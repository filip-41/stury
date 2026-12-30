//! Sub-quadratic semantic & columnar diff, RFC 6902 / lossless CST patch application, and
//! guarded semistructured 3-way CST merge (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

#[cfg(feature = "__columnar")]
mod columnar;
mod merge;
mod patch;
mod semantic;
mod tape;

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::{format, string::String, vec, vec::Vec};
use core::{cmp::Ordering, fmt};

use crate::model::columnar::hash::{
    MERSENNE_P, cmp_i64_f64, cmp_u64_f64, hash_bytes, mersenne_residue_f64, mersenne_residue_i64,
    mersenne_residue_u64, mix64,
};
use crate::model::cst::{driver::ValueSpec, helpers::canonical_decimal, layout::EditError};
use crate::model::write::{
    format_decimal128, write_f64_display_bytes, write_f64_json_bytes, write_i64_bytes,
    write_json_escaped_str_sink, write_u64_bytes,
};
use crate::model::{DocElemRoots, Node, NodeKind, NodeRole, TreeTape};

#[cfg(feature = "__columnar")]
pub use columnar::{
    ColumnarDiffOptions, ColumnarDiffResult, ColumnarRowChange, diff_batches,
    diff_batches_with_options,
};
pub use merge::{
    ConflictKind, ConflictStrategy, MergeConflict, MergeFavor, MergeOptions, MergeResult,
    merge_cst, merge_values,
};
#[cfg(feature = "__columnar")]
pub use patch::apply_patch_scalar;
pub use patch::{
    PatchOptions, apply_patch_cst, apply_patch_to_session, apply_patch_to_session_with_options,
    apply_patch_value, apply_patch_value_with_options,
};
#[cfg(feature = "__columnar")]
pub use semantic::diff_scalars;
pub use semantic::{diff_tapes, diff_to_json_patch, diff_values, parse_json_patch};

/// Default maximum container nesting depth for diff, patch, and merge traversals.
pub const DEFAULT_MAX_DEPTH: usize = 1024;
/// Default Myers edit-distance cutoff before switching to Patience/Histogram LCS.
const DEFAULT_MAX_MYERS_EDITS: usize = 128;
/// Golden-ratio mixing constant shared across diff hashing and seeding.
pub(crate) const GOLDEN_SEED: u64 = 0x9e37_79b9_7f4a_7c15;

/// Format-neutral owned semantic value used across [`DiffOp`], patching, and 3-way merge.
#[derive(Debug)]
pub enum DiffValue {
    /// Null literal.
    Null,
    /// Boolean literal.
    Bool(bool),
    /// Signed 64-bit integer.
    Int(i64),
    /// Unsigned 64-bit integer.
    UInt(u64),
    /// IEEE-754 64-bit floating-point number.
    Float(f64),
    /// Exact canonical decimal numeric literal (preserves precision beyond `i64`/`u64`/`f64`).
    Decimal(String),
    /// Days since Unix epoch (`1970-01-01`).
    Date32(i32),
    /// Lossless 64-bit timestamp preserving tick resolution unit and timezone ID.
    Timestamp64 {
        /// Ticks since Unix epoch in `unit`.
        ticks: i64,
        /// Interned timezone identifier (`0` = naive / no timezone).
        tz_id: u16,
        /// Tick resolution unit discriminant in `0..=3` matching `TimeUnit as u8`
        /// (`0` = second, `1` = millisecond, `2` = microsecond, `3` = nanosecond;
        /// values `>= 4` are clamped to `Nanosecond` in `to_scalar`).
        unit: u8,
    },
    /// Owned UTF-8 string.
    String(String),
    /// Owned raw binary byte sequence.
    Bytes(Vec<u8>),
    /// Ordered list of values.
    Array(Vec<DiffValue>),
    /// Ordered list of `(key, value)` object/mapping entries.
    Object(Vec<(String, DiffValue)>),
}

impl Clone for DiffValue {
    fn clone(&self) -> Self {
        map_tree_iter(
            self,
            0,
            None,
            || Ok::<_, core::convert::Infallible>(Self::Null),
            |v| {
                Ok(match v {
                    Self::Array(xs) => TreeStep::Arr(xs),
                    Self::Object(es) => TreeStep::Obj(es),
                    Self::Null => TreeStep::Scalar(Self::Null),
                    Self::Bool(b) => TreeStep::Scalar(Self::Bool(*b)),
                    Self::Int(i) => TreeStep::Scalar(Self::Int(*i)),
                    Self::UInt(u) => TreeStep::Scalar(Self::UInt(*u)),
                    Self::Float(f) => TreeStep::Scalar(Self::Float(*f)),
                    Self::Decimal(d) => TreeStep::Scalar(Self::Decimal(d.clone())),
                    Self::Date32(d) => TreeStep::Scalar(Self::Date32(*d)),
                    Self::Timestamp64 { ticks, tz_id, unit } => {
                        TreeStep::Scalar(Self::Timestamp64 {
                            ticks: *ticks,
                            tz_id: *tz_id,
                            unit: *unit,
                        })
                    }
                    Self::String(s) => TreeStep::Scalar(Self::String(s.clone())),
                    Self::Bytes(b) => TreeStep::Scalar(Self::Bytes(b.clone())),
                })
            },
            Clone::clone,
            Self::Array,
            Self::Object,
            || Self::Null,
        )
        .unwrap_or(Self::Null)
    }
}

impl Drop for DiffValue {
    fn drop(&mut self) {
        let mut stack = match self {
            Self::Array(xs) if !xs.is_empty() => core::mem::take(xs),
            Self::Object(es) if !es.is_empty() => {
                core::mem::take(es).into_iter().map(|(_, v)| v).collect()
            }
            _ => return,
        };
        while let Some(mut val) = stack.pop() {
            match &mut val {
                Self::Array(xs) => stack.append(xs),
                Self::Object(es) => stack.extend(es.drain(..).map(|(_, v)| v)),
                _ => {}
            }
        }
    }
}

impl PartialEq for DiffValue {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.semantically_eq(other)
    }
}

impl DiffValue {
    /// Returns `true` if this value is a primitive scalar (not `Array` or `Object`).
    #[inline]
    #[must_use]
    pub const fn is_scalar(&self) -> bool {
        !matches!(self, Self::Array(_) | Self::Object(_))
    }
    /// Returns a coarse structural kind tag for type-change detection.
    #[inline]
    #[must_use]
    pub const fn kind_tag(&self) -> u8 {
        match self {
            Self::Null => 0,
            Self::Bool(_) => 1,
            Self::Int(_) | Self::UInt(_) | Self::Float(_) | Self::Decimal(_) => 2,
            Self::String(_) => 3,
            Self::Bytes(_) => 4,
            Self::Array(_) => 5,
            Self::Object(_) => 6,
            Self::Date32(_) => 7,
            Self::Timestamp64 { .. } => 8,
        }
    }
    /// Materializes the subtree rooted at `idx` in a [`TreeTape`] into an owned [`DiffValue`].
    #[must_use]
    pub fn from_tape(tape: &TreeTape<'_>, idx: usize) -> Self {
        from_tape_depth(tape, idx, 0, DEFAULT_MAX_DEPTH).unwrap_or(Self::Null)
    }
    /// Materializes the subtree rooted at `idx` in a [`TreeTape`], returning
    /// [`DiffError::DepthExceeded`] when nesting exceeds `max_depth`.
    pub fn try_from_tape(
        tape: &TreeTape<'_>,
        idx: usize,
        max_depth: usize,
    ) -> Result<Self, DiffError> {
        from_tape_depth(tape, idx, 0, max_depth).map_err(|()| DiffError::DepthExceeded)
    }
    /// Converts this value into a CST [`ValueSpec`].
    pub fn to_value_spec(&self) -> Result<ValueSpec, PatchError> {
        to_value_spec_depth(self, 0, DEFAULT_MAX_DEPTH)
    }
    /// Converts a [`crate::model::columnar::ScalarValue`] into a [`DiffValue`].
    #[cfg(feature = "__columnar")]
    #[must_use]
    pub fn from_scalar(val: &crate::model::columnar::ScalarValue) -> Self {
        from_scalar_depth(val, 0, DEFAULT_MAX_DEPTH)
    }
    /// Converts a [`crate::model::columnar::ScalarValue`] into a [`DiffValue`], returning
    /// [`DiffError::DepthExceeded`] when nesting exceeds `max_depth`.
    #[cfg(feature = "__columnar")]
    pub fn try_from_scalar(
        val: &crate::model::columnar::ScalarValue,
        max_depth: usize,
    ) -> Result<Self, DiffError> {
        from_scalar_depth_checked(val, 0, max_depth).map_err(|()| DiffError::DepthExceeded)
    }
    /// Converts this [`DiffValue`] into a [`crate::model::columnar::ScalarValue`].
    #[cfg(feature = "__columnar")]
    #[must_use]
    pub fn to_scalar(&self) -> crate::model::columnar::ScalarValue {
        to_scalar_depth(self, 0, DEFAULT_MAX_DEPTH)
    }
    /// Semantic equality across numeric encodings, `-0.0 == +0.0`, canonical `NaN == NaN`,
    /// and last-key-wins order-insensitive object comparison.
    #[must_use]
    pub fn semantically_eq(&self, other: &Self) -> bool {
        semantically_eq_iter(self, other)
    }
    /// Computes a deterministic seeded 64-bit content hash consistent with [`Self::semantically_eq`].
    #[must_use]
    pub fn content_hash(&self, seed: u64) -> u64 {
        content_hash_depth(self, seed, 0)
    }
    #[must_use]
    pub(crate) fn to_display_json(&self) -> String {
        let mut out = Vec::new();
        let _ = write_diff_value_fmt(self, &mut out, 0, false);
        String::from_utf8(out).unwrap_or_default()
    }
    pub(crate) fn to_key_string(&self) -> String {
        match self {
            Self::String(s) => s.clone(),
            other => other.to_display_json(),
        }
    }
    /// Looks up an object field by key name (last occurrence wins if duplicates exist).
    #[must_use]
    pub fn get_field(&self, key: &str) -> Option<&Self> {
        match self {
            Self::Object(es) => es.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    pub(crate) fn get_path(&self, segs: &[String], path: &str) -> Result<&Self, PatchError> {
        let mut cur = self;
        for seg in segs {
            cur = match cur {
                Self::Object(_) => cur
                    .get_field(seg)
                    .ok_or_else(|| PatchError::NotFound { path: path.into() })?,
                Self::Array(xs) => parse_rfc6901_index(seg)
                    .and_then(|i| xs.get(i))
                    .ok_or_else(|| PatchError::IndexOutOfBounds { path: path.into() })?,
                _ => return Err(PatchError::NotFound { path: path.into() }),
            };
        }
        Ok(cur)
    }
}

/// Single structural diff or RFC 6902 JSON Patch operation.
#[derive(Debug, Clone, PartialEq)]
pub enum DiffOp {
    /// Adds a value at RFC 6901 JSON Pointer `path`.
    Add {
        /// Destination pointer.
        path: String,
        /// Value to insert.
        value: DiffValue,
    },
    /// Removes the value at RFC 6901 JSON Pointer `path`.
    Remove {
        /// Target pointer.
        path: String,
    },
    /// Replaces the existing value at RFC 6901 JSON Pointer `path`.
    Replace {
        /// Target pointer.
        path: String,
        /// Previous value when known.
        old_value: Option<DiffValue>,
        /// Replacement value.
        value: DiffValue,
    },
    /// Moves a value from RFC 6901 pointer `from` to `path`.
    Move {
        /// Source pointer.
        from: String,
        /// Destination pointer.
        path: String,
    },
    /// Copies the value at RFC 6901 pointer `from` to `path`.
    Copy {
        /// Source pointer.
        from: String,
        /// Destination pointer.
        path: String,
    },
    /// Asserts that the value at RFC 6901 pointer `path` equals `value`.
    Test {
        /// Target pointer.
        path: String,
        /// Expected value.
        value: DiffValue,
    },
}

impl DiffOp {
    #[inline]
    pub(crate) fn path(&self) -> &str {
        match self {
            Self::Add { path, .. }
            | Self::Remove { path }
            | Self::Replace { path, .. }
            | Self::Move { path, .. }
            | Self::Copy { path, .. }
            | Self::Test { path, .. } => path,
        }
    }
}

/// Options controlling semantic and cross-format [`diff_tapes`] / [`diff_values`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffOptions<'a> {
    /// Optional primary-key field name for `O(N)` object-array matching.
    pub array_key: Option<&'a str>,
    /// Enable content-hash move detection.
    pub detect_moves: bool,
    /// Maximum Myers edit distance before falling back to Patience/Histogram LCS.
    pub max_myers_edits: usize,
    /// Maximum container nesting depth.
    pub max_depth: usize,
    /// Seed for content hashing (`0` uses a deterministic built-in seed).
    pub seed: u64,
    /// Optional upper bound on emitted operations.
    pub max_ops: Option<usize>,
    /// Populate [`DiffOp::Replace::old_value`] (set `false` to skip materializing old values).
    pub include_old_values: bool,
    /// Paths to skip during diffing (RFC 6901 JSON Pointers, dot paths, or `*`/`**` wildcards).
    pub ignore_paths: Vec<String>,
}

impl Default for DiffOptions<'_> {
    #[inline]
    fn default() -> Self {
        Self {
            array_key: None,
            detect_moves: true,
            max_myers_edits: DEFAULT_MAX_MYERS_EDITS,
            max_depth: DEFAULT_MAX_DEPTH,
            seed: 0,
            max_ops: None,
            include_old_values: true,
            ignore_paths: Vec::new(),
        }
    }
}

