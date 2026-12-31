//! Columnar logical types ([`LogicalType`]), temporal metadata ([`TimeUnit`], [`TimezoneTable`]),
//! owned scalar values ([`ScalarValue`]), and cross-type widening/coercion helpers.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;

use super::{VARIANT_EMPTY_METADATA, decode_variant_framed};

/// Resolution unit for [`LogicalType::Timestamp64`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum TimeUnit {
    /// Whole seconds since Unix epoch.
    Second = 0,
    /// Milliseconds since Unix epoch.
    Millisecond = 1,
    /// Microseconds since Unix epoch.
    Microsecond = 2,
    /// Nanoseconds since Unix epoch.
    Nanosecond = 3,
}

impl TimeUnit {
    /// Number of ticks per second for this resolution unit.
    #[inline(always)]
    #[must_use]
    pub(crate) const fn ticks_per_sec(self) -> i128 {
        match self {
            Self::Second => 1,
            Self::Millisecond => 1_000,
            Self::Microsecond => 1_000_000,
            Self::Nanosecond => 1_000_000_000,
        }
    }

    /// Converts `ticks` from `self` resolution to `dst` resolution with checked overflow.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn convert_ticks(self, ticks: i64, dst: Self) -> Option<i64> {
        if self == dst {
            return Some(ticks);
        }
        let (st, dt) = (self.ticks_per_sec(), dst.ticks_per_sec());
        let t = i128::from(ticks);
        let scaled = if dt > st {
            t.checked_mul(dt / st)?
        } else {
            t.div_euclid(st / dt)
        };
        i64::try_from(scaled).ok()
    }
}

/// Converts `(ticks, unit)` into exact signed 128-bit nanoseconds since the Unix epoch without
/// overflow for any `i64` tick count.
#[inline(always)]
#[must_use]
pub(crate) const fn timestamp_to_nanos(ticks: i64, unit: TimeUnit) -> i128 {
    (ticks as i128) * (1_000_000_000 / unit.ticks_per_sec())
}

/// Schema-level interned timezone name table for [`LogicalType::Timestamp64::tz_id`].
///
/// Preserves the `.sty`/Parquet/TOML convention:
/// - `0` ([`Self::NAIVE`]): naive / no timezone (`None`),
/// - `1` ([`Self::UTC`]): `"UTC"`,
/// - `>= 2`: index `(tz_id - 2)` into the table's custom zone names (e.g. `"America/New_York"`,
///   `"Europe/Zurich"`, `"+05:30"`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct TimezoneTable {
    timezones: Vec<Box<str>>,
    index: alloc::collections::BTreeMap<Box<str>, u16>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<TimezoneTable>();
};

impl TimezoneTable {
    /// Reserved `tz_id` for naive timestamps (no timezone).
    pub const NAIVE: u16 = 0;
    /// Reserved `tz_id` for `"UTC"`.
    pub const UTC: u16 = 1;

