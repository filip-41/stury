//! Frozen arena-indexed Schema IR (`SchemaDoc`), `Decimal128`, Tarjan SCC `TierClassifier`,
//! peephole fusion, and cross-dialect regex normalization (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::fmt::{self, Write as _};

use regex_automata::dfa::{Automaton as _, StartKind, dense};
use regex_automata::nfa::thompson::{self, pikevm::PikeVM};
use regex_automata::util::primitives::StateID;
use regex_automata::util::{start, syntax};
use regex_automata::{Anchored, MatchKind};

use super::{SchemaDialect, SchemaError};

const MAX_REGEX_DFA_BYTES: usize = 256 * 1024;
const MAX_REGEX_NFA_BYTES: usize = 2 * 1024 * 1024;

macro_rules! id_newtype {
    ($(#[$meta:meta])* $vis:vis $name:ident) => {
        $(#[$meta])*
        #[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Debug, Default)]
        #[repr(transparent)]
        $vis struct $name(
            /// Raw 32-bit arena index.
            pub u32,
        );
        #[allow(dead_code)]
        impl $name {
            /// Sentinel representing an absent handle.
            $vis const NONE: Self = Self(u32::MAX);
            /// Returns `true` when this handle equals [`Self::NONE`].
            #[must_use]
            $vis const fn is_none(self) -> bool { self.0 == u32::MAX }
        }
    };
}
id_newtype!(
    /// 32-bit typed index into `SchemaDoc`'s node arena (`u32::MAX` is [`Self::NONE`]).
    pub SchemaNodeId
);
impl SchemaNodeId {
    /// Returns the index as `usize`, or `None` for [`Self::NONE`].
    #[must_use]
    pub fn index(self) -> Option<usize> {
        (!self.is_none()).then_some(self.0 as usize)
    }
}
id_newtype!(
    /// 32-bit interned symbol index into [`SymbolPool`].
    pub SymbolId
);
id_newtype!(pub(crate) QNameId);

/// Static execution tier assigned per node by the Tarjan SCC classifier.
#[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
#[repr(u8)]
pub enum ExecTier {
    /// Tier 1: O(1)-state-per-depth `DemandSink` streaming push validation.
    Tier1Stream = 1,
    /// Tier 2: `TreeTape` branching / XML XSD 1.0 / `VectorBatch` columnar pushdown.
    Tier2TapeVec = 2,
    /// Tier 3: dynamic scope (`$dynamicRef`/`$recursiveRef`) and `unevaluated*` annotation lattice.
    Tier3Dynamic = 3,
}

/// Cross-dialect value type bitmask (`LEX_INT` vs `MATH_INT` separates Draft-04 from Draft-07+).
#[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
#[repr(transparent)]
pub(crate) struct SchemaType(pub(crate) u16);

#[allow(dead_code)]
impl SchemaType {
    pub(crate) const EMPTY: Self = Self(0);
    pub(crate) const NULL: Self = Self(1 << 0);
    pub(crate) const BOOL: Self = Self(1 << 1);
    pub(crate) const LEX_INT: Self = Self(1 << 2);
    pub(crate) const MATH_INT: Self = Self(1 << 3);
    pub(crate) const NUMBER: Self = Self(1 << 4);
    pub(crate) const STRING: Self = Self(1 << 5);
    pub(crate) const ARRAY: Self = Self(1 << 6);
    pub(crate) const OBJECT: Self = Self(1 << 7);
    pub(crate) const XML_ELEM: Self = Self(1 << 8);
    pub(crate) const XML_ATTR: Self = Self(1 << 9);
    pub(crate) const BINARY: Self = Self(1 << 10);
    pub(crate) const SEMANTIC_INT: Self = Self(Self::LEX_INT.0 | Self::MATH_INT.0);
    pub(crate) const JSON_NUM: Self = Self(Self::LEX_INT.0 | Self::MATH_INT.0 | Self::NUMBER.0);
    pub(crate) const ANY_JSON: Self = Self(0x00FF);
    pub(crate) const ANY: Self = Self(0x07FF);
    #[must_use]
    pub(crate) const fn is_empty(self) -> bool {
        self.0 == 0
    }
    #[must_use]
    pub(crate) const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }
    #[must_use]
    pub(crate) const fn intersects(self, other: Self) -> bool {
        (self.0 & other.0) != 0
    }
    #[must_use]
    pub(crate) const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
    #[must_use]
    pub(crate) const fn intersect(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }
    #[must_use]
    pub(crate) const fn without(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }
}

#[allow(dead_code)]
pub(crate) mod node_flags {
    pub(crate) const CONTAINS_ANNOTATES: u32 = 1 << 1;
    pub(crate) const UNIQUE_COLUMN: u32 = 1 << 4;
    pub(crate) const PRIMARY_KEY: u32 = 1 << 5;
    pub(crate) const IS_RESOURCE_ROOT: u32 = 1 << 6;
    pub(crate) const HAS_DYNAMIC_ANCHOR: u32 = 1 << 7;
    pub(crate) const SYNTH_ALL_OF: u32 = 1 << 8;
    pub(crate) const CAN_STREAM: u32 = 1 << 9;
    pub(crate) const IS_TRUE: u32 = 1 << 10;
    pub(crate) const UNCONSTRAINED_OBJ: u32 = 1 << 11;
    pub(crate) const UNCONSTRAINED_ARR: u32 = 1 << 12;
}

#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
#[repr(u8)]
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) enum NodeKind {
    True = 0,
    False = 1,
    TypeGuard = 2,
    Const = 3,
    Enum = 4,
    Numeric = 5,
    String = 6,
    Binary = 7,
    Object = 8,
    Array = 9,
    AllOf = 10,
    AnyOf = 11,
    OneOf = 12,
    Not = 13,
    IfThenElse = 14,
    StaticRef = 15,
    DynamicRef = 16,
    XsdElement = 17,
    XsdComplex = 18,
    XsdSimple = 19,
    OpaqueCheck = 20,
}

/// Exact 16-byte cache-aligned arena node (four nodes per 64-byte cache line).
#[derive(Copy, Clone, PartialEq, Eq, Debug)]
#[repr(C)]
pub struct SchemaNode {
    pub(crate) kind: NodeKind,
    /// Assigned execution tier (populated by [`SchemaDoc::compile`]).
    pub tier: ExecTier,
    pub(crate) types: SchemaType,
    pub(crate) flags: u32,
    pub(crate) payload_a: u32,
    pub(crate) payload_b: u32,
}

impl SchemaNode {
    #[must_use]
    pub(crate) const fn new(
        kind: NodeKind,
        types: SchemaType,
        payload_a: u32,
        payload_b: u32,
    ) -> Self {
        Self {
            kind,
            tier: ExecTier::Tier1Stream,
            types,
            flags: 0,
            payload_a,
            payload_b,
        }
    }
    #[must_use]
    pub(crate) const fn with_flags(mut self, flags: u32) -> Self {
        self.flags = flags;
        self
    }
}
const _: () = assert!(core::mem::size_of::<SchemaNode>() == 16);

/// Exact base-10 decimal (`mantissa * 10^(-scale)`, `scale <= 38`).
#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
#[repr(C)]
pub struct Decimal128 {
    /// Signed 128-bit integer mantissa.
    pub mantissa: i128,
    /// Base-10 fractional digit count (`0..=38`).
    pub scale: u8,
}
pub(crate) const POW10_U128: [u128; 39] = {
    let mut tbl = [1u128; 39];
    let mut i = 1usize;
    while i < 39 {
        tbl[i] = tbl[i - 1] * 10;
        i += 1;
    }
    tbl
};
#[inline]
const fn mul_u128_wide(a: u128, b: u128) -> (u128, u128) {
    let mask = u64::MAX as u128;
    let (a_lo, a_hi, b_lo, b_hi) = (a & mask, a >> 64, b & mask, b >> 64);
    let (p0, p1, p2, p3) = (a_lo * b_lo, a_lo * b_hi, a_hi * b_lo, a_hi * b_hi);
    let mid = (p0 >> 64) + (p1 & mask) + (p2 & mask);
    (
        p3 + (p1 >> 64) + (p2 >> 64) + (mid >> 64),
        (p0 & mask) | (mid << 64),
    )
}
const fn rem_u256_by_u128(hi: u128, lo: u128, d: u128) -> u128 {
    let (mut r, mut i) = (hi % d, 128u32);
    while i > 0 {
        i -= 1;
        let shifted = if r >= d - r { r - (d - r) } else { r + r };
        let next = shifted + ((lo >> i) & 1);
        r = if next >= d { next - d } else { next };
    }
    r
}

impl Decimal128 {
    /// Zero (`0`).
    pub const ZERO: Self = Self {
        mantissa: 0,
        scale: 0,
    };
    /// Constructs a normalized decimal from an exact `i128`.
    #[must_use]
    pub const fn from_i128(v: i128) -> Self {
        Self {
            mantissa: v,
            scale: 0,
        }
    }
    /// Constructs a normalized decimal from an `i64`.
    #[must_use]
    pub const fn from_i64(v: i64) -> Self {
        Self::from_i128(v as i128)
    }
    /// Constructs a decimal with `scale <= 38` and strips trailing fractional zeros.
    #[must_use]
    pub const fn new(mantissa: i128, scale: u8) -> Option<Self> {
        if scale > 38 {
            None
        } else {
            Some(Self { mantissa, scale }.normalize())
        }
    }
    /// Removes trailing fractional zeros; canonicalizes zero to `(0, 0)`.
    #[must_use]
    pub const fn normalize(self) -> Self {
        if self.mantissa == 0 {
            return Self::ZERO;
        }
        let (mut m, mut s) = (self.mantissa, self.scale);
        while s > 0 && m % 10 == 0 {
            m /= 10;
            s -= 1;
        }
        Self {
            mantissa: m,
            scale: s,
        }
    }
    /// Returns `true` when the value has zero fractional part.
    #[must_use]
    pub const fn is_integer(self) -> bool {
        self.normalize().scale == 0
    }
    /// Returns total significant decimal digits (XSD `totalDigits`).
    #[must_use]
    pub const fn total_digits(self) -> u8 {
        let n = self.normalize();
        if n.mantissa == 0 {
            return 1;
        }
        let (mut v, mut d) = (n.mantissa.unsigned_abs(), 0u8);
        while v > 0 {
            d += 1;
            v /= 10;
        }
        if d < n.scale { n.scale } else { d }
    }
    /// Returns canonical fractional digit count (XSD `fractionDigits`).
    #[must_use]
    pub const fn fraction_digits(self) -> u8 {
        self.normalize().scale
    }
    /// Parses an exact base-10 decimal literal (with optional sign, fraction, and exponent).
    #[must_use]
    pub fn from_str_exact(s: &str) -> Option<Self> {
        fn strip_sign(b: &[u8]) -> Option<(bool, &[u8])> {
            match *b.first()? {
                b'-' => Some((true, &b[1..])),
                b'+' => Some((false, &b[1..])),
                _ => Some((false, b)),
            }
        }
        let s = s.trim();
        let (mant_str, exp, exp_ovf) = match s.find(['e', 'E']) {
            Some(pos) => {
                let (eneg, digs) = strip_sign(&s.as_bytes()[pos + 1..])?;
                if digs.is_empty() || !digs.iter().all(u8::is_ascii_digit) {
                    return None;
                }
                let (mut ev, mut ovf) = (0i128, false);
                for &b in digs {
                    if ev > i128::MAX / 20 {
                        ovf = true;
                    } else {
                        ev = ev * 10 + i128::from(b - b'0');
                    }
                }
                (&s[..pos], if eneg { -ev } else { ev }, ovf)
            }
            None => (s, 0, false),
        };
        let (neg, body) = strip_sign(mant_str.as_bytes())?;
        let (mut dot, mut dig, mut frac, mut mag, mut tz) = (false, false, 0i128, 0u128, 0i128);
        for &b in body {
            match b {
                b'0'..=b'9' => {
                    dig = true;
                    let d = u128::from(b - b'0');
                    frac += i128::from(dot);
                    if d == 0 {
                        tz += i128::from(mag != 0);
                    } else {
                        if tz > 0 {
                            mag = mag.checked_mul(*POW10_U128.get(usize::try_from(tz).ok()?)?)?;
                            tz = 0;
                        }
                        mag = mag.checked_mul(10)?.checked_add(d)?;
                    }
                }
                b'.' if !dot => dot = true,
                _ => return None,
            }
        }
        if !dig {
            return None;
        }
        if mag == 0 {
            return Some(Self::ZERO);
        }
        if exp_ovf {
            return None;
        }
        let eff = exp - frac + tz;
        let scale = if eff >= 0 {
            mag = mag.checked_mul(*POW10_U128.get(usize::try_from(eff).ok()?)?)?;
            0
        } else {
            u8::try_from(eff.unsigned_abs()).ok().filter(|&s| s <= 38)?
        };
        let mantissa = if neg && mag == (i128::MAX as u128) + 1 {
            i128::MIN
        } else {
            let m = i128::try_from(mag).ok()?;
            if neg { -m } else { m }
        };
        Some(Self { mantissa, scale }.normalize())
    }
    /// Exact divisibility check (`self / divisor` is an exact integer).
    #[must_use]
    pub fn is_multiple_of(self, divisor: Self) -> Option<bool> {
        let (a, b) = (self.normalize(), divisor.normalize());
        if b.mantissa == 0 {
            return None;
        }
        if a.mantissa == 0 {
            return Some(true);
        }
        let (a_mag, b_mag) = (a.mantissa.unsigned_abs(), b.mantissa.unsigned_abs());
        if a.scale == b.scale {
            Some(a_mag % b_mag == 0)
        } else if a.scale < b.scale {
            let mult = *POW10_U128.get(usize::from(b.scale - a.scale))?;
            let (hi, lo) = mul_u128_wide(a_mag, mult);
            Some(rem_u256_by_u128(hi, lo, b_mag) == 0)
        } else {
            // Normalized `a` with `a.scale > b.scale >= 0` has `a_mag % 10 != 0`, so it can never
            // be divisible by `b_mag * 10^(a.scale - b.scale)`.
            Some(false)
        }
    }
    /// Computes canonical exact numeric comparison without overflow.
    #[must_use]
    pub fn cmp_exact(self, other: Self) -> Ordering {
        let (a, b) = (self.normalize(), other.normalize());
        let (sa, sb) = (a.mantissa.signum(), b.mantissa.signum());
        if sa != sb {
            return sa.cmp(&sb);
        }
        if sa == 0 {
            return Ordering::Equal;
        }
        let (am, bm) = (a.mantissa.unsigned_abs(), b.mantissa.unsigned_abs());
        let ord = match a.scale.cmp(&b.scale) {
            Ordering::Equal => am.cmp(&bm),
            Ordering::Less => match POW10_U128.get(usize::from(b.scale - a.scale)) {
                Some(&p) => mul_u128_wide(am, p).cmp(&(0, bm)),
                None => Ordering::Greater,
            },
            Ordering::Greater => match POW10_U128.get(usize::from(a.scale - b.scale)) {
                Some(&p) => (0, am).cmp(&mul_u128_wide(bm, p)),
                None => Ordering::Less,
            },
        };
        if sa < 0 { ord.reverse() } else { ord }
    }
    /// Converts to `f64` (lossy beyond 53 bits of significand).
    #[must_use]
    pub fn to_f64_lossy(self) -> f64 {
        let n = self.normalize();
        if n.scale == 0 {
            n.mantissa as f64
        } else {
            (n.mantissa as f64) / libm::pow(10.0, f64::from(n.scale))
        }
    }
}

impl PartialOrd for Decimal128 {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Decimal128 {
    fn cmp(&self, other: &Self) -> Ordering {
        self.cmp_exact(*other)
    }
}
impl fmt::Display for Decimal128 {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let n = self.normalize();
        if n.scale == 0 {
            return write!(f, "{}", n.mantissa);
        }
        if n.mantissa < 0 {
            f.write_char('-')?;
        }
        let digits = format!("{}", n.mantissa.unsigned_abs());
        let scale = usize::from(n.scale);
        if digits.len() <= scale {
            write!(f, "0.{:0>width$}", digits, width = scale)
        } else {
            let split = digits.len() - scale;
            write!(f, "{}.{}", &digits[..split], &digits[split..])
        }
    }
}

/// Canonical literal value stored for `const`, `enum`, and defaults.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
pub enum SchemaLiteral {
    /// `null` literal.
    Null,
    /// Boolean literal.
    Bool(bool),
    /// Exact normalized base-10 number (`1 == 1.0`).
    Number(Decimal128),
    /// UTF-8 string literal.
    String(String),
    /// Raw binary bytes literal.
    Binary(Vec<u8>),
    /// Ordered array literal.
    Array(Vec<SchemaLiteral>),
    /// Key-sorted object literal.
    Object(Vec<(String, SchemaLiteral)>),
}

impl SchemaLiteral {
    /// Constructs a canonical [`SchemaLiteral::Object`] with entries sorted by key.
    #[must_use]
    pub fn object(mut entries: Vec<(String, Self)>) -> Self {
        crate::model::sort_by_cold(&mut entries, &mut |a, b| a.0.cmp(&b.0));
        Self::Object(entries)
    }

    pub(crate) fn as_object(&self) -> Option<&[(String, Self)]> {
        if let Self::Object(e) = self {
            Some(e)
        } else {
            None
        }
    }
    pub(crate) fn as_array(&self) -> Option<&[Self]> {
        if let Self::Array(a) = self {
            Some(a)
        } else {
            None
        }
    }
    pub(crate) fn as_str(&self) -> Option<&str> {
        if let Self::String(s) = self {
            Some(s.as_str())
        } else {
            None
        }
    }
    pub(crate) fn as_bool(&self) -> Option<bool> {
        if let Self::Bool(b) = self {
            Some(*b)
        } else {
            None
        }
    }
    pub(crate) fn as_decimal(&self) -> Option<Decimal128> {
        if let Self::Number(d) = self {
            Some(*d)
        } else {
            None
        }
    }
    pub(crate) fn get(&self, key: &str) -> Option<&Self> {
        self.as_object()?
            .iter()
            .rev()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }
    pub(crate) fn as_u32_nonneg(&self) -> Option<u32> {
        let d = self.as_decimal()?.normalize();
        (d.scale == 0 && d.mantissa >= 0).then(|| u32::try_from(d.mantissa).ok())?
    }

    /// Recursively normalizes numbers and sorts object keys for canonical equality/hashing.
    pub(crate) fn to_canonical(&self) -> Self {
        match self {
            Self::Null => Self::Null,
            Self::Bool(b) => Self::Bool(*b),
            Self::Number(d) => Self::Number(d.normalize()),
            Self::String(s) => Self::String(s.clone()),
            Self::Binary(b) => Self::Binary(b.clone()),
            Self::Array(a) => Self::Array(a.iter().map(Self::to_canonical).collect()),
            Self::Object(e) => Self::object(
                e.iter()
                    .map(|(k, v)| (k.clone(), v.to_canonical()))
                    .collect(),
            ),
        }
    }

    /// Converts this schema literal into a columnar [`crate::model::columnar::ScalarValue`].
    #[cfg(feature = "__columnar")]
    #[must_use]
    pub fn to_scalar(&self) -> crate::model::columnar::ScalarValue {
        use crate::model::columnar::ScalarValue as SV;
        use alloc::boxed::Box;
        match self {
            Self::Null => SV::Null,
            Self::Bool(b) => SV::Bool(*b),
            Self::Number(d) => {
                let n = d.normalize();
                if n.scale == 0
                    && let Ok(i) = i64::try_from(n.mantissa)
                {
                    SV::Int64(i)
                } else {
                    SV::Float64(n.to_f64_lossy())
                }
            }
            Self::String(s) => SV::Utf8(s.clone()),
            Self::Binary(b) => SV::Binary(b.clone()),
            Self::Array(a) => SV::List(a.iter().map(Self::to_scalar).collect()),
            Self::Object(e) => SV::Struct(
                e.iter()
                    .map(|(k, v)| (Box::from(k.as_str()), v.to_scalar()))
                    .collect(),
            ),
        }
    }
}

