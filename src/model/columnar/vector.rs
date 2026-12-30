//! Physical column storage (`ColumnData`), compact dictionary key arrays (`DictKeys`), and pure
//! Arrow typed column vectors (`ColumnVector`) owning their own per-column backing buffers.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use super::variant::VariantColumn;
use super::{
    BudgetAccount, BufferBacking, BufferBackingList, LogicalType, ScalarValue, StringView,
    TrackedBuf, ValidityBitmap,
};

const MAX_PACK_BUF_BYTES: usize = 1 << 30;

/// Physical dictionary index storage using `u16` whenever cardinality `<= u16::MAX` (halving key
/// RAM and cache bandwidth) and widening to `u32` for larger dictionaries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DictKeys {
    /// 16-bit dictionary codes (used whenever dictionary cardinality `<= u16::MAX`).
    U16(Vec<u16>),
    /// 32-bit dictionary codes for high-cardinality dictionaries.
    U32(Vec<u32>),
}

macro_rules! for_dict_keys {
    ($self:expr, $v:ident => $body:expr) => {
        match $self {
            DictKeys::U16($v) => $body,
            DictKeys::U32($v) => $body,
        }
    };
}

impl DictKeys {
    /// Builds [`DictKeys`] from owned `u32` codes, choosing `U16` when `dict_len <= u16::MAX`.
    #[inline]
    #[must_use]
    pub fn from_u32_vec(keys: Vec<u32>, dict_len: usize) -> Self {
        if dict_len <= u16::MAX as usize && keys.iter().all(|&k| k <= u16::MAX as u32) {
            Self::U16(keys.into_iter().map(|k| k as u16).collect())
        } else {
            Self::U32(keys)
        }
    }

    crate::model::ref_getters! {
        /// Returns the number of rows indexed by these keys.
        fn len -> usize = |s| for_dict_keys!(s, v => v.len());
        /// Returns `true` if `self.len() == 0`.
        fn is_empty -> bool = |s| s.len() == 0;
        /// Returns the physical key bit width (`16` or `32`).
        fn key_bits -> u8 = |s| match s { Self::U16(_) => 16, Self::U32(_) => 32 };
        /// Estimates heap bytes occupied by this key vector.
        fn estimated_bytes -> usize = |s| s.len().saturating_mul(usize::from(s.key_bits() / 8));
    }

    /// Returns the dictionary entry index for row `row`.
    #[inline(always)]
    #[must_use]
    pub fn get(&self, row: usize) -> usize {
        for_dict_keys!(self, v => v[row] as usize)
    }

    /// Appends one dictionary code, widening `U16` to `U32` if `code > u16::MAX`.
    #[inline]
    pub fn push(&mut self, code: u32) {
        match self {
            Self::U16(v) => match u16::try_from(code) {
                Ok(c) => v.push(c),
                Err(_) => {
                    let mut wide: Vec<u32> = v.iter().map(|&x| u32::from(x)).collect();
                    wide.push(code);
                    *self = Self::U32(wide);
                }
            },
            Self::U32(v) => v.push(code),
        }
    }

    /// Clears all keys while preserving allocated capacity.
    #[inline]
    pub fn clear(&mut self) {
        for_dict_keys!(self, v => v.clear());
    }

    /// Compacts keys to retain only the row indices listed in `sel`.
    #[inline]
    pub fn compact_by_sel(&mut self, sel: &[u32]) {
        for_dict_keys!(self, v => compact_vec_by_sel(v, sel));
    }

    /// Appends `other` keys into `self`, widening `U16` to `U32` if `other` is `U32`.
    pub fn extend_from(&mut self, other: &Self) {
        match (self, other) {
            (Self::U16(d), Self::U16(s)) => d.extend_from_slice(s),
            (Self::U32(d), Self::U32(s)) => d.extend_from_slice(s),
            (Self::U32(d), Self::U16(s)) => d.extend(s.iter().map(|&k| u32::from(k))),
            (dst @ Self::U16(_), Self::U32(s)) => {
                let Self::U16(old) = core::mem::replace(dst, Self::U32(Vec::new())) else {
                    unreachable!()
                };
                let mut widened = Vec::with_capacity(old.len() + s.len());
                widened.extend(old.into_iter().map(u32::from));
                widened.extend_from_slice(s);
                *dst = Self::U32(widened);
            }
        }
    }
}

/// Decoupled physical storage backing a [`ColumnVector`].
#[derive(Debug, Clone)]
#[non_exhaustive]
pub enum ColumnData<'src> {
    /// Contiguous `i32` array (backs `Int32`, `Date32`, `Decimal(p <= 9)`).
    FlatI32(Vec<i32>),
    /// Contiguous `i64` array (backs `Int64`, `Timestamp64`, `Decimal(p <= 18)`).
    FlatI64(Vec<i64>),
    /// Contiguous `u64` array (backs `UInt64`).
    FlatU64(Vec<u64>),
    /// Contiguous `i128` array (backs `Decimal(p <= 38)`).
    FlatI128(Vec<i128>),
    /// Contiguous IEEE-754 `f64` array (backs `Float64`).
    FlatF64(Vec<f64>),
    /// Contiguous 1-byte-per-row boolean array (`0` = false, `1` = true).
    FlatBool(Vec<u8>),
    /// Contiguous 16-byte Arrow `Utf8View`/`BinaryView` array owning its backing buffers.
    StringView {
        /// Per-row relocatable 16-byte views.
        views: Vec<StringView>,
        /// Per-column backing buffers referenced by out-of-line views.
        buffers: BufferBackingList<'src>,
    },
    /// Dictionary-encoded column mapping per-row `u16`/`u32` keys into a shared `Arc` value table.
    Dictionary {
        /// Row-to-dictionary index table (`U16` when cardinality `<= u16::MAX`, else `U32`).
        keys: DictKeys,
        /// Distinct shared dictionary value table (never nested `Dict<Dict<T>>`).
        values: Arc<ColumnVector<'src>>,
    },
    /// Run-length-1 constant vector repeating `value` for `len` rows.
    Constant {
        /// Repeated scalar value.
        value: ScalarValue,
        /// Logical row count.
        len: usize,
    },
    /// Boxed Parquet VARIANT v1 column owning its own backing buffers and metadata.
    Variant(Box<VariantColumn<'src>>),
    /// Fixed-schema nested struct column storing named child column vectors of length `len`.
    Struct {
        /// Named child column vectors, each having `field.len() == len`.
        fields: Vec<(Box<str>, ColumnVector<'src>)>,
        /// Physical row count (preserved even for 0-field structs).
        len: usize,
    },
    /// Arrow-compatible variable-length list column (`offsets.len() == rows + 1`).
    List {
        /// Monotonic element offsets into `values` (`offsets[0] == 0`, `offsets.len() == rows + 1`).
        offsets: Vec<u32>,
        /// Flattened child element column vector.
        values: Box<ColumnVector<'src>>,
    },
}

macro_rules! for_flat_data {
    ($data:expr, $v:ident => $body:expr, $rest:tt) => {
        match $data {
            ColumnData::FlatI32($v) => $body,
            ColumnData::FlatI64($v) => $body,
            ColumnData::FlatU64($v) => $body,
            ColumnData::FlatI128($v) => $body,
            ColumnData::FlatF64($v) => $body,
            ColumnData::FlatBool($v) => $body,
            _ => $rest,
        }
    };
}

macro_rules! map_flat_owned {
    ($data:expr, $($var:ident),+ ; $other:pat => $rest:expr) => {
        match $data {
            $(ColumnData::$var(v) => ColumnData::$var(v),)+
            $other => $rest,
        }
    };
}

impl<'src> ColumnData<'src> {
    /// Returns the number of physical rows stored in this column payload.
    #[inline]
    #[must_use]
    pub fn len(&self) -> usize {
        for_flat_data!(self, v => v.len(), {
            match self {
                Self::StringView { views, .. } => views.len(),
                Self::Dictionary { keys, .. } => keys.len(),
                Self::Constant { len, .. } | Self::Struct { len, .. } => *len,
                Self::Variant(v) => v.len(),
                Self::List { offsets, .. } => offsets.len().saturating_sub(1),
                _ => unreachable!(),
            }
        })
    }

    /// Returns `true` if `self.len() == 0`.
    #[inline]
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// Unique `'static` identity token for an immutable shared dictionary table.
///
/// Cloning a [`ColumnVector`] resets the token and weak self-reference to `None` so a mutated
/// clone can never alias the original dictionary's cached probe or aggregation mappings, while
/// sharing an immutable `Arc<ColumnVector<'static>>` preserves pointer identity and enables O(1)
/// zero-clone `into_owned` / gather upgrades across lifetime boundaries with zero reference cycles.
#[derive(Default)]
struct DictTag {
    token: Option<Arc<()>>,
    static_self: Option<alloc::sync::Weak<ColumnVector<'static>>>,
}

impl core::fmt::Debug for DictTag {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_tuple("DictTag")
            .field(&self.token.is_some())
            .finish()
    }
}

impl Clone for DictTag {
    #[inline]
    fn clone(&self) -> Self {
        Self::default()
    }
}

/// Pure Arrow typed columnar array pairing logical type, physical data (with per-column backing
/// buffers), an inline Arrow [`ValidityBitmap`], and an optional 8-byte boxed `absent` bitmap.
///
/// **Invariant:** Whenever `absent` has bit `row == 1`, `validity` has bit `row == 0`.
#[derive(Debug, Clone)]
pub struct ColumnVector<'src> {
    /// Logical type metadata.
    pub logical_type: LogicalType,
    /// Physical storage representation.
    pub data: ColumnData<'src>,
    validity: Option<ValidityBitmap>,
    absent: Option<Box<ValidityBitmap>>,
    dict_tag: DictTag,
}

const _: () = {
    assert!(core::mem::size_of::<Option<Box<ValidityBitmap>>>() == core::mem::size_of::<usize>());
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<ColumnVector<'static>>();
};

#[inline]
pub(crate) fn compact_vec_by_sel<T: Copy>(vec: &mut Vec<T>, sel: &[u32]) {
    if sel.is_empty() {
        vec.clear();
        return;
    }
    if sel.windows(2).all(|w| w[0] < w[1]) {
        for (dst, &src) in sel.iter().enumerate() {
            vec[dst] = vec[src as usize];
        }
        vec.truncate(sel.len());
    } else {
        *vec = sel.iter().map(|&src| vec[src as usize]).collect();
    }
}

#[inline(always)]
fn pad_bitmap(bm: &mut ValidityBitmap, target: usize, fill: bool) {
    while bm.len() < target {
        bm.push(fill);
    }
}

#[inline]
fn normalize_validity_and_absent(
    len: usize,
    validity: Option<ValidityBitmap>,
    absent: Option<Box<ValidityBitmap>>,
) -> (Option<ValidityBitmap>, Option<Box<ValidityBitmap>>) {
    if validity.is_none() && absent.is_none() {
        return (None, None);
    }
    let target = len
        .max(validity.as_ref().map_or(0, ValidityBitmap::len))
        .max(absent.as_deref().map_or(0, ValidityBitmap::len));
    let absent = absent.and_then(|mut a| {
        pad_bitmap(&mut a, target, false);
        (a.count_valid() > 0).then_some(a)
    });
    let mut val = match (validity, absent.is_some()) {
        (Some(mut v), _) => {
            pad_bitmap(&mut v, target, true);
            Some(v)
        }
        (None, true) => Some(ValidityBitmap::all_valid(target)),
        (None, false) => None,
    };
    if let (Some(v), Some(a)) = (&mut val, &absent) {
        for i in 0..target {
            if a.is_valid(i) {
                v.set_null(i);
            }
        }
    }
    (val.filter(|v| !v.all_are_valid()), absent)
}