    /// Creates an empty [`TimezoneTable`] (containing only the implicit `0 = naive` and `1 = UTC`
    /// entries).
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self {
            timezones: Vec::new(),
            index: alloc::collections::BTreeMap::new(),
        }
    }

    crate::model::ref_getters! {
        /// Returns custom timezone names indexed by `tz_id - 2`.
        fn as_slice -> &[Box<str>] = |s| s.timezones.as_slice();
        /// Returns the number of custom (`tz_id >= 2`) timezones stored in this table.
        fn len -> usize = |s| s.timezones.len();
        /// Returns `true` if no custom (`tz_id >= 2`) timezones are registered.
        fn is_empty -> bool = |s| s.timezones.is_empty();
    }

    /// Looks up the `tz_id` for `tz` without mutating the table.
    #[must_use]
    pub fn lookup(&self, tz: Option<&str>) -> Option<u16> {
        match tz {
            None | Some("") => Some(Self::NAIVE),
            Some("UTC") => Some(Self::UTC),
            Some(name) => self.index.get(name).copied(),
        }
    }

    /// Interns `tz`, returning its `tz_id`, or an error if all `65_534` custom slots are full.
    pub fn try_intern(&mut self, tz: Option<&str>) -> Result<u16, crate::model::SourceError> {
        if let Some(id) = self.lookup(tz) {
            return Ok(id);
        }
        let name = tz.unwrap_or("");
        let id = self
            .timezones
            .len()
            .checked_add(2)
            .and_then(|n| u16::try_from(n).ok())
            .ok_or_else(|| {
                crate::model::SourceError::new(
                    "timezone",
                    crate::model::SourceErrorKind::InvalidArgument,
                    "timezone table exceeded 65,534 custom entries",
                )
            })?;
        let boxed: Box<str> = Box::from(name);
        self.index.insert(boxed.clone(), id);
        self.timezones.push(boxed);
        Ok(id)
    }

    /// Interns `tz`, returning its `tz_id` (`0` for `None`/`""`, `1` for `"UTC"`, `>= 2` for named
    /// zones; falls back to [`Self::UTC`] if the 16-bit table is exhausted).
    pub fn intern(&mut self, tz: Option<&str>) -> u16 {
        self.try_intern(tz).unwrap_or(Self::UTC)
    }

    /// Resolves `tz_id` to its exact timezone string (`None` for `0` or an unregistered ID `>= 2`).
    #[must_use]
    pub fn resolve(&self, tz_id: u16) -> Option<&str> {
        match tz_id {
            Self::NAIVE => None,
            Self::UTC => Some("UTC"),
            id => self.timezones.get((id - 2) as usize).map(Box::as_ref),
        }
    }

    /// Resolves `tz_id` to its timezone string, falling back to `"UTC"` for any non-zero `tz_id`
    /// absent from this table (preserving legacy `tz_id != 0 => UTC` compatibility).
    #[must_use]
    pub fn resolve_or_utc(&self, tz_id: u16) -> Option<&str> {
        match tz_id {
            Self::NAIVE => None,
            Self::UTC => Some("UTC"),
            id => Some(
                self.timezones
                    .get((id - 2) as usize)
                    .map_or("UTC", Box::as_ref),
            ),
        }
    }

    /// Merges all custom timezones from `other` into `self`, returning a dense `old_tz_id ->
    /// new_tz_id` lookup table (or an empty `Vec` when every ID is unchanged), or an error if the
    /// merged table would exceed `65_534` custom entries.
    #[allow(dead_code)]
    pub fn try_merge_from(
        &mut self,
        other: &TimezoneTable,
    ) -> Result<Vec<u16>, crate::model::SourceError> {
        if other.is_empty() {
            return Ok(Vec::new());
        }
        let mut map = Vec::with_capacity(other.timezones.len() + 2);
        map.push(Self::NAIVE);
        map.push(Self::UTC);
        let mut changed = false;
        for (i, name) in other.timezones.iter().enumerate() {
            let old_id = (i as u16).saturating_add(2);
            let new_id = self.try_intern(Some(name.as_ref()))?;
            if new_id != old_id {
                changed = true;
            }
            map.push(new_id);
        }
        Ok(if changed { map } else { Vec::new() })
    }

    /// Merges all custom timezones from `other` into `self`, returning a dense `old_tz_id ->
    /// new_tz_id` lookup table (or an empty `Vec` when every ID is unchanged).
    ///
    /// Pass the returned slice to [`super::OwnedBatch::remap_timezones`] and
    /// [`LogicalType::remap_timezones`].
    #[allow(dead_code)]
    #[must_use]
    pub fn merge_from(&mut self, other: &TimezoneTable) -> Vec<u16> {
        if other.is_empty() {
            return Vec::new();
        }
        let mut map = Vec::with_capacity(other.timezones.len() + 2);
        map.push(Self::NAIVE);
        map.push(Self::UTC);
        let mut changed = false;
        for (i, name) in other.timezones.iter().enumerate() {
            let old_id = (i as u16).saturating_add(2);
            let new_id = self.intern(Some(name.as_ref()));
            if new_id != old_id {
                changed = true;
            }
            map.push(new_id);
        }
        if changed { map } else { Vec::new() }
    }
}

#[inline]
pub(crate) fn remap_tz_id(id: u16, map: &[u16]) -> u16 {
    if id < 2 {
        id
    } else {
        map.get(usize::from(id)).copied().unwrap_or(id)
    }
}