/// One navigation step along a schema path for [`SchemaDoc::inspect_path`].
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum SchemaPathStep<'a> {
    /// Descend into an object property by key name.
    Prop(&'a str),
    /// Descend into an array item schema.
    Elem,
}

/// Read-only resolved schema metadata and constraints at a path inside a [`SchemaDoc`].
#[derive(Clone, Default, Debug, PartialEq, Eq)]
pub struct SchemaPathInfo {
    /// Whether this property is required by its enclosing object schema (`None` at root or array elements).
    pub required: Option<bool>,
    /// `true` when the resolved schema is an explicit `false` (reject-all) schema.
    pub is_false: bool,
    /// Allowed JSON Schema type names (`"null"`, `"boolean"`, `"integer"`, `"number"`, `"string"`, `"array"`, `"object"`).
    pub types: Vec<String>,
    /// Optional human-readable `title` annotation.
    pub title: Option<String>,
    /// Optional human-readable `description` annotation.
    pub description: Option<String>,
    /// Optional `default` literal value.
    pub default: Option<SchemaLiteral>,
    /// Optional `const` literal value.
    pub const_val: Option<SchemaLiteral>,
    /// Bounded list (up to 64 entries) of `enum` literal values.
    pub enum_vals: Vec<SchemaLiteral>,
    /// Direct child property summaries for object schemas (non-recursive beyond direct children).
    pub properties: BTreeMap<String, SchemaPathInfo>,
    /// Set of required child property names on this object schema.
    pub required_keys: BTreeSet<String>,
    /// Whether `additionalProperties` is explicitly allowed (`Some(true)`) or forbidden (`Some(false)`).
    pub additional_properties_allowed: Option<bool>,
    /// Inclusive numeric lower bound (`minimum`).
    pub minimum: Option<String>,
    /// Exclusive numeric lower bound (`exclusiveMinimum`).
    pub exclusive_minimum: Option<String>,
    /// Inclusive numeric upper bound (`maximum`).
    pub maximum: Option<String>,
    /// Exclusive numeric upper bound (`exclusiveMaximum`).
    pub exclusive_maximum: Option<String>,
    /// Numeric divisibility constraint (`multipleOf`).
    pub multiple_of: Option<String>,
    /// Minimum string length in Unicode scalar values (`minLength`).
    pub min_length: Option<u64>,
    /// Maximum string length in Unicode scalar values (`maxLength`).
    pub max_length: Option<u64>,
    /// Regular expression constraint (`pattern`).
    pub pattern: Option<String>,
    /// String format identifier (`format`, e.g. `"email"`, `"date-time"`).
    pub format: Option<String>,
    /// Minimum array length (`minItems`).
    pub min_items: Option<u64>,
    /// Maximum array length (`maxItems`).
    pub max_items: Option<u64>,
    /// Whether array elements must be unique (`uniqueItems`).
    pub unique_items: bool,
    /// Minimum object property count (`minProperties`).
    pub min_properties: Option<u64>,
    /// Maximum object property count (`maxProperties`).
    pub max_properties: Option<u64>,
    /// JSON Schema `deprecated` annotation.
    pub deprecated: bool,
    /// JSON Schema `readOnly` annotation.
    pub read_only: bool,
    /// JSON Schema `writeOnly` annotation.
    pub write_only: bool,
}

#[inline]
fn is_composite_lit(lit: &SchemaLiteral) -> bool {
    matches!(lit, SchemaLiteral::Array(_) | SchemaLiteral::Object(_))
}

#[inline]
pub(crate) const fn hash_decimal_parts(mant: i128, scale: u8) -> u64 {
    splitmix64(
        4 ^ splitmix64(mant as u64)
            ^ splitmix64(((mant >> 64) as u64).rotate_left(17))
            ^ (scale as u64),
    )
}

/// SplitMix64 finalizer shared by tape structural hashing.
#[inline]
pub(crate) const fn splitmix64(mut x: u64) -> u64 {
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}
#[inline]
pub(crate) fn splitmix64_bytes(bytes: &[u8]) -> u64 {
    bytes
        .iter()
        .fold(0xcbf2_9ce4_8422_2325u64 ^ (bytes.len() as u64), |h, &b| {
            splitmix64(h ^ u64::from(b))
        })
}
pub(crate) use crate::model::pointer::{
    encode_seg as escape_json_pointer_seg, push_seg as push_json_pointer_seg,
};
pub(crate) struct JsonObjSink<'a> {
    sink: crate::model::write::JsonSink<'a>,
    first: bool,
}
impl<'a> JsonObjSink<'a> {
    fn comma(&mut self) {
        if !self.first {
            let _ = self.sink.push_byte(b',');
        }
        self.first = false;
    }
    fn key(&mut self, k: &str) {
        self.comma();
        let _ = self.sink.push_byte(b'"');
        let _ = self.sink.push_bytes(k.as_bytes());
        let _ = self.sink.push_bytes(b"\":");
    }
    pub(crate) fn str_field(&mut self, k: &str, v: &str) {
        self.key(k);
        let _ = self
            .sink
            .push_json_str(v.as_bytes(), crate::model::write::C_STR);
    }
    pub(crate) fn bool_field(&mut self, k: &str, v: bool) {
        self.key(k);
        let _ = self.sink.push_bytes(if v { b"true" } else { b"false" });
    }
    pub(crate) fn array_field(&mut self, k: &str, f: impl FnOnce(&mut Self)) {
        self.key(k);
        let _ = self.sink.push_byte(b'[');
        let prev = core::mem::replace(&mut self.first, true);
        f(self);
        self.first = prev;
        let _ = self.sink.push_byte(b']');
    }
    pub(crate) fn elem_obj(&mut self, f: impl FnOnce(&mut Self)) {
        self.comma();
        let _ = self.sink.push_byte(b'{');
        let prev = core::mem::replace(&mut self.first, true);
        f(self);
        self.first = prev;
        let _ = self.sink.push_byte(b'}');
    }
}
pub(crate) fn json_object_string(f: impl FnOnce(&mut JsonObjSink<'_>)) -> String {
    let mut buf = Vec::new();
    {
        let mut w = JsonObjSink {
            sink: crate::model::write::JsonSink::compact_direct(&mut buf),
            first: true,
        };
        let _ = w.sink.push_byte(b'{');
        f(&mut w);
        let _ = w.sink.push_byte(b'}');
        let _ = w.sink.flush_buf();
    }
    String::from_utf8(buf).unwrap_or_default()
}
#[cfg(feature = "fmt-xml")]
pub(crate) fn tape_str<'a>(tape: &'a crate::model::TreeTape<'_>, idx: usize) -> &'a str {
    tape.nodes()
        .get(idx)
        .and_then(|&n| tape.raw_bytes(n))
        .and_then(|b| core::str::from_utf8(b).ok())
        .unwrap_or("")
}
#[cfg(any(feature = "fmt-xml", feature = "schema-tools"))]
pub(crate) fn xml_elem_bounds(tape: &crate::model::TreeTape<'_>, idx: usize) -> (usize, usize) {
    let nodes = tape.nodes();
    (
        idx.saturating_add((nodes[idx].n() as usize).max(1))
            .min(nodes.len()),
        tape.first_content(u32::try_from(idx).unwrap_or(u32::MAX)),
    )
}
#[cfg(any(feature = "fmt-xml", feature = "schema-tools"))]
pub(crate) fn xml_for_each_attr(
    tape: &crate::model::TreeTape<'_>,
    ei: usize,
    end: usize,
    first_content: usize,
    mut f: impl FnMut(usize, usize),
) {
    let (nodes, lim, mut c) = (tape.nodes(), first_content.min(end), ei + 2);
    while c + 1 < lim
        && nodes[c].role() == Some(crate::model::NodeRole::Key)
        && nodes[c + 1].kind() == Some(crate::model::NodeKind::Attr)
    {
        f(c, c + 1);
        c += 2;
    }
}
#[cfg(feature = "fmt-xml")]
pub(crate) const XML_NS: &str = "http://www.w3.org/XML/1998/namespace";
#[cfg(feature = "fmt-xml")]
pub(crate) fn xml_split_qname<'a>(
    raw: &'a str,
    is_attr: bool,
    lookup: impl FnOnce(&str) -> &'a str,
) -> (&'a str, &'a str) {
    match raw.split_once(':') {
        Some(("xml", l)) => (XML_NS, l),
        Some((p, l)) => (lookup(p), l),
        None => (if is_attr { "" } else { lookup("") }, raw),
    }
}
#[cfg(feature = "fmt-xml")]
pub(crate) fn xml_resolve_qname<'a>(
    tape: &'a crate::model::TreeTape<'_>,
    ei: usize,
    raw: &'a str,
    is_attr: bool,
) -> (&'a str, &'a str) {
    xml_split_qname(raw, is_attr, |want| {
        let (Ok(e32), Some(sc)) = (u32::try_from(ei), tape.ns_scopes()) else {
            return "";
        };
        let mut hit = "";
        for (pid, uid) in sc.in_scope_namespaces(e32) {
            if sc
                .prefix_bytes(pid)
                .and_then(|b| core::str::from_utf8(b).ok())
                == Some(want)
            {
                hit = sc
                    .uri_bytes(uid)
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .unwrap_or("");
            }
        }
        hit
    })
}
#[cfg(feature = "schema-tools")]
pub(crate) fn sql_str_type(
    fmt: Option<StringFormat>,
    max_len: Option<u32>,
    cap_varchar: bool,
) -> String {
    if let Some(f) = fmt {
        return String::from(match f {
            StringFormat::DateTime => "TIMESTAMP",
            StringFormat::Date => "DATE",
            StringFormat::Time => "TIME",
            StringFormat::Uuid => "UUID",
            _ => "TEXT",
        });
    }
    match max_len {
        Some(n) if !cap_varchar || (n > 0 && n <= 65_535) => format!("VARCHAR({n})"),
        _ => String::from("TEXT"),
    }
}
#[cfg(feature = "schema-tools")]
pub(crate) fn sql_decimal_type(precision: Option<u8>, scale: Option<u8>) -> String {
    match precision {
        Some(p) => format!("NUMERIC({p}, {})", scale.unwrap_or(0)),
        None => String::from("NUMERIC"),
    }
}
#[cfg(feature = "schema-tools")]
pub(crate) fn sql_quote_ident(id: &str) -> String {
    format!("\"{}\"", id.replace('"', "\"\""))
}
#[cfg(feature = "schema-tools")]
pub(crate) fn sql_quote_str(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}
#[cfg(feature = "schema-tools")]
pub(crate) fn sql_scalar_literal(lit: &SchemaLiteral) -> Option<(&'static str, String)> {
    Some(match lit {
        SchemaLiteral::Bool(b) => ("BOOLEAN", String::from(if *b { "TRUE" } else { "FALSE" })),
        SchemaLiteral::Number(d) if d.is_integer() => ("BIGINT", format!("{d}")),
        SchemaLiteral::Number(d) => ("DOUBLE PRECISION", format!("{d}")),
        SchemaLiteral::String(s) => ("TEXT", sql_quote_str(s)),
        _ => return None,
    })
}
pub(crate) fn tape_children(tape: &crate::model::TreeTape<'_>, idx: usize) -> Vec<usize> {
    let end = idx.saturating_add((tape.nodes()[idx].n() as usize).max(1));
    let (mut out, mut c) = (Vec::new(), idx + 1);
    while c < end {
        out.push(c);
        c = tape.next_sibling(c);
    }
    out
}
pub(crate) fn tape_obj_entries(
    tape: &crate::model::TreeTape<'_>,
    idx: usize,
    buf: &mut Vec<u8>,
) -> Vec<(String, usize, usize)> {
    let end = idx.saturating_add((tape.nodes()[idx].n() as usize).max(1));
    let (mut out, mut c) = (Vec::new(), idx + 1);
    while c + 1 < end {
        let k = tape.decode_string_lossy(tape.nodes()[c], buf);
        let vi = tape.next_sibling(c);
        if vi >= end {
            break;
        }
        out.push((k, c, vi));
        c = tape.next_sibling(vi);
    }
    out
}
pub(crate) fn tape_to_schema_lit(
    tape: &crate::model::TreeTape<'_>,
    idx: usize,
    depth: usize,
    max_depth: usize,
    buf: &mut Vec<u8>,
    canonical_objects: bool,
) -> Result<SchemaLiteral, SchemaError> {
    use crate::model::NodeKind as TapeKind;
    if depth > max_depth {
        return Err(SchemaError::LimitExceeded {
            limit: "json schema nesting depth",
        });
    }
    let node = *tape.nodes().get(idx).ok_or_else(|| SchemaError::Syntax {
        dialect: SchemaDialect::JsonDraft202012,
        offset: 0,
        message: String::from("truncated JSON tape"),
    })?;
    Ok(match node.kind() {
        Some(TapeKind::Null) => SchemaLiteral::Null,
        Some(TapeKind::False) => SchemaLiteral::Bool(false),
        Some(TapeKind::True) => SchemaLiteral::Bool(true),
        Some(TapeKind::String) => SchemaLiteral::String(tape.decode_string_lossy(node, buf)),
        Some(TapeKind::Number) => {
            let s = core::str::from_utf8(tape.raw_bytes(node).unwrap_or(&[])).map_err(|_| {
                SchemaError::Syntax {
                    dialect: SchemaDialect::JsonDraft202012,
                    offset: usize::try_from(node.lo()).unwrap_or(usize::MAX),
                    message: String::from("non-UTF-8 number token"),
                }
            })?;
            let d = Decimal128::from_str_exact(s).ok_or_else(|| {
                SchemaError::invalid(
                    "#",
                    format!("numeric literal `{s}` out of Decimal128 range"),
                )
            })?;
            SchemaLiteral::Number(d)
        }
        Some(TapeKind::Array) => {
            let items = tape_children(tape, idx);
            let mut out = Vec::with_capacity(items.len());
            for it in items {
                out.push(tape_to_schema_lit(
                    tape,
                    it,
                    depth + 1,
                    max_depth,
                    buf,
                    canonical_objects,
                )?);
            }
            SchemaLiteral::Array(out)
        }
        Some(TapeKind::Object) => {
            let entries = tape_obj_entries(tape, idx, buf);
            let mut out = Vec::with_capacity(entries.len());
            for (k, _, v) in entries {
                out.push((
                    k,
                    tape_to_schema_lit(tape, v, depth + 1, max_depth, buf, canonical_objects)?,
                ));
            }
            if canonical_objects {
                SchemaLiteral::object(out)
            } else {
                SchemaLiteral::Object(out)
            }
        }
        _ if canonical_objects => {
            return Err(SchemaError::Syntax {
                dialect: SchemaDialect::Avro,
                offset: 0,
                message: String::from("unexpected tape node kind"),
            });
        }
        _ => SchemaLiteral::Null,
    })
}
#[cfg(feature = "schema-tools")]
pub(crate) fn quote_json_str(s: &str) -> String {
    let mut out = Vec::with_capacity(s.len() + 2);
    crate::model::write::write_quoted_escaped_str_sink(s.as_bytes(), b'"', false, &mut out);
    String::from_utf8(out).unwrap_or_default()
}
#[cfg(feature = "schema-tools")]
pub(crate) fn format_literal_json(
    lit: &SchemaLiteral,
    enc: BinaryEncoding,
    spaced: bool,
) -> String {
    let (sep, kv) = if spaced { (", ", ": ") } else { (",", ":") };
    match lit {
        SchemaLiteral::Null => String::from("null"),
        SchemaLiteral::Bool(b) => String::from(if *b { "true" } else { "false" }),
        SchemaLiteral::Number(d) => format!("{d}"),
        SchemaLiteral::String(s) => quote_json_str(s),
        SchemaLiteral::Binary(b) => {
            let mut s = String::new();
            match enc {
                BinaryEncoding::Hex => crate::model::write::encode_hex_lower_sink(b, &mut s),
                BinaryEncoding::Base64 => crate::model::write::encode_base64_std_sink(b, &mut s),
                BinaryEncoding::Raw => {}
            }
            quote_json_str(&s)
        }
        SchemaLiteral::Array(xs) => format!(
            "[{}]",
            xs.iter()
                .map(|e| format_literal_json(e, enc, spaced))
                .collect::<Vec<_>>()
                .join(sep)
        ),
        SchemaLiteral::Object(es) => {
            let mut pairs: Vec<(&str, String)> = es
                .iter()
                .map(|(k, v)| (k.as_str(), format_literal_json(v, enc, spaced)))
                .collect();
            if spaced {
                crate::model::sort_by_cold(&mut pairs, &mut |a, b| a.0.cmp(b.0));
            }
            format!(
                "{{{}}}",
                pairs
                    .into_iter()
                    .map(|(k, v)| format!("{}{kv}{v}", quote_json_str(k)))
                    .collect::<Vec<_>>()
                    .join(sep)
            )
        }
    }
}

/// Deterministic `no_std` string interner mapping UTF-8 strings to dense [`SymbolId`] handles.
#[derive(Clone, Default, Debug)]
pub struct SymbolPool {
    strings: Vec<String>,
    index: BTreeMap<String, SymbolId>,
}

impl SymbolPool {
    /// Creates an empty symbol pool.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            strings: Vec::new(),
            index: BTreeMap::new(),
        }
    }
    /// Interns `s` and returns its stable [`SymbolId`].
    pub fn intern(&mut self, s: &str) -> SymbolId {
        if let Some(&id) = self.index.get(s) {
            return id;
        }
        let id = SymbolId(u32::try_from(self.strings.len()).unwrap_or(u32::MAX - 1));
        self.strings.push(String::from(s));
        self.index.insert(String::from(s), id);
        id
    }
    /// Looks up an already-interned string without allocating.
    #[must_use]
    pub fn lookup(&self, s: &str) -> Option<SymbolId> {
        self.index.get(s).copied()
    }
    /// Resolves `id` back to its interned string slice.
    #[inline]
    #[must_use]
    pub fn get(&self, id: SymbolId) -> Option<&str> {
        (!id.is_none()).then(|| self.strings.get(id.0 as usize).map(String::as_str))?
    }
    /// Resolves `id` back to its interned UTF-8 byte slice.
    #[inline]
    #[must_use]
    pub(crate) fn get_bytes(&self, id: SymbolId) -> Option<&[u8]> {
        (!id.is_none()).then(|| self.strings.get(id.0 as usize).map(String::as_bytes))?
    }
    /// Number of distinct interned symbols.
    #[must_use]
    pub fn len(&self) -> usize {
        self.strings.len()
    }
    /// Returns `true` when zero symbols have been interned.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.strings.is_empty()
    }
}

#[derive(Clone, Debug)]
pub(crate) struct ResourceScope {
    pub(crate) base_uri: SymbolId,
    pub(crate) root_node: SchemaNodeId,
    pub(crate) dynamic_anchors: Vec<(SymbolId, SchemaNodeId)>,
}

impl ResourceScope {
    #[must_use]
    pub(crate) fn find_dynamic_anchor(&self, sym: SymbolId) -> Option<SchemaNodeId> {
        self.dynamic_anchors
            .binary_search_by_key(&sym, |&(s, _)| s)
            .ok()
            .map(|i| self.dynamic_anchors[i].1)
    }
}