#[inline]
fn lift_dict_validity_and_absent(
    keys: &DictKeys,
    values: &ColumnVector<'_>,
    mut validity: Option<ValidityBitmap>,
    mut absent: Option<Box<ValidityBitmap>>,
) -> (Option<ValidityBitmap>, Option<Box<ValidityBitmap>>) {
    let const_null = matches!(
        &values.data,
        ColumnData::Constant {
            value: ScalarValue::Null,
            ..
        }
    );
    let const_abs = matches!(
        &values.data,
        ColumnData::Constant {
            value: ScalarValue::Absent,
            ..
        }
    );
    let inner_val = values.validity.is_some() || const_null || const_abs;
    let inner_abs = values.absent.is_some() || const_abs;
    if !inner_val && !inner_abs {
        return (validity, absent);
    }
    let len = keys.len();
    if inner_abs {
        let ab = absent.get_or_insert_with(|| Box::new(ValidityBitmap::all_null(len)));
        pad_bitmap(ab, len, false);
        for dst in 0..len {
            if validity
                .as_ref()
                .is_none_or(|bm| dst >= bm.len() || bm.is_valid(dst))
                && (const_abs || values.is_absent(keys.get(dst)))
            {
                ab.set_valid(dst);
            }
        }
    }
    if inner_val {
        let bm = validity.get_or_insert_with(|| ValidityBitmap::all_valid(len));
        pad_bitmap(bm, len, true);
        for dst in 0..len {
            if bm.is_valid(dst) && (const_null || const_abs || !values.is_valid(keys.get(dst))) {
                bm.set_null(dst);
            }
        }
    }
    (validity, absent)
}

fn normalize_data_bitmaps(
    data: &ColumnData<'_>,
    mut validity: Option<ValidityBitmap>,
    mut absent: Option<Box<ValidityBitmap>>,
) -> (Option<ValidityBitmap>, Option<Box<ValidityBitmap>>) {
    match data {
        ColumnData::Dictionary { keys, values } => {
            (validity, absent) = lift_dict_validity_and_absent(keys, values, validity, absent);
        }
        ColumnData::Variant(vc) => {
            let len = vc.values.len();
            for (i, sv) in vc.values.iter().enumerate() {
                if sv.is_empty() || sv.inline_bytes() == Some(&[0u8]) {
                    let bm = validity.get_or_insert_with(|| ValidityBitmap::all_valid(len));
                    pad_bitmap(bm, len, true);
                    bm.set_null(i);
                }
            }
        }
        ColumnData::Constant { value, len } if *len > 0 => {
            if value.is_absent() {
                validity = Some(ValidityBitmap::all_null(*len));
                absent = Some(Box::new(ValidityBitmap::all_valid(*len)));
            } else if value.is_null() {
                validity = Some(ValidityBitmap::all_null(*len));
            }
        }
        _ => {}
    }
    normalize_validity_and_absent(data.len(), validity, absent)
}

pub(crate) fn compact_views_and_buffers<'src>(
    views: &mut [StringView],
    buffers: &mut BufferBackingList<'src>,
    validity: Option<&ValidityBitmap>,
    sel: Option<&[u32]>,
    raw_len: usize,
    default_view: StringView,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> bool {
    let backing_bytes: usize = buffers.as_slice().iter().map(BufferBacking::len).sum();
    if backing_bytes == 0 {
        return false;
    }
    let active = sel.map(|indices| {
        let mut m = vec![false; views.len()];
        for &r in indices {
            if let Some(slot) = m.get_mut(r as usize) {
                *slot = true;
            }
        }
        m
    });
    let is_live = |idx: usize| {
        active.as_ref().map_or(idx < raw_len, |m| m[idx])
            && validity.is_none_or(|bm| bm.is_valid(idx))
    };
    let live_bytes: usize = views
        .iter()
        .enumerate()
        .filter(|&(i, sv)| is_live(i) && !sv.is_inline())
        .map(|(_, sv)| sv.len())
        .fold(0usize, usize::saturating_add);
    if live_bytes.saturating_mul(4) >= backing_bytes {
        return false;
    }
    if live_bytes == 0 {
        for sv in views.iter_mut().filter(|sv| !sv.is_inline()) {
            *sv = default_view;
        }
        buffers.clear();
        return true;
    }
    let inherited = budget.is_none().then(|| {
        buffers
            .as_slice()
            .iter()
            .find_map(BufferBacking::budget_account)
            .cloned()
    });
    let eff_budget = budget.or(inherited.as_ref().and_then(|o| o.as_ref()));
    let mut rem = 0usize;
    if let Some(acct) = eff_budget {
        if !acct.try_reserve(live_bytes) {
            return false;
        }
        rem = live_bytes;
    }
    let old_slice = buffers.as_slice();
    let (mut new_bufs, mut cur_buf) = (
        BufferBackingList::Empty,
        Vec::with_capacity(live_bytes.min(MAX_PACK_BUF_BYTES)),
    );
    let flush = |cur: &mut Vec<u8>, bufs: &mut BufferBackingList<'src>, rem: &mut usize| {
        if cur.is_empty() {
            return;
        }
        let flushed = core::mem::take(cur);
        let bk = if let Some(acct) = eff_budget {
            let len = flushed.len();
            *rem = rem.saturating_sub(len);
            BufferBacking::from_tracked(Arc::new(TrackedBuf::with_budget(
                flushed,
                len,
                Arc::clone(acct),
            )))
        } else {
            BufferBacking::from_vec(flushed)
        };
        let _ = bufs.push(bk);
    };
    for (idx, sv) in views.iter_mut().enumerate() {
        if !is_live(idx) {
            *sv = default_view;
            continue;
        }
        if sv.is_inline() {
            continue;
        }
        let bytes = sv.as_bytes(old_slice);
        if !cur_buf.is_empty() && cur_buf.len().saturating_add(bytes.len()) > MAX_PACK_BUF_BYTES {
            flush(&mut cur_buf, &mut new_bufs, &mut rem);
        }
        let bidx = u32::try_from(new_bufs.len()).expect("packed buffer count exceeds u32::MAX");
        let off = u32::try_from(cur_buf.len()).expect("packed buffer offset exceeds u32::MAX");
        cur_buf.extend_from_slice(bytes);
        *sv = sv.with_loc(bidx, off);
    }
    flush(&mut cur_buf, &mut new_bufs, &mut rem);
    if let Some(acct) = eff_budget
        && rem > 0
    {
        acct.release(rem);
    }
    *buffers = new_bufs;
    true
}

impl<'src> ColumnVector<'src> {
    /// Creates an all-valid [`ColumnVector`] with `logical_type` and `data`.
    #[inline]
    #[must_use]
    pub fn new(logical_type: LogicalType, data: ColumnData<'src>) -> Self {
        Self::with_validity_and_absent(logical_type, data, None, None)
    }

    /// Creates a [`ColumnVector`] backed by an Arrow-compatible optional [`ValidityBitmap`].
    #[inline]
    #[must_use]
    pub fn with_validity(
        logical_type: LogicalType,
        data: ColumnData<'src>,
        validity: Option<ValidityBitmap>,
    ) -> Self {
        Self::with_validity_and_absent(logical_type, data, validity, None)
    }

    /// Creates a [`ColumnVector`] with explicit `validity` and optional `absent` bitmaps.
    #[must_use]
    pub fn with_validity_and_absent(
        logical_type: LogicalType,
        data: ColumnData<'src>,
        validity: Option<ValidityBitmap>,
        absent: Option<Box<ValidityBitmap>>,
    ) -> Self {
        let (validity, absent) = normalize_data_bitmaps(&data, validity, absent);
        Self {
            logical_type,
            data,
            validity,
            absent,
            dict_tag: DictTag::default(),
        }
    }

    /// Assigns a fresh dictionary identity token after in-place dictionary updates (such as Arrow
    /// delta dictionaries) so downstream caches invalidate prior entries.
    #[inline]
    pub(crate) fn refresh_dict_identity(&mut self) {
        self.dict_tag = DictTag {
            token: Some(Arc::new(())),
            static_self: None,
        };
    }

    /// Returns this dictionary value table's immutable identity token, if sealed.
    #[allow(dead_code)]
    #[inline(always)]
    #[must_use]
    pub(crate) fn dict_identity(&self) -> Option<&Arc<()>> {
        self.dict_tag.token.as_ref()
    }