/// Logical type metadata attached to every [`super::ColumnVector`].
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum LogicalType {
    /// Always-null column.
    Null,
    /// Boolean value (`false`/`true`).
    Bool,
    /// 32-bit signed integer.
    Int32,
    /// 64-bit signed integer.
    Int64,
    /// 64-bit unsigned integer.
    UInt64,
    /// IEEE-754 64-bit floating-point number.
    Float64,
    /// Fixed-point decimal backed by `i32` (`precision <= 9`), `i64` (`<= 18`), or `i128` (`<= 38`).
    Decimal {
        /// Total decimal digits (`1..=38`).
        precision: u8,
        /// Fractional scale (may be negative).
        scale: i8,
    },
    /// Days since the Unix epoch (`1970-01-01`).
    Date32,
    /// 64-bit timestamp ticks with unit and interned timezone identifier.
    Timestamp64 {
        /// Tick resolution.
        unit: TimeUnit,
        /// Interned timezone identifier (`0` = naive / no timezone).
        tz_id: u16,
    },
    /// UTF-8 string stored via [`super::StringView`].
    Utf8,
    /// Arbitrary binary byte string stored via [`super::StringView`].
    Binary,
    /// Dictionary-encoded column with `key_bits`-wide integer keys and `value_type` values.
    Dict {
        /// Key bit width (for example, `16` or `32`).
        key_bits: u8,
        /// Logical type of dictionary values.
        value_type: Box<LogicalType>,
    },
    /// Parquet VARIANT v1 semi-structured column owning its backing buffers.
    Variant,
    /// Fixed-schema nested struct column with named child fields.
    Struct(Arc<[(Box<str>, LogicalType)]>),
    /// Variable-length list column with Arrow-style `u32` offsets over child elements.
    List(Box<LogicalType>),
}

impl LogicalType {
    /// Strips any wrapping [`LogicalType::Dict`] layers, returning the underlying value type.
    #[inline]
    #[must_use]
    pub fn unwrap_dict(&self) -> &Self {
        let mut cur = self;
        while let Self::Dict { value_type, .. } = cur {
            cur = value_type;
        }
        cur
    }

    /// Returns `true` for numeric types (`Int32`, `Int64`, `UInt64`, `Float64`, `Decimal`),
    /// unwrapping any dictionary encoding.
    #[inline]
    #[must_use]
    pub fn is_numeric(&self) -> bool {
        matches!(
            self.unwrap_dict(),
            Self::Int32 | Self::Int64 | Self::UInt64 | Self::Float64 | Self::Decimal { .. }
        )
    }

    /// Remaps all custom [`TimezoneTable`] IDs inside this logical type in place using `map` (as
    /// returned by [`TimezoneTable::merge_from`]).
    #[allow(dead_code)]
    pub fn remap_timezones(&mut self, map: &[u16]) {
        if map.is_empty() {
            return;
        }
        match self {
            Self::Timestamp64 { tz_id, .. } => *tz_id = remap_tz_id(*tz_id, map),
            Self::Dict { value_type, .. } => value_type.remap_timezones(map),
            Self::Struct(fields) => {
                let mut updated: Vec<(Box<str>, LogicalType)> = fields.to_vec();
                for (_, fty) in &mut updated {
                    fty.remap_timezones(map);
                }
                *fields = Arc::from(updated);
            }
            Self::List(inner) => inner.remap_timezones(map),
            _ => {}
        }
    }
}

/// Owned compact scalar value for constants, predicates, statistics, and row materialization.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum ScalarValue {
    /// SQL/JSON `null`.
    Null,
    /// Missing / absent field value (distinct from `Null` in `Sq` and semi-structured projection).
    Absent,
    /// Boolean scalar.
    Bool(bool),
    /// 32-bit signed integer (also represents narrow `Decimal`).
    Int32(i32),
    /// 64-bit signed integer (also represents medium `Decimal`).
    Int64(i64),
    /// 64-bit unsigned integer.
    UInt64(u64),
    /// 128-bit signed integer.
    Int128(i128),
    /// Exact lossless 128-bit scaled decimal.
    Decimal128 {
        /// Unscaled 128-bit integer mantissa.
        value: i128,
        /// Total decimal precision (`1..=38`).
        precision: u8,
        /// Fractional decimal scale.
        scale: i8,
    },
    /// Days since Unix epoch (`1970-01-01`).
    Date32(i32),
    /// Lossless 64-bit timestamp with unit and interned timezone identifier.
    Timestamp64 {
        /// Ticks since Unix epoch in `unit`.
        ticks: i64,
        /// Interned timezone identifier (`0` = naive / no timezone).
        tz_id: u16,
        /// Tick resolution unit.
        unit: TimeUnit,
    },
    /// 64-bit IEEE-754 float.
    Float64(f64),
    /// Owned UTF-8 string.
    Utf8(String),
    /// Owned raw byte sequence.
    Binary(Vec<u8>),
    /// Owned length-prefixed Parquet VARIANT v1 payload (`[meta_len: u32 LE][metadata][value]`).
    /// Construct with [`ScalarValue::variant`] and inspect with [`ScalarValue::variant_parts`].
    Variant(Vec<u8>),
    /// Owned nested struct value preserving field names and values.
    Struct(Vec<(Box<str>, ScalarValue)>),
    /// Owned nested list of scalar elements.
    List(Vec<ScalarValue>),
}