/// Sparse optional metadata attached to a [`SchemaNodeId`] (annotations, defaults, codegen names).
#[derive(Clone, Default, Debug)]
pub struct NodeMeta {
    /// Optional human-readable `title`.
    pub title: Option<SymbolId>,
    /// Optional human-readable `description`.
    pub description: Option<SymbolId>,
    /// Optional `default` literal index.
    pub default_literal: Option<u32>,
    /// Optional nominal type/definition name hint (for codegen hoisting and diagnostics).
    pub name_hint: Option<SymbolId>,
    /// JSON Schema `deprecated` annotation.
    pub deprecated: bool,
    /// JSON Schema `readOnly` annotation.
    pub read_only: bool,
    /// JSON Schema `writeOnly` annotation.
    pub write_only: bool,
}

#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub(crate) struct NumSpec {
    pub(crate) min: Option<Decimal128>,
    pub(crate) max: Option<Decimal128>,
    pub(crate) min_exclusive: bool,
    pub(crate) max_exclusive: bool,
    pub(crate) multiple_of: Option<Decimal128>,
    pub(crate) max_total_digits: Option<u8>,
    pub(crate) max_fraction_digits: Option<u8>,
}

/// Pre-normalized, fast-path numeric bounds built during [`SchemaDoc::compile`].
#[derive(Copy, Clone, Default, Debug)]
pub(crate) struct CompiledNum {
    pub(crate) min: Option<Decimal128>,
    pub(crate) max: Option<Decimal128>,
    pub(crate) fast_min_i64: Option<i64>,
    pub(crate) fast_max_i64: Option<i64>,
    pub(crate) min_exclusive: bool,
    pub(crate) max_exclusive: bool,
    pub(crate) simple_bounds: bool,
    pub(crate) i64_fast_ok: bool,
}

impl CompiledNum {
    pub(crate) fn from_spec(spec: &NumSpec) -> Self {
        let bound_i64 = |b: Option<Decimal128>, excl: bool, delta: i64| -> Option<i64> {
            let d = b?;
            let v = (d.scale == 0).then(|| i64::try_from(d.mantissa).ok())??;
            if excl { v.checked_add(delta) } else { Some(v) }
        };
        let (min, max) = (
            spec.min.map(Decimal128::normalize),
            spec.max.map(Decimal128::normalize),
        );
        let fast_min_i64 = bound_i64(min, spec.min_exclusive, 1);
        let fast_max_i64 = bound_i64(max, spec.max_exclusive, -1);
        let simple_bounds = spec.multiple_of.is_none()
            && spec.max_total_digits.is_none()
            && spec.max_fraction_digits.is_none();
        let i64_fast_ok = simple_bounds
            && (min.is_none() || fast_min_i64.is_some())
            && (max.is_none() || fast_max_i64.is_some());
        Self {
            min,
            max,
            fast_min_i64,
            fast_max_i64,
            min_exclusive: spec.min_exclusive,
            max_exclusive: spec.max_exclusive,
            simple_bounds,
            i64_fast_ok,
        }
    }
}