    /// Upgrades a sealed `'static` dictionary's weak self-reference into the canonical shared
    /// `Arc<ColumnVector<'static>>` in O(1) without cloning buffers or views.
    #[inline(always)]
    #[must_use]
    pub(crate) fn upgrade_static_dict_arc(&self) -> Option<Arc<ColumnVector<'static>>> {
        self.dict_tag
            .static_self
            .as_ref()
            .and_then(alloc::sync::Weak::upgrade)
    }

    /// Converts an immutable sealed dictionary table into an owned `'static` `Arc` preserving its
    /// identity token so downstream operators reuse cross-batch caches across lifetime boundaries.
    #[allow(dead_code)]
    #[must_use]
    pub(crate) fn clone_to_owned_dict_arc(&self) -> Arc<ColumnVector<'static>> {
        if let Some(arc) = self.upgrade_static_dict_arc() {
            return arc;
        }
        let token = self.dict_tag.token.clone();
        let mut owned = self.clone().into_owned();
        Arc::new_cyclic(|weak| {
            owned.dict_tag = DictTag {
                token,
                static_self: Some(weak.clone()),
            };
            owned
        })
    }

    /// Wraps `base` in a [`ColumnData::Dictionary`] indexed by `keys`, flattening nested dicts
    /// and choosing `DictKeys::U16` whenever dictionary cardinality `<= u16::MAX`.
    #[must_use]
    pub fn wrap_dictionary(keys: Vec<u32>, base: &ColumnVector<'src>) -> Self {
        match &base.data {
            ColumnData::Dictionary { keys: ik, values } => {
                Self::compose_dictionary(&keys, ik, Arc::clone(values), base)
            }
            _ => {
                let mut cloned = base.clone();
                cloned.refresh_dict_identity();
                Self::wrap_dictionary_arc(keys, Arc::new(cloned))
            }
        }
    }

    /// Zero-clone variant of [`Self::wrap_dictionary`] taking an already-shared `Arc<ColumnVector>`.
    #[must_use]
    pub fn wrap_dictionary_arc(keys: Vec<u32>, base: Arc<ColumnVector<'src>>) -> Self {
        match &base.data {
            ColumnData::Dictionary { keys: ik, values } => {
                Self::compose_dictionary(&keys, ik, Arc::clone(values), &base)
            }
            _ => {
                let dkeys = DictKeys::from_u32_vec(keys, base.len());
                let lt = LogicalType::Dict {
                    key_bits: dkeys.key_bits(),
                    value_type: Box::new(base.logical_type.clone()),
                };
                Self::new(
                    lt,
                    ColumnData::Dictionary {
                        keys: dkeys,
                        values: base,
                    },
                )
            }
        }
    }

    fn compose_dictionary(
        outer_keys: &[u32],
        inner_keys: &DictKeys,
        inner_values: Arc<ColumnVector<'src>>,
        outer_base: &ColumnVector<'src>,
    ) -> Self {
        let len = outer_keys.len();
        let mut composed = Vec::with_capacity(len);
        let mut val_bm = outer_base
            .validity
            .is_some()
            .then(|| ValidityBitmap::all_valid(len));
        let mut abs_bm = outer_base
            .absent
            .is_some()
            .then(|| ValidityBitmap::all_null(len));
        for (dst, &k) in outer_keys.iter().enumerate() {
            let idx = k as usize;
            composed.push(inner_keys.get(idx) as u32);
            if let Some(bm) = &mut val_bm
                && !outer_base.is_valid(idx)
            {
                bm.set_null(dst);
            }
            if let Some(bm) = &mut abs_bm
                && outer_base.is_absent(idx)
            {
                bm.set_valid(dst);
            }
        }
        let dkeys = DictKeys::from_u32_vec(composed, inner_values.len());
        Self::with_validity_and_absent(
            LogicalType::Dict {
                key_bits: dkeys.key_bits(),
                value_type: Box::new(inner_values.logical_type.unwrap_dict().clone()),
            },
            ColumnData::Dictionary {
                keys: dkeys,
                values: inner_values,
            },
            val_bm,
            abs_bm.map(Box::new),
        )
    }

    /// Allocates an empty [`ColumnVector`] matching `logical_type` with reserved `capacity`.
    #[must_use]
    pub(crate) fn new_empty(logical_type: LogicalType, capacity: usize) -> Self {
        let data = match &logical_type {
            LogicalType::Null => ColumnData::Constant {
                value: ScalarValue::Null,
                len: 0,
            },
            LogicalType::Bool => ColumnData::FlatBool(Vec::with_capacity(capacity)),
            LogicalType::Int32
            | LogicalType::Date32
            | LogicalType::Decimal {
                precision: 0..=9, ..
            } => ColumnData::FlatI32(Vec::with_capacity(capacity)),
            LogicalType::Int64
            | LogicalType::Timestamp64 { .. }
            | LogicalType::Decimal {
                precision: 10..=18, ..
            } => ColumnData::FlatI64(Vec::with_capacity(capacity)),
            LogicalType::UInt64 => ColumnData::FlatU64(Vec::with_capacity(capacity)),
            LogicalType::Float64 => ColumnData::FlatF64(Vec::with_capacity(capacity)),
            LogicalType::Decimal { .. } => ColumnData::FlatI128(Vec::with_capacity(capacity)),
            LogicalType::Utf8 | LogicalType::Binary => ColumnData::StringView {
                views: Vec::with_capacity(capacity),
                buffers: BufferBackingList::Empty,
            },
            LogicalType::Dict {
                key_bits,
                value_type,
            } => ColumnData::Dictionary {
                keys: if *key_bits <= 16 {
                    DictKeys::U16(Vec::with_capacity(capacity))
                } else {
                    DictKeys::U32(Vec::with_capacity(capacity))
                },
                values: Arc::new(Self::new_empty((**value_type).clone(), 0)),
            },
            LogicalType::Variant => {
                ColumnData::Variant(Box::new(VariantColumn::with_capacity(capacity)))
            }
            LogicalType::Struct(fields) => ColumnData::Struct {
                fields: fields
                    .iter()
                    .map(|(n, t)| (n.clone(), Self::new_empty(t.clone(), capacity)))
                    .collect(),
                len: 0,
            },
            LogicalType::List(elem_ty) => {
                let mut offsets = Vec::with_capacity(capacity.saturating_add(1));
                offsets.push(0);
                ColumnData::List {
                    offsets,
                    values: Box::new(Self::new_empty((**elem_ty).clone(), capacity)),
                }
            }
        };
        Self {
            logical_type,
            data,
            validity: None,
            absent: None,
            dict_tag: DictTag::default(),
        }
    }

    crate::model::ref_getters! {
        /// Returns the number of physical rows currently stored in this column.
        fn len -> usize = |s| s.data.len();
        /// Returns `true` if `self.len() == 0`.
        fn is_empty -> bool = |s| s.len() == 0;
        /// Returns the inline Arrow validity bitmap (`None` means every row is valid).
        fn validity -> Option<&ValidityBitmap> = |s| s.validity.as_ref();
        /// Returns the optional absence bitmap (`None` means no row is absent).
        fn absent -> Option<&ValidityBitmap> = |s| s.absent.as_deref();
        /// Returns `true` iff this column has an allocated absence bitmap.
        fn has_absent -> bool = |s| s.absent.is_some();
        /// Zero-overhead O(1) check returning `true` iff every row is valid with no validity
        /// bitmap allocated.
        fn is_fast_all_valid -> bool = |s| {
            s.validity.is_none()
                && !matches!(
                    &s.data,
                    ColumnData::Constant { value, .. } if value.is_null_or_absent()
                )
        };
    }

    /// Returns `true` if physical row `row` is valid (neither `null` nor `absent`).
    #[inline(always)]
    #[must_use]
    pub fn is_valid(&self, row: usize) -> bool {
        !matches!(&self.data, ColumnData::Constant { value, .. } if value.is_null_or_absent())
            && self.validity.as_ref().is_none_or(|bm| bm.is_valid(row))
    }

    /// Returns `true` if physical row `row` is explicitly `absent` (distinct from `null`).
    #[inline(always)]
    #[must_use]
    pub fn is_absent(&self, row: usize) -> bool {
        matches!(
            &self.data,
            ColumnData::Constant {
                value: ScalarValue::Absent,
                ..
            }
        ) || self
            .absent
            .as_deref()
            .is_some_and(|bm| row < bm.len() && bm.is_valid(row))
    }

    /// Returns `true` if physical row `row` is explicitly `null` (invalid and not `absent`).
    #[inline(always)]
    #[must_use]
    pub fn is_null(&self, row: usize) -> bool {
        !self.is_valid(row) && !self.is_absent(row)
    }

    /// Returns `true` when this column uses flat fixed-width primitive storage (`Flat*`).
    #[allow(dead_code)]
    #[inline(always)]
    #[must_use]
    pub(crate) const fn is_flat_fixed(&self) -> bool {
        matches!(
            self.data,
            ColumnData::FlatI32(_)
                | ColumnData::FlatI64(_)
                | ColumnData::FlatU64(_)
                | ColumnData::FlatI128(_)
                | ColumnData::FlatF64(_)
                | ColumnData::FlatBool(_)
        )
    }

    /// Decodes a [`super::VariantRef`] at physical `row` across `Variant`, `Dictionary`, and
    /// `Constant(Variant)` columns.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn variant_ref_at(&self, mut row: usize) -> Option<super::VariantRef<'_>> {
        let mut cur = self;
        while let ColumnData::Dictionary { keys, values } = &cur.data {
            row = keys.get(row);
            cur = values;
        }
        match &cur.data {
            ColumnData::Variant(vc) => vc.value_ref(row),
            ColumnData::Constant {
                value: sv @ ScalarValue::Variant(_),
                ..
            } => {
                let (m, raw) = sv.variant_parts()?;
                super::VariantRef::decode(m, raw)
            }
            _ => None,
        }
    }

    /// Splits simultaneous mutable borrows of `self.data` and the inline Arrow validity bitmap.
    #[allow(dead_code)]
    #[inline(always)]
    pub(crate) fn data_and_arrow_validity_mut(
        &mut self,
    ) -> (&mut ColumnData<'src>, &mut Option<ValidityBitmap>) {
        self.absent = None;
        self.dict_tag = DictTag::default();
        (&mut self.data, &mut self.validity)
    }

    /// Replaces this column's row validity with a pure Arrow optional [`ValidityBitmap`].
    #[inline]
    pub fn set_arrow_validity(&mut self, validity: Option<ValidityBitmap>) {
        self.set_validity_and_absent(validity, None);
    }

    /// Borrows this column as a zero-copy [`super::DecodedSlice`].
    #[inline]
    #[must_use]
    pub(crate) fn decode(&self) -> super::DecodedSlice<'_> {
        super::DecodedSlice::decode(self)
    }

    /// Borrows physical row `row` as a zero-allocation [`crate::model::value_view::ValueView`],
    /// returning `None` only for nested `Struct`/`List` or container `Variant` values.
    #[inline]
    #[must_use]
    pub(crate) fn row_view(&self, row: usize) -> Option<crate::model::value_view::ValueView<'_>> {
        self.decode().row_view(row)
    }

    /// Replaces both `validity` and `absent` bitmaps, normalizing lengths and invariants.
    pub fn set_validity_and_absent(
        &mut self,
        validity: Option<ValidityBitmap>,
        absent: Option<Box<ValidityBitmap>>,
    ) {
        (self.validity, self.absent) = normalize_data_bitmaps(&self.data, validity, absent);
        self.dict_tag = DictTag::default();
    }

    /// Normalizes all `absent` rows to `null` in O(1) by dropping the optional `absent` bitmap.
    #[inline]
    pub fn normalize_absent_to_null(&mut self) {
        self.absent = None;
        self.dict_tag = DictTag::default();
    }

    #[inline(always)]
    fn set_row_flags(&mut self, row: usize, valid: bool, absent: bool) {
        self.dict_tag = DictTag::default();
        let target = self.data.len().max(row + 1);
        if valid {
            if let Some(bm) = &mut self.validity {
                pad_bitmap(bm, target, true);
                bm.set_valid(row);
            }
        } else {
            let bm = self
                .validity
                .get_or_insert_with(|| ValidityBitmap::all_valid(target));
            pad_bitmap(bm, target, true);
            bm.set_null(row);
        }
        if absent {
            let ab = self
                .absent
                .get_or_insert_with(|| Box::new(ValidityBitmap::all_null(target)));
            pad_bitmap(ab, target, false);
            ab.set_valid(row);
        } else if let Some(ab) = &mut self.absent {
            pad_bitmap(ab, target, false);
            ab.set_null(row);
        }
    }

    /// Marks physical row `row` as valid, clearing any null or absent bit.
    #[inline(always)]
    pub fn set_valid(&mut self, row: usize) {
        if self.validity.is_none() && self.absent.is_none() {
            return;
        }
        self.set_row_flags(row, true, false);
    }

    /// Marks physical row `row` as explicit `null` (invalid and not absent).
    #[inline(always)]
    pub fn set_null(&mut self, row: usize) {
        self.set_row_flags(row, false, false);
    }

    /// Marks physical row `row` as `absent` (invalid in `validity` and `1` in `absent`).
    #[inline(always)]
    pub fn set_absent(&mut self, row: usize) {
        self.set_row_flags(row, false, true);
    }

    /// Extends bitmaps (if allocated) by one valid row; zero-cost when both bitmaps are `None`.
    #[inline(always)]
    pub(crate) fn push_valid_row(&mut self) {
        self.dict_tag = DictTag::default();
        if let Some(bm) = &mut self.validity {
            bm.push(true);
        }
        if let Some(ab) = &mut self.absent {
            ab.push(false);
        }
    }

    fn clear_for_reuse_inner(&mut self, keep_shared_dicts: bool) {
        for_flat_data!(&mut self.data, v => v.clear(), {
            match &mut self.data {
                ColumnData::StringView { views, buffers } => {
                    views.clear();
                    buffers.clear();
                }
                ColumnData::Dictionary { keys, values } => {
                    keys.clear();
                    if !keep_shared_dicts {
                        if let Some(v) = Arc::get_mut(values) {
                            v.clear_for_reuse();
                        } else {
                            *values = Arc::new(Self::new_empty(values.logical_type.clone(), 0));
                        }
                    }
                }
                ColumnData::Constant { len, .. } => *len = 0,
                ColumnData::Variant(v) => v.clear_for_reuse(),
                ColumnData::Struct { fields, len } => {
                    fields
                        .iter_mut()
                        .for_each(|(_, f)| f.clear_for_reuse_inner(keep_shared_dicts));
                    *len = 0;
                }
                ColumnData::List { offsets, values } => {
                    offsets.clear();
                    offsets.push(0);
                    values.clear_for_reuse_inner(keep_shared_dicts);
                }
                _ => unreachable!(),
            }
        });
        self.validity = None;
        self.absent = None;
        self.dict_tag = DictTag::default();
    }

    /// Clears all row data while preserving allocated `Vec` capacities for morsel reuse.
    pub fn clear_for_reuse(&mut self) {
        self.clear_for_reuse_inner(false);
    }

    /// Clears all row data while preserving allocated `Vec` capacities and keeping shared
    /// `Arc<ColumnVector>` dictionary value tables intact for cursor reuse.
    #[allow(dead_code)]
    pub(crate) fn clear_for_reuse_keep_shared_dicts(&mut self) {
        self.clear_for_reuse_inner(true);
    }

    /// Compacts this column to retain only the row indices listed in `sel`.
    pub fn compact_by_sel(&mut self, sel: &[u32]) {
        self.dict_tag = DictTag::default();
        for_flat_data!(&mut self.data, v => compact_vec_by_sel(v, sel), {
            match &mut self.data {
                ColumnData::StringView { views, .. } => compact_vec_by_sel(views, sel),
                ColumnData::Dictionary { keys, .. } => keys.compact_by_sel(sel),
                ColumnData::Constant { len, .. } => *len = sel.len(),
                ColumnData::Variant(v) => v.compact_by_sel(sel),
                ColumnData::Struct { fields, len } => {
                    fields.iter_mut().for_each(|(_, f)| f.compact_by_sel(sel));
                    *len = sel.len();
                }
                ColumnData::List { offsets, values } => {
                    let mut new_offsets = Vec::with_capacity(sel.len().saturating_add(1));
                    let mut elem_sel = Vec::new();
                    new_offsets.push(0u32);
                    for &r in sel {
                        let ri = r as usize;
                        elem_sel.extend(offsets[ri]..offsets[ri + 1]);
                        new_offsets.push(elem_sel.len() as u32);
                    }
                    values.compact_by_sel(&elem_sel);
                    *offsets = new_offsets;
                }
                _ => unreachable!(),
            }
        });
        if let Some(bm) = &self.validity {
            let c = bm.compact_by_sel(sel);
            self.validity = (!c.all_are_valid()).then_some(c);
        }
        if let Some(ab) = &self.absent {
            let c = ab.compact_by_sel(sel);
            self.absent = (c.count_valid() > 0).then(|| Box::new(c));
        }
    }

    /// Rewrites live out-of-line payloads into fresh owned buffer(s) when `< 25%` of this column's
    /// backing buffers are referenced by live rows.
    pub(crate) fn compact_dead_buffers_with_budget(
        &mut self,
        sel: Option<&[u32]>,
        raw_len: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        let validity = self.validity.clone();
        match &mut self.data {
            ColumnData::StringView { views, buffers } => compact_views_and_buffers(
                views,
                buffers,
                validity.as_ref(),
                sel,
                raw_len,
                StringView::EMPTY,
                budget,
            ),
            ColumnData::Variant(vc) => compact_views_and_buffers(
                &mut vc.values,
                &mut vc.buffers,
                validity.as_ref(),
                sel,
                raw_len,
                VariantColumn::null_view(),
                budget,
            ),
            ColumnData::Dictionary { values, .. } => Arc::get_mut(values).is_some_and(|v| {
                let vlen = v.len();
                v.compact_dead_buffers_with_budget(None, vlen, budget)
            }),
            ColumnData::Struct { fields, .. } => fields.iter_mut().fold(false, |any, (_, f)| {
                any | f.compact_dead_buffers_with_budget(sel, raw_len, budget)
            }),
            ColumnData::List { values, .. } => {
                let vlen = values.len();
                values.compact_dead_buffers_with_budget(None, vlen, budget)
            }
            _ => false,
        }
    }

    /// Converts all borrowed per-column backing buffers into owned `'static` buffers, reserving
    /// against `budget` when provided.
    #[must_use]
    pub(crate) fn into_owned_with_budget(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<ColumnVector<'static>> {
        let data = map_flat_owned!(
            self.data, FlatI32, FlatI64, FlatU64, FlatI128, FlatF64, FlatBool;
            other => match other {
                ColumnData::StringView { views, buffers } => ColumnData::StringView {
                    views,
                    buffers: buffers.into_owned_with_budget(budget)?,
                },
                ColumnData::Dictionary { keys, values } => {
                    if let Some(static_arc) = values.upgrade_static_dict_arc() {
                        ColumnData::Dictionary {
                            keys,
                            values: static_arc,
                        }
                    } else {
                        let token = values.dict_tag.token.clone();
                        let inner = Arc::try_unwrap(values).unwrap_or_else(|arc| (*arc).clone());
                        let mut owned = inner.into_owned_with_budget(budget)?;
                        owned.dict_tag = DictTag {
                            token,
                            static_self: None,
                        };
                        ColumnData::Dictionary {
                            keys,
                            values: Arc::new(owned),
                        }
                    }
                }
                ColumnData::Constant { value, len } => ColumnData::Constant { value, len },
                ColumnData::Variant(vc) => {
                    ColumnData::Variant(Box::new((*vc).into_owned_with_budget(budget)?))
                }
                ColumnData::Struct { fields, len } => ColumnData::Struct {
                    fields: fields
                        .into_iter()
                        .map(|(n, f)| Some((n, f.into_owned_with_budget(budget)?)))
                        .collect::<Option<Vec<_>>>()?,
                    len,
                },
                ColumnData::List { offsets, values } => ColumnData::List {
                    offsets,
                    values: Box::new((*values).into_owned_with_budget(budget)?),
                },
                _ => unreachable!(),
            }
        );
        Some(ColumnVector {
            logical_type: self.logical_type,
            data,
            validity: self.validity,
            absent: self.absent,
            dict_tag: DictTag::default(),
        })
    }

    /// Converts all borrowed per-column backing buffers into owned `'static` buffers.
    #[must_use]
    pub fn into_owned(self) -> ColumnVector<'static> {
        self.into_owned_with_budget(None)
            .expect("unbounded into_owned cannot fail")
    }

    /// Estimates untracked heap bytes held by this column's arrays, bitmaps, and untracked buffers.
    #[must_use]
    pub fn estimated_bytes(&self) -> usize {
        let data_bytes = for_flat_data!(
            &self.data,
            v => v.len().saturating_mul(core::mem::size_of_val(v.first().unwrap_or(&Default::default()))),
            {
                match &self.data {
                    ColumnData::StringView { views, buffers } => views
                        .len()
                        .saturating_mul(16)
                        .saturating_add(buffers.untracked_bytes()),
                    ColumnData::Dictionary { keys, values } => keys
                        .estimated_bytes()
                        .saturating_add(values.estimated_bytes()),
                    ColumnData::Constant { .. } => 0,
                    ColumnData::Variant(v) => v.estimated_bytes(),
                    ColumnData::Struct { fields, .. } => fields
                        .iter()
                        .map(|(_, f)| f.estimated_bytes())
                        .fold(0usize, usize::saturating_add),
                    ColumnData::List { offsets, values } => offsets
                        .len()
                        .saturating_mul(4)
                        .saturating_add(values.estimated_bytes()),
                    _ => unreachable!(),
                }
            }
        );
        let bm_bytes = |bm: Option<&ValidityBitmap>| bm.map_or(0, |b| b.words().len() * 8);
        data_bytes
            .saturating_add(bm_bytes(self.validity.as_ref()))
            .saturating_add(bm_bytes(self.absent.as_deref()))
    }

    /// Returns total bytes held in budget-tracked owned buffers attached to this column.
    #[allow(dead_code)]
    #[must_use]
    pub(crate) fn tracked_buffer_bytes(&self) -> usize {
        match &self.data {
            ColumnData::StringView { buffers, .. } => buffers.tracked_bytes(),
            ColumnData::Variant(vc) => vc.buffers.tracked_bytes(),
            ColumnData::Dictionary { values, .. } => values.tracked_buffer_bytes(),
            ColumnData::Struct { fields, .. } => fields
                .iter()
                .map(|(_, f)| f.tracked_buffer_bytes())
                .fold(0usize, usize::saturating_add),
            ColumnData::List { values, .. } => values.tracked_buffer_bytes(),
            _ => 0,
        }
    }

    fn row_scalar(&self, row: usize, typed: bool) -> ScalarValue {
        if typed && let Some(v) = self.row_view(row) {
            return v.to_owned_scalar();
        }
        if !self.is_valid(row) {
            return if self.is_absent(row) {
                ScalarValue::Absent
            } else {
                ScalarValue::Null
            };
        }
        match &self.data {
            ColumnData::FlatI32(v) => ScalarValue::Int32(v[row]),
            ColumnData::FlatI64(v) => ScalarValue::Int64(v[row]),
            ColumnData::FlatU64(v) => ScalarValue::UInt64(v[row]),
            ColumnData::FlatI128(v) => ScalarValue::Int128(v[row]),
            ColumnData::FlatF64(v) => ScalarValue::Float64(v[row]),
            ColumnData::FlatBool(v) => ScalarValue::Bool(v[row] != 0),
            ColumnData::StringView { views, buffers } => {
                let bytes = views[row].as_bytes(buffers.as_slice());
                if matches!(self.logical_type, LogicalType::Binary) {
                    ScalarValue::Binary(bytes.to_vec())
                } else {
                    ScalarValue::Utf8(String::from_utf8_lossy(bytes).into_owned())
                }
            }
            ColumnData::Dictionary { keys, values } => values.row_scalar(keys.get(row), typed),
            ColumnData::Constant { value, .. } => value.clone(),
            ColumnData::Variant(v) if typed => v.slice_row_typed_scalar(row),
            ColumnData::Variant(v) => v.slice_row_scalar(row),
            ColumnData::Struct { fields, .. } => ScalarValue::Struct(
                fields
                    .iter()
                    .map(|(n, f)| (n.clone(), f.row_scalar(row, typed)))
                    .collect(),
            ),
            ColumnData::List { offsets, values } => {
                let (s, e) = (offsets[row] as usize, offsets[row + 1] as usize);
                ScalarValue::List((s..e).map(|i| values.row_scalar(i, typed)).collect())
            }
        }
    }

    /// Materializes physical row `row` as an owned [`ScalarValue`].
    #[inline]
    #[must_use]
    pub fn slice_row_scalar(&self, row: usize) -> ScalarValue {
        self.row_scalar(row, false)
    }

    /// Materializes physical row `row` as a lossless logical [`ScalarValue`].
    #[inline]
    #[must_use]
    pub fn slice_row_typed_scalar(&self, row: usize) -> ScalarValue {
        if self.validity.as_ref().is_none_or(|bm| bm.is_valid(row)) {
            match (&self.data, &self.logical_type) {
                (ColumnData::FlatI64(v), LogicalType::Int64) => return ScalarValue::Int64(v[row]),
                (ColumnData::FlatI32(v), LogicalType::Int32) => return ScalarValue::Int32(v[row]),
                (ColumnData::FlatU64(v), LogicalType::UInt64) => {
                    return ScalarValue::UInt64(v[row]);
                }
                (ColumnData::FlatF64(v), LogicalType::Float64) => {
                    return ScalarValue::Float64(v[row]);
                }
                (ColumnData::FlatBool(v), LogicalType::Bool) => {
                    return ScalarValue::Bool(v[row] != 0);
                }
                (ColumnData::FlatI32(v), LogicalType::Date32) => {
                    return ScalarValue::Date32(v[row]);
                }
                (ColumnData::FlatI64(v), LogicalType::Timestamp64 { unit, tz_id }) => {
                    return ScalarValue::Timestamp64 {
                        ticks: v[row],
                        unit: *unit,
                        tz_id: *tz_id,
                    };
                }
                (ColumnData::StringView { views, buffers }, LogicalType::Utf8) => {
                    let bytes = views[row].as_bytes(buffers.as_slice());
                    return ScalarValue::Utf8(String::from_utf8_lossy(bytes).into_owned());
                }
                (ColumnData::StringView { views, buffers }, LogicalType::Binary) => {
                    let bytes = views[row].as_bytes(buffers.as_slice());
                    return ScalarValue::Binary(bytes.to_vec());
                }
                _ => {}
            }
        }
        self.row_scalar(row, true)
    }

    /// Builds a dense typed [`ColumnVector<'static>`] from owned [`ScalarValue`]s using fallible
    /// allocations (`None` on OOM), preserving both `validity` and `absent` bitmaps as well as
    /// `Variant` dictionary metadata.
    #[must_use]
    pub fn try_from_scalars(
        target_ty: LogicalType,
        scalars: &[ScalarValue],
    ) -> Option<ColumnVector<'static>> {
        use super::TimeUnit;
        use LogicalType as T;
        use ScalarValue as S;

        let len = scalars.len();
        let (mut val_bm, mut abs_bm): (Option<ValidityBitmap>, Option<Box<ValidityBitmap>>) =
            (None, None);
        for (i, s) in scalars.iter().enumerate() {
            match s {
                S::Null => val_bm
                    .get_or_insert_with(|| ValidityBitmap::all_valid(len))
                    .set_null(i),
                S::Absent => {
                    val_bm
                        .get_or_insert_with(|| ValidityBitmap::all_valid(len))
                        .set_null(i);
                    abs_bm
                        .get_or_insert_with(|| Box::new(ValidityBitmap::all_null(len)))
                        .set_valid(i);
                }
                _ => {}
            }
        }

        use crate::model::decimal::{decimal_to_f64, rescale_decimal128_sat};

        let target_ty = match target_ty {
            T::Dict { value_type, .. } => *value_type,
            other => other,
        };

        macro_rules! flat {
            ($var:ident, |$s:ident| $e:expr) => {{
                let mut v = Vec::new();
                v.try_reserve_exact(len).ok()?;
                for $s in scalars {
                    v.push($e);
                }
                ColumnData::$var(v)
            }};
        }

        let (out_ty, data) = match target_ty {
            T::Null => (
                T::Null,
                ColumnData::Constant {
                    value: S::Null,
                    len,
                },
            ),
            T::Bool => (
                T::Bool,
                flat!(FlatBool, |s| u8::from(matches!(s, S::Bool(true)))),
            ),
            ty @ (T::Int32 | T::Date32) => (
                ty,
                flat!(FlatI32, |s| match *s {
                    S::Int32(x) | S::Date32(x) => x,
                    S::Int64(x) => x as i32,
                    _ => 0,
                }),
            ),
            T::Int64 => (
                T::Int64,
                flat!(FlatI64, |s| match *s {
                    S::Int64(x) | S::Timestamp64 { ticks: x, .. } => x,
                    S::Int32(x) | S::Date32(x) => i64::from(x),
                    S::UInt64(x) => x as i64,
                    _ => 0,
                }),
            ),
            ty @ T::Timestamp64 { unit, .. } => (
                ty,
                flat!(FlatI64, |s| match *s {
                    S::Timestamp64 {
                        ticks, unit: su, ..
                    } => su.convert_ticks(ticks, unit).unwrap_or(if ticks < 0 {
                        i64::MIN
                    } else {
                        i64::MAX
                    }),
                    S::Date32(d) => TimeUnit::Second
                        .convert_ticks(i64::from(d) * 86_400, unit)
                        .unwrap_or(if d < 0 { i64::MIN } else { i64::MAX }),
                    S::Int64(x) => x,
                    S::Int32(x) => i64::from(x),
                    S::UInt64(x) => x as i64,
                    _ => 0,
                }),
            ),
            T::UInt64 => (
                T::UInt64,
                flat!(FlatU64, |s| match *s {
                    S::UInt64(x) => x,
                    S::Int64(x) => x as u64,
                    S::Int32(x) => x as u64,
                    _ => 0,
                }),
            ),
            T::Float64 => (
                T::Float64,
                flat!(FlatF64, |s| match *s {
                    S::Float64(x) => x,
                    S::Int64(x) => x as f64,
                    S::Int32(x) => f64::from(x),
                    S::UInt64(x) => x as f64,
                    S::Decimal128 { value, scale, .. } => decimal_to_f64(value, scale),
                    _ => 0.0,
                }),
            ),
            ty @ T::Decimal { precision, scale } => {
                let extract = |s: &S| -> i128 {
                    let (v, ss) = match *s {
                        S::Decimal128 {
                            value, scale: ss, ..
                        } => (value, ss),
                        S::Int128(v) => (v, 0),
                        S::Int64(x) => (i128::from(x), 0),
                        S::Int32(x) => (i128::from(x), 0),
                        S::UInt64(x) => (i128::from(x), 0),
                        _ => return 0,
                    };
                    rescale_decimal128_sat(v, ss, scale)
                };
                let d = match precision {
                    0..=9 => flat!(FlatI32, |s| {
                        extract(s).clamp(i128::from(i32::MIN), i128::from(i32::MAX)) as i32
                    }),
                    10..=18 => flat!(FlatI64, |s| {
                        extract(s).clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64
                    }),
                    _ => flat!(FlatI128, |s| extract(s)),
                };
                (ty, d)
            }
            ty @ (T::Utf8 | T::Binary) => {
                let mut views = Vec::new();
                views.try_reserve_exact(len).ok()?;
                let (mut cur, mut buffers) = (Vec::new(), BufferBackingList::Empty);
                for s in scalars {
                    let b: &[u8] = match s {
                        S::Utf8(st) => st.as_bytes(),
                        S::Binary(b) => b.as_slice(),
                        _ => b"",
                    };
                    if let Some(inline) = StringView::try_new_inline(b) {
                        views.push(inline);
                    } else {
                        if !cur.is_empty() && cur.len().saturating_add(b.len()) > MAX_PACK_BUF_BYTES
                        {
                            let flushed = core::mem::take(&mut cur);
                            let _ = buffers.push(BufferBacking::from_vec(flushed));
                        }
                        let bidx = u32::try_from(buffers.len()).ok()?;
                        let off = u32::try_from(cur.len()).ok()?;
                        cur.try_reserve(b.len()).ok()?;
                        cur.extend_from_slice(b);
                        views.push(StringView::try_new_outline(b, bidx, off)?);
                    }
                }
                if !cur.is_empty() {
                    let _ = buffers.push(BufferBacking::from_vec(cur));
                }
                (ty, ColumnData::StringView { views, buffers })
            }
            T::List(elem_ty) => {
                let mut offsets = Vec::new();
                offsets.try_reserve_exact(len.checked_add(1)?).ok()?;
                offsets.push(0u32);
                let mut flat = Vec::new();
                for s in scalars {
                    if let S::List(xs) = s {
                        flat.try_reserve(xs.len()).ok()?;
                        flat.extend(xs.iter().cloned());
                    }
                    offsets.push(u32::try_from(flat.len()).ok()?);
                }
                let values = Self::try_from_scalars((*elem_ty).clone(), &flat)?;
                (
                    T::List(elem_ty),
                    ColumnData::List {
                        offsets,
                        values: Box::new(values),
                    },
                )
            }
            T::Struct(fields) => {
                let mut cols = Vec::new();
                cols.try_reserve_exact(fields.len()).ok()?;
                let mut col_buf = Vec::new();
                col_buf.try_reserve_exact(len).ok()?;
                for (fi, (fname, fty)) in fields.iter().enumerate() {
                    col_buf.clear();
                    for s in scalars {
                        col_buf.push(match s {
                            S::Struct(sf) => {
                                if let Some((k, v)) = sf.get(fi)
                                    && k.as_ref() == fname.as_ref()
                                {
                                    v.clone()
                                } else {
                                    sf.iter()
                                        .find(|(k, _)| k.as_ref() == fname.as_ref())
                                        .map_or(S::Null, |(_, v)| v.clone())
                                }
                            }
                            _ => S::Null,
                        });
                    }
                    cols.push((
                        fname.clone(),
                        Self::try_from_scalars(fty.clone(), &col_buf)?,
                    ));
                }
                (T::Struct(fields), ColumnData::Struct { fields: cols, len })
            }
            T::Variant => (
                T::Variant,
                ColumnData::Variant(Box::new(super::variant::variant_column_from_scalars(
                    scalars,
                ))),
            ),
            T::Dict { .. } => unreachable!(),
        };
        Some(ColumnVector::with_validity_and_absent(
            out_ty, data, val_bm, abs_bm,
        ))
    }
}