/// Error returned by semantic or columnar diff operations.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum DiffError {
    /// Document nesting exceeded [`DiffOptions::max_depth`].
    DepthExceeded,
    /// Value cannot be serialized into strict RFC 6902 JSON.
    UnspellableValue(&'static str),
    /// Invalid key column index or mismatched schema in columnar diff.
    InvalidColumn {
        /// Human-readable explanation.
        message: String,
    },
    /// Duplicate primary key encountered when uniqueness is strictly enforced.
    DuplicateKey {
        /// Row index where the duplicate key was observed.
        row: usize,
    },
}

impl fmt::Display for DiffError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::DepthExceeded => f.write_str("maximum diff nesting depth exceeded"),
            Self::UnspellableValue(m) => write!(f, "value cannot be serialized to JSON: {m}"),
            Self::InvalidColumn { message } => write!(f, "invalid columnar diff schema: {message}"),
            Self::DuplicateKey { row } => write!(f, "duplicate primary key at row {row}"),
        }
    }
}
impl core::error::Error for DiffError {}

/// Error returned by RFC 6902 / lossless CST patch application or patch parsing.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum PatchError {
    /// Malformed RFC 6901 JSON Pointer syntax.
    InvalidPointer {
        /// Offending pointer string.
        pointer: String,
    },
    /// Malformed RFC 6902 JSON Patch input.
    InvalidPatchJson {
        /// Diagnostic description.
        message: String,
    },
    /// Target path, member, or array index does not exist.
    NotFound {
        /// Target pointer.
        path: String,
    },
    /// Invalid operation target.
    InvalidTarget {
        /// Target pointer.
        path: String,
        /// Explanation.
        reason: &'static str,
    },
    /// Array index is out of bounds or invalid.
    IndexOutOfBounds {
        /// Target pointer.
        path: String,
    },
    /// RFC 6902 `test` operation failed.
    TestFailed {
        /// Target pointer.
        path: String,
    },
    /// Value cannot be converted into the target CST format.
    UnspellableValue(&'static str),
    /// Nesting depth exceeded during patch conversion or application.
    DepthExceeded,
    /// Cumulative node/memory budget exceeded.
    BudgetExceeded,
    /// Underlying lossless CST [`EditError`].
    CstEdit(EditError),
}

impl From<EditError> for PatchError {
    #[inline]
    fn from(err: EditError) -> Self {
        Self::CstEdit(err)
    }
}
impl fmt::Display for PatchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPointer { pointer } => write!(f, "invalid JSON Pointer: {pointer:?}"),
            Self::InvalidPatchJson { message } => write!(f, "invalid JSON Patch: {message}"),
            Self::NotFound { path } => write!(f, "patch target not found: {path:?}"),
            Self::InvalidTarget { path, reason } => {
                write!(f, "invalid patch target {path:?}: {reason}")
            }
            Self::IndexOutOfBounds { path } => write!(f, "array index out of bounds at {path:?}"),
            Self::TestFailed { path } => write!(f, "RFC 6902 test operation failed at {path:?}"),
            Self::UnspellableValue(m) => write!(f, "unspellable patch value: {m}"),
            Self::DepthExceeded => f.write_str("maximum patch nesting depth exceeded"),
            Self::BudgetExceeded => f.write_str("patch node budget exceeded"),
            Self::CstEdit(e) => write!(f, "CST edit failed during patch application: {e}"),
        }
    }
}
impl core::error::Error for PatchError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::CstEdit(e) => Some(e),
            _ => None,
        }
    }
}

/// Error returned by guarded 3-way CST merge operations.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum MergeError {
    /// Duplicate object/mapping key detected by the duplicate-key safety guard.
    DuplicateKey {
        /// Revision where the duplicate was found.
        revision: &'static str,
        /// Container pointer.
        path: String,
        /// Duplicate normalized key name.
        key: String,
    },
    /// YAML anchor, alias, or merge-key (`<<`) safety guard refused silent unsharing.
    YamlAnchorGuard {
        /// Affected pointer.
        path: String,
        /// Reason explaining the refusal.
        reason: &'static str,
    },
    /// Nesting depth exceeded [`MergeOptions::max_depth`].
    DepthExceeded,
    /// Patch lowering failure while applying merged edits onto the CST.
    Patch(PatchError),
    /// Underlying lossless CST [`EditError`].
    CstEdit(EditError),
}

impl From<EditError> for MergeError {
    #[inline]
    fn from(err: EditError) -> Self {
        Self::CstEdit(err)
    }
}
impl From<PatchError> for MergeError {
    #[inline]
    fn from(err: PatchError) -> Self {
        match err {
            PatchError::CstEdit(EditError::AliasUnshare) => Self::YamlAnchorGuard {
                path: String::new(),
                reason: "merge mutation would unshare a YAML alias or anchor",
            },
            other => Self::Patch(other),
        }
    }
}
impl fmt::Display for MergeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::DuplicateKey {
                revision,
                path,
                key,
            } => write!(
                f,
                "duplicate-key guard refused merge: duplicate key {key:?} at {path:?} in {revision}"
            ),
            Self::YamlAnchorGuard { path, reason } => {
                write!(f, "YAML anchor guard refused merge at {path:?}: {reason}")
            }
            Self::DepthExceeded => f.write_str("maximum merge nesting depth exceeded"),
            Self::Patch(e) => write!(f, "merge patch error: {e}"),
            Self::CstEdit(e) => write!(f, "merge CST edit error: {e}"),
        }
    }
}
impl core::error::Error for MergeError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Patch(e) => Some(e),
            Self::CstEdit(e) => Some(e),
            _ => None,
        }
    }
}

// Shared O(1) open-addressing hash table & primary-key index

const EMPTY_SLOT: u32 = u32::MAX;

/// Flat open-addressing hash table supporting unique lookups and `O(1)` FIFO duplicate chaining.
pub(crate) struct IndexTable {
    mask: usize,
    slots: Vec<(u64, u32)>,
    queue: Vec<(u32, u32)>,
    next: Vec<u32>,
}

impl IndexTable {
    pub(crate) fn new(expected_keys: usize, fifo_cap: usize) -> Self {
        let cap = expected_keys
            .saturating_mul(2)
            .max(16)
            .checked_next_power_of_two()
            .unwrap_or(1usize << (usize::BITS - 1));
        Self {
            mask: cap - 1,
            slots: vec![(0, EMPTY_SLOT); cap],
            queue: vec![(EMPTY_SLOT, EMPTY_SLOT); if fifo_cap > 0 { cap } else { 0 }],
            next: vec![EMPTY_SLOT; fifo_cap],
        }
    }
    #[inline]
    fn probe(&self, hash: u64, mut eq: impl FnMut(usize) -> bool) -> (usize, bool) {
        let mut s = (hash as usize) & self.mask;
        loop {
            let (sh, rep) = self.slots[s];
            if rep == EMPTY_SLOT || (sh == hash && eq(rep as usize)) {
                return (s, rep != EMPTY_SLOT);
            }
            s = (s + 1) & self.mask;
        }
    }
    pub(crate) fn insert_unique(
        &mut self,
        idx: usize,
        h: u64,
        eq: impl FnMut(usize) -> bool,
    ) -> bool {
        let (s, found) = self.probe(h, eq);
        if !found {
            self.slots[s] = (h, idx as u32);
        }
        !found
    }
    pub(crate) fn insert_fifo(
        &mut self,
        idx: usize,
        h: u64,
        eq: impl FnMut(usize) -> bool,
    ) -> bool {
        let (id, (s, found)) = (idx as u32, self.probe(h, eq));
        if !found {
            (self.slots[s], self.queue[s]) = ((h, id), (id, id));
        } else {
            (self.next[self.queue[s].1 as usize], self.queue[s].1) = (id, id);
        }
        !found
    }
    pub(crate) fn get(&self, h: u64, eq: impl FnMut(usize) -> bool) -> Option<usize> {
        let (s, found) = self.probe(h, eq);
        found.then(|| self.slots[s].1 as usize)
    }
    pub(crate) fn pop_fifo(&mut self, h: u64, eq: impl FnMut(usize) -> bool) -> Option<usize> {
        let (s, found) = self.probe(h, eq);
        let head = found
            .then(|| self.queue[s].0)
            .filter(|&x| x != EMPTY_SLOT)?;
        self.queue[s].0 = self.next[head as usize];
        Some(head as usize)
    }
}

/// `O(N)` unique scalar primary-key index over object arrays, shared by diff & 3-way merge.
pub(crate) struct KeyedIndex<K> {
    pub(crate) keys: Vec<(K, u64)>,
    table: IndexTable,
}

impl<K: Copy> KeyedIndex<K> {
    pub(crate) fn build_with<'a, T>(
        items: &'a [T],
        mut key_of: impl FnMut(&'a T) -> Option<(K, u64)>,
        mut eq: impl FnMut(K, K) -> bool,
    ) -> Option<Self> {
        let (mut keys, mut table) = (
            Vec::<(K, u64)>::with_capacity(items.len()),
            IndexTable::new(items.len(), 0),
        );
        for (idx, item) in items.iter().enumerate() {
            let (kv, h) = key_of(item)?;
            if !table.insert_unique(idx, h, |p| eq(keys[p].0, kv)) {
                return None;
            }
            keys.push((kv, h));
        }
        Some(Self { keys, table })
    }
    #[inline]
    pub(crate) fn find_with(&self, hash: u64, mut eq: impl FnMut(K) -> bool) -> Option<usize> {
        self.table.get(hash, |p| eq(self.keys[p].0))
    }
}

// RFC 6901 JSON Pointer utilities

#[inline]
#[must_use]
fn encode_pointer<S: AsRef<str>>(segments: &[S]) -> String {
    crate::model::pointer::encode(segments)
}

#[inline]
#[must_use]
fn join_pointer(parent: &str, seg: &str) -> String {
    crate::model::pointer::join(parent, seg)
}

fn decode_pointer(pointer: &str) -> Result<Vec<String>, PatchError> {
    crate::model::pointer::parse_segments(pointer).ok_or_else(|| PatchError::InvalidPointer {
        pointer: pointer.into(),
    })
}

pub(crate) use crate::model::cst::driver::parse_canonical_index as parse_rfc6901_index;

// Canonical numeric equality, iterative semantic equality, and content hashing

pub(crate) const HASH_TAG_NULL: u64 = 0x1111_2222_3333_4444;
pub(crate) const HASH_TAG_BOOL: u64 = 0x2222_3333_4444_5555;
pub(crate) const HASH_TAG_NUM: u64 = 0x3333_4444_5555_6666;
const HASH_TAG_NAN: u64 = 0x4444_5555_6666_7777;
const HASH_TAG_POS_INF: u64 = 0x5555_6666_7777_8888;
const HASH_TAG_NEG_INF: u64 = 0x6666_7777_8888_9999;
pub(crate) const HASH_TAG_STR: u64 = 0x7777_8888_9999_aaaa;
const HASH_TAG_BYTES: u64 = 0x8888_9999_aaaa_bbbb;
pub(crate) const HASH_TAG_ARR: u64 = 0x9999_aaaa_bbbb_cccc;
pub(crate) const HASH_TAG_OBJ: u64 = 0xaaaa_bbbb_cccc_dddd;
const HASH_TAG_DATE32: u64 = 0xbbbb_cccc_dddd_eeee;
const HASH_TAG_TIMESTAMP64: u64 = 0xcccc_dddd_eeee_ffff;

const INV_10_MOD_P: u64 = MERSENNE_P - (MERSENNE_P - 1) / 10;