/// Seeded 64-bit SplitMix-based hash folded to 32 bits for JSON object property key probing.
#[inline]
fn key_hash32(bytes: &[u8], seed: u64) -> u32 {
    let mut h = seed ^ (bytes.len() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    let (chunks, rem) = bytes.as_chunks::<8>();
    for c in chunks {
        h = (h ^ u64::from_le_bytes(*c)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    }
    if !rem.is_empty() {
        let tail = rem
            .iter()
            .enumerate()
            .fold(0u64, |a, (i, &b)| a | (u64::from(b) << (i * 8)));
        h = (h ^ tail).wrapping_mul(0x94D0_49BB_1331_11EB);
    }
    h ^= h >> 30;
    h = h.wrapping_mul(0xBF58_476D_1CE4_E5B9);
    h ^= h >> 27;
    (h ^ (h >> 32)) as u32
}

const MAX_PROP_PROBE: usize = 16;

#[derive(Copy, Clone, Debug)]
pub(crate) struct PropHashSlot {
    pub(crate) hash: u32,
    pub(crate) sym: SymbolId,
    pub(crate) schema: SchemaNodeId,
    pub(crate) req_idx: u32,
}

impl Default for PropHashSlot {
    fn default() -> Self {
        Self {
            hash: 0,
            sym: SymbolId::NONE,
            schema: SchemaNodeId::NONE,
            req_idx: u32::MAX,
        }
    }
}

/// Precompiled `dependentRequired` / Draft-06/07 array `dependencies` entry for Tier-1 streaming.
#[derive(Clone, Default, Debug)]
pub(crate) struct CompiledDepReq {
    pub(crate) trigger_idx: u32,
    pub(crate) req_mask_u64: u64,
    pub(crate) extra_req: Vec<u32>,
}

/// Precompiled open-addressed key lookup (with sorted binary-search fallback when probe chains
/// exceed `MAX_PROP_PROBE`) and required-mask acceleration table for [`ObjectSpec`].
#[derive(Clone, Default, Debug)]
pub(crate) struct CompiledObj {
    pub(crate) table: Vec<PropHashSlot>,
    pub(crate) mask: usize,
    pub(crate) seed: u64,
    pub(crate) req_mask_u64: u64,
    pub(crate) req_len_le64: bool,
    pub(crate) add_props: Option<SchemaNodeId>,
    pub(crate) add_props_is_true: bool,
    pub(crate) prop_names: Option<SchemaNodeId>,
    pub(crate) prop_names_all_known_ok: bool,
    pub(crate) dep_reqs: Vec<CompiledDepReq>,
    pub(crate) dep_trig_mask_u64: u64,
    pub(crate) dep_all_le64: bool,
}

impl CompiledObj {
    #[cold]
    fn lookup_sorted(&self, symbols: &SymbolPool, key: &[u8]) -> Option<(SchemaNodeId, u32)> {
        let idx = self
            .table
            .binary_search_by(|slot| symbols.get_bytes(slot.sym).unwrap_or(&[]).cmp(key))
            .ok()?;
        let slot = self.table[idx];
        Some((slot.schema, slot.req_idx))
    }

    #[inline]
    pub(crate) fn lookup_bytes(
        &self,
        symbols: &SymbolPool,
        key: &[u8],
    ) -> Option<(SchemaNodeId, u32)> {
        if self.table.is_empty() {
            return None;
        }
        if self.mask == 0 {
            return self.lookup_sorted(symbols, key);
        }
        let h = key_hash32(key, self.seed);
        let mut idx = (h as usize) & self.mask;
        loop {
            let slot = self.table[idx];
            if slot.sym.is_none() {
                return None;
            }
            if slot.hash == h && symbols.get_bytes(slot.sym) == Some(key) {
                return Some((slot.schema, slot.req_idx));
            }
            idx = (idx + 1) & self.mask;
        }
    }
}

#[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
#[repr(u8)]
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) enum WhiteSpaceMode {
    #[default]
    Preserve = 0,
    Replace = 1,
    Collapse = 2,
}

macro_rules! string_formats {
    ($($(#[$m:meta])* $v:ident = $n:literal $($json:literal)?;)*) => {
        /// Known string `format` and XSD lexical format identifiers.
        #[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
        #[repr(u16)]
        pub enum StringFormat { $($(#[$m])* $v = $n,)* }
        impl StringFormat {
            /// Parses a JSON Schema `format` keyword string into a [`StringFormat`].
            #[must_use]
            pub fn from_json_name(name: &str) -> Self {
                match name { $($($json => Self::$v,)?)* _ => Self::Unknown }
            }
            /// Decodes a stored format discriminant.
            #[must_use]
            pub const fn from_u16(raw: u16) -> Option<Self> {
                match raw { $($n => Some(Self::$v),)* _ => None }
            }
            /// Returns the JSON Schema `format` keyword name (`None` for XSD-only formats).
            #[must_use]
            pub const fn as_json_name(self) -> Option<&'static str> {
                match self { $(Self::$v => string_formats!(@json $($json)?),)* }
            }
        }
    };
    (@json) => { None };
    (@json $j:literal) => { Some($j) };
}
string_formats! {
    /// No format constraint.
    None = 0;
    /// RFC 3339 / ISO 8601 `date-time`.
    DateTime = 1 "date-time";
    /// RFC 3339 `date`.
    Date = 2 "date";
    /// RFC 3339 `time`.
    Time = 3 "time";
    /// RFC 3339 / ISO 8601 `duration`.
    Duration = 4 "duration";
    /// RFC 5321 `email`.
    Email = 5 "email";
    /// RFC 6531 `idn-email`.
    IdnEmail = 6 "idn-email";
    /// RFC 1123 `hostname`.
    Hostname = 7 "hostname";
    /// RFC 5890 `idn-hostname`.
    IdnHostname = 8 "idn-hostname";
    /// Dotted-quad `ipv4`.
    Ipv4 = 9 "ipv4";
    /// RFC 4291 `ipv6`.
    Ipv6 = 10 "ipv6";
    /// RFC 3986 `uri`.
    Uri = 11 "uri";
    /// RFC 3986 `uri-reference`.
    UriReference = 12 "uri-reference";
    /// RFC 3987 `iri`.
    Iri = 13 "iri";
    /// RFC 3987 `iri-reference`.
    IriReference = 14 "iri-reference";
    /// RFC 4122 `uuid`.
    Uuid = 15 "uuid";
    /// RFC 6570 `uri-template`.
    UriTemplate = 16 "uri-template";
    /// RFC 6901 `json-pointer`.
    JsonPointer = 17 "json-pointer";
    /// Relative JSON Pointer.
    RelativeJsonPointer = 18 "relative-json-pointer";
    /// ECMA-262 `regex`.
    Regex = 19 "regex";
    /// XSD `xs:anyURI`.
    AnyUri = 20;
    /// XSD `xs:QName`.
    QName = 21;
    /// XSD `xs:hexBinary`.
    HexBinary = 22;
    /// XSD `xs:base64Binary`.
    Base64Binary = 23;
    /// XSD `xs:gYear`.
    GYear = 24;
    /// XSD `xs:gYearMonth`.
    GYearMonth = 25;
    /// XSD `xs:gMonthDay`.
    GMonthDay = 26;
    /// XSD `xs:gDay`.
    GDay = 27;
    /// XSD `xs:gMonth`.
    GMonth = 28;
    /// XSD `xs:language` (BCP 47).
    Language = 29;
    /// XSD `xs:Name`.
    XmlName = 30;
    /// XSD `xs:NCName`.
    XmlNCName = 31;
    /// XSD `xs:NMTOKEN`.
    XmlNMToken = 32;
    /// Unrecognized custom format name.
    Unknown = 0xFFFF;
}

#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub(crate) struct StrSpec {
    pub(crate) min_len_chars: u32,
    pub(crate) max_len_chars: Option<u32>,
    pub(crate) regex_id: Option<u32>,
    pub(crate) format: Option<u16>,
    pub(crate) assert_format: bool,
    pub(crate) whitespace: WhiteSpaceMode,
}

#[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
#[repr(u8)]
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) enum BinaryEncoding {
    #[default]
    Raw = 0,
    Hex = 1,
    Base64 = 2,
}

#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub(crate) struct BinSpec {
    pub(crate) min_bytes: u32,
    pub(crate) max_bytes: Option<u32>,
    pub(crate) encoding: BinaryEncoding,
}

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
pub(crate) struct PropEntry {
    pub(crate) name: SymbolId,
    pub(crate) schema: SchemaNodeId,
}

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
pub(crate) struct PatternPropEntry {
    pub(crate) regex_id: u32,
    pub(crate) schema: SchemaNodeId,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct DepRequiredEntry {
    pub(crate) trigger: SymbolId,
    pub(crate) required: Vec<SymbolId>,
}

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
pub(crate) struct DepSchemaEntry {
    pub(crate) trigger: SymbolId,
    pub(crate) schema: SchemaNodeId,
}

#[derive(Clone, Default, Debug)]
pub(crate) struct ObjectSpec {
    pub(crate) props: Vec<PropEntry>,
    pub(crate) required: Vec<SymbolId>,
    pub(crate) pattern_props: Vec<PatternPropEntry>,
    pub(crate) property_names: Option<SchemaNodeId>,
    pub(crate) additional_props: Option<SchemaNodeId>,
    pub(crate) unevaluated_props: Option<SchemaNodeId>,
    pub(crate) dep_required: Vec<DepRequiredEntry>,
    pub(crate) dep_schemas: Vec<DepSchemaEntry>,
    pub(crate) min_props: u32,
    pub(crate) max_props: Option<u32>,
}

impl ObjectSpec {
    #[must_use]
    pub(crate) fn find_prop(&self, sym: SymbolId) -> Option<&PropEntry> {
        self.props
            .binary_search_by_key(&sym, |p| p.name)
            .ok()
            .map(|i| &self.props[i])
    }
}

#[derive(Clone, Default, Debug)]
pub(crate) struct ArraySpec {
    pub(crate) prefix_items_start: u32,
    pub(crate) prefix_items_len: u32,
    pub(crate) items: Option<SchemaNodeId>,
    pub(crate) contains: Option<SchemaNodeId>,
    pub(crate) min_contains: u32,
    pub(crate) max_contains: Option<u32>,
    pub(crate) unevaluated_items: Option<SchemaNodeId>,
    pub(crate) min_items: u32,
    pub(crate) max_items: Option<u32>,
    pub(crate) unique_items: bool,
}

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
pub(crate) struct CondSpec {
    pub(crate) cond: SchemaNodeId,
    pub(crate) then_branch: Option<SchemaNodeId>,
    pub(crate) else_branch: Option<SchemaNodeId>,
}

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
pub(crate) struct DynRefSpec {
    pub(crate) init_res: u32,
    pub(crate) fallback: SchemaNodeId,
    pub(crate) anchor: SymbolId,
    pub(crate) bookended: bool,
}

#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
mod xsd_types {
    use super::{QNameId, SchemaNodeId, SymbolId, WhiteSpaceMode};
    use alloc::string::String;
    use alloc::vec::Vec;
    #[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
    #[repr(u8)]
    pub(crate) enum XsdAttrUseKind {
        #[default]
        Optional = 0,
        Required = 1,
        Prohibited = 2,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Debug)]
    pub(crate) struct XsdAttrUse {
        pub(crate) qname: QNameId,
        pub(crate) ty: SchemaNodeId,
        pub(crate) use_kind: XsdAttrUseKind,
        pub(crate) fixed_val: Option<SymbolId>,
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) enum XsdWildcardNs {
        Any,
        Other { target_ns: SymbolId },
        List(Vec<SymbolId>),
    }

    #[cfg(feature = "fmt-xml")]
    impl XsdWildcardNs {
        #[must_use]
        pub(crate) fn matches(&self, ns_uri: SymbolId, empty_sym: SymbolId) -> bool {
            match self {
                Self::Any => true,
                Self::Other { target_ns } => ns_uri != *target_ns && ns_uri != empty_sym,
                Self::List(list) => list.contains(&ns_uri),
            }
        }
        #[must_use]
        pub(crate) fn overlaps(&self, other: &Self, empty_sym: SymbolId) -> bool {
            match (self, other) {
                (Self::Any, _) | (_, Self::Any) | (Self::Other { .. }, Self::Other { .. }) => true,
                (Self::Other { target_ns }, Self::List(list))
                | (Self::List(list), Self::Other { target_ns }) => {
                    list.iter().any(|&ns| ns != *target_ns && ns != empty_sym)
                }
                (Self::List(a), Self::List(b)) => a.iter().any(|ns| b.contains(ns)),
            }
        }
    }

    #[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
    #[repr(u8)]
    pub(crate) enum XsdProcessContents {
        #[default]
        Strict = 0,
        Lax = 1,
        Skip = 2,
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) struct XsdWildcard {
        pub(crate) ns: XsdWildcardNs,
        pub(crate) process: XsdProcessContents,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
    #[repr(u8)]
    pub(crate) enum XsdContentModel {
        #[default]
        Empty = 0,
        Simple = 1,
        ElementOnly = 2,
        Mixed = 3,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Debug)]
    #[repr(u8)]
    pub(crate) enum XsdIdKind {
        Key = 0,
        Unique = 1,
        KeyRef = 2,
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) struct XsdIdConstraint {
        pub(crate) kind: XsdIdKind,
        pub(crate) name: String,
        pub(crate) refer: Option<String>,
        pub(crate) selector: String,
        pub(crate) fields: Vec<String>,
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) struct XsdElemSpec {
        pub(crate) qname: QNameId,
        pub(crate) default_type: SchemaNodeId,
        pub(crate) fixed_val: Option<SymbolId>,
        pub(crate) nillable: bool,
        pub(crate) abstract_elem: bool,
    }

    #[derive(Clone, Default, Debug)]
    pub(crate) struct XsdComplexSpec {
        pub(crate) attrs: Vec<XsdAttrUse>,
        pub(crate) attr_wildcard: Option<XsdWildcard>,
        pub(crate) content_kind: XsdContentModel,
        pub(crate) content_target: u32,
        pub(crate) is_mixed: bool,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Hash, Default, Debug)]
    #[repr(u8)]
    pub(crate) enum XsdSimpleVariety {
        #[default]
        Atomic = 0,
        List = 1,
        Union = 2,
    }

    #[derive(Clone, Default, Debug)]
    pub(crate) struct XsdSimpleSpec {
        pub(crate) variety: XsdSimpleVariety,
        pub(crate) whitespace: WhiteSpaceMode,
        pub(crate) base: Option<SchemaNodeId>,
        pub(crate) item_type: Option<SchemaNodeId>,
        pub(crate) member_types: Vec<SchemaNodeId>,
        pub(crate) facets: Option<SchemaNodeId>,
        pub(crate) builtin: Option<SymbolId>,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
    #[repr(u8)]
    pub(crate) enum CounterOp {
        Reset = 1,
        Inc = 2,
        CheckRange = 3,
    }

    #[derive(Copy, Clone, PartialEq, Eq, Debug)]
    pub(crate) struct CounterBound {
        pub(crate) min: u32,
        pub(crate) max: Option<u32>,
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) enum GlushkovMatch {
        Element {
            qname: QNameId,
            elem_node: SchemaNodeId,
        },
        Wildcard(XsdWildcard),
    }

    #[derive(Clone, PartialEq, Eq, Debug)]
    pub(crate) struct GlushkovTransition {
        pub(crate) from_pos: u16,
        pub(crate) to_pos: u16,
        pub(crate) matcher: GlushkovMatch,
        pub(crate) counter_ops: Vec<(u8, CounterOp)>,
    }

    #[derive(Clone, Default, Debug)]
    pub(crate) struct CountingAutomaton {
        pub(crate) num_positions: u16,
        pub(crate) num_counters: u8,
        pub(crate) is_all_group: bool,
        pub(crate) nullable: bool,
        pub(crate) accept_positions: Vec<u16>,
        pub(crate) counters: Vec<CounterBound>,
        pub(crate) transitions: Vec<GlushkovTransition>,
        pub(crate) all_items: Vec<(QNameId, SchemaNodeId, u32, Option<u32>)>,
    }
}
pub(crate) use xsd_types::*;

#[allow(dead_code)]
#[derive(Clone, Debug)]
pub(crate) enum Constraint<'a> {
    True,
    False,
    TypeOnly(SchemaType),
    Const(&'a SchemaLiteral),
    Enum(&'a [SchemaLiteral]),
    Numeric(&'a NumSpec),
    String(&'a StrSpec),
    Binary(&'a BinSpec),
    Object(&'a ObjectSpec),
    Array(&'a ArraySpec),
    AllOf(&'a [SchemaNodeId]),
    AnyOf(&'a [SchemaNodeId]),
    OneOf(&'a [SchemaNodeId]),
    Not(SchemaNodeId),
    IfThenElse {
        cond: SchemaNodeId,
        then_id: Option<SchemaNodeId>,
        else_id: Option<SchemaNodeId>,
    },
    StaticRef {
        target: SchemaNodeId,
        resource: Option<u32>,
    },
    DynamicRef {
        init_res: u32,
        fallback: SchemaNodeId,
        anchor: SymbolId,
        bookended: bool,
    },
    XsdElement(&'a XsdElemSpec),
    XsdComplex(&'a XsdComplexSpec),
    XsdSimple(&'a XsdSimpleSpec),
    OpaqueCheck {
        sql: SymbolId,
    },
}

/// Flattened object properties and constraints collected across nested `allOf` branches.
#[cfg(feature = "schema-tools")]
#[derive(Default)]
pub(crate) struct AllOfObjectProps {
    pub(crate) props: Vec<(SymbolId, SchemaNodeId)>,
    pub(crate) required: Vec<SymbolId>,
    pub(crate) additional_props: Option<SchemaNodeId>,
    pub(crate) additional_false: bool,
    pub(crate) any_object: bool,
}

/// Compiled arena-indexed schema document shared across validation, subsumption, inference, impact, and codegen.
#[derive(Clone, Default, Debug)]
pub struct SchemaDoc {
    /// Entry-point root schema node.
    #[doc(hidden)]
    pub root: SchemaNodeId,
    /// Primary source dialect of this schema.
    pub dialect: SchemaDialect,
    /// Interned UTF-8 symbol table.
    #[doc(hidden)]
    pub symbols: SymbolPool,
    /// Sparse per-node metadata side table (`title`, `description`, `default`, `name_hint`).
    #[doc(hidden)]
    pub meta: BTreeMap<SchemaNodeId, NodeMeta>,
    pub(crate) nodes: Vec<SchemaNode>,
    pub(crate) node_lists: Vec<SchemaNodeId>,
    #[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
    pub(crate) qnames: Vec<(SymbolId, SymbolId)>,
    #[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
    pub(crate) qname_index: BTreeMap<(SymbolId, SymbolId), QNameId>,
    pub(crate) resources: Vec<ResourceScope>,
    pub(crate) literals: Vec<SchemaLiteral>,
    pub(crate) literal_sets: Vec<(u32, u32)>,
    pub(crate) num_specs: Vec<NumSpec>,
    pub(crate) str_specs: Vec<StrSpec>,
    pub(crate) bin_specs: Vec<BinSpec>,
    pub(crate) obj_specs: Vec<ObjectSpec>,
    pub(crate) arr_specs: Vec<ArraySpec>,
    pub(crate) cond_specs: Vec<CondSpec>,
    pub(crate) dyn_refs: Vec<DynRefSpec>,
    pub(crate) xsd_elems: Vec<XsdElemSpec>,
    pub(crate) xsd_complex: Vec<XsdComplexSpec>,
    pub(crate) xsd_simple: Vec<XsdSimpleSpec>,
    #[allow(dead_code)]
    pub(crate) xsd_id_constraints: BTreeMap<u32, Vec<XsdIdConstraint>>,
    #[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
    pub(crate) automata: Vec<CountingAutomaton>,
    pub(crate) regex_specs: Vec<NormalizedPattern>,
    pub(crate) compiled_nums: Vec<CompiledNum>,
    pub(crate) compiled_objs: Vec<CompiledObj>,
    pub(crate) ddl_keys: Vec<(bool, Vec<String>)>,
    #[allow(dead_code)]
    pub(crate) proto_package: Option<String>,
    #[allow(dead_code)]
    pub(crate) proto_field_numbers: BTreeMap<(SchemaNodeId, SymbolId), u32>,
    /// Optional RFC 6901 JSON Pointer per compiled schema node (for human-readable diagnostics).
    pub(crate) node_pointers: BTreeMap<SchemaNodeId, SymbolId>,
    /// `true` once [`Self::compile`] has completed sorting, fusion, SCC tiering, and regex build.
    #[doc(hidden)]
    pub compiled: bool,
}

fn slice_range<T>(slice: &[T], start: u32, len: usize) -> &[T] {
    let s = start as usize;
    slice.get(s..s.saturating_add(len)).unwrap_or(&[])
}

macro_rules! push_side {
    ($fn_name:ident, $field:ident, $spec:ty, $kind:path) => {
        pub(crate) fn $fn_name(
            &mut self,
            types: SchemaType,
            spec: $spec,
        ) -> Result<SchemaNodeId, SchemaError> {
            let idx = to_u32(self.$field.len(), concat!(stringify!($field), " overflow"))?;
            self.$field.push(spec);
            self.push_node(SchemaNode::new($kind, types, idx, 0))
        }
    };
    ($fn_name:ident, $field:ident, $spec:ty, $kind:path, flags) => {
        pub(crate) fn $fn_name(
            &mut self,
            types: SchemaType,
            spec: $spec,
            flags: u32,
        ) -> Result<SchemaNodeId, SchemaError> {
            let idx = to_u32(self.$field.len(), concat!(stringify!($field), " overflow"))?;
            self.$field.push(spec);
            self.push_node(SchemaNode::new($kind, types, idx, 0).with_flags(flags))
        }
    };
}

impl SchemaDoc {
    /// Creates a new uncompiled [`SchemaDoc`] for `dialect`.
    #[doc(hidden)]
    #[must_use]
    pub fn new(dialect: SchemaDialect) -> Self {
        Self {
            root: SchemaNodeId::NONE,
            dialect,
            ..Self::default()
        }
    }
    /// Interns a symbol string and returns its [`SymbolId`].
    #[doc(hidden)]
    pub fn intern(&mut self, s: &str) -> SymbolId {
        self.symbols.intern(s)
    }
    /// Resolves a [`SymbolId`] to its string slice.
    #[doc(hidden)]
    #[must_use]
    pub fn sym(&self, id: SymbolId) -> Option<&str> {
        self.symbols.get(id)
    }
    #[cfg(any(test, feature = "fmt-xml"))]
    pub(crate) fn intern_qname(&mut self, ns_uri: &str, local: &str) -> QNameId {
        let (ns, loc) = (self.intern(ns_uri), self.intern(local));
        *self.qname_index.entry((ns, loc)).or_insert_with(|| {
            let id = QNameId(u32::try_from(self.qnames.len()).unwrap_or(u32::MAX - 1));
            self.qnames.push((ns, loc));
            id
        })
    }
    #[cfg(any(test, feature = "fmt-xml", feature = "schema-tools"))]
    #[must_use]
    pub(crate) fn qname(&self, id: QNameId) -> Option<(&str, &str)> {
        let (ns, loc) = *self.qnames.get((!id.is_none()).then_some(id.0 as usize)?)?;
        Some((self.sym(ns)?, self.sym(loc)?))
    }
    pub(crate) fn check_node_budget(&self, max_nodes: usize) -> Result<(), SchemaError> {
        if self.nodes.len() >= max_nodes {
            return Err(SchemaError::LimitExceeded {
                limit: "max_nodes exceeded",
            });
        }
        Ok(())
    }
    pub(crate) fn push_node(&mut self, node: SchemaNode) -> Result<SchemaNodeId, SchemaError> {
        let id = u32::try_from(self.nodes.len())
            .ok()
            .filter(|&n| n < u32::MAX)
            .ok_or(SchemaError::LimitExceeded {
                limit: "max schema nodes",
            })?;
        self.nodes
            .try_reserve(1)
            .map_err(|_| SchemaError::OutOfMemory)?;
        self.nodes.push(node);
        Ok(SchemaNodeId(id))
    }
    pub(crate) fn push_node_list(
        &mut self,
        items: &[SchemaNodeId],
    ) -> Result<(u32, u32), SchemaError> {
        let (s, l) = (
            to_u32(self.node_lists.len(), "node_lists overflow")?,
            to_u32(items.len(), "node_lists overflow")?,
        );
        self.node_lists
            .try_reserve(items.len())
            .map_err(|_| SchemaError::OutOfMemory)?;
        self.node_lists.extend_from_slice(items);
        Ok((s, l))
    }
    pub(crate) fn push_true(&mut self) -> Result<SchemaNodeId, SchemaError> {
        self.push_node(SchemaNode::new(NodeKind::True, SchemaType::ANY, 0, 0))
    }
    pub(crate) fn push_false(&mut self) -> Result<SchemaNodeId, SchemaError> {
        self.push_node(SchemaNode::new(NodeKind::False, SchemaType::EMPTY, 0, 0))
    }
    pub(crate) fn push_type(&mut self, types: SchemaType) -> Result<SchemaNodeId, SchemaError> {
        self.push_node(SchemaNode::new(NodeKind::TypeGuard, types, 0, 0))
    }
    push_side!(push_num, num_specs, NumSpec, NodeKind::Numeric);
    pub(crate) fn push_int_range(
        &mut self,
        types: SchemaType,
        lo: i128,
        hi: i128,
    ) -> Result<SchemaNodeId, SchemaError> {
        self.push_num(
            types,
            NumSpec {
                min: Some(Decimal128::from_i128(lo)),
                max: Some(Decimal128::from_i128(hi)),
                ..NumSpec::default()
            },
        )
    }
    push_side!(push_bin, bin_specs, BinSpec, NodeKind::Binary);
    push_side!(push_obj, obj_specs, ObjectSpec, NodeKind::Object);
    push_side!(push_arr, arr_specs, ArraySpec, NodeKind::Array, flags);
    push_side!(push_cond, cond_specs, CondSpec, NodeKind::IfThenElse);
    push_side!(push_dyn_ref, dyn_refs, DynRefSpec, NodeKind::DynamicRef);
    #[cfg(feature = "fmt-xml")]
    push_side!(
        push_xsd_simple,
        xsd_simple,
        XsdSimpleSpec,
        NodeKind::XsdSimple
    );
    #[cfg(feature = "fmt-xml")]
    push_side!(
        push_xsd_complex,
        xsd_complex,
        XsdComplexSpec,
        NodeKind::XsdComplex
    );
    push_side!(push_str, str_specs, StrSpec, NodeKind::String);
    push_side!(push_const, literals, SchemaLiteral, NodeKind::Const);
    pub(crate) fn push_str_format(
        &mut self,
        types: SchemaType,
        fmt: StringFormat,
        whitespace: WhiteSpaceMode,
    ) -> Result<SchemaNodeId, SchemaError> {
        self.push_str(
            types,
            StrSpec {
                format: Some(fmt as u16),
                assert_format: true,
                whitespace,
                ..StrSpec::default()
            },
        )
    }
    pub(crate) fn push_decimal_spec(
        &mut self,
        precision: Option<u8>,
        scale: u8,
    ) -> Result<SchemaNodeId, SchemaError> {
        let mut spec = NumSpec {
            multiple_of: Decimal128::new(1, scale),
            max_total_digits: precision,
            max_fraction_digits: Some(scale),
            ..NumSpec::default()
        };
        if let Some(p) = precision
            && (1..=38).contains(&p)
        {
            let lim = (POW10_U128[usize::from(p)] - 1) as i128;
            (spec.min, spec.max) = (Decimal128::new(-lim, scale), Decimal128::new(lim, scale));
        }
        self.push_num(SchemaType::JSON_NUM, spec)
    }
    pub(crate) fn set_named_meta(
        &mut self,
        id: SchemaNodeId,
        name: &str,
        title: Option<&str>,
        description: Option<&str>,
        default_literal: Option<u32>,
    ) {
        let name_hint = Some(self.intern(name));
        let title = title.map(|t| self.intern(t));
        let description = description.map(|d| self.intern(d));
        self.meta.insert(
            id,
            NodeMeta {
                title,
                description,
                default_literal,
                name_hint,
                ..NodeMeta::default()
            },
        );
    }
    #[cfg(any(all(feature = "schema-tools", feature = "cst"), feature = "__columnar"))]
    pub(crate) fn root_object_node(
        &self,
        only_opaque_siblings: bool,
    ) -> Option<(SchemaNodeId, u32)> {
        let rid = self.deref_static(self.root);
        let rnode = self.node(rid)?;
        let as_obj = |id: SchemaNodeId| {
            let d = if only_opaque_siblings {
                id
            } else {
                self.deref_static(id)
            };
            self.node(d)
                .filter(|n| {
                    n.kind == NodeKind::Object
                        && (!only_opaque_siblings || n.types.contains(SchemaType::OBJECT))
                })
                .map(|n| (d, n.payload_a))
        };
        if let Some(hit) = as_obj(rid) {
            return Some(hit);
        }
        if rnode.kind == NodeKind::AllOf {
            let list = self.node_list(*rnode);
            if only_opaque_siblings {
                let [f, rest @ ..] = list else { return None };
                return rest
                    .iter()
                    .all(|&c| {
                        self.node(c)
                            .is_some_and(|n| n.kind == NodeKind::OpaqueCheck)
                    })
                    .then(|| as_obj(*f))
                    .flatten();
            }
            return list.iter().find_map(|&cid| as_obj(cid));
        }
        None
    }
    #[cfg(feature = "schema-tools")]
    pub(crate) fn for_each_child(&self, id: SchemaNodeId, mut f: impl FnMut(SchemaNodeId)) {
        match self.constraint(id) {
            Constraint::Object(s) => {
                s.props.iter().for_each(|p| f(p.schema));
                s.pattern_props.iter().for_each(|p| f(p.schema));
                [s.property_names, s.additional_props, s.unevaluated_props]
                    .into_iter()
                    .flatten()
                    .for_each(&mut f);
                s.dep_schemas.iter().for_each(|ds| f(ds.schema));
            }
            Constraint::Array(s) => {
                self.prefix_items(s).iter().copied().for_each(&mut f);
                [s.items, s.contains, s.unevaluated_items]
                    .into_iter()
                    .flatten()
                    .for_each(f);
            }
            Constraint::AllOf(l) | Constraint::AnyOf(l) | Constraint::OneOf(l) => {
                l.iter().copied().for_each(f)
            }
            Constraint::Not(c) => f(c),
            Constraint::IfThenElse {
                cond,
                then_id,
                else_id,
            } => [Some(cond), then_id, else_id]
                .into_iter()
                .flatten()
                .for_each(f),
            Constraint::XsdElement(el) => f(el.default_type),
            Constraint::XsdSimple(xs) => xs.facets.into_iter().for_each(f),
            _ => {}
        }
    }
    #[cfg(feature = "schema-tools")]
    pub(crate) fn collect_all_of_object_props<E>(
        &self,
        root_id: Option<SchemaNodeId>,
        list: &[SchemaNodeId],
        max_depth: Option<usize>,
        overwrite_props: bool,
        mut on_ref: impl FnMut() -> Result<(), E>,
    ) -> Result<AllOfObjectProps, E> {
        let mut seen = root_id.map(|r| BTreeSet::from([r]));
        let mut out = AllOfObjectProps::default();
        let mut stack: Vec<(SchemaNodeId, usize)> = list.iter().rev().map(|&c| (c, 0)).collect();
        while let Some((cid, depth)) = stack.pop() {
            if max_depth.is_some_and(|lim| depth >= lim) {
                continue;
            }
            let target = match seen.as_mut() {
                Some(vis) => {
                    let dc = self.deref(cid, true);
                    if !vis.insert(dc) {
                        continue;
                    }
                    dc
                }
                None => cid,
            };
            match self.constraint(target) {
                Constraint::Object(obj) => {
                    out.any_object = true;
                    for &req in &obj.required {
                        if !out.required.contains(&req) {
                            out.required.push(req);
                        }
                    }
                    for p in &obj.props {
                        if let Some(e) = out.props.iter_mut().find(|(n, _)| *n == p.name) {
                            if overwrite_props {
                                e.1 = p.schema;
                            }
                        } else {
                            out.props.push((p.name, p.schema));
                        }
                    }
                    if let Some(aid) = obj.additional_props {
                        if self.node(self.deref(aid, true)).map(|n| n.kind) == Some(NodeKind::False)
                        {
                            out.additional_false = true;
                        } else if out.additional_props.is_none() {
                            out.additional_props = Some(aid);
                        }
                    }
                }
                Constraint::AllOf(sub) => stack.extend(sub.iter().rev().map(|&c| (c, depth + 1))),
                Constraint::StaticRef { target: t, .. }
                | Constraint::DynamicRef { fallback: t, .. } => {
                    on_ref()?;
                    stack.push((t, depth + 1));
                }
                _ => {}
            }
        }
        Ok(out)
    }
    #[cfg(feature = "schema-tools")]
    pub(crate) fn infer_sql_type(
        &self,
        id: SchemaNodeId,
        json_ty: &str,
        with_formats: bool,
        cap_varchar: bool,
    ) -> String {
        let id = self.deref(id, with_formats);
        let Some(node) = self.node(id) else {
            return String::from(json_ty);
        };
        let nn = node.types.without(SchemaType::NULL);
        let only_num = !nn.is_empty() && nn.without(SchemaType::JSON_NUM).is_empty();
        match self.constraint(id) {
            Constraint::Numeric(ns) if with_formats || only_num => {
                if !nn.intersects(SchemaType::NUMBER) && nn.intersects(SchemaType::SEMANTIC_INT) {
                    return String::from("BIGINT");
                }
                let has_dec = if with_formats {
                    ns.max_total_digits.is_some() || ns.max_fraction_digits.is_some()
                } else {
                    ns.max_total_digits.is_some() && ns.max_fraction_digits.is_some()
                };
                return if has_dec {
                    sql_decimal_type(ns.max_total_digits, ns.max_fraction_digits)
                } else {
                    String::from("DOUBLE PRECISION")
                };
            }
            Constraint::String(ss) if with_formats || nn == SchemaType::STRING => {
                let fmt = with_formats
                    .then(|| {
                        ss.format
                            .and_then(StringFormat::from_u16)
                            .filter(|f| f.as_json_name().is_some())
                    })
                    .flatten();
                return sql_str_type(fmt, ss.max_len_chars, cap_varchar);
            }
            Constraint::Binary(_) if with_formats => return String::from("BYTEA"),
            _ => {}
        }
        String::from(if nn == SchemaType::BOOL {
            "BOOLEAN"
        } else if !nn.is_empty() && nn.without(SchemaType::SEMANTIC_INT).is_empty() {
            "BIGINT"
        } else if only_num {
            "DOUBLE PRECISION"
        } else if nn == SchemaType::STRING {
            "TEXT"
        } else if nn == SchemaType::BINARY {
            "BYTEA"
        } else {
            json_ty
        })
    }
    pub(crate) fn push_list_node(
        &mut self,
        kind: NodeKind,
        types: SchemaType,
        items: &[SchemaNodeId],
    ) -> Result<SchemaNodeId, SchemaError> {
        let (s, l) = self.push_node_list(items)?;
        self.push_node(SchemaNode::new(kind, types, s, l))
    }
    pub(crate) fn push_enum(
        &mut self,
        types: SchemaType,
        lits: Vec<SchemaLiteral>,
    ) -> Result<SchemaNodeId, SchemaError> {
        let (s, l) = (
            to_u32(self.literals.len(), "literals overflow")?,
            to_u32(lits.len(), "literals overflow")?,
        );
        self.literals.extend(lits);
        let idx = to_u32(self.literal_sets.len(), "literal_sets overflow")?;
        self.literal_sets.push((s, l));
        self.push_node(SchemaNode::new(NodeKind::Enum, types, idx, 0))
    }
    pub(crate) fn push_not(&mut self, inner: SchemaNodeId) -> Result<SchemaNodeId, SchemaError> {
        self.push_node(SchemaNode::new(
            NodeKind::Not,
            SchemaType::ANY_JSON,
            inner.0,
            0,
        ))
    }
    pub(crate) fn push_regex(&mut self, pat: NormalizedPattern) -> Result<u32, SchemaError> {
        let id = to_u32(self.regex_specs.len(), "regex_specs overflow")?;
        self.regex_specs.push(pat);
        Ok(id)
    }
    #[cfg(any(feature = "fmt-protobuf", feature = "fmt-avro"))]
    pub(crate) fn push_literal_raw(&mut self, lit: SchemaLiteral) -> Result<u32, SchemaError> {
        let id = to_u32(self.literals.len(), "literals overflow")?;
        self.literals.push(lit);
        Ok(id)
    }
    #[cfg(any(feature = "fmt-protobuf", feature = "fmt-avro"))]
    pub(crate) fn push_static_ref(
        &mut self,
        target: SchemaNodeId,
    ) -> Result<SchemaNodeId, SchemaError> {
        self.push_node(SchemaNode::new(
            NodeKind::StaticRef,
            SchemaType::ANY_JSON,
            target.0,
            u32::MAX,
        ))
    }
    #[cfg(any(feature = "fmt-protobuf", feature = "fmt-avro"))]
    pub(crate) fn overwrite_obj(
        &mut self,
        slot: SchemaNodeId,
        types: SchemaType,
        spec: ObjectSpec,
    ) -> Result<(), SchemaError> {
        let idx = to_u32(self.obj_specs.len(), "obj_specs overflow")?;
        self.obj_specs.push(spec);
        if let Some(n) = self.nodes.get_mut(slot.0 as usize) {
            *n = SchemaNode::new(NodeKind::Object, types, idx, 0);
        }
        Ok(())
    }
    #[cfg(feature = "fmt-protobuf")]
    pub(crate) fn overwrite_list_node(
        &mut self,
        slot: SchemaNodeId,
        kind: NodeKind,
        types: SchemaType,
        items: &[SchemaNodeId],
    ) -> Result<(), SchemaError> {
        let (s, l) = self.push_node_list(items)?;
        if let Some(n) = self.nodes.get_mut(slot.0 as usize) {
            *n = SchemaNode::new(kind, types, s, l);
        }
        Ok(())
    }
    /// Returns a reference to node `id`, or `None` if out of bounds.
    #[doc(hidden)]
    #[must_use]
    pub fn node(&self, id: SchemaNodeId) -> Option<&SchemaNode> {
        self.nodes.get(id.index()?)
    }
    #[inline]
    #[must_use]
    pub(crate) fn deref_static(&self, id: SchemaNodeId) -> SchemaNodeId {
        self.deref(id, false)
    }
    #[must_use]
    pub(crate) fn deref(&self, mut id: SchemaNodeId, dynamic: bool) -> SchemaNodeId {
        for _ in 0..64 {
            id = match self.node(id) {
                Some(n) if n.kind == NodeKind::StaticRef => SchemaNodeId(n.payload_a),
                Some(n) if dynamic && n.kind == NodeKind::DynamicRef => {
                    match self.dyn_refs.get(n.payload_a as usize) {
                        Some(d) => d.fallback,
                        None => break,
                    }
                }
                _ => break,
            }
        }
        id
    }
    #[inline]
    #[must_use]
    pub(crate) fn node_list(&self, node: SchemaNode) -> &[SchemaNodeId] {
        slice_range(&self.node_lists, node.payload_a, node.payload_b as usize)
    }
    /// Returns the execution tier assigned to node `id`.
    #[doc(hidden)]
    #[must_use]
    pub fn node_tier(&self, id: SchemaNodeId) -> ExecTier {
        self.node(id).map_or(ExecTier::Tier1Stream, |n| n.tier)
    }
    /// Returns the highest execution tier required across the entire compiled schema.
    #[doc(hidden)]
    #[must_use]
    pub fn max_tier(&self) -> ExecTier {
        self.nodes
            .iter()
            .map(|n| n.tier)
            .max()
            .unwrap_or(ExecTier::Tier1Stream)
    }
    #[must_use]
    pub(crate) fn prefix_items(&self, arr: &ArraySpec) -> &[SchemaNodeId] {
        slice_range(
            &self.node_lists,
            arr.prefix_items_start,
            arr.prefix_items_len as usize,
        )
    }
    #[must_use]
    pub(crate) fn constraint(&self, id: SchemaNodeId) -> Constraint<'_> {
        let Some(n) = self.node(id) else {
            return Constraint::False;
        };
        let a = n.payload_a as usize;
        macro_rules! get {
            ($v:expr, $c:path) => {
                $v.get(a).map_or(Constraint::False, $c)
            };
        }
        match n.kind {
            NodeKind::True => Constraint::True,
            NodeKind::False => Constraint::False,
            NodeKind::TypeGuard => Constraint::TypeOnly(n.types),
            NodeKind::Const => get!(self.literals, Constraint::Const),
            NodeKind::Enum => self
                .literal_sets
                .get(a)
                .map_or(Constraint::Enum(&[]), |&(s, l)| {
                    Constraint::Enum(slice_range(&self.literals, s, l as usize))
                }),
            NodeKind::Numeric => get!(self.num_specs, Constraint::Numeric),
            NodeKind::String => get!(self.str_specs, Constraint::String),
            NodeKind::Binary => get!(self.bin_specs, Constraint::Binary),
            NodeKind::Object => get!(self.obj_specs, Constraint::Object),
            NodeKind::Array => get!(self.arr_specs, Constraint::Array),
            NodeKind::AllOf => Constraint::AllOf(self.node_list(*n)),
            NodeKind::AnyOf => Constraint::AnyOf(self.node_list(*n)),
            NodeKind::OneOf => Constraint::OneOf(self.node_list(*n)),
            NodeKind::Not => Constraint::Not(SchemaNodeId(n.payload_a)),
            NodeKind::IfThenElse => {
                self.cond_specs
                    .get(a)
                    .map_or(Constraint::True, |c| Constraint::IfThenElse {
                        cond: c.cond,
                        then_id: c.then_branch,
                        else_id: c.else_branch,
                    })
            }
            NodeKind::StaticRef => Constraint::StaticRef {
                target: SchemaNodeId(n.payload_a),
                resource: (n.payload_b != u32::MAX).then_some(n.payload_b),
            },
            NodeKind::DynamicRef => {
                self.dyn_refs
                    .get(a)
                    .map_or(Constraint::False, |d| Constraint::DynamicRef {
                        init_res: d.init_res,
                        fallback: d.fallback,
                        anchor: d.anchor,
                        bookended: d.bookended,
                    })
            }
            NodeKind::XsdElement => get!(self.xsd_elems, Constraint::XsdElement),
            NodeKind::XsdComplex => get!(self.xsd_complex, Constraint::XsdComplex),
            NodeKind::XsdSimple => get!(self.xsd_simple, Constraint::XsdSimple),
            NodeKind::OpaqueCheck => Constraint::OpaqueCheck {
                sql: SymbolId(n.payload_a),
            },
        }
    }
    /// Finalizes the schema IR: sorts lookup tables, runs peephole scalar fusion, compiles regex
    /// DFAs, classifies execution tiers via Tarjan SCC, and builds fast-path validation tables.
    #[doc(hidden)]
    pub fn compile(&mut self) -> Result<(), SchemaError> {
        self.sort_tables();
        self.peephole_fuse();
        for pat in &mut self.regex_specs {
            pat.compile_automaton()?;
        }
        self.classify_tiers_tarjan();
        self.build_fast_tables();
        self.compiled = true;
        Ok(())
    }

    /// Resolves cycle-safe schema metadata, types, child properties, and constraints at `path`.
    #[must_use]
    pub fn inspect_path(&self, path: &[SchemaPathStep<'_>]) -> Option<SchemaPathInfo> {
        if self.root.is_none() || self.nodes.is_empty() {
            return None;
        }
        let mut nodes = vec![self.root];
        let mut req_parent = None;
        for &step in path {
            let (mut next, mut is_req, mut saw_obj) = (Vec::new(), false, false);
            for node_id in nodes {
                let (mut expanded, mut seen) = (Vec::new(), Vec::new());
                self.expand_inspect(node_id, 0, &mut seen, &mut expanded);
                for sub_id in expanded {
                    let Some(node) = self.node(sub_id) else {
                        continue;
                    };
                    match (step, node.kind) {
                        (SchemaPathStep::Prop(k), NodeKind::Object) => {
                            let spec = &self.obj_specs[node.payload_a as usize];
                            saw_obj |= !spec.required.is_empty() || !spec.props.is_empty();
                            if let Some(sym) = self.symbols.lookup(k) {
                                is_req |= spec.required.contains(&sym);
                                if let Some(pe) = spec.props.iter().find(|p| p.name == sym) {
                                    next.push(pe.schema);
                                    continue;
                                }
                            }
                            if let Some(aid) = spec.additional_props
                                && self
                                    .node(self.deref_static(aid))
                                    .is_some_and(|n| n.kind != NodeKind::False)
                            {
                                next.push(aid);
                            }
                        }
                        (SchemaPathStep::Elem, NodeKind::Array) => {
                            let spec = &self.arr_specs[node.payload_a as usize];
                            next.extend_from_slice(slice_range(
                                &self.node_lists,
                                spec.prefix_items_start,
                                spec.prefix_items_len as usize,
                            ));
                            if let Some(it) = spec.items {
                                next.push(it);
                            }
                        }
                        _ => {}
                    }
                }
            }
            if next.is_empty() {
                return None;
            }
            nodes = next;
            req_parent = matches!(step, SchemaPathStep::Prop(_))
                .then_some(is_req)
                .filter(|_| saw_obj);
        }
        let mut info = SchemaPathInfo {
            required: req_parent,
            ..SchemaPathInfo::default()
        };
        let mut visited = Vec::new();
        for id in nodes {
            self.merge_inspect(id, &mut info, true, 0, &mut visited);
        }
        Some(info)
    }

    fn expand_inspect(
        &self,
        id: SchemaNodeId,
        depth: usize,
        seen: &mut Vec<SchemaNodeId>,
        out: &mut Vec<SchemaNodeId>,
    ) {
        if depth >= 32 || out.len() >= 64 || id.is_none() {
            return;
        }
        let rid = self.deref_static(id);
        if seen.contains(&rid) {
            return;
        }
        seen.push(rid);
        out.push(rid);
        let Some(node) = self.node(rid) else { return };
        match node.kind {
            NodeKind::AllOf | NodeKind::AnyOf | NodeKind::OneOf => {
                for &c in slice_range(&self.node_lists, node.payload_a, node.payload_b as usize)
                    .iter()
                    .take(16)
                {
                    self.expand_inspect(c, depth + 1, seen, out);
                }
            }
            NodeKind::DynamicRef => {
                if let Some(dr) = self.dyn_refs.get(node.payload_a as usize) {
                    self.expand_inspect(dr.fallback, depth + 1, seen, out);
                }
            }
            _ => {}
        }
    }

    fn merge_inspect(
        &self,
        raw_id: SchemaNodeId,
        info: &mut SchemaPathInfo,
        collect_props: bool,
        depth: usize,
        visited: &mut Vec<SchemaNodeId>,
    ) {
        if depth >= 32 || raw_id.is_none() {
            return;
        }
        let apply_meta = |id: SchemaNodeId, info: &mut SchemaPathInfo| {
            let Some(m) = self.meta.get(&id) else { return };
            if info.title.is_none() {
                info.title = m.title.and_then(|s| self.sym(s)).map(String::from);
            }
            if info.description.is_none() {
                info.description = m.description.and_then(|s| self.sym(s)).map(String::from);
            }
            if info.default.is_none() {
                info.default = m
                    .default_literal
                    .and_then(|i| self.literals.get(i as usize))
                    .cloned();
            }
            info.deprecated |= m.deprecated;
            info.read_only |= m.read_only;
            info.write_only |= m.write_only;
        };
        apply_meta(raw_id, info);
        let id = self.deref_static(raw_id);
        if visited.contains(&id) {
            return;
        }
        visited.push(id);
        if id != raw_id {
            apply_meta(id, info);
        }
        let Some(node) = self.node(id) else { return };
        if !node.types.is_empty()
            && node.types != SchemaType::ANY_JSON
            && node.types != SchemaType::ANY
        {
            let mut push_ty = |s: &str| {
                if !info.types.iter().any(|x| x == s) {
                    info.types.push(String::from(s));
                }
            };
            for (mask, name) in [
                (SchemaType::NULL, "null"),
                (SchemaType::BOOL, "boolean"),
                (SchemaType::NUMBER, "number"),
                (SchemaType::STRING, "string"),
                (SchemaType::ARRAY, "array"),
                (SchemaType::OBJECT, "object"),
            ] {
                if node.types.intersects(mask) {
                    push_ty(name);
                } else if mask == SchemaType::NUMBER
                    && node.types.intersects(SchemaType::SEMANTIC_INT)
                {
                    push_ty("integer");
                }
            }
        }
        match node.kind {
            NodeKind::False => info.is_false = true,
            NodeKind::Const if info.const_val.is_none() => {
                info.const_val = self.literals.get(node.payload_a as usize).cloned();
            }
            NodeKind::Enum => {
                if let Some(&(s, l)) = self.literal_sets.get(node.payload_a as usize) {
                    for lit in slice_range(&self.literals, s, l as usize).iter().take(64) {
                        if info.enum_vals.len() < 64 && !info.enum_vals.contains(lit) {
                            info.enum_vals.push(lit.clone());
                        }
                    }
                }
            }
            NodeKind::Numeric => {
                if let Some(ns) = self.num_specs.get(node.payload_a as usize) {
                    if let Some(lo) = ns.min {
                        let slot = if ns.min_exclusive {
                            &mut info.exclusive_minimum
                        } else {
                            &mut info.minimum
                        };
                        slot.get_or_insert_with(|| format!("{lo}"));
                    }
                    if let Some(hi) = ns.max {
                        let slot = if ns.max_exclusive {
                            &mut info.exclusive_maximum
                        } else {
                            &mut info.maximum
                        };
                        slot.get_or_insert_with(|| format!("{hi}"));
                    }
                    if info.multiple_of.is_none() {
                        info.multiple_of = ns.multiple_of.map(|m| format!("{m}"));
                    }
                }
            }
            NodeKind::String => {
                if let Some(ss) = self.str_specs.get(node.payload_a as usize) {
                    if info.min_length.is_none() && ss.min_len_chars > 0 {
                        info.min_length = Some(u64::from(ss.min_len_chars));
                    }
                    if info.max_length.is_none() {
                        info.max_length = ss.max_len_chars.map(u64::from);
                    }
                    if info.pattern.is_none() {
                        info.pattern = ss
                            .regex_id
                            .and_then(|r| self.regex_specs.get(r as usize))
                            .map(|p| p.raw.clone());
                    }
                    if info.format.is_none() {
                        info.format = ss
                            .format
                            .and_then(StringFormat::from_u16)
                            .and_then(StringFormat::as_json_name)
                            .map(String::from);
                    }
                }
            }
            NodeKind::Array => {
                if let Some(arr) = self.arr_specs.get(node.payload_a as usize) {
                    if info.min_items.is_none() && arr.min_items > 0 {
                        info.min_items = Some(u64::from(arr.min_items));
                    }
                    if info.max_items.is_none() {
                        info.max_items = arr.max_items.map(u64::from);
                    }
                    info.unique_items |= arr.unique_items;
                }
            }
            NodeKind::Object => {
                if let Some(obj) = self.obj_specs.get(node.payload_a as usize) {
                    if info.min_properties.is_none() && obj.min_props > 0 {
                        info.min_properties = Some(u64::from(obj.min_props));
                    }
                    if info.max_properties.is_none() {
                        info.max_properties = obj.max_props.map(u64::from);
                    }
                    if let Some(aid) = obj.additional_props
                        && let Some(an) = self.node(self.deref_static(aid))
                    {
                        let allow = match an.kind {
                            NodeKind::False => Some(false),
                            NodeKind::True => Some(true),
                            _ => None,
                        };
                        if let Some(b) = allow {
                            info.additional_properties_allowed =
                                Some(if info.additional_properties_allowed == Some(false) {
                                    false
                                } else {
                                    b
                                });
                        }
                    }
                    for &sym in &obj.required {
                        if let Some(name) = self.sym(sym) {
                            info.required_keys.insert(String::from(name));
                        }
                    }
                    if collect_props {
                        let mut prop_visited = Vec::new();
                        for pe in &obj.props {
                            if let Some(name) = self.sym(pe.name) {
                                prop_visited.clear();
                                let entry = info.properties.entry(String::from(name)).or_default();
                                self.merge_inspect(
                                    pe.schema,
                                    entry,
                                    false,
                                    depth + 1,
                                    &mut prop_visited,
                                );
                            }
                        }
                    }
                }
            }
            NodeKind::AllOf | NodeKind::AnyOf | NodeKind::OneOf => {
                for &c in slice_range(&self.node_lists, node.payload_a, node.payload_b as usize)
                    .iter()
                    .take(16)
                {
                    self.merge_inspect(c, info, collect_props, depth + 1, visited);
                }
            }
            NodeKind::DynamicRef => {
                if let Some(dr) = self.dyn_refs.get(node.payload_a as usize) {
                    self.merge_inspect(dr.fallback, info, collect_props, depth + 1, visited);
                }
            }
            _ => {}
        }
        if collect_props {
            for req in &info.required_keys {
                info.properties.entry(req.clone()).or_default().required = Some(true);
            }
        }
    }
    fn can_stream_scalar_node(&self, id: SchemaNodeId) -> bool {
        let deref_id = self.deref_static(id);
        let Some(&dn) = self.node(deref_id) else {
            return false;
        };
        if dn.tier != ExecTier::Tier1Stream {
            return false;
        }
        match dn.kind {
            NodeKind::True
            | NodeKind::False
            | NodeKind::TypeGuard
            | NodeKind::Numeric
            | NodeKind::String
            | NodeKind::Binary => true,
            NodeKind::Const => self
                .literals
                .get(dn.payload_a as usize)
                .is_none_or(|l| !is_composite_lit(l)),
            NodeKind::Enum => !matches!(
                self.constraint(deref_id),
                Constraint::Enum(ls) if ls.iter().any(is_composite_lit)
            ),
            _ => false,
        }
    }
    pub(crate) fn compute_node_fast_flags(&self, id: SchemaNodeId, allow_t1_ext: bool) -> u32 {
        let deref_id = self.deref_static(id);
        let Some(&dn) = self.node(deref_id) else {
            return 0;
        };
        let is_true_id = |x| {
            self.node(self.deref_static(x))
                .is_some_and(|n| n.kind == NodeKind::True)
        };
        let mut fl = if dn.kind == NodeKind::True {
            node_flags::IS_TRUE
        } else {
            0
        };
        let t1 = dn.tier == ExecTier::Tier1Stream;
        let can_stream = match dn.kind {
            NodeKind::True
            | NodeKind::False
            | NodeKind::TypeGuard
            | NodeKind::Numeric
            | NodeKind::String
            | NodeKind::Binary
            | NodeKind::Const
            | NodeKind::Enum => self.can_stream_scalar_node(deref_id),
            NodeKind::Object => {
                let o = &self.obj_specs[dn.payload_a as usize];
                let tier_ok = if o.dep_required.is_empty() {
                    t1
                } else {
                    allow_t1_ext && dn.tier == ExecTier::Tier2TapeVec
                };
                tier_ok
                    && o.dep_schemas.is_empty()
                    && o.unevaluated_props.is_none()
                    && o.pattern_props.is_empty()
                    && o.property_names
                        .is_none_or(|pn| allow_t1_ext && self.can_stream_scalar_node(pn))
            }
            NodeKind::Array => {
                let a = &self.arr_specs[dn.payload_a as usize];
                a.unevaluated_items.is_none()
                    && a.contains
                        .is_none_or(|c| allow_t1_ext && self.can_stream_scalar_node(c))
                    && if a.unique_items {
                        allow_t1_ext && dn.tier == ExecTier::Tier2TapeVec
                    } else {
                        t1
                    }
            }
            _ => false,
        };
        if can_stream {
            fl |= node_flags::CAN_STREAM;
        }
        for (bit, want, is_obj) in [
            (node_flags::UNCONSTRAINED_OBJ, SchemaType::OBJECT, true),
            (node_flags::UNCONSTRAINED_ARR, SchemaType::ARRAY, false),
        ] {
            if !(dn.types.contains(want) || dn.kind == NodeKind::True) {
                continue;
            }
            let unc = match dn.kind {
                NodeKind::True
                | NodeKind::TypeGuard
                | NodeKind::Numeric
                | NodeKind::String
                | NodeKind::Binary => true,
                NodeKind::Object => {
                    !is_obj || {
                        let o = &self.obj_specs[dn.payload_a as usize];
                        o.props.is_empty()
                            && o.required.is_empty()
                            && o.pattern_props.is_empty()
                            && o.property_names.is_none()
                            && o.additional_props.is_none_or(is_true_id)
                            && o.unevaluated_props.is_none()
                            && o.dep_required.is_empty()
                            && o.dep_schemas.is_empty()
                            && o.min_props == 0
                            && o.max_props.is_none()
                    }
                }
                NodeKind::Array => {
                    is_obj || {
                        let a = &self.arr_specs[dn.payload_a as usize];
                        a.prefix_items_len == 0
                            && a.items.is_none_or(is_true_id)
                            && a.contains.is_none()
                            && a.unevaluated_items.is_none()
                            && a.min_items == 0
                            && a.max_items.is_none()
                            && !a.unique_items
                    }
                }
                _ => false,
            };
            if unc {
                fl |= bit;
            }
        }
        fl
    }
    fn build_compiled_obj(&self, obj_idx: usize, obj: &ObjectSpec) -> CompiledObj {
        let mut slots = Vec::with_capacity(obj.props.len() + obj.required.len());
        for p in &obj.props {
            let req_idx = obj
                .required
                .binary_search(&p.name)
                .ok()
                .map_or(u32::MAX, |r| r as u32);
            slots.push(PropHashSlot {
                hash: 0,
                sym: p.name,
                schema: self.deref_static(p.schema),
                req_idx,
            });
        }
        for (ri, &sym) in obj.required.iter().enumerate() {
            if obj.find_prop(sym).is_none() {
                slots.push(PropHashSlot {
                    hash: 0,
                    sym,
                    schema: SchemaNodeId::NONE,
                    req_idx: ri as u32,
                });
            }
        }
        let (mut dep_reqs, mut dep_trig_mask_u64, mut dep_all_le64) = (Vec::new(), 0u64, true);
        if !obj.dep_required.is_empty() {
            let mut extra_idx: BTreeMap<SymbolId, u32> = BTreeMap::new();
            let mut next_idx = obj.required.len() as u32;
            let mut assign = |sym: SymbolId| -> u32 {
                if let Ok(ri) = obj.required.binary_search(&sym) {
                    return ri as u32;
                }
                *extra_idx.entry(sym).or_insert_with(|| {
                    let id = next_idx;
                    next_idx = next_idx.saturating_add(1);
                    id
                })
            };
            dep_reqs.reserve(obj.dep_required.len());
            for dep in &obj.dep_required {
                let trigger_idx = assign(dep.trigger);
                if trigger_idx < 64 {
                    dep_trig_mask_u64 |= 1u64 << trigger_idx;
                } else {
                    dep_all_le64 = false;
                }
                let (mut req_mask_u64, mut extra_req) = (0u64, Vec::new());
                for &rs in &dep.required {
                    let ri = assign(rs);
                    if ri < 64 {
                        req_mask_u64 |= 1u64 << ri;
                    } else {
                        dep_all_le64 = false;
                        extra_req.push(ri);
                    }
                }
                dep_reqs.push(CompiledDepReq {
                    trigger_idx,
                    req_mask_u64,
                    extra_req,
                });
            }
            for slot in &mut slots {
                if slot.req_idx == u32::MAX
                    && let Some(&idx) = extra_idx.get(&slot.sym)
                {
                    slot.req_idx = idx;
                }
            }
            for (sym, idx) in extra_idx {
                if obj.find_prop(sym).is_none() {
                    slots.push(PropHashSlot {
                        hash: 0,
                        sym,
                        schema: SchemaNodeId::NONE,
                        req_idx: idx,
                    });
                }
            }
        }
        let prop_names = obj.property_names.map(|id| self.deref_static(id));
        let prop_names_all_known_ok = prop_names.is_some_and(|pn_id| {
            let Some(&pn) = self.node(pn_id) else {
                return false;
            };
            if pn.kind == NodeKind::True {
                return true;
            }
            if !pn.types.contains(SchemaType::STRING) {
                return false;
            }
            if pn.kind == NodeKind::TypeGuard {
                return true;
            }
            if pn.kind != NodeKind::String {
                return false;
            }
            let spec = &self.str_specs[pn.payload_a as usize];
            if spec.regex_id.is_some()
                || spec.format.is_some()
                || spec.whitespace != WhiteSpaceMode::Preserve
            {
                return false;
            }
            slots.iter().all(|slot| {
                let Some(s) = self.symbols.get(slot.sym) else {
                    return false;
                };
                let len = if s.is_ascii() {
                    s.len()
                } else {
                    s.chars().count()
                };
                len >= spec.min_len_chars as usize
                    && spec.max_len_chars.is_none_or(|ml| len <= ml as usize)
            })
        });
        let mut seed = splitmix64(
            (obj_idx as u64)
                .wrapping_mul(0x9E37_79B9_7F4A_7C15)
                .wrapping_add(0x9E37_79B9_7F4A_7C15)
                ^ (slots.len() as u64).wrapping_mul(0xBF58_476D_1CE4_E5B9)
                ^ (self.nodes.len() as u64),
        );
        let (mut table, mut mask) = (Vec::new(), 0usize);
        if !slots.is_empty() {
            let cap = (slots.len() * 2).max(4).next_power_of_two();
            let try_mask = cap - 1;
            let mut built = false;
            for attempt in 0..2u64 {
                let cur_seed = if attempt == 0 {
                    seed
                } else {
                    splitmix64((seed ^ 0x94D0_49BB_1331_11EB).wrapping_add(0x9E37_79B9_7F4A_7C15))
                };
                let mut cand = vec![PropHashSlot::default(); cap];
                let ok = slots.iter().all(|slot| {
                    let Some(bytes) = self.symbols.get_bytes(slot.sym) else {
                        return true;
                    };
                    let h = key_hash32(bytes, cur_seed);
                    let mut idx = (h as usize) & try_mask;
                    for _ in 0..MAX_PROP_PROBE {
                        if cand[idx].sym.is_none() {
                            cand[idx] = PropHashSlot { hash: h, ..*slot };
                            return true;
                        }
                        idx = (idx + 1) & try_mask;
                    }
                    false
                });
                if ok {
                    (table, mask, seed, built) = (cand, try_mask, cur_seed, true);
                    break;
                }
            }
            if !built {
                crate::model::sort_by_cold(&mut slots, &mut |a, b| {
                    self.symbols
                        .get_bytes(a.sym)
                        .unwrap_or(&[])
                        .cmp(self.symbols.get_bytes(b.sym).unwrap_or(&[]))
                });
                table = slots;
            }
        }
        let req_len_le64 = obj.required.len() <= 64;
        let req_mask_u64 = match obj.required.len() {
            0 | 65.. => 0,
            64 => u64::MAX,
            n => (1u64 << n) - 1,
        };
        let add_props = obj.additional_props.map(|id| self.deref_static(id));
        let add_props_is_true = add_props.is_none_or(|id| {
            self.node(id)
                .is_some_and(|n| (n.flags & node_flags::IS_TRUE) != 0)
        });
        CompiledObj {
            table,
            mask,
            seed,
            req_mask_u64,
            req_len_le64,
            add_props,
            add_props_is_true,
            prop_names,
            prop_names_all_known_ok,
            dep_reqs,
            dep_trig_mask_u64,
            dep_all_le64,
        }
    }
    fn build_fast_tables(&mut self) {
        self.compiled_nums = self.num_specs.iter().map(CompiledNum::from_spec).collect();
        let extra_flags: Vec<u32> = (0..self.nodes.len())
            .map(|i| self.compute_node_fast_flags(SchemaNodeId(i as u32), true))
            .collect();
        for (node, fl) in self.nodes.iter_mut().zip(extra_flags) {
            node.flags |= fl;
        }
        self.compiled_objs = self
            .obj_specs
            .iter()
            .enumerate()
            .map(|(i, o)| self.build_compiled_obj(i, o))
            .collect();
    }
    fn sort_tables(&mut self) {
        for res in &mut self.resources {
            crate::model::sort_by_cold(&mut res.dynamic_anchors, &mut |a, b| a.0.cmp(&b.0));
            res.dynamic_anchors.dedup_by_key(|e| e.0);
        }
        for cx in &mut self.xsd_complex {
            crate::model::sort_by_cold(&mut cx.attrs, &mut |a, b| a.qname.cmp(&b.qname));
        }
        for obj in &mut self.obj_specs {
            crate::model::sort_by_cold(&mut obj.props, &mut |a, b| a.name.cmp(&b.name));
            obj.required.sort();
            obj.required.dedup();
            for dep in &mut obj.dep_required {
                dep.required.sort();
                dep.required.dedup();
            }
        }
    }
    fn peephole_fuse(&mut self) {
        for idx in 0..self.nodes.len() {
            let node = self.nodes[idx];
            match node.kind {
                NodeKind::AnyOf if node.payload_b == 2 => {
                    let s = node.payload_a as usize;
                    if let Some(fused) = self.try_fuse_nullable(
                        self.node_lists[s],
                        self.node_lists[s + 1],
                        node.flags,
                    ) {
                        self.nodes[idx] = fused;
                    }
                }
                NodeKind::AllOf => {
                    let (s, len) = (node.payload_a as usize, node.payload_b as usize);
                    if len == 0 {
                        self.nodes[idx] = SchemaNode::new(NodeKind::True, SchemaType::ANY, 0, 0)
                            .with_flags(node.flags);
                        continue;
                    }
                    let children = self.node_lists[s..s + len].to_vec();
                    if children
                        .iter()
                        .any(|&c| self.node(c).is_some_and(|n| n.kind == NodeKind::False))
                    {
                        self.nodes[idx] = SchemaNode::new(NodeKind::False, SchemaType::EMPTY, 0, 0)
                            .with_flags(node.flags);
                    } else if let Some(fused) = self.try_fuse_all_of(&children, node.flags) {
                        self.nodes[idx] = fused;
                    }
                }
                _ => {}
            }
        }
    }
    fn try_fuse_nullable(
        &self,
        a_id: SchemaNodeId,
        b_id: SchemaNodeId,
        flags: u32,
    ) -> Option<SchemaNode> {
        let (a, b) = (*self.node(a_id)?, *self.node(b_id)?);
        let is_null = |n: SchemaNode| n.kind == NodeKind::TypeGuard && n.types == SchemaType::NULL;
        let is_scalar = |n: SchemaNode| {
            matches!(
                n.kind,
                NodeKind::TypeGuard | NodeKind::Numeric | NodeKind::String | NodeKind::Binary
            ) && !n.types.intersects(SchemaType::NULL)
        };
        let sc = match (is_null(a) && is_scalar(b), is_null(b) && is_scalar(a)) {
            (true, _) => b,
            (_, true) => a,
            _ => return None,
        };
        Some(
            SchemaNode::new(
                sc.kind,
                sc.types.union(SchemaType::NULL),
                sc.payload_a,
                sc.payload_b,
            )
            .with_flags(sc.flags | flags),
        )
    }
    fn try_fuse_all_of(
        &mut self,
        children: &[SchemaNodeId],
        parent_flags: u32,
    ) -> Option<SchemaNode> {
        let (mut types, mut flags) = (SchemaType::ANY, parent_flags);
        let (mut num_acc, mut str_cand, mut str_cnt): (Option<NumSpec>, Option<(u32, u32)>, usize) =
            (None, None, 0);
        for &cid in children {
            let cn = *self.node(cid)?;
            flags |= cn.flags;
            match cn.kind {
                NodeKind::True => {}
                NodeKind::TypeGuard => types = types.intersect(cn.types),
                NodeKind::Numeric => {
                    types = types.intersect(cn.types);
                    let spec = self.num_specs.get(cn.payload_a as usize)?.clone();
                    match &mut num_acc {
                        None => num_acc = Some(spec),
                        Some(acc) => {
                            if !merge_num_spec(acc, &spec) {
                                return None;
                            }
                        }
                    }
                }
                NodeKind::String => {
                    types = types.intersect(cn.types);
                    str_cnt += 1;
                    str_cand = Some((cn.payload_a, cn.payload_b));
                }
                _ => return None,
            }
        }
        if types.is_empty() {
            return Some(
                SchemaNode::new(NodeKind::False, SchemaType::EMPTY, 0, 0).with_flags(flags),
            );
        }
        if num_acc.is_some()
            && str_cnt > 0
            && types.intersects(SchemaType::JSON_NUM)
            && types.intersects(SchemaType::STRING)
        {
            return None;
        }
        if let Some(ref acc) = num_acc
            && types.intersects(SchemaType::JSON_NUM)
            && str_cnt == 0
        {
            if is_num_spec_empty(acc) {
                return types.without(SchemaType::JSON_NUM).is_empty().then_some(
                    SchemaNode::new(NodeKind::False, SchemaType::EMPTY, 0, 0).with_flags(flags),
                );
            }
            let id = u32::try_from(self.num_specs.len()).ok()?;
            self.num_specs.push(acc.clone());
            return Some(SchemaNode::new(NodeKind::Numeric, types, id, 0).with_flags(flags));
        }
        if str_cnt == 1
            && num_acc.is_none()
            && let Some((pa, pb)) = str_cand
        {
            return Some(SchemaNode::new(NodeKind::String, types, pa, pb).with_flags(flags));
        }
        (num_acc.is_none() && str_cnt == 0)
            .then_some(SchemaNode::new(NodeKind::TypeGuard, types, 0, 0).with_flags(flags))
    }
    /// Iterative O(|V| + |E|) Tarjan SCC classifier assigning [`ExecTier`] bottom-up across the
    /// in-place applicator condensation DAG (never propagating upward across property/item edges).
    fn classify_tiers_tarjan(&mut self) {
        let n = self.nodes.len();
        if n == 0 {
            return;
        }
        let has_dyn = !self.dyn_refs.is_empty();
        let regex_needs_t2 = |rid: u32| {
            self.regex_specs.get(rid as usize).is_some_and(|p| {
                matches!(
                    p.capability,
                    RegexCapability::NonRegular | RegexCapability::PikeVmOnly
                )
            })
        };
        let mut intrinsic = vec![ExecTier::Tier1Stream; n];
        let mut adj: Vec<Vec<usize>> = vec![Vec::new(); n];
        for (i, node) in self.nodes.iter().enumerate() {
            let mut t = match node.kind {
                NodeKind::DynamicRef => ExecTier::Tier3Dynamic,
                NodeKind::String
                    if self.str_specs[node.payload_a as usize]
                        .regex_id
                        .is_some_and(regex_needs_t2) =>
                {
                    ExecTier::Tier2TapeVec
                }
                NodeKind::Const
                    if self
                        .literals
                        .get(node.payload_a as usize)
                        .is_some_and(is_composite_lit) =>
                {
                    ExecTier::Tier2TapeVec
                }
                NodeKind::Enum
                    if self
                        .literal_sets
                        .get(node.payload_a as usize)
                        .is_some_and(|&(s, l)| {
                            slice_range(&self.literals, s, l as usize)
                                .iter()
                                .any(is_composite_lit)
                        }) =>
                {
                    ExecTier::Tier2TapeVec
                }
                NodeKind::Object => {
                    let s = &self.obj_specs[node.payload_a as usize];
                    if s.unevaluated_props.is_some() {
                        ExecTier::Tier3Dynamic
                    } else if !s.dep_required.is_empty()
                        || !s.dep_schemas.is_empty()
                        || s.pattern_props.iter().any(|pp| regex_needs_t2(pp.regex_id))
                    {
                        ExecTier::Tier2TapeVec
                    } else {
                        ExecTier::Tier1Stream
                    }
                }
                NodeKind::Array => {
                    let s = &self.arr_specs[node.payload_a as usize];
                    if s.unevaluated_items.is_some() {
                        ExecTier::Tier3Dynamic
                    } else if s.unique_items {
                        ExecTier::Tier2TapeVec
                    } else {
                        ExecTier::Tier1Stream
                    }
                }
                NodeKind::AllOf
                | NodeKind::AnyOf
                | NodeKind::OneOf
                | NodeKind::Not
                | NodeKind::IfThenElse
                | NodeKind::OpaqueCheck
                | NodeKind::XsdElement
                | NodeKind::XsdComplex
                | NodeKind::XsdSimple => ExecTier::Tier2TapeVec,
                _ => ExecTier::Tier1Stream,
            };
            if has_dyn && (node.flags & node_flags::HAS_DYNAMIC_ANCHOR) != 0 {
                t = ExecTier::Tier3Dynamic;
            }
            intrinsic[i] = t;
            let mut push = |id: SchemaNodeId| {
                if let Some(ci) = id.index().filter(|&ci| ci < n) {
                    adj[i].push(ci);
                }
            };
            match node.kind {
                NodeKind::AllOf | NodeKind::AnyOf | NodeKind::OneOf => {
                    for &c in self.node_list(*node) {
                        push(c);
                    }
                }
                NodeKind::Not | NodeKind::StaticRef => push(SchemaNodeId(node.payload_a)),
                NodeKind::IfThenElse => {
                    if let Some(cs) = self.cond_specs.get(node.payload_a as usize) {
                        for id in [Some(cs.cond), cs.then_branch, cs.else_branch]
                            .into_iter()
                            .flatten()
                        {
                            push(id);
                        }
                    }
                }
                NodeKind::DynamicRef => {
                    if let Some(dr) = self.dyn_refs.get(node.payload_a as usize) {
                        push(dr.fallback);
                    }
                }
                _ => {}
            }
        }
        if has_dyn {
            for res in &self.resources {
                if !res.dynamic_anchors.is_empty()
                    && let Some(ri) = res.root_node.index().filter(|&ri| ri < n)
                {
                    intrinsic[ri] = ExecTier::Tier3Dynamic;
                }
            }
        }
        let mut tier: Vec<Option<ExecTier>> = vec![None; n];
        tarjan_scc(&adj, |comp| {
            let t = comp
                .iter()
                .flat_map(|&u| adj[u].iter().filter_map(|&w| tier[w]))
                .chain(comp.iter().map(|&u| intrinsic[u]))
                .max()
                .unwrap_or(ExecTier::Tier1Stream);
            for &u in comp {
                tier[u] = Some(t);
                self.nodes[u].tier = t;
            }
        });
    }
}

/// Iterative O(|V| + |E|) Tarjan SCC over `adj`, calling `on_scc` once per component in reverse
/// topological order (every component reachable from `comp` is reported before `comp`).
pub(crate) fn tarjan_scc(adj: &[Vec<usize>], mut on_scc: impl FnMut(&[usize])) {
    let n = adj.len();
    let (mut idx_of, mut low, mut on_stk) = (vec![u32::MAX; n], vec![0u32; n], vec![false; n]);
    let (mut tstk, mut cstk, mut comp, mut cur) = (Vec::new(), Vec::new(), Vec::new(), 0u32);
    for start in 0..n {
        if idx_of[start] != u32::MAX {
            continue;
        }
        cstk.push((start, 0usize));
        (idx_of[start], low[start], on_stk[start], cur) = (cur, cur, true, cur + 1);
        tstk.push(start);
        while let Some((v, ne)) = cstk.last_mut() {
            let v = *v;
            if let Some(&w) = adj[v].get(*ne) {
                *ne += 1;
                if idx_of[w] == u32::MAX {
                    (idx_of[w], low[w], on_stk[w], cur) = (cur, cur, true, cur + 1);
                    tstk.push(w);
                    cstk.push((w, 0));
                } else if on_stk[w] {
                    low[v] = low[v].min(idx_of[w]);
                }
                continue;
            }
            cstk.pop();
            if let Some(&(p, _)) = cstk.last() {
                low[p] = low[p].min(low[v]);
            }
            if low[v] == idx_of[v] {
                comp.clear();
                while let Some(w) = tstk.pop() {
                    on_stk[w] = false;
                    comp.push(w);
                    if w == v {
                        break;
                    }
                }
                on_scc(&comp);
            }
        }
    }
}

pub(crate) fn to_u32(len: usize, limit: &'static str) -> Result<u32, SchemaError> {
    u32::try_from(len).map_err(|_| SchemaError::LimitExceeded { limit })
}

pub(crate) fn min_opt<T: Ord>(a: Option<T>, b: Option<T>) -> Option<T> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.min(y)),
        (x, y) => x.or(y),
    }
}

pub(crate) fn merge_num_bounds(
    min: &mut Option<Decimal128>,
    min_excl: &mut bool,
    max: &mut Option<Decimal128>,
    max_excl: &mut bool,
    td: &mut Option<u8>,
    fd: &mut Option<u8>,
    other: &NumSpec,
) {
    if let Some(om) = other.min {
        match min.map(|am| om.cmp_exact(am)) {
            None | Some(Ordering::Greater) => (*min, *min_excl) = (Some(om), other.min_exclusive),
            Some(Ordering::Equal) => *min_excl |= other.min_exclusive,
            Some(Ordering::Less) => {}
        }
    }
    if let Some(om) = other.max {
        match max.map(|am| om.cmp_exact(am)) {
            None | Some(Ordering::Less) => (*max, *max_excl) = (Some(om), other.max_exclusive),
            Some(Ordering::Equal) => *max_excl |= other.max_exclusive,
            Some(Ordering::Greater) => {}
        }
    }
    *td = min_opt(*td, other.max_total_digits);
    *fd = min_opt(*fd, other.max_fraction_digits);
}

fn merge_num_spec(acc: &mut NumSpec, other: &NumSpec) -> bool {
    merge_num_bounds(
        &mut acc.min,
        &mut acc.min_exclusive,
        &mut acc.max,
        &mut acc.max_exclusive,
        &mut acc.max_total_digits,
        &mut acc.max_fraction_digits,
        other,
    );
    match (acc.multiple_of, other.multiple_of) {
        (None, Some(m)) => acc.multiple_of = Some(m),
        (Some(a), Some(b)) if a.cmp_exact(b) != Ordering::Equal => {
            if b.is_multiple_of(a) == Some(true) {
                acc.multiple_of = Some(b);
            } else if a.is_multiple_of(b) != Some(true) {
                return false;
            }
        }
        _ => {}
    }
    true
}

fn is_num_spec_empty(spec: &NumSpec) -> bool {
    let (Some(lo), Some(hi)) = (spec.min, spec.max) else {
        return false;
    };
    match lo.cmp_exact(hi) {
        Ordering::Greater => true,
        Ordering::Equal => spec.min_exclusive || spec.max_exclusive,
        Ordering::Less => false,
    }
}

#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
#[repr(u8)]
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) enum RegexDialect {
    Ecma262 = 0,
    Xsd10 = 1,
    SqlLike = 3,
    SqlILike = 4,
    SqlSimilarTo = 5,
}

#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
#[repr(u8)]
pub(crate) enum RegexCapability {
    AnchoredDfa = 0,
    UnanchoredDfa = 1,
    PikeVmOnly = 2,
    NonRegular = 3,
}

#[derive(Clone)]
pub(crate) struct NormalizedPattern {
    pub(crate) raw: String,
    pub(crate) normalized: String,
    pub(crate) dialect: RegexDialect,
    pub(crate) anchored: bool,
    pub(crate) capability: RegexCapability,
    pub(crate) dfa: Option<Arc<dense::DFA<Vec<u32>>>>,
    pub(crate) anchored_start: Option<StateID>,
    pub(crate) pikevm: Option<Arc<PikeVM>>,
}

impl fmt::Debug for NormalizedPattern {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NormalizedPattern")
            .field("raw", &self.raw)
            .field("normalized", &self.normalized)
            .field("dialect", &self.dialect)
            .field("anchored", &self.anchored)
            .field("capability", &self.capability)
            .field("has_dfa", &self.dfa.is_some())
            .field("has_pikevm", &self.pikevm.is_some())
            .finish()
    }
}

pub(crate) fn build_dense_dfa(
    pat: &str,
    start_kind: StartKind,
    dfa_limit: usize,
) -> Option<dense::DFA<Vec<u32>>> {
    dense::Builder::new()
        .configure(
            dense::Config::new()
                .start_kind(start_kind)
                .match_kind(MatchKind::All)
                .dfa_size_limit(Some(dfa_limit)),
        )
        .syntax(syntax::Config::new().unicode(true).nest_limit(128))
        .thompson(thompson::Config::new().nfa_size_limit(Some(MAX_REGEX_NFA_BYTES)))
        .build(pat)
        .ok()
}

impl NormalizedPattern {
    fn uncompiled(
        raw: &str,
        normalized: String,
        dialect: RegexDialect,
        anchored: bool,
        capability: RegexCapability,
    ) -> Self {
        Self {
            raw: String::from(raw),
            normalized,
            dialect,
            anchored,
            capability,
            dfa: None,
            anchored_start: None,
            pikevm: None,
        }
    }
    fn compile_automaton(&mut self) -> Result<(), SchemaError> {
        if self.capability == RegexCapability::NonRegular
            || self.dfa.is_some()
            || self.pikevm.is_some()
        {
            return Ok(());
        }
        let start_kind = if self.anchored {
            StartKind::Anchored
        } else {
            StartKind::Both
        };
        if let Some(dfa) = build_dense_dfa(&self.normalized, start_kind, MAX_REGEX_DFA_BYTES) {
            self.anchored_start = self
                .anchored
                .then(|| {
                    dfa.start_state(&start::Config::new().anchored(Anchored::Yes))
                        .ok()
                })
                .flatten();
            self.dfa = Some(Arc::new(dfa));
            self.capability = if self.anchored {
                RegexCapability::AnchoredDfa
            } else {
                RegexCapability::UnanchoredDfa
            };
            return Ok(());
        }
        let vm = PikeVM::builder()
            .syntax(syntax::Config::new().unicode(true).nest_limit(128))
            .thompson(thompson::Config::new().nfa_size_limit(Some(MAX_REGEX_NFA_BYTES)))
            .build(&self.normalized)
            .map_err(|e| SchemaError::InvalidRegex {
                pattern: self.raw.clone(),
                message: format!("{e}"),
            })?;
        self.pikevm = Some(Arc::new(vm));
        self.capability = RegexCapability::PikeVmOnly;
        Ok(())
    }
}

pub(crate) fn normalize_pattern(
    raw: &str,
    dialect: RegexDialect,
    sql_escape: Option<char>,
) -> Result<NormalizedPattern, SchemaError> {
    let anc = |norm| {
        NormalizedPattern::uncompiled(raw, norm, dialect, true, RegexCapability::AnchoredDfa)
    };
    match dialect {
        RegexDialect::Xsd10 => Ok(anc(format!(r"\A(?:{})\z", normalize_xsd10_regex(raw)?))),
        RegexDialect::Ecma262 => normalize_ecma262_regex(raw),
        RegexDialect::SqlLike => Ok(anc(normalize_sql_like(raw, sql_escape, false))),
        RegexDialect::SqlILike => Ok(anc(normalize_sql_like(raw, sql_escape, true))),
        RegexDialect::SqlSimilarTo => Ok(anc(normalize_sql_similar_to(raw, sql_escape)?)),
    }
}

const XML10_NAME_START: &str = r":A-Z_a-z\u{C0}-\u{D6}\u{D8}-\u{F6}\u{F8}-\u{2FF}\u{370}-\u{37D}\u{37F}-\u{1FFF}\u{200C}-\u{200D}\u{2070}-\u{218F}\u{2C00}-\u{2FEF}\u{3001}-\u{D7FF}\u{F900}-\u{FDCF}\u{FDF0}-\u{FFFD}\u{10000}-\u{EFFFF}";
const XML10_NAME_CONT: &str = r"\-.0-9\u{B7}\u{0300}-\u{036F}\u{203F}-\u{2040}";
const ECMA_WS_CLASS: &str = r" \t\n\r\x0B\x0C\u{00A0}\u{2028}\u{2029}\u{FEFF}\p{Zs}";

fn normalize_xsd10_regex(raw: &str) -> Result<String, SchemaError> {
    let mut p = XsdRegexParser {
        src: raw,
        pos: 0,
        depth: 0,
    };
    let out = p.parse_expr(false)?;
    if p.pos != p.src.len() {
        return Err(p.err("unexpected trailing character in XSD regex"));
    }
    Ok(out)
}
struct XsdRegexParser<'a> {
    src: &'a str,
    pos: usize,
    depth: usize,
}
impl XsdRegexParser<'_> {
    fn peek(&self) -> Option<char> {
        self.src[self.pos..].chars().next()
    }
    fn next_ch(&mut self) -> Option<char> {
        let c = self.peek()?;
        self.pos += c.len_utf8();
        Some(c)
    }
    fn err(&self, msg: &str) -> SchemaError {
        SchemaError::InvalidRegex {
            pattern: String::from(self.src),
            message: String::from(msg),
        }
    }
    fn parse_expr(&mut self, in_group: bool) -> Result<String, SchemaError> {
        let mut out = String::new();
        while let Some(c) = self.peek() {
            match c {
                ')' if in_group => break,
                ')' => return Err(self.err("unmatched ')'")),
                '(' => {
                    if self.depth >= 64 {
                        return Err(self.err("regex group nesting depth exceeded"));
                    }
                    self.next_ch();
                    self.depth += 1;
                    let inner = self.parse_expr(true)?;
                    self.depth -= 1;
                    if self.next_ch() != Some(')') {
                        return Err(self.err("unclosed '('"));
                    }
                    let _ = write!(out, "(?:{inner})");
                }
                '[' => out.push_str(&self.parse_char_class()?),
                '.' => {
                    self.next_ch();
                    out.push_str(r"[^\r\n]");
                }
                '^' | '$' => {
                    self.next_ch();
                    let _ = write!(out, "\\{c}");
                }
                '\\' => self.emit_escape(&mut out, false)?,
                _ => {
                    self.next_ch();
                    out.push(c);
                }
            }
        }
        Ok(out)
    }
    /// Rewrites XSD `[G-[C]]` -> `[[G]--[C]]` and `[^G-[C]]` -> `[[^G]--[C]]` so negation binds before subtraction.
    fn parse_char_class(&mut self) -> Result<String, SchemaError> {
        if self.depth >= 64 || self.next_ch() != Some('[') {
            return Err(self.err("invalid or deeply nested '['"));
        }
        self.depth += 1;
        let negated = self.peek() == Some('^');
        if negated {
            self.next_ch();
        }
        let (mut base, mut subtracted) = (String::new(), None);
        while let Some(c) = self.peek() {
            if c == ']' {
                self.next_ch();
                self.depth -= 1;
                let inner = format!("[{}{base}]", if negated { "^" } else { "" });
                return Ok(subtracted.map_or(inner.clone(), |sub| format!("[{inner}--{sub}]")));
            }
            if c == '-' && self.src[self.pos + 1..].starts_with('[') {
                self.next_ch();
                subtracted = Some(self.parse_char_class()?);
                if self.peek() != Some(']') {
                    return Err(self.err("expected ']' after character class subtraction"));
                }
                continue;
            }
            if c == '\\' {
                self.emit_escape(&mut base, true)?;
            } else {
                self.next_ch();
                if matches!(c, '[' | '&' | '~') {
                    base.push('\\');
                }
                base.push(c);
            }
        }
        Err(self.err("unclosed '['"))
    }
    fn emit_escape(&mut self, out: &mut String, in_class: bool) -> Result<(), SchemaError> {
        self.next_ch();
        let c = self
            .next_ch()
            .ok_or_else(|| self.err("trailing backslash"))?;
        match c {
            'n' | 'r' | 't' | '\\' | '|' | '.' | '-' | '^' | '?' | '*' | '+' | '{' | '}' | '('
            | ')' | '[' | ']' => {
                out.push('\\');
                out.push(c);
            }
            'd' => out.push_str(r"\p{Nd}"),
            'D' => out.push_str(r"\P{Nd}"),
            'w' => out.push_str(r"[^\p{P}\p{Z}\p{C}]"),
            'W' => out.push_str(r"[\p{P}\p{Z}\p{C}]"),
            's' | 'S' | 'i' | 'I' | 'c' | 'C' => {
                let (a, b) = match c.to_ascii_lowercase() {
                    's' => (r" \t\r\n", ""),
                    'i' => (XML10_NAME_START, ""),
                    _ => (XML10_NAME_START, XML10_NAME_CONT),
                };
                write_class_body(out, c.is_ascii_uppercase(), in_class, a, b);
            }
            'p' | 'P' => {
                if self.next_ch() != Some('{') {
                    return Err(self.err("expected '{' after \\p or \\P"));
                }
                let start = self.pos;
                while self.peek().is_some_and(|ch| ch != '}') {
                    self.next_ch();
                }
                let name = &self.src[start..self.pos];
                if self.next_ch() != Some('}') {
                    return Err(self.err("unclosed Unicode property escape"));
                }
                let _ = match XSD_UNICODE_BLOCKS.iter().find(|&&(k, _)| k == name) {
                    Some(&(_, r)) => write!(out, "[{}{r}]", if c == 'P' { "^" } else { "" }),
                    None => write!(out, "\\{c}{{{name}}}"),
                };
            }
            _ => return Err(self.err("unsupported XSD regex escape")),
        }
        Ok(())
    }
}
const XSD_UNICODE_BLOCKS: &[(&str, &str)] = &[
    ("IsBasicLatin", r"\u{0000}-\u{007F}"),
    ("IsLatin-1Supplement", r"\u{0080}-\u{00FF}"),
    ("IsLatinExtended-A", r"\u{0100}-\u{017F}"),
    ("IsLatinExtended-B", r"\u{0180}-\u{024F}"),
    ("IsGreek", r"\u{0370}-\u{03FF}"),
    ("IsGreekandCoptic", r"\u{0370}-\u{03FF}"),
    ("IsCyrillic", r"\u{0400}-\u{04FF}"),
    ("IsHebrew", r"\u{0590}-\u{05FF}"),
    ("IsArabic", r"\u{0600}-\u{06FF}"),
    ("IsGeneralPunctuation", r"\u{2000}-\u{206F}"),
    ("IsCurrencySymbols", r"\u{20A0}-\u{20CF}"),
    ("IsArrows", r"\u{2190}-\u{21FF}"),
    ("IsMathematicalOperators", r"\u{2200}-\u{22FF}"),
    ("IsHiragana", r"\u{3040}-\u{309F}"),
    ("IsKatakana", r"\u{30A0}-\u{30FF}"),
    ("IsCJKUnifiedIdeographs", r"\u{4E00}-\u{9FFF}"),
];

fn write_class_body(out: &mut String, neg: bool, in_cls: bool, a: &str, b: &str) {
    let _ = if !neg && in_cls {
        write!(out, "{a}{b}")
    } else {
        write!(out, "[{}{a}{b}]", if neg { "^" } else { "" })
    };
}

#[derive(Copy, Clone, PartialEq, Eq)]
enum ClsState {
    Start,
    Atom,
    AfterDash,
}
impl ClsState {
    fn on_atom(self) -> Self {
        if self == Self::AfterDash {
            Self::Start
        } else {
            Self::Atom
        }
    }
    fn step(
        &mut self,
        out: &mut String,
        in_cls: &mut bool,
        c: char,
        next: Option<char>,
        esc_bs: bool,
    ) {
        if c == ']' {
            *in_cls = false;
            out.push(']');
        } else if c == '-' {
            if *self == Self::Atom && next.is_some_and(|nc| nc != ']') {
                out.push('-');
                *self = Self::AfterDash;
            } else {
                out.push_str(r"\-");
                *self = self.on_atom();
            }
        } else {
            if matches!(c, '[' | '&' | '~') || (esc_bs && c == '\\') {
                out.push('\\');
            }
            out.push(c);
            *self = self.on_atom();
        }
    }
}

fn normalize_ecma262_regex(raw: &str) -> Result<NormalizedPattern, SchemaError> {
    let bytes = raw.as_bytes();
    let (mut in_cls, mut depth, mut has_top_alt, mut i) = (false, 0usize, false, 0usize);
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                if !in_cls
                    && let Some(&nx) = bytes.get(i + 1)
                    && ((nx.is_ascii_digit() && nx != b'0')
                        || (nx == b'k' && bytes.get(i + 2) == Some(&b'<')))
                {
                    return Ok(NormalizedPattern::uncompiled(
                        raw,
                        String::from(raw),
                        RegexDialect::Ecma262,
                        false,
                        RegexCapability::NonRegular,
                    ));
                }
                i += 1;
                if i < bytes.len() {
                    let ch = raw[i..].chars().next().unwrap_or('\0');
                    i += ch.len_utf8();
                }
                continue;
            }
            b']' if in_cls => in_cls = false,
            _ if in_cls => {}
            b'[' => in_cls = true,
            b'(' => {
                depth += 1;
                if bytes.get(i + 1) == Some(&b'?')
                    && (matches!(bytes.get(i + 2), Some(b'=' | b'!'))
                        || (bytes.get(i + 2) == Some(&b'<')
                            && matches!(bytes.get(i + 3), Some(b'=' | b'!'))))
                {
                    return Ok(NormalizedPattern::uncompiled(
                        raw,
                        String::from(raw),
                        RegexDialect::Ecma262,
                        false,
                        RegexCapability::NonRegular,
                    ));
                }
            }
            b')' => depth = depth.saturating_sub(1),
            b'|' if depth == 0 => has_top_alt = true,
            _ => {}
        }
        i += 1;
    }
    let ends_dollar = bytes.last() == Some(&b'$')
        && bytes[..bytes.len() - 1]
            .iter()
            .rev()
            .take_while(|&&b| b == b'\\')
            .count()
            % 2
            == 0;
    let anchored = !has_top_alt && bytes.first() == Some(&b'^') && ends_dollar && bytes.len() >= 2;
    let slice = if anchored {
        &raw[1..raw.len() - 1]
    } else {
        raw
    };
    let sbytes = slice.as_bytes();
    let mut out = String::with_capacity(raw.len() + 16);
    if anchored {
        out.push_str(r"\A(?:");
    }
    in_cls = false;
    let (mut cls_st, mut k) = (ClsState::Start, 0usize);
    while k < slice.len() {
        let ch = slice[k..].chars().next().unwrap();
        let next_off = k + ch.len_utf8();
        if ch == '\\'
            && let Some(nx) = slice.get(next_off..).and_then(|s| s.chars().next())
        {
            let after_nx = next_off + nx.len_utf8();
            match nx {
                'd' | 'D' | 'w' | 'W' | 's' | 'S' => {
                    let body = match nx.to_ascii_lowercase() {
                        'd' => "0-9",
                        'w' => "A-Za-z0-9_",
                        _ => ECMA_WS_CLASS,
                    };
                    write_class_body(&mut out, nx.is_ascii_uppercase(), in_cls, body, "");
                    cls_st = ClsState::Start;
                }
                '0' if !sbytes.get(after_nx).is_some_and(u8::is_ascii_digit) => {
                    out.push_str(r"\x00");
                    cls_st = cls_st.on_atom();
                }
                '/' => {
                    out.push('/');
                    cls_st = cls_st.on_atom();
                }
                'u' if sbytes.get(after_nx) == Some(&b'{') => {
                    out.push_str(r"\u{");
                    k = after_nx + 1;
                    while k < slice.len() && sbytes[k] != b'}' {
                        let uc = slice[k..].chars().next().unwrap();
                        out.push(uc);
                        k += uc.len_utf8();
                    }
                    if k < slice.len() {
                        out.push('}');
                        k += 1;
                    }
                    cls_st = cls_st.on_atom();
                    continue;
                }
                'u' if after_nx + 4 <= sbytes.len()
                    && sbytes[after_nx..after_nx + 4]
                        .iter()
                        .all(u8::is_ascii_hexdigit) =>
                {
                    out.push_str(r"\u{");
                    out.push_str(&slice[after_nx..after_nx + 4]);
                    out.push('}');
                    cls_st = cls_st.on_atom();
                    k = after_nx + 4;
                    continue;
                }
                _ => {
                    let _ = write!(out, "\\{nx}");
                    cls_st = cls_st.on_atom();
                }
            }
            k = after_nx;
            continue;
        }
        if !in_cls && ch == '[' {
            if sbytes.get(next_off) == Some(&b']') {
                out.push_str(r"[^\s\S]");
                k = next_off + 1;
                continue;
            }
            if sbytes.get(next_off) == Some(&b'^') && sbytes.get(next_off + 1) == Some(&b']') {
                out.push_str(r"[\s\S]");
                k = next_off + 2;
                continue;
            }
            (in_cls, cls_st) = (true, ClsState::Start);
            out.push('[');
            k = next_off;
            if sbytes.get(k) == Some(&b'^') {
                out.push('^');
                k += 1;
            }
            continue;
        }
        if in_cls {
            let next_ch = slice.get(next_off..).and_then(|s| s.chars().next());
            cls_st.step(&mut out, &mut in_cls, ch, next_ch, false);
        } else {
            match ch {
                '^' => out.push_str(r"\A"),
                '$' => out.push_str(r"\z"),
                '.' => out.push_str(r"[^\n\r\u{2028}\u{2029}]"),
                _ => out.push(ch),
            }
        }
        k = next_off;
    }
    if anchored {
        out.push_str(r")\z");
    }
    let cap = if anchored {
        RegexCapability::AnchoredDfa
    } else {
        RegexCapability::UnanchoredDfa
    };
    Ok(NormalizedPattern::uncompiled(
        raw,
        out,
        RegexDialect::Ecma262,
        anchored,
        cap,
    ))
}
pub(crate) fn push_escaped_regex_literal(out: &mut String, c: char) {
    if r"\.+*?()|[]{}^$#-&~".contains(c) {
        out.push('\\');
    }
    out.push(c);
}
fn normalize_sql_like(raw: &str, escape: Option<char>, ci: bool) -> String {
    let mut out = String::from(if ci { r"\A(?i:(?:" } else { r"\A(?:" });
    let mut chars = raw.chars();
    while let Some(c) = chars.next() {
        if escape == Some(c) {
            if let Some(lit) = chars.next() {
                push_escaped_regex_literal(&mut out, lit);
            }
        } else if c == '%' {
            out.push_str("(?s:.*)");
        } else if c == '_' {
            out.push_str("(?s:.)");
        } else {
            push_escaped_regex_literal(&mut out, c);
        }
    }
    out.push_str(if ci { r"))\z" } else { r")\z" });
    out
}

fn normalize_sql_similar_to(raw: &str, escape: Option<char>) -> Result<String, SchemaError> {
    let mut out = String::from(r"\A(?:");
    let chars: Vec<char> = raw.chars().collect();
    let (mut in_class, mut cls_st, mut k) = (false, ClsState::Start, 0usize);
    while k < chars.len() {
        let c = chars[k];
        if escape == Some(c) {
            let Some(&lit) = chars.get(k + 1) else {
                return Err(SchemaError::InvalidRegex {
                    pattern: String::from(raw),
                    message: String::from("trailing escape in SQL SIMILAR TO pattern"),
                });
            };
            push_escaped_regex_literal(&mut out, lit);
            if in_class {
                cls_st = cls_st.on_atom();
            }
            k += 2;
            continue;
        }
        if in_class {
            cls_st.step(&mut out, &mut in_class, c, chars.get(k + 1).copied(), true);
            k += 1;
            continue;
        }
        match c {
            '%' => out.push_str("(?s:.*)"),
            '_' => out.push_str("(?s:.)"),
            '[' => {
                in_class = true;
                cls_st = ClsState::Start;
                out.push('[');
                if chars.get(k + 1) == Some(&'^') {
                    out.push('^');
                    k += 1;
                }
            }
            '|' | '*' | '+' | '?' | '(' | ')' | '{' | '}' => out.push(c),
            '.' | '^' | '$' | '\\' => {
                out.push('\\');
                out.push(c);
            }
            _ => out.push(c),
        }
        k += 1;
    }
    if in_class {
        return Err(SchemaError::InvalidRegex {
            pattern: String::from(raw),
            message: String::from("unclosed '[' in SQL SIMILAR TO pattern"),
        });
    }
    out.push_str(r")\z");
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use regex_automata::dfa::Automaton;
    use regex_automata::{Anchored, Input};

    fn compile_pat(raw: &str, dialect: RegexDialect, esc: Option<char>) -> NormalizedPattern {
        let mut p = normalize_pattern(raw, dialect, esc).unwrap();
        p.compile_automaton().unwrap();
        p
    }
    fn dfa_matches(pat: &NormalizedPattern, s: &str) -> bool {
        let dfa = pat.dfa.as_ref().expect("compiled dense DFA");
        let input = if pat.anchored {
            Input::new(s.as_bytes()).anchored(Anchored::Yes)
        } else {
            Input::new(s.as_bytes())
        };
        dfa.try_search_fwd(&input).unwrap().is_some()
    }
    fn dec(s: &str) -> Decimal128 {
        Decimal128::from_str_exact(s).unwrap()
    }

    #[test]
    fn decimal128_exact_parse_order_and_multiple_of() {
        let (a, b, q) = (dec("1.00"), dec("1"), dec("0.1"));
        assert!(a == b && a.is_integer());
        assert_eq!(dec("1e2"), Decimal128::from_i64(100));
        assert_eq!(dec("-0.00"), Decimal128::ZERO);
        assert_eq!(
            (dec("0.3").is_multiple_of(q), dec("0.35").is_multiple_of(q)),
            (Some(true), Some(false))
        );
        assert!(dec("-1.5") < dec("-1.25"));
        assert_eq!(
            (
                dec("12.340").total_digits(),
                dec("12.340").fraction_digits()
            ),
            (4, 2)
        );
    }

    #[test]
    fn xsd10_char_class_negation_nested_subtraction_and_xml_names() {
        let pat = compile_pat("[^abc-[ad]]", RegexDialect::Xsd10, None);
        assert_eq!(pat.normalized, r"\A(?:[[^abc]--[ad]])\z");
        for ch in ["a", "b", "c", "d"] {
            assert!(!dfa_matches(&pat, ch));
        }
        assert!(dfa_matches(&pat, "e"));
        let nested = compile_pat("[a-z-[d-f-[e]]]", RegexDialect::Xsd10, None);
        assert!(
            dfa_matches(&nested, "e") && !dfa_matches(&nested, "d") && !dfa_matches(&nested, "f")
        );
        let name = compile_pat(r"\i\c*", RegexDialect::Xsd10, None);
        assert!(dfa_matches(&name, "ns:tag-1.0") && !dfa_matches(&name, "1bad"));
    }

    #[test]
    fn regex_norm_all_dialects() {
        let ecma = compile_pat(r"^\d{3}-\w+$", RegexDialect::Ecma262, None);
        assert!(ecma.anchored && dfa_matches(&ecma, "123-abc_9") && !dfa_matches(&ecma, "12-abc"));
        assert_eq!(
            normalize_pattern(r"(?=foo)foobar", RegexDialect::Ecma262, None)
                .unwrap()
                .capability,
            RegexCapability::NonRegular
        );
        let like = compile_pat("foo_%!%", RegexDialect::SqlLike, Some('!'));
        assert!(dfa_matches(&like, "fooXanything%") && !dfa_matches(&like, "foo%"));
        assert!(dfa_matches(
            &compile_pat("abc%", RegexDialect::SqlILike, None),
            "AbCdef"
        ));
        let sim = compile_pat("(a|b)+_%", RegexDialect::SqlSimilarTo, None);
        assert!(dfa_matches(&sim, "abbaXrest") && !dfa_matches(&sim, "cX"));
    }

    #[test]
    fn tarjan_scc_tier_classification_cycles_and_peephole_fusion() {
        let mut doc = SchemaDoc::new(SchemaDialect::JsonDraft202012);
        let null_g = doc.push_type(SchemaType::NULL).unwrap();
        let num_node = doc
            .push_num(
                SchemaType::SEMANTIC_INT,
                NumSpec {
                    min: Some(Decimal128::ZERO),
                    ..NumSpec::default()
                },
            )
            .unwrap();
        let nullable_num = doc
            .push_list_node(NodeKind::AnyOf, SchemaType::ANY_JSON, &[null_g, num_node])
            .unwrap();

        let cyc_a = doc.push_true().unwrap();
        let cyc_b = doc
            .push_node(SchemaNode::new(
                NodeKind::StaticRef,
                SchemaType::ANY_JSON,
                cyc_a.0,
                u32::MAX,
            ))
            .unwrap();
        doc.nodes[cyc_a.0 as usize] =
            SchemaNode::new(NodeKind::StaticRef, SchemaType::ANY_JSON, cyc_b.0, u32::MAX);

        let anchor_sym = doc.intern("node");
        let dyn_node = doc
            .push_dyn_ref(
                SchemaType::ANY_JSON,
                DynRefSpec {
                    init_res: 0,
                    fallback: nullable_num,
                    anchor: anchor_sym,
                    bookended: true,
                },
            )
            .unwrap();
        let (k_a, k_b) = (doc.intern("a"), doc.intern("b"));
        let root = doc
            .push_obj(
                SchemaType::OBJECT,
                ObjectSpec {
                    props: vec![
                        PropEntry {
                            name: k_b,
                            schema: dyn_node,
                        },
                        PropEntry {
                            name: k_a,
                            schema: nullable_num,
                        },
                    ],
                    required: vec![k_a],
                    ..ObjectSpec::default()
                },
            )
            .unwrap();
        doc.root = root;
        doc.compile().unwrap();

        assert!(
            doc.node(nullable_num).unwrap().kind == NodeKind::Numeric
                && doc
                    .node(nullable_num)
                    .unwrap()
                    .types
                    .contains(SchemaType::NULL)
        );
        for id in [nullable_num, cyc_a, cyc_b, root] {
            assert_eq!(doc.node_tier(id), ExecTier::Tier1Stream);
        }
        assert_eq!(
            (doc.node_tier(dyn_node), doc.max_tier()),
            (ExecTier::Tier3Dynamic, ExecTier::Tier3Dynamic)
        );
    }

    #[test]
    fn decimal128_extreme_exponents_and_zero_folding() {
        assert_eq!(
            Decimal128::from_str_exact(&format!("0.{}1e10001", "0".repeat(10_000))),
            Some(Decimal128::from_i64(1))
        );
        assert_eq!(
            Decimal128::from_str_exact(&format!("1{}e-10001", "0".repeat(10_001))),
            Some(Decimal128::from_i64(1))
        );
        assert_eq!(
            Decimal128::from_str_exact("0e99999999999999999999"),
            Some(Decimal128::ZERO)
        );
        assert_eq!(
            Decimal128::from_str_exact("-0.000e-99999999999999999999"),
            Some(Decimal128::ZERO)
        );
        for bad in ["1e99999999999999999999", "0e", "0e+"] {
            assert_eq!(Decimal128::from_str_exact(bad), None);
        }
        assert_eq!(
            dec("1.5").is_multiple_of(Decimal128::from_i64(1)),
            Some(false)
        );
        assert_eq!(
            Decimal128 {
                mantissa: 1,
                scale: 50
            }
            .cmp_exact(Decimal128::from_i64(1)),
            Ordering::Less
        );
    }

    #[test]
    fn tier_classifier_promotes_res_root_nonreg_unique_and_composite() {
        let mut doc = SchemaDoc::new(SchemaDialect::JsonDraft202012);
        let nr_rid = doc
            .push_regex(normalize_pattern(r"(?=a)ab", RegexDialect::Ecma262, None).unwrap())
            .unwrap();
        let str_nr = doc
            .push_str(
                SchemaType::STRING,
                StrSpec {
                    regex_id: Some(nr_rid),
                    ..StrSpec::default()
                },
            )
            .unwrap();
        let true_id = doc.push_true().unwrap();
        let pp_obj = doc
            .push_obj(
                SchemaType::OBJECT,
                ObjectSpec {
                    pattern_props: vec![PatternPropEntry {
                        regex_id: nr_rid,
                        schema: true_id,
                    }],
                    ..ObjectSpec::default()
                },
            )
            .unwrap();
        let uniq_arr = doc
            .push_arr(
                SchemaType::ARRAY,
                ArraySpec {
                    unique_items: true,
                    ..ArraySpec::default()
                },
                0,
            )
            .unwrap();
        let comp_const = doc
            .push_const(
                SchemaType::ARRAY,
                SchemaLiteral::Array(vec![SchemaLiteral::Number(Decimal128::from_i64(1))]),
            )
            .unwrap();
        let scalar_const = doc
            .push_const(
                SchemaType::STRING,
                SchemaLiteral::String(String::from("ok")),
            )
            .unwrap();
        let comp_enum = doc
            .push_enum(
                SchemaType::OBJECT,
                vec![SchemaLiteral::object(vec![(
                    String::from("a"),
                    SchemaLiteral::Bool(true),
                )])],
            )
            .unwrap();
        let anc_sym = doc.intern("n");
        let target = doc.push_type(SchemaType::STRING).unwrap();
        let dyn_ref = doc
            .push_dyn_ref(
                SchemaType::ANY_JSON,
                DynRefSpec {
                    init_res: 0,
                    fallback: target,
                    anchor: anc_sym,
                    bookended: true,
                },
            )
            .unwrap();
        let res_root = doc
            .push_node(
                SchemaNode::new(NodeKind::TypeGuard, SchemaType::OBJECT, 0, 0)
                    .with_flags(node_flags::IS_RESOURCE_ROOT),
            )
            .unwrap();
        let uri_sym = doc.intern("urn:test");
        doc.resources.push(ResourceScope {
            base_uri: uri_sym,
            root_node: res_root,
            dynamic_anchors: vec![(anc_sym, target)],
        });
        doc.root = res_root;
        doc.compile().unwrap();

        for id in [str_nr, pp_obj, uniq_arr, comp_const, comp_enum] {
            assert_eq!(doc.node_tier(id), ExecTier::Tier2TapeVec);
        }
        assert_eq!(doc.node_tier(scalar_const), ExecTier::Tier1Stream);
        assert_eq!(
            (doc.node_tier(dyn_ref), doc.node_tier(res_root)),
            (ExecTier::Tier3Dynamic, ExecTier::Tier3Dynamic)
        );
    }

    #[test]
    fn ecma262_and_sql_similar_to_normalization() {
        for (raw, yes, no) in [
            ("^.$", &["a"][..], &["\n", "\r", "\u{2028}", "\u{2029}"][..]),
            (r"^\s$", &["\u{2028}", "\u{2029}"], &[]),
            ("^[a[b]$", &["["], &[]),
            ("^[a&&b]$", &["a", "&", "b"], &[]),
            ("^[a~~b]$", &["~"], &[]),
            (r"^\0$", &["\0"], &[]),
            ("^[]$", &[], &["a", ""]),
            ("^[^]$", &["\n", "x"], &[]),
        ] {
            let p = compile_pat(raw, RegexDialect::Ecma262, None);
            for s in yes {
                assert!(dfa_matches(&p, s), "{raw} should match {s:?}");
            }
            for s in no {
                assert!(!dfa_matches(&p, s), "{raw} should reject {s:?}");
            }
        }
        assert!(
            normalize_pattern("^[a--b]$", RegexDialect::Ecma262, None)
                .unwrap()
                .compile_automaton()
                .is_err()
        );

        let sim_dash = compile_pat("[a!-z]", RegexDialect::SqlSimilarTo, Some('!'));
        assert!(
            ["a", "-", "z"]
                .into_iter()
                .all(|s| dfa_matches(&sim_dash, s))
                && !dfa_matches(&sim_dash, "m")
        );
        let sim_ops = compile_pat(r"[a&&b~~c[d\e]", RegexDialect::SqlSimilarTo, None);
        for ch in ["a", "&", "b", "~", "c", "[", "d", "\\", "e"] {
            assert!(dfa_matches(&sim_ops, ch), "SIMILAR TO must match {ch:?}");
        }
    }

    #[test]
    fn intern_qname_indexed_dedup() {
        let mut doc = SchemaDoc::new(SchemaDialect::Xsd10);
        let ids: Vec<_> = (0..500)
            .map(|i| doc.intern_qname("urn:ns", &format!("e{i}")))
            .collect();
        assert_eq!(doc.qnames.len(), 500);
        for (i, &id) in ids.iter().enumerate() {
            assert_eq!(doc.intern_qname("urn:ns", &format!("e{i}")), id);
        }
        assert_eq!(doc.qnames.len(), 500);
    }

    #[test]
    fn merge_inspect_populates_shared_ref_siblings_and_self_recursive_prop() {
        let mut doc = SchemaDoc::new(SchemaDialect::JsonDraft202012);
        let shared = doc.push_type(SchemaType::STRING).unwrap();
        let ref_a = doc
            .push_node(SchemaNode::new(
                NodeKind::StaticRef,
                SchemaType::ANY,
                shared.0,
                0,
            ))
            .unwrap();
        let ref_b = doc
            .push_node(SchemaNode::new(
                NodeKind::StaticRef,
                SchemaType::ANY,
                shared.0,
                0,
            ))
            .unwrap();
        let root_slot = SchemaNodeId(doc.nodes.len() as u32);
        let ref_self = SchemaNodeId(root_slot.0 + 1);

        let ka = doc.intern("first");
        let kb = doc.intern("second");
        let knext = doc.intern("next");
        let root = doc
            .push_obj(
                SchemaType::OBJECT,
                ObjectSpec {
                    props: vec![
                        PropEntry {
                            name: ka,
                            schema: ref_a,
                        },
                        PropEntry {
                            name: kb,
                            schema: ref_b,
                        },
                        PropEntry {
                            name: knext,
                            schema: ref_self,
                        },
                    ],
                    ..ObjectSpec::default()
                },
            )
            .unwrap();
        assert_eq!(root, root_slot);
        let pushed_self = doc
            .push_node(SchemaNode::new(
                NodeKind::StaticRef,
                SchemaType::ANY,
                root.0,
                0,
            ))
            .unwrap();
        assert_eq!(pushed_self, ref_self);
        doc.root = root;
        doc.compile().unwrap();

        let info = doc.inspect_path(&[]).expect("root path info");
        assert_eq!(
            info.properties.get("first").map(|p| &p.types),
            Some(&vec![String::from("string")])
        );
        assert_eq!(
            info.properties.get("second").map(|p| &p.types),
            Some(&vec![String::from("string")])
        );
        assert_eq!(
            info.properties.get("next").map(|p| &p.types),
            Some(&vec![String::from("object")])
        );
    }
}