impl ColumnVector<'static> {
    /// Seals an immutable `'static` dictionary value table into a shared `Arc` stamped with a
    /// unique identity token and weak self-reference so `into_owned` and indexed gathers upgrade
    /// to the canonical `Arc<ColumnVector<'static>>` in O(1) without cloning buffers or views.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn seal_dict_arc(mut self) -> Arc<Self> {
        Arc::new_cyclic(|weak| {
            self.dict_tag = DictTag {
                token: Some(Arc::new(())),
                static_self: Some(weak.clone()),
            };
            self
        })
    }

    /// Seals a `'static` dictionary value table with an identity token only (no weak self-ref)
    /// so single-owner `Arc::make_mut` callers (such as Arrow IPC delta dictionaries) can still
    /// mutate in place when `strong_count == 1`.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn seal_mutable_dict_arc(mut self) -> Arc<Self> {
        self.dict_tag = DictTag {
            token: Some(Arc::new(())),
            static_self: None,
        };
        Arc::new(self)
    }
}

#[inline]
fn try_alloc_filled<T: Copy, E>(
    len: usize,
    val: T,
    charge: &mut impl FnMut(usize) -> Result<(), E>,
    oom: impl Fn() -> E,
) -> Result<Vec<T>, E> {
    let bytes = len
        .checked_mul(core::mem::size_of::<T>())
        .ok_or_else(&oom)?;
    charge(bytes)?;
    let mut out = Vec::new();
    out.try_reserve_exact(len).map_err(|_| oom())?;
    out.resize(len, val);
    Ok(out)
}