impl ScalarValue {
    /// Remaps all custom [`TimezoneTable`] IDs inside this scalar value in place using `map` (as
    /// returned by [`TimezoneTable::merge_from`]).
    #[allow(dead_code)]
    pub fn remap_timezones(&mut self, map: &[u16]) {
        if map.is_empty() {
            return;
        }
        match self {
            Self::Timestamp64 { tz_id, .. } => *tz_id = remap_tz_id(*tz_id, map),
            Self::Struct(fields) => {
                for (_, val) in fields {
                    val.remap_timezones(map);
                }
            }
            Self::List(items) => {
                for item in items {
                    item.remap_timezones(map);
                }
            }
            _ => {}
        }
    }

    /// Estimates `(heap_bytes, node_count)` iteratively using a fixed 16-slot stack worklist
    /// (spilling to a `Vec` only beyond 16 queued descendants), avoiding recursion stack overflow.
    #[must_use]
    pub fn heap_size_and_nodes(&self) -> (usize, usize) {
        let mut heap = Vec::new();
        self.heap_size_and_nodes_with_scratch(&mut heap)
    }

    /// Like [`Self::heap_size_and_nodes`], reusing the caller-supplied spill buffer across calls
    /// to avoid repeated allocations on wide rows.
    #[must_use]
    pub fn heap_size_and_nodes_with_scratch<'a>(
        &'a self,
        heap: &mut Vec<&'a ScalarValue>,
    ) -> (usize, usize) {
        heap.clear();
        let mut inline: [Option<&ScalarValue>; 16] = [None; 16];
        let mut inline_len = 1usize;
        inline[0] = Some(self);
        let entry_sz = core::mem::size_of::<(Box<str>, ScalarValue)>();
        let val_sz = core::mem::size_of::<ScalarValue>();
        let mut bytes = val_sz;
        let mut nodes = 0usize;

        while let Some(v) = heap.pop().or_else(|| {
            if inline_len > 0 {
                inline_len -= 1;
                inline[inline_len].take()
            } else {
                None
            }
        }) {
            nodes = nodes.saturating_add(1);
            match v {
                Self::Utf8(s) => bytes = bytes.saturating_add(s.len()),
                Self::Binary(b) | Self::Variant(b) => bytes = bytes.saturating_add(b.len()),
                Self::List(items) => {
                    bytes = bytes.saturating_add(items.len().saturating_mul(val_sz));
                    for item in items {
                        if inline_len < inline.len() {
                            inline[inline_len] = Some(item);
                            inline_len += 1;
                        } else {
                            heap.push(item);
                        }
                    }
                }
                Self::Struct(fields) => {
                    for (k, fv) in fields {
                        bytes = bytes.saturating_add(k.len().saturating_add(entry_sz));
                        if inline_len < inline.len() {
                            inline[inline_len] = Some(fv);
                            inline_len += 1;
                        } else {
                            heap.push(fv);
                        }
                    }
                }
                _ => {}
            }
        }
        (bytes, nodes)
    }

    /// Estimates the total byte footprint of this [`ScalarValue`] iteratively (never recurses).
    #[inline]
    #[must_use]
    pub fn heap_size(&self) -> usize {
        self.heap_size_and_nodes().0
    }

    /// Estimates heap bytes owned by this [`ScalarValue`] beyond `size_of::<Self>()`.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn heap_bytes(&self) -> usize {
        match self {
            Self::Utf8(s) => s.len(),
            Self::Binary(b) | Self::Variant(b) => b.len(),
            Self::List(_) | Self::Struct(_) => self
                .heap_size()
                .saturating_sub(core::mem::size_of::<Self>()),
            _ => 0,
        }
    }

    /// Constructs a self-contained [`ScalarValue::Variant`] carrying Parquet VARIANT v1
    /// `metadata` and `value` bytes in length-prefixed framing (`[meta_len: u32 LE][meta][val]`).
    #[must_use]
    pub fn variant(metadata: &[u8], value: &[u8]) -> Self {
        let mut out = Vec::new();
        frame_variant_into(metadata, value, &mut out);
        Self::Variant(out)
    }

    crate::model::ref_getters! {
        /// Returns `(metadata, value)` slices if this scalar is a validly framed `Variant`.
        fn variant_parts -> Option<(&[u8], &[u8])> = |s| match s { Self::Variant(b) => decode_variant_framed(b), _ => None };
        /// Returns `true` if this scalar is [`ScalarValue::Null`].
        fn is_null -> bool = |s| matches!(s, Self::Null);
        /// Returns `true` if this scalar is [`ScalarValue::Absent`].
        fn is_absent -> bool = |s| matches!(s, Self::Absent);
        /// Returns `true` if this scalar is [`ScalarValue::Null`] or [`ScalarValue::Absent`].
        fn is_null_or_absent -> bool = |s| matches!(s, Self::Null | Self::Absent);
    }

    /// Borrows this scalar as a zero-allocation 24-byte `Copy` [`crate::model::value_view::ValueView`].
    #[must_use]
    pub(crate) fn as_view(&self) -> crate::model::value_view::ValueView<'_> {
        use crate::model::value_view::ValueView;
        match self {
            Self::Null => ValueView::Null,
            Self::Absent => ValueView::Absent,
            &Self::Bool(b) => ValueView::Bool(b),
            &Self::Int32(v) => ValueView::Int32(v),
            &Self::Int64(v) => ValueView::Int64(v),
            &Self::UInt64(v) => ValueView::UInt64(v),
            &Self::Int128(v) => ValueView::int128(v),
            &Self::Decimal128 {
                value,
                precision,
                scale,
            } => ValueView::decimal128(value, precision, scale),
            &Self::Date32(d) => ValueView::Date32(d),
            &Self::Timestamp64 { ticks, tz_id, unit } => {
                ValueView::Timestamp64 { ticks, unit, tz_id }
            }
            &Self::Float64(f) => ValueView::Float64(f),
            Self::Utf8(s) => ValueView::Utf8(s.as_bytes()),
            Self::Binary(b) => ValueView::Binary(b.as_slice()),
            Self::Variant(b) => ValueView::Variant(b.as_slice()),
            Self::List(items) => ValueView::List(items.as_slice()),
            Self::Struct(fields) => ValueView::Struct(fields.as_slice()),
        }
    }

    /// Maps this scalar value to its corresponding [`LogicalType`].
    #[inline]
    #[must_use]
    pub fn logical_type(&self) -> LogicalType {
        self.as_view().logical_type()
    }
}