#[inline]
const fn mersenne_mul_p(a: u64, b: u64) -> u64 {
    let prod = (a as u128) * (b as u128);
    let r = ((prod as u64) & MERSENNE_P) + ((prod >> 61) as u64);
    if r >= MERSENNE_P { r - MERSENNE_P } else { r }
}

const fn mersenne_pow_p(mut base: u64, mut exp: u64) -> u64 {
    let mut acc = 1u64;
    while exp > 0 {
        if (exp & 1) != 0 {
            acc = mersenne_mul_p(acc, base);
        }
        base = mersenne_mul_p(base, base);
        exp >>= 1;
    }
    acc
}

fn mersenne_residue_decimal(raw: &[u8]) -> Option<u64> {
    let (neg, digits, exp) = canonical_decimal(raw)?;
    if digits.is_empty() {
        return Some(0);
    }
    let mut r = 0u64;
    for &d in &digits {
        r = mersenne_mul_p(r, 10) + u64::from(d - b'0');
        if r >= MERSENNE_P {
            r -= MERSENNE_P;
        }
    }
    let exp_mod = (exp.unsigned_abs() % u128::from(MERSENNE_P - 1)) as u64;
    let factor = if exp >= 0 {
        mersenne_pow_p(10, exp_mod)
    } else {
        mersenne_pow_p(INV_10_MOD_P, exp_mod)
    };
    let scaled = mersenne_mul_p(r, factor);
    Some(if neg && scaled != 0 {
        MERSENNE_P - scaled
    } else {
        scaled
    })
}

fn decimal_big_mul(digits_rev: &mut Vec<u8>, mul: u32) {
    let mut carry = 0u64;
    for d in digits_rev.iter_mut() {
        let v = u64::from(*d) * u64::from(mul) + carry;
        *d = (v % 10) as u8;
        carry = v / 10;
    }
    while carry > 0 {
        digits_rev.push((carry % 10) as u8);
        carry /= 10;
    }
}

fn f64_to_canonical_decimal(f: f64) -> Option<(bool, Vec<u8>, i128)> {
    if !f.is_finite() {
        return None;
    }
    if f == 0.0 {
        return Some((false, Vec::new(), 0));
    }
    let bits = f.to_bits();
    let neg = (bits >> 63) != 0;
    let abs = bits & 0x7fff_ffff_ffff_ffff;
    let exp_raw = ((abs >> 52) & 0x7ff) as i32;
    let frac = abs & ((1u64 << 52) - 1);
    let (mut mant, mut exp2) = if exp_raw == 0 {
        (frac, -1074i32)
    } else {
        ((1u64 << 52) | frac, exp_raw - 1075)
    };
    let tz = mant.trailing_zeros();
    mant >>= tz;
    exp2 += tz as i32;
    let mut rev = Vec::with_capacity(64);
    while mant > 0 {
        rev.push((mant % 10) as u8);
        mant /= 10;
    }
    let mut exp10 = if exp2 >= 0 {
        let mut rem = exp2 as u32;
        while rem >= 29 {
            decimal_big_mul(&mut rev, 1u32 << 29);
            rem -= 29;
        }
        if rem > 0 {
            decimal_big_mul(&mut rev, 1u32 << rem);
        }
        0i128
    } else {
        let mut rem = (-exp2) as u32;
        const POW5_13: u32 = 1_220_703_125;
        while rem >= 13 {
            decimal_big_mul(&mut rev, POW5_13);
            rem -= 13;
        }
        if rem > 0 {
            decimal_big_mul(&mut rev, 5u32.pow(rem));
        }
        i128::from(exp2)
    };
    let start = rev.iter().position(|&d| d != 0).unwrap_or(0);
    exp10 += start as i128;
    let digits: Vec<u8> = rev[start..].iter().rev().map(|&d| d + b'0').collect();
    if digits.is_empty() {
        return Some((false, Vec::new(), 0));
    }
    Some((neg, digits, exp10))
}

fn eq_decimal_decimal(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    matches!(
        (canonical_decimal(a.as_bytes()), canonical_decimal(b.as_bytes())),
        (Some(ca), Some(cb)) if ca == cb
    )
}

fn eq_decimal_i64(a: &str, b: i64) -> bool {
    let mut out = Vec::with_capacity(24);
    write_i64_bytes(b, &mut out);
    matches!(
        (canonical_decimal(a.as_bytes()), canonical_decimal(&out)),
        (Some(ca), Some(cb)) if ca == cb
    )
}

fn eq_decimal_u64(a: &str, b: u64) -> bool {
    let mut out = Vec::with_capacity(24);
    write_u64_bytes(b, &mut out);
    matches!(
        (canonical_decimal(a.as_bytes()), canonical_decimal(&out)),
        (Some(ca), Some(cb)) if ca == cb
    )
}

fn f64_shortest_canonical_decimal(f: f64) -> Option<(bool, Vec<u8>, i128)> {
    if !f.is_finite() {
        return None;
    }
    if f == 0.0 {
        return Some((false, Vec::new(), 0));
    }
    let mut buf = Vec::with_capacity(32);
    write_f64_json_bytes(f, &mut buf);
    canonical_decimal(&buf)
}

fn eq_decimal_f64(a: &str, f: f64) -> bool {
    if !f.is_finite() {
        return false;
    }
    let Some(ca) = canonical_decimal(a.as_bytes()) else {
        return false;
    };
    if f == 0.0 {
        return ca.1.is_empty();
    }
    if ca.1.is_empty() || ca.0 != f.is_sign_negative() {
        return false;
    }
    let Some(cb) = f64_to_canonical_decimal(f) else {
        return false;
    };
    ca == cb
}

fn format_canonical_decimal(neg: bool, digits: &[u8], exp: i128) -> String {
    if digits.is_empty() {
        return String::from("0");
    }
    let mut out = String::with_capacity(digits.len() + 24);
    if neg {
        out.push('-');
    }
    if exp == 0 {
        for &d in digits {
            out.push(d as char);
        }
    } else if exp > 0 && exp <= 20 && digits.len().saturating_add(exp as usize) <= 40 {
        for &d in digits {
            out.push(d as char);
        }
        for _ in 0..exp {
            out.push('0');
        }
    } else if (-20..0).contains(&exp) && (-exp) as usize <= digits.len() + 6 {
        let sc = (-exp) as usize;
        if digits.len() <= sc {
            out.push_str("0.");
            for _ in 0..(sc - digits.len()) {
                out.push('0');
            }
            for &d in digits {
                out.push(d as char);
            }
        } else {
            let split = digits.len() - sc;
            for &d in &digits[..split] {
                out.push(d as char);
            }
            out.push('.');
            for &d in &digits[split..] {
                out.push(d as char);
            }
        }
    } else if let Some(sci_exp) = exp.checked_add((digits.len() - 1) as i128) {
        // Scientific notation: d.ddde±E
        out.push(digits[0] as char);
        if digits.len() > 1 {
            out.push('.');
            for &d in &digits[1..] {
                out.push(d as char);
            }
        }
        out.push('e');
        if sci_exp >= 0 {
            out.push('+');
        }
        let _ = core::fmt::Write::write_fmt(&mut out, format_args!("{sci_exp}"));
    } else {
        // `exp + (digits.len() - 1)` exceeds `i128::MAX`: emit mantissa + raw exponent safely.
        for &d in digits {
            out.push(d as char);
        }
        out.push('e');
        if exp >= 0 {
            out.push('+');
        }
        let _ = core::fmt::Write::write_fmt(&mut out, format_args!("{exp}"));
    }
    out
}

#[inline]
pub(crate) fn eq_f64_canonical(a: f64, b: f64) -> bool {
    (a == b) || (a.is_nan() && b.is_nan())
}