#[inline]
fn try_gather_fixed<T: Copy, E>(
    src: &[T],
    indices: &[u32],
    charge: &mut impl FnMut(usize) -> Result<(), E>,
    oom: impl Fn() -> E,
    oob: impl Fn() -> E,
) -> Result<Vec<T>, E> {
    let rows = indices.len();
    let bytes = rows
        .checked_mul(core::mem::size_of::<T>())
        .ok_or_else(&oom)?;
    for &i in indices {
        if (i as usize) >= src.len() {
            return Err(oob());
        }
    }
    charge(bytes)?;
    let mut out = Vec::new();
    out.try_reserve_exact(rows).map_err(|_| oom())?;
    out.extend(indices.iter().map(|&i| src[i as usize]));
    Ok(out)
}

#[inline]
fn try_gather_bitmap<E>(
    bm: Option<&ValidityBitmap>,
    indices: &[u32],
    default_bit: bool,
    charge: &mut impl FnMut(usize) -> Result<(), E>,
    oom: impl Fn() -> E,
    oob: impl Fn() -> E,
) -> Result<Option<ValidityBitmap>, E> {
    let rows = indices.len();
    let Some(bm) = bm else {
        return Ok(None);
    };
    if rows == 0 {
        return Ok(None);
    }
    let needed = if default_bit {
        !bm.all_are_valid()
    } else {
        bm.count_valid() > 0
    };
    if !needed {
        return Ok(None);
    }
    let words = try_alloc_filled(rows.div_ceil(64), 0u64, charge, &oom)?;
    let mut out = ValidityBitmap::from_words(words, rows);
    for (dst, &src) in indices.iter().enumerate() {
        let idx = src as usize;
        if idx >= bm.len() {
            if default_bit {
                return Err(oob());
            }
            continue;
        }
        if bm.is_valid(idx) {
            out.set_valid(dst);
        }
    }
    let keep = if default_bit {
        !out.all_are_valid()
    } else {
        out.count_valid() > 0
    };
    Ok(keep.then_some(out))
}