/// Writes length-prefixed Parquet VARIANT v1 framing (`[meta_len: u32 LE][meta][val]`) into `out`.
#[inline]
pub(crate) fn frame_variant_into(metadata: &[u8], value: &[u8], out: &mut Vec<u8>) {
    let meta = if metadata.is_empty() {
        &VARIANT_EMPTY_METADATA[..]
    } else {
        metadata
    };
    out.clear();
    out.reserve(4 + meta.len() + value.len());
    out.extend_from_slice(&(meta.len() as u32).to_le_bytes());
    out.extend_from_slice(meta);
    out.extend_from_slice(value);
}

/// Widens two [`LogicalType`]s into their common supertype across heterogeneous rows/files.
#[doc(hidden)]
pub fn widen_logical_type(cur: &LogicalType, next: &LogicalType) -> LogicalType {
    use LogicalType as L;
    const D20: L = L::Decimal {
        precision: 20,
        scale: 0,
    };
    const D38: L = L::Decimal {
        precision: 38,
        scale: 0,
    };
    let (a, b) = (cur.unwrap_dict(), next.unwrap_dict());
    if *a == L::Null {
        return b.clone();
    }
    if *b == L::Null || a == b {
        return a.clone();
    }
    let is_int = |t: &L| matches!(t, L::Int32 | L::Int64 | L::UInt64);
    let is_num = |t: &L| is_int(t) || matches!(t, L::Decimal { .. });
    match (a, b) {
        (L::Int32, L::Int64) | (L::Int64, L::Int32) => L::Int64,
        _ if (*a == L::Float64 && is_num(b)) || (*b == L::Float64 && is_num(a)) => L::Float64,
        _ if (is_int(a) || *a == D20) && (is_int(b) || *b == D20) => D20,
        _ if (is_int(a) || matches!(a, L::Decimal { scale: 0, .. }))
            && (is_int(b) || matches!(b, L::Decimal { scale: 0, .. })) =>
        {
            D38
        }
        (L::List(ea), L::List(eb)) => L::List(alloc::boxed::Box::new(widen_logical_type(ea, eb))),
        (L::Struct(fa), L::Struct(fb)) => {
            let mut merged: Vec<(alloc::boxed::Box<str>, L)> = fa.to_vec();
            for (k, vty) in fb.iter() {
                if let Some((_, existing)) = merged.iter_mut().find(|(ek, _)| ek == k) {
                    *existing = widen_logical_type(existing, vty);
                } else {
                    merged.push((k.clone(), vty.clone()));
                }
            }
            L::Struct(alloc::sync::Arc::from(merged))
        }
        _ => L::Variant,
    }
}