fn content_hash_depth(val: &DiffValue, seed: u64, depth: usize) -> u64 {
    enum Frame<'a> {
        Arr(&'a [DiffValue], usize, u64),
        Obj(Vec<(u64, &'a DiffValue)>, usize, u64),
    }

    #[inline]
    fn hash_scalar(v: &DiffValue, seed: u64) -> Option<u64> {
        Some(match v {
            DiffValue::Null => mix64(seed ^ HASH_TAG_NULL),
            DiffValue::Bool(b) => mix64(u64::from(*b) ^ seed ^ HASH_TAG_BOOL),
            DiffValue::Int(i) => mix64(mersenne_residue_i64(*i) ^ seed ^ HASH_TAG_NUM),
            DiffValue::UInt(u) => mix64(mersenne_residue_u64(*u) ^ seed ^ HASH_TAG_NUM),
            DiffValue::Float(f) => match mersenne_residue_f64(*f) {
                Some(r) => mix64(r ^ seed ^ HASH_TAG_NUM),
                None if f.is_nan() => mix64(seed ^ HASH_TAG_NAN),
                None if f.is_sign_negative() => mix64(seed ^ HASH_TAG_NEG_INF),
                None => mix64(seed ^ HASH_TAG_POS_INF),
            },
            DiffValue::Decimal(d) => match mersenne_residue_decimal(d.as_bytes()) {
                Some(r) => mix64(r ^ seed ^ HASH_TAG_NUM),
                None => mix64(hash_bytes(d.as_bytes(), seed) ^ HASH_TAG_NUM),
            },
            DiffValue::Date32(d) => mix64((*d as i64 as u64) ^ seed ^ HASH_TAG_DATE32),
            DiffValue::Timestamp64 { ticks, tz_id, unit } => mix64(
                mix64((*ticks as u64) ^ seed)
                    ^ (u64::from(*tz_id) << 8)
                    ^ u64::from(*unit)
                    ^ HASH_TAG_TIMESTAMP64,
            ),
            DiffValue::String(s) => mix64(hash_bytes(s.as_bytes(), seed) ^ HASH_TAG_STR),
            DiffValue::Bytes(b) => mix64(hash_bytes(b.as_slice(), seed) ^ HASH_TAG_BYTES),
            DiffValue::Array(_) | DiffValue::Object(_) => return None,
        })
    }

    let (mut stack, mut next, mut done) = (Vec::<Frame<'_>>::new(), Some(val), None::<u64>);
    loop {
        if let Some(cur) = next.take() {
            if depth + stack.len() >= DEFAULT_MAX_DEPTH {
                done = Some(mix64(seed ^ HASH_TAG_NULL));
            } else if let Some(h) = hash_scalar(cur, seed) {
                done = Some(h);
            } else if let DiffValue::Array(xs) = cur {
                stack.push(Frame::Arr(
                    xs,
                    0,
                    mix64(seed ^ HASH_TAG_ARR ^ (xs.len() as u64)),
                ));
            } else if let DiffValue::Object(es) = cur {
                let mut seen = (es.len() > 8).then(BTreeSet::new);
                let mut entries = Vec::with_capacity(es.len());
                for (ri, (k, v)) in es.iter().rev().enumerate() {
                    if seen.as_mut().map_or_else(
                        || !es[es.len() - ri..].iter().any(|(k2, _)| k2 == k),
                        |s| s.insert(k.as_str()),
                    ) {
                        entries.push((hash_bytes(k.as_bytes(), seed), v));
                    }
                }
                stack.push(Frame::Obj(entries, 0, 0));
            }
            continue;
        }
        let child_depth = depth + stack.len();
        let mut vh = done.take();
        match stack.last_mut() {
            None => return vh.unwrap_or_else(|| mix64(seed ^ HASH_TAG_NULL)),
            Some(Frame::Arr(items, idx, acc)) => loop {
                if let Some(h) = vh.take() {
                    *acc =
                        mix64(acc.wrapping_add(h ^ ((*idx - 1) as u64).wrapping_mul(GOLDEN_SEED)));
                }
                if *idx >= items.len() {
                    done = Some(*acc);
                    stack.pop();
                    break;
                }
                let cur = &items[*idx];
                *idx += 1;
                if child_depth >= DEFAULT_MAX_DEPTH {
                    vh = Some(mix64(seed ^ HASH_TAG_NULL));
                } else if let Some(h) = hash_scalar(cur, seed) {
                    vh = Some(h);
                } else {
                    next = Some(cur);
                    break;
                }
            },
            Some(Frame::Obj(entries, idx, sum)) => loop {
                if let Some(h) = vh.take() {
                    *sum = sum.wrapping_add(mix64(entries[*idx - 1].0 ^ mix64(h)));
                }
                if *idx >= entries.len() {
                    done = Some(mix64(
                        mix64(seed ^ HASH_TAG_OBJ ^ (entries.len() as u64)).wrapping_add(*sum),
                    ));
                    stack.pop();
                    break;
                }
                let v = entries[*idx].1;
                *idx += 1;
                if child_depth >= DEFAULT_MAX_DEPTH {
                    vh = Some(mix64(seed ^ HASH_TAG_NULL));
                } else if let Some(h) = hash_scalar(v, seed) {
                    vh = Some(h);
                } else {
                    next = Some(v);
                    break;
                }
            },
        }
    }
}

fn semantically_eq_iter(a: &DiffValue, b: &DiffValue) -> bool {
    let mut stack = vec![(a, b)];
    while let Some((lhs, rhs)) = stack.pop() {
        match (lhs, rhs) {
            (DiffValue::Null, DiffValue::Null) => {}
            (DiffValue::Bool(x), DiffValue::Bool(y)) if x == y => {}
            (DiffValue::Int(x), DiffValue::Int(y)) if x == y => {}
            (DiffValue::UInt(x), DiffValue::UInt(y)) if x == y => {}
            (DiffValue::Int(x), DiffValue::UInt(y)) | (DiffValue::UInt(y), DiffValue::Int(x))
                if *x >= 0 && (*x as u64) == *y => {}
            (DiffValue::Int(x), DiffValue::Float(y)) | (DiffValue::Float(y), DiffValue::Int(x))
                if cmp_i64_f64(*x, *y) == Some(Ordering::Equal) => {}
            (DiffValue::UInt(x), DiffValue::Float(y))
            | (DiffValue::Float(y), DiffValue::UInt(x))
                if cmp_u64_f64(*x, *y) == Some(Ordering::Equal) => {}
            (DiffValue::Float(x), DiffValue::Float(y)) if eq_f64_canonical(*x, *y) => {}
            (DiffValue::Decimal(x), DiffValue::Decimal(y)) if eq_decimal_decimal(x, y) => {}
            (DiffValue::Decimal(x), DiffValue::Int(y))
            | (DiffValue::Int(y), DiffValue::Decimal(x))
                if eq_decimal_i64(x, *y) => {}
            (DiffValue::Decimal(x), DiffValue::UInt(y))
            | (DiffValue::UInt(y), DiffValue::Decimal(x))
                if eq_decimal_u64(x, *y) => {}
            (DiffValue::Decimal(x), DiffValue::Float(y))
            | (DiffValue::Float(y), DiffValue::Decimal(x))
                if eq_decimal_f64(x, *y) => {}
            (DiffValue::Date32(x), DiffValue::Date32(y)) if x == y => {}
            (
                DiffValue::Timestamp64 {
                    ticks: tx,
                    tz_id: zx,
                    unit: ux,
                },
                DiffValue::Timestamp64 {
                    ticks: ty,
                    tz_id: zy,
                    unit: uy,
                },
            ) if tx == ty && zx == zy && ux == uy => {}
            (DiffValue::String(x), DiffValue::String(y)) if x == y => {}
            (DiffValue::Bytes(x), DiffValue::Bytes(y)) if x == y => {}
            (DiffValue::Array(xs), DiffValue::Array(ys)) if xs.len() == ys.len() => {
                stack.extend(xs.iter().zip(ys))
            }
            (DiffValue::Object(xs), DiffValue::Object(ys)) => {
                if xs.len() == ys.len()
                    && xs.len() <= 8
                    && xs.iter().zip(ys).all(|((kx, _), (ky, _))| kx == ky)
                    && (1..xs.len()).all(|i| !xs[..i].iter().any(|(k, _)| k == &xs[i].0))
                {
                    stack.extend(xs.iter().zip(ys).map(|((_, vx), (_, vy))| (vx, vy)));
                    continue;
                }
                let mx: BTreeMap<_, _> = xs.iter().map(|(k, v)| (k.as_str(), v)).collect();
                let my: BTreeMap<_, _> = ys.iter().map(|(k, v)| (k.as_str(), v)).collect();
                if mx.len() != my.len() {
                    return false;
                }
                for (k, vx) in mx {
                    let Some(&vy) = my.get(k) else { return false };
                    stack.push((vx, vy));
                }
            }
            _ => return false,
        }
    }
    true
}

// TreeTape / ValueSpec / ScalarValue conversions

#[inline]
fn raw_node_str(tape: &TreeTape<'_>, n: Node) -> String {
    tape.raw_bytes(n)
        .map(|b| String::from_utf8_lossy(b).into_owned())
        .unwrap_or_default()
}
#[inline]
fn elem_tag(tape: &TreeTape<'_>, idx: usize) -> String {
    tape.nodes()
        .get(idx + 1)
        .map(|&tn| raw_node_str(tape, tn))
        .unwrap_or_default()
}

fn parse_tape_number(raw: &[u8]) -> Option<DiffValue> {
    let s = core::str::from_utf8(raw).ok()?;
    if let Ok(i) = s.parse::<i64>() {
        return Some(DiffValue::Int(i));
    }
    if let Ok(u) = s.parse::<u64>() {
        return Some(DiffValue::UInt(u));
    }
    if let Some((neg, digits, exp)) = canonical_decimal(raw) {
        if digits.is_empty() {
            return Some(DiffValue::Int(0));
        }
        if exp >= 0
            && (digits.len() as i128).saturating_add(exp) <= 20
            && let Some(acc) = 10u128.checked_pow(exp as u32).and_then(|p| {
                digits
                    .iter()
                    .fold(0u128, |a, &d| a * 10 + u128::from(d - b'0'))
                    .checked_mul(p)
            })
        {
            let sv = if neg {
                (acc as i128).wrapping_neg()
            } else {
                acc as i128
            };
            if let Ok(i) = i64::try_from(sv) {
                return Some(DiffValue::Int(i));
            }
            if !neg && let Ok(u) = u64::try_from(acc) {
                return Some(DiffValue::UInt(u));
            }
        }
        // Keep ordinary shortest round-trip floats as Float; reserve Decimal for precision loss,
        // overflow, exact integer literals outside i64/u64, and `exp > 22` (`1e23+` cannot be
        // exact in IEEE-754 f64 because 5^23 > 2^53).
        let is_plain_int = !s.as_bytes().iter().any(|b| matches!(b, b'.' | b'e' | b'E'));
        if !is_plain_int
            && exp <= 22
            && let Ok(f) = s.parse::<f64>()
            && f.is_finite()
            && {
                let canon = if exp >= 0 {
                    f64_to_canonical_decimal(f)
                } else {
                    f64_shortest_canonical_decimal(f)
                };
                canon.is_some_and(|(fn_, fd, fe)| fn_ == neg && fd == digits && fe == exp)
            }
        {
            return Some(DiffValue::Float(f));
        }
        return Some(DiffValue::Decimal(format_canonical_decimal(
            neg, &digits, exp,
        )));
    }
    s.parse::<f64>().ok().map(DiffValue::Float)
}

#[inline]
fn scalar_from_tape(tape: &TreeTape<'_>, n: Node, buf: &mut Vec<u8>) -> Option<DiffValue> {
    Some(match n.kind() {
        Some(NodeKind::False | NodeKind::True) => DiffValue::Bool(n.kind() == Some(NodeKind::True)),
        Some(NodeKind::Int) => DiffValue::Int(n.lo() as i64),
        Some(NodeKind::Timestamp64) => DiffValue::Timestamp64 {
            ticks: n.lo() as i64,
            tz_id: (n.n() & 0xFFFF) as u16,
            unit: ((n.n() >> 16) & 3) as u8,
        },
        Some(NodeKind::Date32) => DiffValue::Date32(n.lo() as i32),
        Some(NodeKind::Uint) => DiffValue::UInt(n.lo()),
        Some(NodeKind::Float) => DiffValue::Float(f64::from_bits(n.lo())),
        Some(NodeKind::Number) => tape
            .raw_bytes(n)
            .and_then(parse_tape_number)
            .unwrap_or(DiffValue::Null),
        Some(NodeKind::String) => DiffValue::String(tape.decode_string_lossy(n, buf)),
        Some(NodeKind::Bytes) => {
            DiffValue::Bytes(tape.raw_bytes(n).map(<[u8]>::to_vec).unwrap_or_default())
        }
        Some(NodeKind::Decimal64) => {
            decimal_to_diff_value(i128::from(n.lo() as i64), ((n.n() >> 8) & 0xFF) as i8)
        }
        Some(NodeKind::Text | NodeKind::Attr) => DiffValue::String(raw_node_str(tape, n)),
        Some(NodeKind::Array | NodeKind::Object | NodeKind::Document | NodeKind::Element) => {
            return None;
        }
        _ => DiffValue::Null,
    })
}

pub(super) trait TapeVisitHook {
    type Err;
    type ObjState;
    type ArrState;

    fn depth_err() -> Self::Err;
    fn build_val(&self) -> bool;
    fn on_enter_node(&mut self, _idx: usize) -> Result<(), Self::Err> {
        Ok(())
    }
    fn on_open_object(&mut self, _cap_hint: usize) -> Self::ObjState;
    fn on_object_key(
        &mut self,
        _state: &mut Self::ObjState,
        _key_idx: usize,
        _key_val: &DiffValue,
        _key_str: &str,
    ) -> Result<(), Self::Err> {
        Ok(())
    }
    fn on_object_val_done(&mut self, _state: &mut Self::ObjState) {}
    fn on_open_array(&mut self) -> Self::ArrState;
    fn on_array_elem_enter(&mut self, _state: &mut Self::ArrState) {}
    fn on_array_elem_done(&mut self, _state: &mut Self::ArrState) {}
}

struct NoopTapeHook;

impl TapeVisitHook for NoopTapeHook {
    type Err = ();
    type ObjState = ();
    type ArrState = ();

    #[inline(always)]
    fn depth_err() {}
    #[inline(always)]
    fn build_val(&self) -> bool {
        true
    }
    #[inline(always)]
    fn on_open_object(&mut self, _cap_hint: usize) {}
    #[inline(always)]
    fn on_open_array(&mut self) {}
}

pub(crate) fn from_tape_depth(
    tape: &TreeTape<'_>,
    idx: usize,
    depth: usize,
    max_depth: usize,
) -> Result<DiffValue, ()> {
    from_tape_depth_with_hook(tape, idx, depth, max_depth, &mut NoopTapeHook)
}

pub(super) fn from_tape_depth_with_hook<H: TapeVisitHook>(
    tape: &TreeTape<'_>,
    idx: usize,
    depth: usize,
    max_depth: usize,
    hook: &mut H,
) -> Result<DiffValue, H::Err> {
    enum Frame<O, A> {
        Arr(usize, usize, Vec<DiffValue>, A),
        Obj(usize, usize, Vec<(String, DiffValue)>, Option<String>, O),
        Doc(String),
        Elem(
            Vec<(String, DiffValue)>,
            Vec<(String, Vec<usize>)>,
            usize,
            usize,
            Option<Vec<DiffValue>>,
        ),
    }

    let nodes = tape.nodes();
    let (mut buf, mut stack, mut next, mut done) = (
        Vec::new(),
        Vec::<Frame<H::ObjState, H::ArrState>>::new(),
        Some(idx),
        None,
    );

    loop {
        if let Some(cur_idx) = next.take() {
            if depth + stack.len() > max_depth {
                return Err(H::depth_err());
            }
            let Some(&n) = nodes.get(cur_idx) else {
                done = Some(DiffValue::Null);
                continue;
            };
            hook.on_enter_node(cur_idx)?;
            if !hook.build_val() && !matches!(n.kind(), Some(NodeKind::Array | NodeKind::Object)) {
                done = Some(DiffValue::Null);
                continue;
            }
            if let Some(v) = scalar_from_tape(tape, n, &mut buf) {
                done = Some(v);
                continue;
            }
            let end = cur_idx.saturating_add(n.n() as usize).min(nodes.len());
            match n.kind() {
                Some(NodeKind::Array) => {
                    let st = hook.on_open_array();
                    stack.push(Frame::Arr(end, cur_idx + 1, Vec::new(), st));
                }
                Some(NodeKind::Object) => {
                    let st = hook.on_open_object(((end - cur_idx) / 2).max(8));
                    stack.push(Frame::Obj(end, cur_idx + 1, Vec::new(), None, st));
                }
                Some(NodeKind::Document) => match tape.doc_element_roots(cur_idx) {
                    DocElemRoots::Empty => done = Some(DiffValue::Null),
                    DocElemRoots::Single(el) => {
                        stack.push(Frame::Doc(elem_tag(tape, el)));
                        next = Some(el);
                    }
                    DocElemRoots::Multi => {
                        let (groups, text_nodes) = tape.collect_doc_multi_children(cur_idx);
                        let mut non_ws = String::new();
                        for ti in text_nodes {
                            if let Some(b) = tape.raw_bytes(nodes[ti]) {
                                non_ws.push_str(&String::from_utf8_lossy(b));
                            }
                        }
                        if groups.is_empty() {
                            done = Some(DiffValue::String(non_ws));
                        } else {
                            let mut attrs = Vec::new();
                            if !non_ws.is_empty() {
                                attrs.push((String::from("#text"), DiffValue::String(non_ws)));
                            }
                            let groups: Vec<(String, Vec<usize>)> = groups
                                .into_iter()
                                .map(|(t, l)| (String::from_utf8_lossy(t).into_owned(), l))
                                .collect();
                            stack.push(Frame::Elem(attrs, groups, 0, 0, None));
                        }
                    }
                },
                Some(NodeKind::Element) => {
                    let (mut cur, mut attrs, mut groups) = (
                        cur_idx + 2,
                        Vec::new(),
                        crate::model::TagGroups::<&[u8]>::new(),
                    );
                    let (mut all_text, mut non_ws) = (String::new(), String::new());
                    while cur < end {
                        let cn = nodes[cur];
                        match cn.kind() {
                            Some(NodeKind::String) if cn.role() == Some(NodeRole::Key) => {
                                if cur + 1 < end && nodes[cur + 1].kind() == Some(NodeKind::Attr) {
                                    attrs.push((
                                        format!("@{}", tape.decode_string_lossy(cn, &mut buf)),
                                        DiffValue::String(raw_node_str(tape, nodes[cur + 1])),
                                    ));
                                }
                                cur += 2;
                            }
                            Some(NodeKind::Element) => {
                                let tag = nodes
                                    .get(cur + 1)
                                    .and_then(|tn| tape.raw_bytes(*tn))
                                    .unwrap_or(&[]);
                                groups.push(tag, cur);
                                cur = tape.next_sibling(cur);
                            }
                            Some(NodeKind::Text) => {
                                if let Some(b) = tape.raw_bytes(cn) {
                                    let s = String::from_utf8_lossy(b);
                                    all_text.push_str(&s);
                                    if !cn.is_ws_only() {
                                        non_ws.push_str(&s);
                                    }
                                }
                                cur += 1;
                            }
                            _ => cur = tape.next_sibling(cur),
                        }
                    }
                    let groups = groups.into_vec();
                    if attrs.is_empty() && groups.is_empty() {
                        done = Some(DiffValue::String(all_text));
                    } else {
                        if !non_ws.is_empty() {
                            attrs.push((String::from("#text"), DiffValue::String(non_ws)));
                        }
                        if groups.is_empty() {
                            done = Some(DiffValue::Object(attrs));
                        } else {
                            let groups: Vec<(String, Vec<usize>)> = groups
                                .into_iter()
                                .map(|(t, l)| (String::from_utf8_lossy(t).into_owned(), l))
                                .collect();
                            stack.push(Frame::Elem(attrs, groups, 0, 0, None));
                        }
                    }
                }
                _ => unreachable!(),
            }
            continue;
        }

        let child_depth = depth + stack.len();
        match stack.last_mut() {
            None => return Ok(done.unwrap_or(DiffValue::Null)),
            Some(Frame::Arr(end, cur, items, arr_st)) => {
                if let Some(v) = done.take() {
                    hook.on_array_elem_done(arr_st);
                    if hook.build_val() {
                        items.push(v);
                    }
                    *cur = tape.next_sibling(*cur);
                }
                while *cur < *end {
                    let cn = nodes[*cur];
                    if !hook.build_val()
                        && !matches!(cn.kind(), Some(NodeKind::Array | NodeKind::Object))
                    {
                        if child_depth > max_depth {
                            return Err(H::depth_err());
                        }
                        hook.on_array_elem_enter(arr_st);
                        hook.on_enter_node(*cur)?;
                        hook.on_array_elem_done(arr_st);
                        *cur = tape.next_sibling(*cur);
                        continue;
                    }
                    let Some(v) = scalar_from_tape(tape, cn, &mut buf) else {
                        hook.on_array_elem_enter(arr_st);
                        next = Some(*cur);
                        break;
                    };
                    if child_depth > max_depth {
                        return Err(H::depth_err());
                    }
                    hook.on_array_elem_enter(arr_st);
                    hook.on_enter_node(*cur)?;
                    hook.on_array_elem_done(arr_st);
                    items.push(v);
                    *cur = tape.next_sibling(*cur);
                }
                if next.is_none()
                    && let Some(Frame::Arr(_, _, items, _)) = stack.pop()
                {
                    done = Some(if hook.build_val() {
                        DiffValue::Array(items)
                    } else {
                        DiffValue::Null
                    });
                }
            }
            Some(Frame::Obj(end, ki, entries, pending_key, obj_st)) => {
                if let Some(v) = done.take() {
                    hook.on_object_val_done(obj_st);
                    if hook.build_val()
                        && let Some(k) = pending_key.take()
                    {
                        entries.push((k, v));
                    } else {
                        *pending_key = None;
                    }
                }
                while *ki < *end {
                    let cur_ki = *ki;
                    let kv = if let Some(v) = scalar_from_tape(tape, nodes[cur_ki], &mut buf) {
                        if child_depth > max_depth {
                            return Err(H::depth_err());
                        }
                        v
                    } else {
                        from_tape_depth(tape, cur_ki, child_depth, max_depth)
                            .map_err(|()| H::depth_err())?
                    };
                    let k = kv.to_key_string();
                    hook.on_object_key(obj_st, cur_ki, &kv, &k)?;
                    let vi = tape.next_sibling(cur_ki);
                    if vi >= *end {
                        hook.on_object_val_done(obj_st);
                        *ki = *end;
                        break;
                    }
                    *ki = tape.next_sibling(vi);
                    let vn = nodes[vi];
                    if !hook.build_val()
                        && !matches!(vn.kind(), Some(NodeKind::Array | NodeKind::Object))
                    {
                        if child_depth > max_depth {
                            return Err(H::depth_err());
                        }
                        hook.on_enter_node(vi)?;
                        hook.on_object_val_done(obj_st);
                    } else if hook.build_val()
                        && let Some(vv) = scalar_from_tape(tape, vn, &mut buf)
                    {
                        if child_depth > max_depth {
                            return Err(H::depth_err());
                        }
                        hook.on_enter_node(vi)?;
                        hook.on_object_val_done(obj_st);
                        entries.push((k, vv));
                    } else {
                        *pending_key = hook.build_val().then_some(k);
                        next = Some(vi);
                        break;
                    }
                }
                if next.is_none()
                    && let Some(Frame::Obj(_, _, entries, _, _)) = stack.pop()
                {
                    done = Some(if hook.build_val() {
                        DiffValue::Object(entries)
                    } else {
                        DiffValue::Null
                    });
                }
            }
            Some(Frame::Doc(_)) => {
                let v = done.take().unwrap_or(DiffValue::Null);
                if let Some(Frame::Doc(tag)) = stack.pop() {
                    done = Some(DiffValue::Object(vec![(tag, v)]));
                }
            }
            Some(Frame::Elem(attrs, groups, gi, ei, arr)) => {
                if let Some(v) = done.take() {
                    if let Some(a) = arr.as_mut() {
                        a.push(v);
                        *ei += 1;
                        if *ei >= groups[*gi].1.len() {
                            let tag = core::mem::take(&mut groups[*gi].0);
                            attrs.push((tag, DiffValue::Array(arr.take().unwrap())));
                            (*gi, *ei) = (*gi + 1, 0);
                        }
                    } else {
                        attrs.push((core::mem::take(&mut groups[*gi].0), v));
                        (*gi, *ei) = (*gi + 1, 0);
                    }
                }
                if *gi >= groups.len() {
                    if let Some(Frame::Elem(attrs, ..)) = stack.pop() {
                        done = Some(DiffValue::Object(attrs));
                    }
                } else {
                    let indices = &groups[*gi].1;
                    if indices.len() > 1 && arr.is_none() {
                        *arr = Some(Vec::with_capacity(indices.len()));
                    }
                    next = Some(indices[*ei]);
                }
            }
        }
    }
}

fn decimal_to_diff_value(value: i128, scale: i8) -> DiffValue {
    if scale == 0 {
        if let Ok(v) = i64::try_from(value) {
            return DiffValue::Int(v);
        }
        if let Ok(v) = u64::try_from(value) {
            return DiffValue::UInt(v);
        }
    }
    let mut s = String::new();
    format_decimal128(value, scale, &mut s);
    DiffValue::Decimal(s)
}

enum TreeStep<'a, S, T, K> {
    Scalar(T),
    Arr(&'a [S]),
    Obj(&'a [(K, S)]),
}

#[allow(clippy::too_many_arguments)]
fn map_tree_iter<'a, S: 'a, T, K: 'a, K2, E>(
    root: &'a S,
    base_depth: usize,
    max_depth: Option<usize>,
    mut on_depth: impl FnMut() -> Result<T, E>,
    mut classify: impl FnMut(&'a S) -> Result<TreeStep<'a, S, T, K>, E>,
    mut map_key: impl FnMut(&K) -> K2,
    mk_arr: impl Fn(Vec<T>) -> T,
    mk_obj: impl Fn(Vec<(K2, T)>) -> T,
    fallback: impl Fn() -> T,
) -> Result<T, E> {
    enum Frame<'a, S, T, K, K2> {
        Arr(&'a [S], Vec<T>),
        Obj(&'a [(K, S)], Vec<(K2, T)>),
    }

    let (mut stack, mut next, mut done) = (Vec::<Frame<'a, S, T, K, K2>>::new(), Some(root), None);
    loop {
        if let Some(cur) = next.take() {
            let cur_depth = base_depth.saturating_add(stack.len());
            if max_depth.is_some_and(|lim| cur_depth >= lim) {
                done = Some(on_depth()?);
            } else {
                match classify(cur)? {
                    TreeStep::Scalar(v) => done = Some(v),
                    TreeStep::Arr([]) => done = Some(mk_arr(Vec::new())),
                    TreeStep::Arr(xs) => stack.push(Frame::Arr(xs, Vec::with_capacity(xs.len()))),
                    TreeStep::Obj([]) => done = Some(mk_obj(Vec::new())),
                    TreeStep::Obj(es) => stack.push(Frame::Obj(es, Vec::with_capacity(es.len()))),
                }
            }
            continue;
        }
        let child_depth = base_depth.saturating_add(stack.len());
        match stack.last_mut() {
            None => return Ok(done.unwrap_or_else(fallback)),
            Some(Frame::Arr(src, dst)) => {
                if let Some(v) = done.take() {
                    dst.push(v);
                }
                while dst.len() < src.len() {
                    if max_depth.is_some_and(|lim| child_depth >= lim) {
                        dst.push(on_depth()?);
                        continue;
                    }
                    let cur = &src[dst.len()];
                    match classify(cur)? {
                        TreeStep::Scalar(v) => dst.push(v),
                        _ => {
                            next = Some(cur);
                            break;
                        }
                    }
                }
                if next.is_none()
                    && let Some(Frame::Arr(_, dst)) = stack.pop()
                {
                    done = Some(mk_arr(dst));
                }
            }
            Some(Frame::Obj(src, dst)) => {
                if let Some(v) = done.take() {
                    dst.push((map_key(&src[dst.len()].0), v));
                }
                while dst.len() < src.len() {
                    let (k, cur) = &src[dst.len()];
                    if max_depth.is_some_and(|lim| child_depth >= lim) {
                        dst.push((map_key(k), on_depth()?));
                        continue;
                    }
                    match classify(cur)? {
                        TreeStep::Scalar(v) => dst.push((map_key(k), v)),
                        _ => {
                            next = Some(cur);
                            break;
                        }
                    }
                }
                if next.is_none()
                    && let Some(Frame::Obj(_, dst)) = stack.pop()
                {
                    done = Some(mk_obj(dst));
                }
            }
        }
    }
}

pub(crate) fn to_value_spec_depth(
    val: &DiffValue,
    depth: usize,
    max_depth: usize,
) -> Result<ValueSpec, PatchError> {
    map_tree_iter(
        val,
        depth,
        Some(max_depth),
        || Err(PatchError::DepthExceeded),
        |v| {
            Ok(match v {
                DiffValue::Null => TreeStep::Scalar(ValueSpec::Null),
                DiffValue::Bool(b) => TreeStep::Scalar(ValueSpec::Bool(*b)),
                DiffValue::Int(i) => TreeStep::Scalar(ValueSpec::Int(*i)),
                DiffValue::UInt(u) => TreeStep::Scalar(
                    i64::try_from(*u)
                        .map(ValueSpec::Int)
                        .unwrap_or_else(|_| ValueSpec::Raw(format!("{u}"))),
                ),
                DiffValue::Float(f) => TreeStep::Scalar(ValueSpec::Float(*f)),
                DiffValue::Decimal(d) => {
                    let Some((neg, digits, exp)) = canonical_decimal(d.as_bytes()) else {
                        return Err(PatchError::UnspellableValue(
                            "invalid decimal literal cannot be lowered to CST ValueSpec",
                        ));
                    };
                    TreeStep::Scalar(ValueSpec::Raw(format_canonical_decimal(neg, &digits, exp)))
                }
                DiffValue::Date32(d) => TreeStep::Scalar(ValueSpec::Int(i64::from(*d))),
                DiffValue::Timestamp64 { ticks, .. } => TreeStep::Scalar(ValueSpec::Int(*ticks)),
                DiffValue::String(s) => TreeStep::Scalar(ValueSpec::String(s.clone())),
                DiffValue::Bytes(_) => {
                    return Err(PatchError::UnspellableValue(
                        "binary bytes cannot be lowered to text CST ValueSpec",
                    ));
                }
                DiffValue::Array(xs) => TreeStep::Arr(xs),
                DiffValue::Object(es) => TreeStep::Obj(es),
            })
        },
        Clone::clone,
        ValueSpec::Array,
        ValueSpec::Object,
        || ValueSpec::Null,
    )
}

#[cfg(feature = "__columnar")]
fn classify_scalar(
    v: &crate::model::columnar::ScalarValue,
) -> TreeStep<'_, crate::model::columnar::ScalarValue, DiffValue, alloc::boxed::Box<str>> {
    use crate::model::columnar::ScalarValue as SV;
    match v {
        SV::Null | SV::Absent => TreeStep::Scalar(DiffValue::Null),
        SV::Bool(b) => TreeStep::Scalar(DiffValue::Bool(*b)),
        SV::Int32(i) => TreeStep::Scalar(DiffValue::Int(i64::from(*i))),
        SV::Date32(d) => TreeStep::Scalar(DiffValue::Date32(*d)),
        SV::Int64(i) => TreeStep::Scalar(DiffValue::Int(*i)),
        SV::Timestamp64 { ticks, tz_id, unit } => TreeStep::Scalar(DiffValue::Timestamp64 {
            ticks: *ticks,
            tz_id: *tz_id,
            unit: *unit as u8,
        }),
        SV::UInt64(u) => TreeStep::Scalar(DiffValue::UInt(*u)),
        SV::Int128(i) => TreeStep::Scalar(decimal_to_diff_value(*i, 0)),
        SV::Decimal128 { value, scale, .. } => {
            TreeStep::Scalar(decimal_to_diff_value(*value, *scale))
        }
        SV::Float64(f) => TreeStep::Scalar(DiffValue::Float(*f)),
        SV::Utf8(s) => TreeStep::Scalar(DiffValue::String(s.clone())),
        SV::Binary(b) | SV::Variant(b) => TreeStep::Scalar(DiffValue::Bytes(b.clone())),
        SV::List(xs) => TreeStep::Arr(xs),
        SV::Struct(fs) => TreeStep::Obj(fs),
    }
}

#[cfg(feature = "__columnar")]
fn from_scalar_depth(
    val: &crate::model::columnar::ScalarValue,
    depth: usize,
    max_depth: usize,
) -> DiffValue {
    map_tree_iter(
        val,
        depth,
        Some(max_depth),
        || Ok::<_, core::convert::Infallible>(DiffValue::Null),
        |v| Ok(classify_scalar(v)),
        |k| String::from(k.as_ref()),
        DiffValue::Array,
        DiffValue::Object,
        || DiffValue::Null,
    )
    .unwrap_or(DiffValue::Null)
}

#[cfg(feature = "__columnar")]
pub(crate) fn from_scalar_depth_checked(
    val: &crate::model::columnar::ScalarValue,
    depth: usize,
    max_depth: usize,
) -> Result<DiffValue, ()> {
    map_tree_iter(
        val,
        depth,
        Some(max_depth.saturating_add(1)),
        || Err(()),
        |v| Ok(classify_scalar(v)),
        |k| String::from(k.as_ref()),
        DiffValue::Array,
        DiffValue::Object,
        || DiffValue::Null,
    )
}

#[cfg(feature = "__columnar")]
fn to_scalar_depth(
    val: &DiffValue,
    depth: usize,
    max_depth: usize,
) -> crate::model::columnar::ScalarValue {
    use crate::model::columnar::ScalarValue as SV;
    map_tree_iter(
        val,
        depth,
        Some(max_depth),
        || Ok::<_, core::convert::Infallible>(SV::Null),
        |v| {
            Ok(match v {
                DiffValue::Null => TreeStep::Scalar(SV::Null),
                DiffValue::Bool(b) => TreeStep::Scalar(SV::Bool(*b)),
                DiffValue::Int(i) => TreeStep::Scalar(SV::Int64(*i)),
                DiffValue::UInt(u) => TreeStep::Scalar(SV::UInt64(*u)),
                DiffValue::Float(f) => TreeStep::Scalar(SV::Float64(*f)),
                DiffValue::Decimal(d) => {
                    let parsed = canonical_decimal(d.as_bytes()).and_then(|(neg, digits, exp)| {
                        if digits.len() > 38 {
                            return None;
                        }
                        let scale = exp.checked_neg().and_then(|s| i8::try_from(s).ok())?;
                        let precision = digits.len().max(usize::from(scale.max(0) as u8));
                        if precision > 38 {
                            return None;
                        }
                        let mut mag = 0u128;
                        for &b in &digits {
                            mag = mag.checked_mul(10)?.checked_add(u128::from(b - b'0'))?;
                        }
                        let val = if neg {
                            i128::try_from(mag).ok()?.checked_neg()?
                        } else {
                            i128::try_from(mag).ok()?
                        };
                        Some(SV::Decimal128 {
                            value: val,
                            precision: precision.max(1) as u8,
                            scale,
                        })
                    });
                    TreeStep::Scalar(parsed.unwrap_or_else(|| SV::Utf8(d.clone())))
                }
                DiffValue::Date32(d) => TreeStep::Scalar(SV::Date32(*d)),
                DiffValue::Timestamp64 { ticks, tz_id, unit } => {
                    let tu = match *unit {
                        0 => crate::model::columnar::TimeUnit::Second,
                        1 => crate::model::columnar::TimeUnit::Millisecond,
                        2 => crate::model::columnar::TimeUnit::Microsecond,
                        _ => crate::model::columnar::TimeUnit::Nanosecond,
                    };
                    TreeStep::Scalar(SV::Timestamp64 {
                        ticks: *ticks,
                        tz_id: *tz_id,
                        unit: tu,
                    })
                }
                DiffValue::String(s) => TreeStep::Scalar(SV::Utf8(s.clone())),
                DiffValue::Bytes(b) => TreeStep::Scalar(SV::Binary(b.clone())),
                DiffValue::Array(xs) => TreeStep::Arr(xs),
                DiffValue::Object(es) => TreeStep::Obj(es),
            })
        },
        |k| alloc::boxed::Box::from(k.as_str()),
        SV::List,
        SV::Struct,
        || SV::Null,
    )
    .unwrap_or(SV::Null)
}

// JSON serialization & strict RFC 8259 JSON parser (delegating scalar formatting to model::write)

#[inline]
pub(crate) fn write_json_str(s: &str, out: &mut Vec<u8>) {
    write_json_escaped_str_sink(s.as_bytes(), false, out);
}

pub(crate) fn write_diff_value_fmt(
    val: &DiffValue,
    out: &mut Vec<u8>,
    depth: usize,
    strict: bool,
) -> Result<(), DiffError> {
    enum Frame<'a> {
        Arr(&'a [DiffValue], usize),
        Obj(&'a [(String, DiffValue)], usize),
    }

    let (sep, colon): (&[u8], &[u8]) = if strict { (b",", b":") } else { (b", ", b": ") };
    let (mut stack, mut next) = (Vec::<Frame<'_>>::new(), Some(val));
    loop {
        if let Some(v) = next.take() {
            if depth + stack.len() >= DEFAULT_MAX_DEPTH {
                if strict {
                    return Err(DiffError::DepthExceeded);
                }
                out.extend_from_slice(b"...");
                continue;
            }
            match v {
                DiffValue::Null => out.extend_from_slice(b"null"),
                DiffValue::Bool(b) => out.extend_from_slice(if *b { b"true" } else { b"false" }),
                DiffValue::Int(i) => write_i64_bytes(*i, out),
                DiffValue::UInt(u) => write_u64_bytes(*u, out),
                DiffValue::Float(f) if !f.is_finite() => {
                    if strict {
                        return Err(DiffError::UnspellableValue(
                            "non-finite float cannot be serialized to strict JSON",
                        ));
                    }
                    out.extend_from_slice(if f.is_nan() {
                        b"NaN"
                    } else if f.is_sign_negative() {
                        b"-Infinity"
                    } else {
                        b"Infinity"
                    });
                }
                DiffValue::Float(f) if *f == 0.0 => out.push(b'0'),
                DiffValue::Float(f) => write_f64_display_bytes(*f, out),
                DiffValue::Decimal(d) => {
                    if let Some((neg, digits, exp)) = canonical_decimal(d.as_bytes()) {
                        out.extend_from_slice(
                            format_canonical_decimal(neg, &digits, exp).as_bytes(),
                        );
                    } else if strict {
                        return Err(DiffError::UnspellableValue(
                            "invalid decimal literal cannot be serialized to strict JSON",
                        ));
                    } else {
                        write_json_str(d, out);
                    }
                }
                DiffValue::Date32(d) => {
                    if strict {
                        return Err(DiffError::UnspellableValue(
                            "Date32 cannot be serialized to strict JSON without schema",
                        ));
                    }
                    out.extend_from_slice(b"\"date(");
                    write_i64_bytes(i64::from(*d), out);
                    out.extend_from_slice(b")\"");
                }
                DiffValue::Timestamp64 { ticks, tz_id, unit } => {
                    if strict {
                        return Err(DiffError::UnspellableValue(
                            "Timestamp64 cannot be serialized to strict JSON without schema",
                        ));
                    }
                    out.extend_from_slice(b"\"ts(");
                    write_i64_bytes(*ticks, out);
                    out.extend_from_slice(b",u=");
                    write_u64_bytes(u64::from(*unit), out);
                    out.extend_from_slice(b",tz=");
                    write_u64_bytes(u64::from(*tz_id), out);
                    out.extend_from_slice(b")\"");
                }
                DiffValue::String(s) => write_json_str(s, out),
                DiffValue::Bytes(b) => {
                    if strict {
                        return Err(DiffError::UnspellableValue(
                            "raw binary bytes cannot be serialized to strict JSON",
                        ));
                    }
                    const HEX: &[u8; 16] = b"0123456789abcdef";
                    out.extend_from_slice(b"\"0x");
                    for &byte in b {
                        out.extend_from_slice(&[
                            HEX[(byte >> 4) as usize],
                            HEX[(byte & 15) as usize],
                        ]);
                    }
                    out.push(b'"');
                }
                DiffValue::Array(xs) => {
                    out.push(b'[');
                    stack.push(Frame::Arr(xs, 0));
                }
                DiffValue::Object(es) => {
                    out.push(b'{');
                    stack.push(Frame::Obj(es, 0));
                }
            }
            continue;
        }
        match stack.last_mut() {
            None => return Ok(()),
            Some(Frame::Arr(xs, i)) if *i < xs.len() => {
                if *i > 0 {
                    out.extend_from_slice(sep);
                }
                (next, *i) = (Some(&xs[*i]), *i + 1);
            }
            Some(Frame::Obj(es, i)) if *i < es.len() => {
                if *i > 0 {
                    out.extend_from_slice(sep);
                }
                write_json_str(&es[*i].0, out);
                out.extend_from_slice(colon);
                (next, *i) = (Some(&es[*i].1), *i + 1);
            }
            Some(f) => {
                out.push(if matches!(f, Frame::Arr(..)) {
                    b']'
                } else {
                    b'}'
                });
                stack.pop();
            }
        }
    }
}

#[cfg(feature = "fmt-json")]
pub(crate) fn parse_json_value(input: &[u8]) -> Result<DiffValue, PatchError> {
    let tape = crate::formats::json::build_with_options(
        input,
        crate::formats::json::ParseOptions {
            max_depth: DEFAULT_MAX_DEPTH,
            ..Default::default()
        },
    )
    .map_err(|e| {
        if e.kind == crate::model::ParseErrorKind::DepthExceeded {
            PatchError::DepthExceeded
        } else {
            PatchError::InvalidPatchJson {
                message: format!("{e}"),
            }
        }
    })?;
    let val =
        from_tape_depth(&tape, 0, 0, DEFAULT_MAX_DEPTH).map_err(|()| PatchError::DepthExceeded)?;
    let mut stack = vec![&val];
    while let Some(v) = stack.pop() {
        match v {
            DiffValue::Float(f) if !f.is_finite() => {
                return Err(PatchError::InvalidPatchJson {
                    message: String::from("JSON number overflows finite f64"),
                });
            }
            DiffValue::Decimal(d) if !d.parse::<f64>().is_ok_and(f64::is_finite) => {
                return Err(PatchError::InvalidPatchJson {
                    message: String::from("JSON number overflows finite f64"),
                });
            }
            DiffValue::Array(xs) => stack.extend(xs),
            DiffValue::Object(es) => stack.extend(es.iter().map(|(_, v)| v)),
            _ => {}
        }
    }
    Ok(val)
}

#[cfg(not(feature = "fmt-json"))]
pub(crate) fn parse_json_value(_input: &[u8]) -> Result<DiffValue, PatchError> {
    Err(PatchError::InvalidPatchJson {
        message: String::from("JSON Patch parsing requires the `fmt-json` feature"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_nested_obj(depth: usize, leaf: DiffValue) -> DiffValue {
        let mut cur = leaf;
        for i in (0..depth).rev() {
            cur = DiffValue::Object(vec![(format!("k{}", i % 7), cur)]);
        }
        cur
    }

    fn drop_value_spec_iter(mut root: ValueSpec) {
        let mut stack = vec![core::mem::replace(&mut root, ValueSpec::Null)];
        while let Some(mut val) = stack.pop() {
            match &mut val {
                ValueSpec::Array(xs) => stack.append(xs),
                ValueSpec::Object(es) => stack.extend(es.drain(..).map(|(_, v)| v)),
                _ => {}
            }
        }
    }

    #[cfg(feature = "__columnar")]
    fn drop_scalar_iter(mut root: crate::model::columnar::ScalarValue) {
        use crate::model::columnar::ScalarValue as SV;
        let mut stack = vec![core::mem::replace(&mut root, SV::Null)];
        while let Some(mut val) = stack.pop() {
            match &mut val {
                SV::List(xs) => stack.append(xs),
                SV::Struct(es) => stack.extend(es.drain(..).map(|(_, v)| v)),
                _ => {}
            }
        }
    }

    #[test]
    fn iterative_depth_helpers_round_trip_and_respect_limits() {
        let depth = if cfg!(miri) { 64 } else { 5_500 };
        let a = build_nested_obj(depth, DiffValue::Int(7));
        let cloned = a.clone();
        assert!(a.semantically_eq(&cloned));
        drop(cloned);

        if depth > DEFAULT_MAX_DEPTH {
            assert_eq!(a.to_value_spec(), Err(PatchError::DepthExceeded));
        }
        let raised = to_value_spec_depth(&a, 0, depth + 16).unwrap();
        assert!(matches!(raised, ValueSpec::Object(_)));
        drop_value_spec_iter(raised);

        #[cfg(feature = "__columnar")]
        {
            let sv = to_scalar_depth(&a, 0, depth + 16);
            let rt = from_scalar_depth(&sv, 0, depth + 16);
            assert!(rt.semantically_eq(&a));
            drop_scalar_iter(sv);
        }
    }

    #[test]
    fn parse_tape_number_preserves_shortest_floats_and_exact_decimals() {
        assert_eq!(parse_tape_number(b"0.1"), Some(DiffValue::Float(0.1)));
        assert_eq!(
            parse_tape_number(b"3.14"),
            Some(DiffValue::Float("3.14".parse().unwrap()))
        );
        assert_eq!(parse_tape_number(b"19.99"), Some(DiffValue::Float(19.99)));

        assert!(matches!(
            parse_tape_number(b"18446744073709551617"),
            Some(DiffValue::Decimal(_))
        ));
        assert!(matches!(
            parse_tape_number(b"0.1234567890123456789"),
            Some(DiffValue::Decimal(_))
        ));
        assert!(matches!(
            parse_tape_number(b"1e400"),
            Some(DiffValue::Decimal(_))
        ));

        let a = parse_tape_number(b"18446744073709551616").unwrap();
        let b = parse_tape_number(b"18446744073709551617").unwrap();
        assert!(
            !diff_values(&a, &b, &DiffOptions::default())
                .unwrap()
                .is_empty()
        );
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn decimal_0_1_round_trips_xml_html_cbor_and_scalar() {
        #[cfg(feature = "fmt-xml")]
        {
            let mut s =
                crate::ops::edit::EditSession::parse(b"<r><x>0</x></r>", crate::FormatId::Xml)
                    .unwrap();
            let ops = parse_json_patch(br#"[{"op":"replace","path":"/r/x","value":0.1}]"#).unwrap();
            apply_patch_to_session(&mut s, &ops).unwrap();
            assert_eq!(
                s.commit(crate::ops::edit::EditOptions::default())
                    .unwrap()
                    .bytes,
                b"<r><x>0.1</x></r>"
            );
        }

        #[cfg(feature = "fmt-html")]
        {
            let mut s =
                crate::ops::edit::EditSession::parse(b"<div><p>0</p></div>", crate::FormatId::Html)
                    .unwrap();
            let ops =
                parse_json_patch(br#"[{"op":"replace","path":"/div/p","value":0.1}]"#).unwrap();
            apply_patch_to_session(&mut s, &ops).unwrap();
            assert_eq!(
                s.commit(crate::ops::edit::EditOptions::default())
                    .unwrap()
                    .bytes,
                b"<div><p>0.1</p></div>"
            );
        }

        #[cfg(feature = "fmt-binary")]
        {
            let jt = crate::formats::json::build(b"0.1").unwrap();
            let mut cbor_bytes = Vec::new();
            cbor_bytes.push(0xFB);
            cbor_bytes.extend_from_slice(&0.1f64.to_be_bytes());
            let ct = crate::formats::cbor::parse(&cbor_bytes).unwrap().tape;
            assert!(
                diff_tapes(&jt, &ct, &DiffOptions::default())
                    .unwrap()
                    .is_empty()
            );
        }

        #[cfg(feature = "__columnar")]
        {
            use crate::model::columnar::ScalarValue;
            let ops = parse_json_patch(br#"[{"op":"test","path":"/v","value":0.1}]"#).unwrap();
            let doc = ScalarValue::Struct(vec![(
                alloc::boxed::Box::from("v"),
                ScalarValue::Float64(0.1),
            )]);
            assert!(apply_patch_scalar(&doc, &ops).is_ok());
        }
    }

    #[test]
    fn write_diff_value_fmt_canonicalizes_and_blocks_decimal_injection() {
        for (raw, want) in [("+1", "1"), ("01", "1"), (".5", "0.5"), ("1.", "1")] {
            let mut out = Vec::new();
            write_diff_value_fmt(&DiffValue::Decimal(String::from(raw)), &mut out, 0, true)
                .unwrap();
            assert_eq!(core::str::from_utf8(&out).unwrap(), want, "raw={raw}");
        }

        let injected = DiffValue::Decimal(String::from("1},{\"op\":\"remove\",\"path\":\"/admin"));
        let mut strict_out = Vec::new();
        assert!(matches!(
            write_diff_value_fmt(&injected, &mut strict_out, 0, true),
            Err(DiffError::UnspellableValue(_))
        ));
        assert!(matches!(
            to_value_spec_depth(&injected, 0, DEFAULT_MAX_DEPTH),
            Err(PatchError::UnspellableValue(_))
        ));
        let mut display_out = Vec::new();
        write_diff_value_fmt(&injected, &mut display_out, 0, false).unwrap();
        let display_str = core::str::from_utf8(&display_out).unwrap();
        assert!(display_str.starts_with('"') && display_str.ends_with('"'));
    }

    #[cfg(all(feature = "fmt-json", feature = "fmt-html"))]
    #[test]
    fn html_patch_preserves_bigint_decimal_as_element_text() {
        let mut s =
            crate::ops::edit::EditSession::parse(b"<div><p>0</p></div>", crate::FormatId::Html)
                .unwrap();
        let ops =
            parse_json_patch(br#"[{"op":"replace","path":"/div/p","value":18446744073709551617}]"#)
                .unwrap();
        apply_patch_to_session(&mut s, &ops).unwrap();
        assert_eq!(
            s.commit(crate::ops::edit::EditOptions::default())
                .unwrap()
                .bytes,
            b"<div><p>18446744073709551617</p></div>"
        );
    }

    #[test]
    fn extreme_exponents_and_decimal128_precision_never_overflow() {
        let min_exp = "1e-170141183460469231731687303715884105728";
        let max_exp = "12e170141183460469231731687303715884105727";

        assert!(mersenne_residue_decimal(min_exp.as_bytes()).is_some());
        assert!(mersenne_residue_decimal(max_exp.as_bytes()).is_some());

        for (raw, expected) in [
            (min_exp, "1e-170141183460469231731687303715884105728"),
            (max_exp, "12e+170141183460469231731687303715884105727"),
            ("0.00001", "0.00001"),
        ] {
            let (neg, digits, exp) = canonical_decimal(raw.as_bytes()).unwrap();
            assert_eq!(format_canonical_decimal(neg, &digits, exp), expected);
            let mut out = Vec::new();
            write_diff_value_fmt(&DiffValue::Decimal(String::from(raw)), &mut out, 0, true)
                .unwrap();
            assert_eq!(core::str::from_utf8(&out).unwrap(), expected);
        }

        #[cfg(feature = "__columnar")]
        {
            use crate::model::columnar::ScalarValue;
            let i128_max_s = "170141183460469231731687303715884105727";
            assert!(matches!(
                to_scalar_depth(
                    &DiffValue::Decimal(String::from(min_exp)),
                    0,
                    DEFAULT_MAX_DEPTH
                ),
                ScalarValue::Utf8(_)
            ));
            assert!(matches!(
                to_scalar_depth(
                    &DiffValue::Decimal(String::from(max_exp)),
                    0,
                    DEFAULT_MAX_DEPTH
                ),
                ScalarValue::Utf8(_)
            ));
            assert!(matches!(
                to_scalar_depth(
                    &DiffValue::Decimal(String::from(i128_max_s)),
                    0,
                    DEFAULT_MAX_DEPTH
                ),
                ScalarValue::Utf8(_)
            ));
            assert_eq!(
                to_scalar_depth(
                    &DiffValue::Decimal(String::from("0.00001")),
                    0,
                    DEFAULT_MAX_DEPTH
                ),
                ScalarValue::Decimal128 {
                    value: 1,
                    precision: 5,
                    scale: 5,
                }
            );
        }
    }

    #[cfg(all(feature = "fmt-json", feature = "fmt-xml"))]
    #[test]
    fn xml_patch_preserves_high_precision_and_bigint_decimals_in_elem_and_attr() {
        for num in ["0.1234567890123456789", "18446744073709551617"] {
            let mut s = crate::ops::edit::EditSession::parse(
                br#"<r a="0"><x>0</x></r>"#,
                crate::FormatId::Xml,
            )
            .unwrap();
            let patch = format!(
                r#"[{{"op":"replace","path":"/r/x","value":{num}}},{{"op":"replace","path":"/r/@a","value":{num}}}]"#
            );
            let ops = parse_json_patch(patch.as_bytes()).unwrap();
            apply_patch_to_session(&mut s, &ops).unwrap();
            let want = format!(r#"<r a="{num}"><x>{num}</x></r>"#);
            assert_eq!(
                s.commit(crate::ops::edit::EditOptions::default())
                    .unwrap()
                    .bytes,
                want.as_bytes()
            );
        }
    }

    #[test]
    fn f64_to_canonical_decimal_chunking_matches_exact_extremes() {
        fn naive_f64_to_canonical_decimal(f: f64) -> (bool, Vec<u8>, i128) {
            let bits = f.to_bits();
            let neg = (bits >> 63) != 0;
            let abs = bits & 0x7fff_ffff_ffff_ffff;
            let exp_raw = ((abs >> 52) & 0x7ff) as i32;
            let frac = abs & ((1u64 << 52) - 1);
            let (mut mant, mut exp2) = if exp_raw == 0 {
                (frac, -1074i32)
            } else {
                ((1u64 << 52) | frac, exp_raw - 1075)
            };
            let tz = mant.trailing_zeros();
            mant >>= tz;
            exp2 += tz as i32;
            let mut rev = Vec::new();
            while mant > 0 {
                rev.push((mant % 10) as u8);
                mant /= 10;
            }
            let mut exp10 = if exp2 >= 0 {
                for _ in 0..exp2 {
                    decimal_big_mul(&mut rev, 2);
                }
                0i128
            } else {
                for _ in 0..(-exp2) {
                    decimal_big_mul(&mut rev, 5);
                }
                i128::from(exp2)
            };
            let start = rev.iter().position(|&d| d != 0).unwrap_or(0);
            exp10 += start as i128;
            let digits = rev[start..].iter().rev().map(|&d| d + b'0').collect();
            (neg, digits, exp10)
        }

        for f in [1e22, f64::MIN_POSITIVE, 5e-324, f64::MAX, -f64::MAX] {
            let got = f64_to_canonical_decimal(f).unwrap();
            let want = naive_f64_to_canonical_decimal(f);
            assert_eq!(got, want, "mismatch for {f:e}");
            let s = format_canonical_decimal(got.0, &got.1, got.2);
            assert_eq!(
                s.parse::<f64>().unwrap(),
                f,
                "round-trip mismatch for {f:e}"
            );
        }
        assert_eq!(
            f64_to_canonical_decimal(1e22),
            Some((false, b"1".to_vec(), 22))
        );
        // 1e23 and 1e308 stay Decimal because exp > 22.
        assert!(matches!(
            parse_tape_number(b"1e23"),
            Some(DiffValue::Decimal(_))
        ));
        assert!(matches!(
            parse_tape_number(b"1e308"),
            Some(DiffValue::Decimal(_))
        ));
        assert_eq!(parse_tape_number(b"1e22"), Some(DiffValue::Float(1e22)));
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn try_from_tape_and_try_from_scalar_enforce_max_depth() {
        let tape = crate::formats::json::build(br#"{"a":{"b":1}}"#).unwrap();
        let ok = DiffValue::try_from_tape(&tape, 0, 2).unwrap();
        assert_eq!(
            ok.get_field("a").and_then(|a| a.get_field("b")),
            Some(&DiffValue::Int(1))
        );
        assert_eq!(
            DiffValue::try_from_tape(&tape, 0, 1).unwrap_err(),
            DiffError::DepthExceeded
        );

        #[cfg(feature = "__columnar")]
        {
            use crate::model::columnar::ScalarValue as SV;
            let nested = SV::Struct(vec![(
                alloc::boxed::Box::from("a"),
                SV::Struct(vec![(alloc::boxed::Box::from("b"), SV::Int64(1))]),
            )]);
            let ok_s = DiffValue::try_from_scalar(&nested, 2).unwrap();
            assert_eq!(
                ok_s.get_field("a").and_then(|a| a.get_field("b")),
                Some(&DiffValue::Int(1))
            );
            assert_eq!(
                DiffValue::try_from_scalar(&nested, 1).unwrap_err(),
                DiffError::DepthExceeded
            );
        }
    }

    #[test]
    fn diff_value_date32_and_timestamp64_semantics_roundtrips_and_formatting() {
        use crate::model::{DemandSink, SinkAction, TapeSink};

        let seed = 0x1234_5678_9abc_def0;

        // 1. Date32 equality, hashing, kind_tag, and non-equality with Int / Timestamp64.
        let d_pos = DiffValue::Date32(19_723);
        let d_pos_same = DiffValue::Date32(19_723);
        let d_neg = DiffValue::Date32(-5);
        assert!(d_pos.is_scalar());
        assert_eq!(d_pos, d_pos_same);
        assert!(d_pos.semantically_eq(&d_pos_same));
        assert_eq!(d_pos.content_hash(seed), d_pos_same.content_hash(seed));
        assert_ne!(d_pos, d_neg);
        assert_ne!(d_pos, DiffValue::Int(19_723));
        assert!(!d_pos.semantically_eq(&DiffValue::Int(19_723)));
        assert_ne!(d_pos, DiffValue::UInt(19_723));
        assert_ne!(d_pos.kind_tag(), DiffValue::Int(19_723).kind_tag());
        assert_eq!(d_pos.clone(), d_pos);

        // 2. Timestamp64 equality and hash consistency across unit (0..=3) and tz_id.
        let ts_cases = [
            (1_700_000_000i64, 0u16, 0u8),
            (1_700_000_000_123i64, 1u16, 1u8),
            (-1_000_000i64, 42u16, 2u8),
            (1_700_000_000_000_000_999i64, 7u16, 3u8),
        ];
        for &(ticks, tz_id, unit) in &ts_cases {
            let a = DiffValue::Timestamp64 { ticks, tz_id, unit };
            let b = DiffValue::Timestamp64 { ticks, tz_id, unit };
            assert!(a.is_scalar());
            assert_eq!(a, b);
            assert!(a.semantically_eq(&b));
            assert_eq!(a.content_hash(seed), b.content_hash(seed));
            assert_eq!(a.clone(), a);
            assert_ne!(a, DiffValue::Int(ticks));
            assert_ne!(a, DiffValue::Date32(ticks as i32));
            assert_ne!(a.kind_tag(), DiffValue::Int(ticks).kind_tag());
            assert_ne!(a.kind_tag(), DiffValue::Date32(0).kind_tag());

            // Different unit or different tz_id must not compare equal.
            let diff_unit = DiffValue::Timestamp64 {
                ticks,
                tz_id,
                unit: (unit + 1) % 4,
            };
            assert_ne!(a, diff_unit);
            assert!(!a.semantically_eq(&diff_unit));
            assert_ne!(a.content_hash(seed), diff_unit.content_hash(seed));

            let diff_tz = DiffValue::Timestamp64 {
                ticks,
                tz_id: tz_id.wrapping_add(1),
                unit,
            };
            assert_ne!(a, diff_tz);
            assert!(!a.semantically_eq(&diff_tz));
            assert_ne!(a.content_hash(seed), diff_tz.content_hash(seed));
        }

        // Same physical instant encoded with different units stays distinct in lossless DiffValue.
        let ts_sec = DiffValue::Timestamp64 {
            ticks: 1,
            tz_id: 0,
            unit: 0,
        };
        let ts_ms = DiffValue::Timestamp64 {
            ticks: 1_000,
            tz_id: 0,
            unit: 1,
        };
        let ts_us = DiffValue::Timestamp64 {
            ticks: 1_000_000,
            tz_id: 0,
            unit: 2,
        };
        let ts_ns = DiffValue::Timestamp64 {
            ticks: 1_000_000_000,
            tz_id: 0,
            unit: 3,
        };
        let all_units = [&ts_sec, &ts_ms, &ts_us, &ts_ns];
        for i in 0..all_units.len() {
            for j in (i + 1)..all_units.len() {
                assert_ne!(all_units[i], all_units[j]);
                assert_ne!(
                    all_units[i].content_hash(seed),
                    all_units[j].content_hash(seed)
                );
            }
        }

        // Cross-field hash separation: swapping bit positions across ticks/tz_id/unit must not collide.
        let ts_unit1 = DiffValue::Timestamp64 {
            ticks: 0,
            tz_id: 0,
            unit: 1,
        };
        let ts_tick1 = DiffValue::Timestamp64 {
            ticks: 1,
            tz_id: 0,
            unit: 0,
        };
        assert_ne!(ts_unit1.content_hash(seed), ts_tick1.content_hash(seed));
        let ts_tz1 = DiffValue::Timestamp64 {
            ticks: 0,
            tz_id: 1,
            unit: 0,
        };
        let ts_tick256 = DiffValue::Timestamp64 {
            ticks: 256,
            tz_id: 0,
            unit: 0,
        };
        assert_ne!(ts_tz1.content_hash(seed), ts_tick256.content_hash(seed));

        // 3. `from_tape` round-trip for Date32 (positive & negative) and all 4 Timestamp64 units.
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        let (r, act) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        for d in [19_723i32, -5i32] {
            let (r, act) = sink.on_typed_scalar(
                regs,
                i64::from(d) as u64,
                0,
                NodeKind::Date32,
                NodeRole::Value,
                0,
            );
            assert_eq!(act, SinkAction::Continue);
            regs = r;
        }
        for &(ticks, tz_id, unit) in &ts_cases {
            let meta = u32::from(tz_id) | (u32::from(unit) << 16);
            let (r, act) = sink.on_typed_scalar(
                regs,
                ticks as u64,
                meta,
                NodeKind::Timestamp64,
                NodeRole::Value,
                0,
            );
            assert_eq!(act, SinkAction::Continue);
            regs = r;
        }
        let (r, act) = sink.on_close(regs, 0, NodeKind::Array);
        assert_eq!(act, SinkAction::Continue);
        sink.finish_regs(r);
        let tape = sink.finish(0).expect("tape finish");

        let expected = DiffValue::Array(vec![
            DiffValue::Date32(19_723),
            DiffValue::Date32(-5),
            DiffValue::Timestamp64 {
                ticks: 1_700_000_000,
                tz_id: 0,
                unit: 0,
            },
            DiffValue::Timestamp64 {
                ticks: 1_700_000_000_123,
                tz_id: 1,
                unit: 1,
            },
            DiffValue::Timestamp64 {
                ticks: -1_000_000,
                tz_id: 42,
                unit: 2,
            },
            DiffValue::Timestamp64 {
                ticks: 1_700_000_000_000_000_999,
                tz_id: 7,
                unit: 3,
            },
        ]);
        assert_eq!(DiffValue::from_tape(&tape, 0), expected);

        // 4. `from_scalar` / `to_scalar` round-trips for Date32 and all 4 TimeUnits.
        #[cfg(feature = "__columnar")]
        {
            use crate::model::columnar::{ScalarValue as SV, TimeUnit};

            for d in [19_723i32, 0, -5] {
                let sv = SV::Date32(d);
                let dv = DiffValue::from_scalar(&sv);
                assert_eq!(dv, DiffValue::Date32(d));
                assert_eq!(dv.to_scalar(), sv);
            }
            for (tu, (ticks, tz_id, unit)) in [
                TimeUnit::Second,
                TimeUnit::Millisecond,
                TimeUnit::Microsecond,
                TimeUnit::Nanosecond,
            ]
            .into_iter()
            .zip(ts_cases)
            {
                let sv = SV::Timestamp64 {
                    ticks,
                    tz_id,
                    unit: tu,
                };
                let dv = DiffValue::from_scalar(&sv);
                assert_eq!(dv, DiffValue::Timestamp64 { ticks, tz_id, unit });
                assert_eq!(dv.to_scalar(), sv);
            }
        }

        // 5. `to_value_spec` lowering.
        assert_eq!(d_pos.to_value_spec(), Ok(ValueSpec::Int(19_723)));
        assert_eq!(d_neg.to_value_spec(), Ok(ValueSpec::Int(-5)));
        for &(ticks, tz_id, unit) in &ts_cases {
            let dv = DiffValue::Timestamp64 { ticks, tz_id, unit };
            assert_eq!(dv.to_value_spec(), Ok(ValueSpec::Int(ticks)));
        }

        // 6. `write_diff_value_fmt` in strict and display modes.
        for (dv, display_want) in [
            (DiffValue::Date32(19_723), "\"date(19723)\""),
            (DiffValue::Date32(-5), "\"date(-5)\""),
            (
                DiffValue::Timestamp64 {
                    ticks: 1_700_000_000,
                    tz_id: 0,
                    unit: 0,
                },
                "\"ts(1700000000,u=0,tz=0)\"",
            ),
            (
                DiffValue::Timestamp64 {
                    ticks: 1_700_000_000_123,
                    tz_id: 1,
                    unit: 1,
                },
                "\"ts(1700000000123,u=1,tz=1)\"",
            ),
            (
                DiffValue::Timestamp64 {
                    ticks: -1_000_000,
                    tz_id: 42,
                    unit: 2,
                },
                "\"ts(-1000000,u=2,tz=42)\"",
            ),
            (
                DiffValue::Timestamp64 {
                    ticks: 1_700_000_000_000_000_999,
                    tz_id: 7,
                    unit: 3,
                },
                "\"ts(1700000000000000999,u=3,tz=7)\"",
            ),
        ] {
            let mut strict_out = Vec::new();
            assert!(matches!(
                write_diff_value_fmt(&dv, &mut strict_out, 0, true),
                Err(DiffError::UnspellableValue(_))
            ));
            let mut display_out = Vec::new();
            write_diff_value_fmt(&dv, &mut display_out, 0, false).unwrap();
            assert_eq!(core::str::from_utf8(&display_out).unwrap(), display_want);
            assert_eq!(dv.to_display_json(), display_want);
        }
    }
}