#[inline]
fn slice_validity_range(
    bm: Option<&ValidityBitmap>,
    start: usize,
    end: usize,
) -> Option<ValidityBitmap> {
    bm.and_then(|bm| {
        let len = end - start;
        let mut out = ValidityBitmap::with_capacity(len);
        for r in start..end {
            out.push(bm.is_valid(r));
        }
        (!out.is_empty() && !out.all_are_valid()).then_some(out)
    })
}

#[inline]
fn slice_absent_range(
    bm: Option<&ValidityBitmap>,
    start: usize,
    end: usize,
) -> Option<ValidityBitmap> {
    bm.and_then(|bm| {
        let len = end - start;
        let mut out = ValidityBitmap::with_capacity(len);
        for r in start..end {
            out.push(r < bm.len() && bm.is_valid(r));
        }
        (!out.is_empty() && out.count_valid() > 0).then_some(out)
    })
}

impl<'src> ColumnVector<'src> {
    /// Returns a sliced copy covering rows `[start..end]`, sharing backing buffers zero-copy.
    #[allow(dead_code)]
    pub(crate) fn slice_range(&self, start: usize, end: usize) -> ColumnVector<'src> {
        assert!(
            start <= end && end <= self.len(),
            "slice_range {start}..{end} out of bounds for len {}",
            self.len()
        );
        let len = end - start;
        if start == 0 && end == self.len() {
            return self.clone();
        }
        let (validity, absent) = match &self.data {
            ColumnData::Constant {
                value: ScalarValue::Absent,
                ..
            } => (None, None),
            ColumnData::Constant {
                value: ScalarValue::Null,
                ..
            } => (
                None,
                slice_absent_range(self.absent(), start, end).map(Box::new),
            ),
            _ => (
                slice_validity_range(self.validity(), start, end),
                slice_absent_range(self.absent(), start, end).map(Box::new),
            ),
        };
        let data = match &self.data {
            ColumnData::FlatBool(v) => ColumnData::FlatBool(v[start..end].to_vec()),
            ColumnData::FlatI32(v) => ColumnData::FlatI32(v[start..end].to_vec()),
            ColumnData::FlatI64(v) => ColumnData::FlatI64(v[start..end].to_vec()),
            ColumnData::FlatU64(v) => ColumnData::FlatU64(v[start..end].to_vec()),
            ColumnData::FlatI128(v) => ColumnData::FlatI128(v[start..end].to_vec()),
            ColumnData::FlatF64(v) => ColumnData::FlatF64(v[start..end].to_vec()),
            ColumnData::StringView { views, buffers } => ColumnData::StringView {
                views: views[start..end].to_vec(),
                buffers: buffers.clone(),
            },
            ColumnData::Dictionary { keys, values } => {
                let sub_keys = match keys {
                    DictKeys::U16(v) => DictKeys::U16(v[start..end].to_vec()),
                    DictKeys::U32(v) => DictKeys::U32(v[start..end].to_vec()),
                };
                ColumnData::Dictionary {
                    keys: sub_keys,
                    values: Arc::clone(values),
                }
            }
            ColumnData::Struct { fields, .. } => ColumnData::Struct {
                fields: fields
                    .iter()
                    .map(|(n, f)| (n.clone(), f.slice_range(start, end)))
                    .collect(),
                len,
            },
            ColumnData::List { offsets, values } => {
                let base = offsets[start] as usize;
                let top = offsets[end] as usize;
                let sub_off = offsets[start..=end]
                    .iter()
                    .map(|&o| o - offsets[start])
                    .collect();
                ColumnData::List {
                    offsets: sub_off,
                    values: Box::new(values.slice_range(base, top)),
                }
            }
            ColumnData::Variant(vc) => {
                let metadata = match &vc.metadata {
                    super::variant::VariantMeta::Shared(a) => {
                        super::variant::VariantMeta::Shared(Arc::clone(a))
                    }
                    super::variant::VariantMeta::PerRow { views, buffers } => {
                        super::variant::VariantMeta::PerRow {
                            views: views[start..end].to_vec(),
                            buffers: buffers.clone(),
                        }
                    }
                };
                ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                    metadata,
                    vc.values[start..end].to_vec(),
                    vc.buffers.clone(),
                )))
            }
            ColumnData::Constant { value, .. } => ColumnData::Constant {
                value: value.clone(),
                len,
            },
        };
        ColumnVector::with_validity_and_absent(self.logical_type.clone(), data, validity, absent)
    }

    /// Allocates an all-NULL column of `rows` rows matching `lt`, charging every buffer
    /// allocation to `charge` before allocating.
    #[allow(dead_code)]
    pub(crate) fn try_all_null<E>(
        lt: LogicalType,
        rows: usize,
        charge: &mut impl FnMut(usize) -> Result<(), E>,
        oom: impl Fn() -> E + Copy,
    ) -> Result<ColumnVector<'static>, E> {
        if let LogicalType::Null = &lt {
            // `ColumnVector::new` runs `normalize_data_bitmaps`, which allocates one all-null
            // bitmap for non-empty `Constant(Null)` columns so direct `.validity()` readers see
            // all-null. Charge first and avoid allocating a duplicate bitmap here.
            if rows > 0 {
                let bm_bytes = rows.div_ceil(64).checked_mul(8).ok_or_else(oom)?;
                charge(bm_bytes)?;
            }
            return Ok(ColumnVector::new(
                lt,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: rows,
                },
            ));
        }
        if let LogicalType::Dict { value_type, .. } = &lt {
            return Self::try_all_null((**value_type).clone(), rows, charge, oom);
        }
        let bm = if rows > 0 {
            let words = try_alloc_filled(rows.div_ceil(64), 0u64, charge, oom)?;
            Some(ValidityBitmap::from_words(words, rows))
        } else {
            None
        };
        let data = match &lt {
            LogicalType::Bool => ColumnData::FlatBool(try_alloc_filled(rows, 0u8, charge, oom)?),
            LogicalType::Int32 | LogicalType::Date32 => {
                ColumnData::FlatI32(try_alloc_filled(rows, 0i32, charge, oom)?)
            }
            LogicalType::Int64 | LogicalType::Timestamp64 { .. } => {
                ColumnData::FlatI64(try_alloc_filled(rows, 0i64, charge, oom)?)
            }
            LogicalType::UInt64 => ColumnData::FlatU64(try_alloc_filled(rows, 0u64, charge, oom)?),
            LogicalType::Float64 => {
                ColumnData::FlatF64(try_alloc_filled(rows, 0.0f64, charge, oom)?)
            }
            LogicalType::Decimal { precision, .. } if *precision <= 9 => {
                ColumnData::FlatI32(try_alloc_filled(rows, 0i32, charge, oom)?)
            }
            LogicalType::Decimal { precision, .. } if *precision <= 18 => {
                ColumnData::FlatI64(try_alloc_filled(rows, 0i64, charge, oom)?)
            }
            LogicalType::Decimal { .. } => {
                ColumnData::FlatI128(try_alloc_filled(rows, 0i128, charge, oom)?)
            }
            LogicalType::Utf8 | LogicalType::Binary => ColumnData::StringView {
                views: try_alloc_filled(rows, StringView::EMPTY, charge, oom)?,
                buffers: BufferBackingList::default(),
            },
            LogicalType::List(inner) => ColumnData::List {
                offsets: try_alloc_filled(rows.checked_add(1).ok_or_else(oom)?, 0u32, charge, oom)?,
                values: Box::new(Self::try_all_null((**inner).clone(), 0, charge, oom)?),
            },
            LogicalType::Struct(fields) => {
                let mut out = Vec::with_capacity(fields.len());
                for (n, f) in fields.iter() {
                    out.push((n.clone(), Self::try_all_null(f.clone(), rows, charge, oom)?));
                }
                ColumnData::Struct {
                    fields: out,
                    len: rows,
                }
            }
            LogicalType::Variant => ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                super::variant::VariantMeta::from_shared(super::variant::VARIANT_EMPTY_METADATA),
                try_alloc_filled(rows, VariantColumn::null_view(), charge, oom)?,
                BufferBackingList::default(),
            ))),
            LogicalType::Null | LogicalType::Dict { .. } => unreachable!(),
        };
        Ok(ColumnVector::with_validity(lt, data, bm))
    }
}