/// Coerces `val` to match a widened target [`LogicalType`] produced by [`widen_logical_type`].
#[doc(hidden)]
pub fn coerce_scalar_to_type(ty: &LogicalType, val: ScalarValue) -> ScalarValue {
    use LogicalType as L;
    use ScalarValue as S;
    match (ty, val) {
        (L::List(elem_ty), S::List(xs)) => S::List(
            xs.into_iter()
                .map(|el| coerce_scalar_to_type(elem_ty, el))
                .collect(),
        ),
        (L::Struct(fields), S::Struct(pairs)) => {
            let out = pairs
                .into_iter()
                .map(|(k, v)| {
                    let target = fields
                        .iter()
                        .find(|(fk, _)| fk == &k)
                        .map_or(&L::Variant, |(_, ft)| ft);
                    (k, coerce_scalar_to_type(target, v))
                })
                .collect();
            S::Struct(out)
        }
        (L::Float64, S::Decimal128 { value, scale, .. }) => {
            S::Float64(crate::model::decimal::decimal_to_f64(value, scale))
        }
        (_, val) => {
            let iv = match val {
                S::Int32(n) => Some(i128::from(n)),
                S::Int64(n) => Some(i128::from(n)),
                S::UInt64(n) => Some(i128::from(n)),
                S::Decimal128 {
                    value, scale: 0, ..
                } => Some(value),
                _ => None,
            };
            match (ty, iv) {
                (L::Int64, Some(n)) if matches!(val, S::Int32(_)) => S::Int64(n as i64),
                (L::Float64, Some(n)) => S::Float64(n as f64),
                (
                    &L::Decimal {
                        precision,
                        scale: 0,
                    },
                    Some(value),
                ) => S::Decimal128 {
                    value,
                    precision,
                    scale: 0,
                },
                _ => val,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timezone_table_preserves_naive_utc_and_named_zones() {
        let mut tzs = TimezoneTable::new();
        assert!(tzs.is_empty());
        assert_eq!(tzs.intern(None), TimezoneTable::NAIVE);
        assert_eq!(tzs.intern(Some("")), TimezoneTable::NAIVE);
        assert_eq!(tzs.intern(Some("UTC")), TimezoneTable::UTC);
        assert_eq!(tzs.intern(Some("America/New_York")), 2);
        assert_eq!(tzs.intern(Some("Europe/Zurich")), 3);
        assert_eq!(tzs.intern(Some("+05:30")), 4);
        assert_eq!(tzs.intern(Some("America/New_York")), 2);
        assert_eq!(tzs.len(), 3);

        assert_eq!(tzs.resolve(0), None);
        assert_eq!(tzs.resolve(1), Some("UTC"));
        assert_eq!(tzs.resolve(2), Some("America/New_York"));
        assert_eq!(tzs.resolve(3), Some("Europe/Zurich"));
        assert_eq!(tzs.resolve(4), Some("+05:30"));
        assert_eq!(tzs.resolve(99), None);
        assert_eq!(tzs.resolve_or_utc(99), Some("UTC"));
        assert_eq!(tzs.resolve_or_utc(0), None);
    }

    #[test]
    fn coerce_scalar_decimal128_to_float64_applies_scale() {
        assert_eq!(
            coerce_scalar_to_type(
                &LogicalType::Float64,
                ScalarValue::Decimal128 {
                    value: 12_345,
                    precision: 9,
                    scale: 2,
                },
            ),
            ScalarValue::Float64(123.45)
        );
        assert_eq!(
            coerce_scalar_to_type(
                &LogicalType::Float64,
                ScalarValue::Decimal128 {
                    value: 5,
                    precision: 9,
                    scale: -2,
                },
            ),
            ScalarValue::Float64(500.0)
        );
    }
}