impl ColumnVector<'static> {
    /// Gathers rows listed in `indices` into a new column vector, charging every allocation to
    /// `charge` BEFORE allocating (preventing REE / nested-list aliasing bombs).
    #[allow(dead_code)]
    pub(crate) fn try_gather_indices<E>(
        &self,
        indices: &[u32],
        charge: &mut impl FnMut(usize) -> Result<(), E>,
        oom: impl Fn() -> E + Copy,
        depth: usize,
        max_depth: usize,
        depth_err: impl Fn() -> E + Copy,
    ) -> Result<ColumnVector<'static>, E> {
        if depth > max_depth {
            return Err(depth_err());
        }
        let col_len = self.len();
        for &i in indices {
            if (i as usize) >= col_len {
                return Err(depth_err());
            }
        }
        let rows = indices.len();
        let (val, abs) = match &self.data {
            ColumnData::Constant {
                value: ScalarValue::Absent,
                ..
            } => (None, None),
            ColumnData::Constant {
                value: ScalarValue::Null,
                ..
            } => (
                None,
                try_gather_bitmap(self.absent(), indices, false, charge, oom, depth_err)?
                    .map(Box::new),
            ),
            _ => (
                try_gather_bitmap(self.validity(), indices, true, charge, oom, depth_err)?,
                try_gather_bitmap(self.absent(), indices, false, charge, oom, depth_err)?
                    .map(Box::new),
            ),
        };
        let data = match &self.data {
            ColumnData::FlatBool(v) => {
                ColumnData::FlatBool(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::FlatI32(v) => {
                ColumnData::FlatI32(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::FlatI64(v) => {
                ColumnData::FlatI64(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::FlatU64(v) => {
                ColumnData::FlatU64(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::FlatF64(v) => {
                ColumnData::FlatF64(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::FlatI128(v) => {
                ColumnData::FlatI128(try_gather_fixed(v, indices, charge, oom, depth_err)?)
            }
            ColumnData::StringView { views, buffers } => ColumnData::StringView {
                views: try_gather_fixed(views, indices, charge, oom, depth_err)?,
                buffers: buffers.clone(),
            },
            ColumnData::Constant { value, .. } => {
                if rows > 0 {
                    let bytes = if value.is_absent() {
                        rows.div_ceil(64)
                            .checked_mul(8)
                            .and_then(|b| b.checked_mul(2))
                            .ok_or_else(oom)?
                    } else if value.is_null() {
                        rows.div_ceil(64).checked_mul(8).ok_or_else(oom)?
                    } else {
                        rows.div_ceil(8)
                    };
                    charge(bytes)?;
                }
                ColumnData::Constant {
                    value: value.clone(),
                    len: rows,
                }
            }
            ColumnData::Dictionary { keys, values } => {
                let out_keys = match keys {
                    DictKeys::U16(v) => {
                        DictKeys::U16(try_gather_fixed(v, indices, charge, oom, depth_err)?)
                    }
                    DictKeys::U32(v) => {
                        DictKeys::U32(try_gather_fixed(v, indices, charge, oom, depth_err)?)
                    }
                };
                ColumnData::Dictionary {
                    keys: out_keys,
                    values: Arc::clone(values),
                }
            }
            ColumnData::Variant(vc) => {
                let out_views = try_gather_fixed(&vc.values, indices, charge, oom, depth_err)?;
                let meta = match &vc.metadata {
                    super::variant::VariantMeta::Shared(a) => {
                        super::variant::VariantMeta::Shared(Arc::clone(a))
                    }
                    super::variant::VariantMeta::PerRow { views, buffers } => {
                        super::variant::VariantMeta::PerRow {
                            views: try_gather_fixed(views, indices, charge, oom, depth_err)?,
                            buffers: buffers.clone(),
                        }
                    }
                };
                ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                    meta,
                    out_views,
                    vc.buffers.clone(),
                )))
            }
            ColumnData::Struct { fields, .. } => {
                let mut out_fields = Vec::with_capacity(fields.len());
                for (nm, fc) in fields {
                    out_fields.push((
                        nm.clone(),
                        fc.try_gather_indices(
                            indices,
                            charge,
                            oom,
                            depth + 1,
                            max_depth,
                            depth_err,
                        )?,
                    ));
                }
                ColumnData::Struct {
                    fields: out_fields,
                    len: rows,
                }
            }
            ColumnData::List { offsets, values } => {
                let rp1 = rows.checked_add(1).ok_or_else(oom)?;
                charge(rp1.checked_mul(4).ok_or_else(oom)?)?;
                let inner_len = values.len();
                let mut total_elems = 0usize;
                for &i in indices {
                    let idx = i as usize;
                    let (&lo, &hi) = match (offsets.get(idx), offsets.get(idx + 1)) {
                        (Some(lo), Some(hi)) => (lo, hi),
                        _ => return Err(depth_err()),
                    };
                    if hi < lo || (hi as usize) > inner_len {
                        return Err(depth_err());
                    }
                    let elen = (hi - lo) as usize;
                    total_elems = total_elems.checked_add(elen).ok_or_else(oom)?;
                }
                if u32::try_from(total_elems).is_err() {
                    return Err(depth_err());
                }
                charge(total_elems.checked_mul(4).ok_or_else(oom)?)?;
                let mut new_offs = Vec::new();
                new_offs.try_reserve_exact(rp1).map_err(|_| oom())?;
                new_offs.push(0u32);
                let mut elem_idx = Vec::new();
                elem_idx.try_reserve_exact(total_elems).map_err(|_| oom())?;
                for &i in indices {
                    let idx = i as usize;
                    elem_idx.extend(offsets[idx]..offsets[idx + 1]);
                    new_offs.push(elem_idx.len() as u32);
                }
                let inner = values.try_gather_indices(
                    &elem_idx,
                    charge,
                    oom,
                    depth + 1,
                    max_depth,
                    depth_err,
                )?;
                ColumnData::List {
                    offsets: new_offs,
                    values: Box::new(inner),
                }
            }
        };
        Ok(ColumnVector::with_validity_and_absent(
            self.logical_type.clone(),
            data,
            val,
            abs,
        ))
    }
}

#[cfg(test)]
mod slice_and_gather_tests {
    use super::*;

    #[test]
    fn slice_range_absent_and_validity_elision() {
        let mut col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3, 4]));
        let mut vbm = ValidityBitmap::all_valid(4);
        vbm.set_null(0);
        vbm.set_null(1);
        let mut abm = ValidityBitmap::all_null(4);
        abm.set_valid(0);
        abm.set_valid(1);
        col.set_validity_and_absent(Some(vbm), Some(Box::new(abm)));

        // All-absent slice of a non-Constant column MUST keep the absent bitmap.
        let abs_slice = col.slice_range(0, 2);
        assert_eq!(abs_slice.len(), 2);
        assert!(abs_slice.absent().is_some());
        assert!(abs_slice.is_absent(0));
        assert!(abs_slice.is_absent(1));
        assert!(!abs_slice.is_valid(0));
        assert!(!abs_slice.is_valid(1));

        // Zero-absent, all-valid slice MUST elide both bitmaps.
        let clean_slice = col.slice_range(2, 4);
        assert_eq!(clean_slice.len(), 2);
        assert!(clean_slice.absent().is_none());
        assert!(clean_slice.validity().is_none());
        assert!(clean_slice.is_valid(0));
        assert!(!clean_slice.is_absent(1));

        // try_gather_indices preserves absent bitmap and rejects OOB indices.
        let mut charged = 0usize;
        let gathered = col
            .try_gather_indices(
                &[0, 2, 1],
                &mut |b| {
                    charged += b;
                    Ok::<(), ()>(())
                },
                || (),
                0,
                8,
                || (),
            )
            .unwrap();
        assert!(gathered.is_absent(0));
        assert!(gathered.is_valid(1));
        assert!(!gathered.is_absent(1));
        assert!(gathered.is_absent(2));
        assert!(charged > 0);

        assert!(
            col.try_gather_indices(&[4], &mut |_| Ok::<(), ()>(()), || (), 0, 8, || ())
                .is_err()
        );

        // try_gather_indices handles DictKeys::U16 without panicking and preserves absent.
        let dict_vals = Arc::new(ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20]),
        ));
        let mut dcol = ColumnVector::new(
            LogicalType::Dict {
                key_bits: 16,
                value_type: Box::new(LogicalType::Int64),
            },
            ColumnData::Dictionary {
                keys: DictKeys::U16(vec![0, 1, 0]),
                values: dict_vals,
            },
        );
        let mut dabm = ValidityBitmap::all_null(3);
        dabm.set_valid(1);
        let mut dvbm = ValidityBitmap::all_valid(3);
        dvbm.set_null(1);
        dcol.set_validity_and_absent(Some(dvbm), Some(Box::new(dabm)));
        let dg = dcol
            .try_gather_indices(&[1, 0], &mut |_| Ok::<(), ()>(()), || (), 0, 8, || ())
            .unwrap();
        assert!(matches!(
            &dg.data,
            ColumnData::Dictionary {
                keys: DictKeys::U16(k),
                ..
            } if k == &[1, 0]
        ));
        assert!(dg.is_absent(0));
        assert!(dg.is_valid(1));

        // try_all_null charges before allocating and avoids double-allocating for LogicalType::Null.
        let mut null_charged = 0usize;
        let nc = ColumnVector::try_all_null(
            LogicalType::Null,
            10,
            &mut |b| {
                null_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(null_charged, 8);
        assert!(nc.validity().is_some());
        assert!(!nc.is_valid(0));

        let mut empty_null_charged = 0usize;
        let nc0 = ColumnVector::try_all_null(
            LogicalType::Null,
            0,
            &mut |b| {
                empty_null_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(empty_null_charged, 0);
        assert!(nc0.validity().is_none());

        let mut int_charged = 0usize;
        let ic = ColumnVector::try_all_null(
            LogicalType::Int64,
            10,
            &mut |b| {
                int_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert!(int_charged >= 8 + 80);
        assert!(ic.validity().is_some());
        assert!(!ic.is_valid(9));

        let mut empty_int_charged = 0usize;
        let ic0 = ColumnVector::try_all_null(
            LogicalType::Int64,
            0,
            &mut |b| {
                empty_int_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(empty_int_charged, 0);
        assert!(ic0.validity().is_none());

        let mut empty_list_charged = 0usize;
        let lc0 = ColumnVector::try_all_null(
            LogicalType::List(Box::new(LogicalType::Int64)),
            0,
            &mut |b| {
                empty_list_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(empty_list_charged, core::mem::size_of::<u32>());
        assert!(lc0.validity().is_none());
        let ColumnData::List { values, .. } = &lc0.data else {
            panic!("expected List");
        };
        assert!(values.validity().is_none());
    }

    #[test]
    fn slice_range_constant_null_and_absent() {
        // Constant(Null) with a partial absent bitmap: rows [0: null, 1: absent, 2: null, 3: null].
        let mut abm = ValidityBitmap::all_null(4);
        abm.set_valid(1);
        let cnull = ColumnVector::with_validity_and_absent(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 4,
            },
            None,
            Some(Box::new(abm)),
        );

        // Partial-absent slice preserves absent bitmap and keeps all-null validity.
        let partial = cnull.slice_range(0, 3);
        assert_eq!(partial.len(), 3);
        assert!(partial.absent().is_some());
        assert!(partial.validity().is_some());
        assert!(!partial.is_absent(0));
        assert!(partial.is_absent(1));
        assert!(!partial.is_absent(2));
        for i in 0..3 {
            assert!(!partial.is_valid(i));
        }

        // Zero-absent slice elides absent bitmap while preserving all-null validity.
        let zero_abs = cnull.slice_range(2, 4);
        assert_eq!(zero_abs.len(), 2);
        assert!(zero_abs.absent().is_none());
        assert!(zero_abs.validity().is_some());
        for i in 0..2 {
            assert!(!zero_abs.is_absent(i));
            assert!(!zero_abs.is_valid(i));
        }

        // Empty start == end slice elides both bitmaps.
        let empty_null = cnull.slice_range(1, 1);
        assert_eq!(empty_null.len(), 0);
        assert!(empty_null.absent().is_none());
        assert!(empty_null.validity().is_none());

        // Constant(Absent) across a non-empty sub-slice and an empty start == end slice.
        let cabsent = ColumnVector::new(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Absent,
                len: 4,
            },
        );

        let sub_abs = cabsent.slice_range(1, 3);
        assert_eq!(sub_abs.len(), 2);
        assert!(sub_abs.absent().is_some());
        assert!(sub_abs.validity().is_some());
        for i in 0..2 {
            assert!(sub_abs.is_absent(i));
            assert!(!sub_abs.is_valid(i));
        }

        let empty_abs = cabsent.slice_range(2, 2);
        assert_eq!(empty_abs.len(), 0);
        assert!(empty_abs.absent().is_none());
        assert!(empty_abs.validity().is_none());
    }

    #[test]
    fn gather_constant_null_preserves_partial_absent_and_charges() {
        let mut abm = ValidityBitmap::all_null(3);
        abm.set_valid(1);
        let cnull = ColumnVector::with_validity_and_absent(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 3,
            },
            None,
            Some(Box::new(abm)),
        );
        let mut charged = 0usize;
        let gathered = cnull
            .try_gather_indices(
                &[0, 1, 2, 1],
                &mut |b| {
                    charged += b;
                    Ok::<(), ()>(())
                },
                || (),
                0,
                8,
                || (),
            )
            .unwrap();
        assert_eq!(gathered.len(), 4);
        assert!(!gathered.is_absent(0));
        assert!(gathered.is_absent(1));
        assert!(!gathered.is_absent(2));
        assert!(gathered.is_absent(3));
        for i in 0..4 {
            assert!(!gathered.is_valid(i));
        }
        // 8 B for gathered absent bitmap + 8 B for rebuilt validity bitmap.
        assert_eq!(charged, 16);

        let mut empty_charged = 0usize;
        let g0 = cnull
            .try_gather_indices(
                &[],
                &mut |b| {
                    empty_charged += b;
                    Ok::<(), ()>(())
                },
                || (),
                0,
                8,
                || (),
            )
            .unwrap();
        assert_eq!(g0.len(), 0);
        assert_eq!(empty_charged, 0);

        let cabsent = ColumnVector::new(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Absent,
                len: 3,
            },
        );
        let mut abs_charged = 0usize;
        let ga = cabsent
            .try_gather_indices(
                &[0, 1],
                &mut |b| {
                    abs_charged += b;
                    Ok::<(), ()>(())
                },
                || (),
                0,
                8,
                || (),
            )
            .unwrap();
        assert_eq!(ga.len(), 2);
        assert!(ga.is_absent(0));
        assert!(ga.is_absent(1));
        assert_eq!(abs_charged, 16);
    }

    #[test]
    fn gather_indices_list_nested_rebase_corrupt_and_budget() {
        let inner = ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20, 30, 40, 50]),
        );
        // Row 0: [10, 20], Row 1: [], Row 2: [30, 40, 50]
        let list = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 2, 2, 5],
                values: Box::new(inner),
            },
        );
        let mut charged = 0usize;
        let gathered = list
            .try_gather_indices(
                &[2, 1, 0, 2],
                &mut |b| {
                    charged += b;
                    Ok::<(), &str>(())
                },
                || "oom",
                0,
                8,
                || "bad",
            )
            .unwrap();
        assert!(charged > 0);
        let ColumnData::List { offsets, values } = &gathered.data else {
            panic!("expected List");
        };
        assert_eq!(offsets, &[0, 3, 3, 5, 8]);
        let ColumnData::FlatI64(vals) = &values.data else {
            panic!("expected FlatI64");
        };
        assert_eq!(vals, &[30, 40, 50, 10, 20, 30, 40, 50]);

        // Nested List<List<Int64>> gather + offset rebasing.
        let nested_inner =
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3, 4]));
        let mid = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 1, 3, 4],
                values: Box::new(nested_inner),
            },
        );
        // Outer row 0: [[1], [2, 3]], row 1: [[4]]
        let nested = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::List(Box::new(LogicalType::Int64)))),
            ColumnData::List {
                offsets: vec![0, 2, 3],
                values: Box::new(mid),
            },
        );
        let ng = nested
            .try_gather_indices(
                &[1, 0],
                &mut |_| Ok::<(), &str>(()),
                || "oom",
                0,
                8,
                || "bad",
            )
            .unwrap();
        let ColumnData::List {
            offsets: outer_off,
            values: mid_out,
        } = &ng.data
        else {
            panic!("expected outer List");
        };
        assert_eq!(outer_off, &[0, 1, 3]);
        let ColumnData::List {
            offsets: inner_off,
            values: leaf_out,
        } = &mid_out.data
        else {
            panic!("expected inner List");
        };
        assert_eq!(inner_off, &[0, 1, 2, 4]);
        let ColumnData::FlatI64(leaf_vals) = &leaf_out.data else {
            panic!("expected FlatI64");
        };
        assert_eq!(leaf_vals, &[4, 1, 2, 3]);

        // Corrupt non-monotonic offsets rejected.
        let bad_mono = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 3, 2],
                values: Box::new(ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2, 3]),
                )),
            },
        );
        assert_eq!(
            bad_mono
                .try_gather_indices(&[1], &mut |_| Ok::<(), &str>(()), || "oom", 0, 8, || "bad")
                .unwrap_err(),
            "bad"
        );

        // Corrupt OOB offset rejected.
        let bad_oob = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 5],
                values: Box::new(ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2]),
                )),
            },
        );
        assert_eq!(
            bad_oob
                .try_gather_indices(&[0], &mut |_| Ok::<(), &str>(()), || "oom", 0, 8, || "bad")
                .unwrap_err(),
            "bad"
        );

        // Budget denial stops gathering cleanly.
        let mut used = 0usize;
        let cap = 24usize;
        let err = list
            .try_gather_indices(
                &[2, 2, 2],
                &mut |b| {
                    if used + b > cap {
                        return Err("oom");
                    }
                    used += b;
                    Ok(())
                },
                || "oom",
                0,
                8,
                || "bad",
            )
            .unwrap_err();
        assert_eq!(err, "oom");
    }

    #[test]
    fn gather_indices_struct_and_variant_per_row_meta() {
        let fields = vec![
            (
                Box::<str>::from("a"),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30])),
            ),
            (
                Box::<str>::from("b"),
                ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(vec![1, 0, 1])),
            ),
        ];
        let s_lt = LogicalType::Struct(Arc::from(vec![
            (Box::<str>::from("a"), LogicalType::Int64),
            (Box::<str>::from("b"), LogicalType::Bool),
        ]));
        let scol = ColumnVector::new(s_lt, ColumnData::Struct { fields, len: 3 });
        let sg = scol
            .try_gather_indices(&[2, 0], &mut |_| Ok::<(), ()>(()), || (), 0, 8, || ())
            .unwrap();
        let ColumnData::Struct {
            fields: out_fields,
            len,
        } = &sg.data
        else {
            panic!("expected Struct");
        };
        assert_eq!(*len, 2);
        let ColumnData::FlatI64(a_vals) = &out_fields[0].1.data else {
            panic!("expected FlatI64");
        };
        assert_eq!(a_vals, &[30, 10]);
        let ColumnData::FlatBool(b_vals) = &out_fields[1].1.data else {
            panic!("expected FlatBool");
        };
        assert_eq!(b_vals, &[1, 1]);

        // Variant with PerRow metadata.
        let m0: &[u8] = &[0x01, 0x01, 0x00, 0x01, b'x'];
        let m1: &[u8] = &[0x01, 0x01, 0x00, 0x01, b'y'];
        let mut meta = super::super::variant::VariantMeta::from_shared(m0);
        meta.push_row_meta(1, m1);
        meta.push_row_meta(2, m0);
        assert!(!meta.is_shared());

        let v0 = StringView::new_inline(&[0x01]);
        let v1 = StringView::new_inline(&[0x02]);
        let v2 = StringView::new_inline(&[0x03]);
        let vc = ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                meta,
                vec![v0, v1, v2],
                BufferBackingList::default(),
            ))),
        );
        let vg = vc
            .try_gather_indices(&[1, 2, 0, 1], &mut |_| Ok::<(), ()>(()), || (), 0, 8, || ())
            .unwrap();
        let ColumnData::Variant(out_vc) = &vg.data else {
            panic!("expected Variant");
        };
        assert!(!out_vc.metadata.is_shared());
        assert_eq!(out_vc.metadata.meta_for_row(0), m1);
        assert_eq!(out_vc.metadata.meta_for_row(1), m0);
        assert_eq!(out_vc.metadata.meta_for_row(2), m0);
        assert_eq!(out_vc.metadata.meta_for_row(3), m1);
        assert_eq!(out_vc.values, vec![v1, v2, v0, v1]);
    }

    #[test]
    fn try_all_null_struct_dict_and_variant() {
        let s_lt = LogicalType::Struct(Arc::from(vec![
            (Box::<str>::from("x"), LogicalType::Int64),
            (Box::<str>::from("y"), LogicalType::Utf8),
        ]));

        let mut s0_charged = 0usize;
        let s0 = ColumnVector::try_all_null(
            s_lt.clone(),
            0,
            &mut |b| {
                s0_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(s0_charged, 0);
        assert_eq!(s0.len(), 0);
        assert!(s0.validity().is_none());

        let mut s3_charged = 0usize;
        let s3 = ColumnVector::try_all_null(
            s_lt,
            3,
            &mut |b| {
                s3_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert!(s3_charged > 0);
        assert_eq!(s3.len(), 3);
        assert!(s3.validity().is_some());
        for i in 0..3 {
            assert!(!s3.is_valid(i));
        }
        let ColumnData::Struct { fields, len } = &s3.data else {
            panic!("expected Struct");
        };
        assert_eq!(*len, 3);
        for (_, f) in fields {
            assert_eq!(f.len(), 3);
            assert!(f.validity().is_some());
            assert!(!f.is_valid(0));
        }

        let d_lt = LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Int64),
        };
        let mut d_charged = 0usize;
        let dc = ColumnVector::try_all_null(
            d_lt,
            4,
            &mut |b| {
                d_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(dc.logical_type, LogicalType::Int64);
        assert_eq!(dc.len(), 4);
        assert!(d_charged >= 8 + 4 * 8);
        assert!(dc.validity().is_some());
        assert!(!dc.is_valid(3));

        let mut v_charged = 0usize;
        let vc = ColumnVector::try_all_null(
            LogicalType::Variant,
            3,
            &mut |b| {
                v_charged += b;
                Ok::<(), ()>(())
            },
            || (),
        )
        .unwrap();
        assert_eq!(vc.logical_type, LogicalType::Variant);
        assert_eq!(vc.len(), 3);
        assert!(v_charged >= 8 + 3 * core::mem::size_of::<StringView>());
        assert!(vc.validity().is_some());
        for i in 0..3 {
            assert!(!vc.is_valid(i));
        }
        let ColumnData::Variant(inner_vc) = &vc.data else {
            panic!("expected Variant");
        };
        assert!(
            inner_vc
                .values
                .iter()
                .all(|v| *v == VariantColumn::null_view())
        );
    }

    #[test]
    fn try_gather_indices_rejects_depth_overflow() {
        let col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1]));
        let res = col.try_gather_indices(
            &[0],
            &mut |_| Ok::<(), &str>(()),
            || "oom",
            9,
            8,
            || "depth",
        );
        assert!(matches!(res, Err("depth")));
    }

    #[test]
    fn try_from_scalars_matches_struct_fields_by_name() {
        let ty = LogicalType::Struct(Arc::from([
            (Box::from("a"), LogicalType::Int64),
            (Box::from("b"), LogicalType::Int64),
        ]));
        let scalars = vec![
            ScalarValue::Struct(vec![
                (Box::from("b"), ScalarValue::Int64(20)),
                (Box::from("a"), ScalarValue::Int64(10)),
            ]),
            ScalarValue::Struct(vec![(Box::from("b"), ScalarValue::Int64(40))]),
        ];
        let col = ColumnVector::try_from_scalars(ty, &scalars).unwrap();
        let ColumnData::Struct { fields, .. } = &col.data else {
            panic!("expected struct");
        };
        assert_eq!(fields[0].1.slice_row_scalar(0), ScalarValue::Int64(10));
        assert_eq!(fields[1].1.slice_row_scalar(0), ScalarValue::Int64(20));
        assert_eq!(fields[0].1.slice_row_scalar(1), ScalarValue::Null);
        assert_eq!(fields[1].1.slice_row_scalar(1), ScalarValue::Int64(40));
    }
}
