//! Canonical non-generic columnar builders shared across formats (`no_std + alloc`, zero `unsafe`).
//!
//! Provides:
//! - [`try_new_inlined_view_fast`]: 13-arm const-generic `0..=12` inline [`StringView`] constructor.
//! - [`PackGrowth`] & [`StringViewPacker`]: non-generic arena-backed [`StringView`] packer using a
//!   runtime chunk limit evaluated only on block flushes (never parameterized over `const PACK_LIMIT`).
//! - [`AdaptiveColStorage`]: non-generic dynamic column widening state machine
//!   (`AllNull -> Int64 { has_gt_2p53 } -> Float64 { was_int } -> Variant`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec::Vec;

use super::variant::{VariantColumn, VariantMeta, variant_enc};
use super::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType,
    ScalarValue, StringView, TrackedBuf, ValidityBitmap,
};

/// Exact IEEE-754 `f64` integer magnitude limit (`2^53`).
pub(crate) const F64_EXACT_INT_LIMIT: u64 = 1u64 << 53;

/// Error returned by [`StringViewPacker`] operations without allocating error strings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub(crate) enum PackError {
    /// Byte payload, buffer index, or buffer offset exceeds Arrow `i32::MAX` / configured limit.
    LimitExceeded,
    /// Allocation or memory-budget reservation failed.
    OutOfMemory,
}

/// Runtime backing-buffer chunk limit for [`StringViewPacker`].
///
/// Kept as a runtime parameter rather than a const generic so the packer struct and all
/// block-flush logic compile once across all formats.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub(crate) struct PackGrowth(pub(crate) usize);

#[allow(dead_code)]
impl PackGrowth {
    /// Maximum buffer chunk size used for fixed-limit packers (`1 MiB`).
    pub(crate) const DEFAULT_FIXED_1M: Self = Self::fixed(1 << 20);

    /// Creates a fixed maximum chunk size limit (clamped to `i32::MAX` at flush time).
    #[inline]
    pub(crate) const fn fixed(max_chunk: usize) -> Self {
        Self(max_chunk)
    }

    #[inline]
    fn limit_for(self) -> usize {
        self.0.min(i32::MAX as usize)
    }
}

/// Constructs an inline [`StringView`] for a compile-time-known length `LEN <= 12`.
///
/// Emits fixed-size register stores without calling `ptr::copy_non_overlapping` for short strings.
#[inline(always)]
#[allow(dead_code)]
fn make_inlined_view<const LEN: usize>(bytes: &[u8]) -> StringView {
    const {
        assert!(LEN <= 12);
    }
    debug_assert_eq!(bytes.len(), LEN);
    let mut lo = [0u8; 4];
    let mut hi = [0u8; 8];
    if LEN <= 4 {
        lo[..LEN].copy_from_slice(&bytes[..LEN]);
    } else {
        lo.copy_from_slice(&bytes[..4]);
        hi[..LEN - 4].copy_from_slice(&bytes[4..LEN]);
    }
    StringView::from_inline_masked(LEN as u32, u32::from_le_bytes(lo), u64::from_le_bytes(hi))
}

/// Constructs an inline [`StringView`] via the 13-arm const-generic dispatch table (`0..=12`),
/// returning `None` if `bytes.len() > 12`.
#[inline]
#[allow(dead_code)]
pub(crate) fn try_new_inlined_view_fast(bytes: &[u8]) -> Option<StringView> {
    Some(match bytes.len() {
        0 => make_inlined_view::<0>(bytes),
        1 => make_inlined_view::<1>(bytes),
        2 => make_inlined_view::<2>(bytes),
        3 => make_inlined_view::<3>(bytes),
        4 => make_inlined_view::<4>(bytes),
        5 => make_inlined_view::<5>(bytes),
        6 => make_inlined_view::<6>(bytes),
        7 => make_inlined_view::<7>(bytes),
        8 => make_inlined_view::<8>(bytes),
        9 => make_inlined_view::<9>(bytes),
        10 => make_inlined_view::<10>(bytes),
        11 => make_inlined_view::<11>(bytes),
        12 => make_inlined_view::<12>(bytes),
        _ => return None,
    })
}

/// Prepares `buf` for appending `needed` bytes, flushing into `buffers` if adding `needed` would
/// exceed `limit`. Returns `(buf_idx, offset)` for the upcoming write.
#[inline]
#[allow(dead_code)]
pub(crate) fn prepare_pack_buf_with_limit(
    needed: usize,
    limit: usize,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(u32, u32), PackError> {
    let limit = limit.min(i32::MAX as usize);
    if needed > i32::MAX as usize {
        return Err(PackError::LimitExceeded);
    }
    let will_flush = !buf.is_empty() && buf.len().saturating_add(needed) > limit;
    let next_bidx = if will_flush {
        buffers.len().checked_add(1)
    } else {
        Some(buffers.len())
    }
    .filter(|&i| i <= i32::MAX as usize)
    .ok_or(PackError::LimitExceeded)?;
    let next_off = if will_flush { 0 } else { buf.len() };
    if next_off > i32::MAX as usize {
        return Err(PackError::LimitExceeded);
    }
    if will_flush {
        flush_pack_buf_inner(buf, buffers, budget)?;
    }
    buf.try_reserve(needed)
        .map_err(|_| PackError::OutOfMemory)?;
    Ok((next_bidx as u32, next_off as u32))
}

/// RAII guard for a byte reservation against a [`BudgetAccount`].
///
/// Releases remaining reserved bytes on drop (including early returns and panics) unless
/// ownership is transferred out via [`Self::disarm`].
#[allow(dead_code)]
struct BudgetGuard<'a> {
    acct: Option<&'a Arc<dyn BudgetAccount>>,
    bytes: usize,
}

#[allow(dead_code)]
impl<'a> BudgetGuard<'a> {
    #[inline]
    fn reserve(acct: Option<&'a Arc<dyn BudgetAccount>>, bytes: usize) -> Option<Self> {
        if let Some(a) = acct
            && bytes > 0
            && !a.try_reserve(bytes)
        {
            return None;
        }
        Some(Self { acct, bytes })
    }

    #[inline]
    fn reconcile(&mut self, actual: usize) -> bool {
        let Some(a) = self.acct else {
            self.bytes = actual;
            return true;
        };
        if actual < self.bytes {
            a.release(self.bytes - actual);
            self.bytes = actual;
            true
        } else if actual > self.bytes {
            let extra = actual - self.bytes;
            if !a.try_reserve(extra) {
                return false;
            }
            self.bytes = actual;
            true
        } else {
            true
        }
    }

    #[inline]
    fn disarm(mut self) {
        self.bytes = 0;
        self.acct = None;
    }

    /// Transfers `data` and this guard's reservation into a [`BufferBacking`], building
    /// [`TrackedBuf`] before disarming so any unwind releases the reservation exactly once.
    #[inline]
    fn into_backing(self, data: Vec<u8>) -> BufferBacking<'static> {
        if let Some(acct) = self.acct
            && self.bytes > 0
        {
            let tracked = TrackedBuf::with_budget(data, self.bytes, Arc::clone(acct));
            self.disarm();
            BufferBacking::from_tracked(Arc::new(tracked))
        } else {
            self.disarm();
            BufferBacking::from_vec(data)
        }
    }
}

impl Drop for BudgetGuard<'_> {
    #[inline]
    fn drop(&mut self) {
        if self.bytes > 0
            && let Some(a) = self.acct
        {
            a.release(self.bytes);
        }
    }
}

/// Flushes a non-empty `buf` into `buffers` with optional budget tracking.
///
/// Marked `#[inline(never)]` (without `#[cold]`) to keep hot append wrappers compact without
/// propagating LLVM cold inline-cost penalties upward on Apple Silicon.
#[inline(never)]
#[allow(dead_code)]
fn flush_pack_buf_inner(
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), PackError> {
    if buf.is_empty() {
        return Ok(());
    }
    let len = buf.len();
    let guard = BudgetGuard::reserve(budget, len).ok_or(PackError::OutOfMemory)?;
    let flushed = core::mem::take(buf);
    let _ = buffers.push(guard.into_backing(flushed));
    Ok(())
}

/// Resolves the bytes referenced by `view` stored in `(cur_buf, buffers)`.
#[inline]
#[allow(dead_code)]
fn resolve_view_bytes<'a>(
    view: &'a StringView,
    cur_buf: &'a [u8],
    buffers: &'a BufferBackingList<'static>,
) -> &'a [u8] {
    if let Some(inline) = view.inline_bytes() {
        return inline;
    }
    let bidx = view.buf_idx().expect("outline view has buf_idx") as usize;
    let off = view.offset().expect("outline view has offset") as usize;
    let len = view.len();
    if bidx < buffers.len() {
        &buffers.as_slice()[bidx].as_slice()[off..off + len]
    } else {
        debug_assert_eq!(bidx, buffers.len());
        &cur_buf[off..off + len]
    }
}

/// Non-generic Arrow `StringView`/`BinaryView` packer owning views, active chunk, and completed
/// backing buffers.
#[allow(dead_code)]
pub(crate) struct StringViewPacker {
    pub(crate) views: Vec<StringView>,
    pack: Vec<u8>,
    buffers: BufferBackingList<'static>,
    growth: PackGrowth,
}

#[allow(dead_code)]
impl StringViewPacker {
    /// Creates an empty packer pre-allocating space for `cap` views.
    #[inline]
    pub(crate) fn with_capacity(cap: usize, growth: PackGrowth) -> Self {
        Self {
            views: Vec::with_capacity(cap),
            pack: Vec::new(),
            buffers: BufferBackingList::Empty,
            growth,
        }
    }

    /// Appends an empty inline view.
    #[inline]
    pub(crate) fn push_empty(&mut self) {
        self.views.push(StringView::EMPTY);
    }

    /// Appends `bytes` as either an inline (`0..=12 B`) or outline view.
    ///
    /// For payloads larger than the current chunk limit, emits a dedicated exact-sized backing
    /// buffer so subsequent small strings do not share an oversized chunk.
    #[inline]
    pub(crate) fn push_bytes(
        &mut self,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if let Some(sv) = try_new_inlined_view_fast(bytes) {
            self.views.push(sv);
            return Ok(());
        }
        self.push_long_encoded(bytes.len(), |dst| dst.extend_from_slice(bytes), budget)
    }

    #[inline(never)]
    fn push_long_encoded(
        &mut self,
        needed: usize,
        encode: impl FnOnce(&mut Vec<u8>),
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if needed > i32::MAX as usize {
            return Err(PackError::LimitExceeded);
        }
        let limit = self.growth.limit_for();
        if needed > limit {
            let next_idx = self
                .buffers
                .len()
                .checked_add(usize::from(!self.pack.is_empty()))
                .filter(|&i| i <= i32::MAX as usize)
                .ok_or(PackError::LimitExceeded)? as u32;
            let mut guard = BudgetGuard::reserve(budget, needed).ok_or(PackError::OutOfMemory)?;
            let mut owned = Vec::new();
            owned
                .try_reserve_exact(needed)
                .map_err(|_| PackError::OutOfMemory)?;
            encode(&mut owned);
            if !guard.reconcile(owned.len()) {
                return Err(PackError::OutOfMemory);
            }
            let sv =
                StringView::try_new_outline(&owned, next_idx, 0).ok_or(PackError::LimitExceeded)?;
            flush_pack_buf_inner(&mut self.pack, &mut self.buffers, budget)?;
            let bk = guard.into_backing(owned);
            let idx = self.buffers.push(bk);
            debug_assert_eq!(idx, next_idx);
            self.views.push(sv);
            return Ok(());
        }
        let (bidx, off) =
            prepare_pack_buf_with_limit(needed, limit, &mut self.pack, &mut self.buffers, budget)?;
        let start = self.pack.len();
        encode(&mut self.pack);
        let Some(sv) = StringView::try_new_outline(&self.pack[start..], bidx, off) else {
            self.pack.truncate(start);
            return Err(PackError::LimitExceeded);
        };
        self.views.push(sv);
        Ok(())
    }

    /// Appends a UTF-8 string encoded as Parquet VARIANT v1 bytes.
    #[inline]
    pub(crate) fn push_variant_str(
        &mut self,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if let Some(inline) = variant_enc::short_str_view(bytes) {
            self.views.push(inline);
            return Ok(());
        }
        let header_len = if bytes.len() <= 63 { 1usize } else { 5usize };
        let needed = header_len
            .checked_add(bytes.len())
            .ok_or(PackError::LimitExceeded)?;
        self.push_long_encoded(needed, |dst| variant_enc::encode_str(dst, bytes), budget)
    }

    /// Appends a binary slice encoded as Parquet VARIANT v1 bytes.
    #[inline]
    pub(crate) fn push_variant_binary(
        &mut self,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if let Some(inline) = variant_enc::short_binary_view(bytes) {
            self.views.push(inline);
            return Ok(());
        }
        let needed = 5usize
            .checked_add(bytes.len())
            .ok_or(PackError::LimitExceeded)?;
        self.push_long_encoded(needed, |dst| variant_enc::encode_binary(dst, bytes), budget)
    }

    /// Flushes any pending bytes in `pack` into `buffers`.
    #[inline]
    fn flush(&mut self, budget: Option<&Arc<dyn BudgetAccount>>) -> Result<(), PackError> {
        flush_pack_buf_inner(&mut self.pack, &mut self.buffers, budget)
    }

    /// Finalizes this packer into a [`ColumnVector<'static>`] with `ColumnData::StringView`.
    pub(crate) fn into_column_vector(
        mut self,
        lt: LogicalType,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        self.flush(budget)?;
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::StringView {
                views: self.views,
                buffers: self.buffers,
            },
            validity,
        ))
    }

    /// Finalizes this packer into a [`ColumnVector<'static>`] with `ColumnData::Variant`
    /// using empty metadata (primitive-only variant values).
    pub(crate) fn into_variant_column(
        self,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        self.into_variant_column_with_meta(VariantMeta::empty(), validity, budget)
    }

    /// Finalizes this packer into a [`ColumnVector<'static>`] with `ColumnData::Variant`
    /// using caller-provided metadata.
    pub(crate) fn into_variant_column_with_meta(
        mut self,
        meta: VariantMeta,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        self.flush(budget)?;
        Ok(ColumnVector::with_validity(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                meta,
                self.views,
                self.buffers,
            ))),
            validity,
        ))
    }
}

/// Marks row `row_idx` as null, lazily allocating `valid` as all-valid up to `row_idx`.
#[inline]
#[allow(dead_code)]
pub(crate) fn mark_null(valid: &mut Option<ValidityBitmap>, row_idx: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(row_idx));
    debug_assert_eq!(bm.len(), row_idx);
    bm.push(false);
}

/// Marks the next row as valid if `valid` has already been allocated.
#[inline]
#[allow(dead_code)]
pub(crate) fn mark_valid(valid: &mut Option<ValidityBitmap>) {
    if let Some(bm) = valid.as_mut() {
        bm.push(true);
    }
}

/// Creates a lazy validity bitmap containing `null_prefix` leading nulls followed by one valid
/// bit (or `None` when `null_prefix == 0`).
#[inline]
#[allow(dead_code)]
fn all_null_then_valid(null_prefix: usize) -> Option<ValidityBitmap> {
    if null_prefix == 0 {
        None
    } else {
        let mut bm = ValidityBitmap::all_null(null_prefix);
        bm.push(true);
        Some(bm)
    }
}

/// Non-generic dynamic column accumulator tracking `Null -> Int64(has_gt_2p53) -> Float64(was_int)
/// -> Variant` and `Utf8`/`Binary` widening with lazy null bitmaps.
#[allow(dead_code)]
pub(crate) enum AdaptiveColStorage {
    /// All observed rows so far are `NULL`.
    AllNull,
    /// Homogeneous `i64` column tracking whether any valid value satisfies `|v| > 2^53`.
    Int64 {
        vals: Vec<i64>,
        valid: Option<ValidityBitmap>,
        has_gt_2p53: bool,
    },
    /// Homogeneous `f64` column with lazy `was_int` bitmap if `Int64` and `Float64` mixed.
    Float64 {
        vals: Vec<f64>,
        valid: Option<ValidityBitmap>,
        was_int: Option<ValidityBitmap>,
    },
    /// Homogeneous UTF-8 string view column.
    Utf8 {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    /// Homogeneous binary view column.
    Binary {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    /// Heterogeneous primitive VARIANT v1 column.
    Variant {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
}

#[allow(dead_code)]
impl AdaptiveColStorage {
    #[inline]
    fn assert_aligned(&self, expected_len: usize) {
        match self {
            Self::AllNull => {}
            Self::Int64 { vals, valid, .. } => {
                debug_assert_eq!(vals.len(), expected_len);
                debug_assert!(valid.as_ref().is_none_or(|bm| bm.len() == expected_len));
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                debug_assert_eq!(vals.len(), expected_len);
                debug_assert!(valid.as_ref().is_none_or(|bm| bm.len() == expected_len));
                debug_assert!(was_int.as_ref().is_none_or(|bm| bm.len() == expected_len));
            }
            Self::Utf8 { packer, valid }
            | Self::Binary { packer, valid }
            | Self::Variant { packer, valid } => {
                debug_assert_eq!(packer.views.len(), expected_len);
                debug_assert!(valid.as_ref().is_none_or(|bm| bm.len() == expected_len));
            }
        }
    }

    /// Appends a `NULL` row at `row_idx`.
    #[inline]
    pub(crate) fn push_null(&mut self, row_idx: usize) {
        self.assert_aligned(row_idx);
        match self {
            Self::AllNull => {}
            Self::Int64 { vals, valid, .. } => {
                vals.push(0);
                mark_null(valid, row_idx);
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                vals.push(0.0);
                mark_null(valid, row_idx);
                if let Some(w) = was_int.as_mut() {
                    w.push(false);
                }
            }
            Self::Utf8 { packer, valid } | Self::Binary { packer, valid } => {
                packer.push_empty();
                mark_null(valid, row_idx);
            }
            Self::Variant { packer, valid } => {
                packer.views.push(VariantColumn::null_view());
                mark_null(valid, row_idx);
            }
        }
    }

    /// Promotes any column state into `Self::Variant`, preserving exact integer vs float identity.
    #[inline(never)]
    fn promote_to_variant(
        &mut self,
        row_idx: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if matches!(self, Self::Variant { .. }) {
            return Ok(());
        }
        let mut packer = StringViewPacker::with_capacity(row_idx + 1, growth);
        // Populate fallible string/binary arms while borrowing `self` so an error preserves the
        // existing column state instead of leaving `Self::AllNull`.
        match self {
            Self::Utf8 { packer: old, valid } => {
                for (i, sv) in old.views.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        let bytes = resolve_view_bytes(sv, &old.pack, &old.buffers);
                        packer.push_variant_str(bytes, budget)?;
                    } else {
                        packer.views.push(VariantColumn::null_view());
                    }
                }
                let valid = core::mem::take(valid);
                *self = Self::Variant { packer, valid };
                return Ok(());
            }
            Self::Binary { packer: old, valid } => {
                for (i, sv) in old.views.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        let bytes = resolve_view_bytes(sv, &old.pack, &old.buffers);
                        packer.push_variant_binary(bytes, budget)?;
                    } else {
                        packer.views.push(VariantColumn::null_view());
                    }
                }
                let valid = core::mem::take(valid);
                *self = Self::Variant { packer, valid };
                return Ok(());
            }
            _ => {}
        }
        let valid = match core::mem::replace(self, Self::AllNull) {
            Self::AllNull => {
                packer.views.resize(row_idx, VariantColumn::null_view());
                (row_idx > 0).then(|| ValidityBitmap::all_null(row_idx))
            }
            Self::Int64 { vals, valid, .. } => {
                for (i, &v) in vals.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        packer.views.push(variant_enc::int64_view(v));
                    } else {
                        packer.views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                for (i, &f) in vals.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        if was_int.as_ref().is_some_and(|w| w.is_valid(i)) {
                            packer.views.push(variant_enc::int64_view(f as i64));
                        } else {
                            packer.views.push(variant_enc::f64_view(f));
                        }
                    } else {
                        packer.views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Utf8 { .. } | Self::Binary { .. } | Self::Variant { .. } => unreachable!(),
        };
        *self = Self::Variant { packer, valid };
        Ok(())
    }

    /// Appends a signed 64-bit integer, tracking `|v| > 2^53` and promoting to `Float64` or
    /// `Variant` as needed.
    #[inline]
    pub(crate) fn push_int(
        &mut self,
        row_idx: usize,
        v: i64,
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.assert_aligned(row_idx);
        let gt = v.unsigned_abs() > F64_EXACT_INT_LIMIT;
        match self {
            Self::AllNull => {
                let mut vals = Vec::with_capacity(cap.max(row_idx + 1));
                vals.resize(row_idx, 0);
                vals.push(v);
                *self = Self::Int64 {
                    vals,
                    valid: all_null_then_valid(row_idx),
                    has_gt_2p53: gt,
                };
            }
            Self::Int64 {
                vals,
                valid,
                has_gt_2p53,
            } => {
                *has_gt_2p53 |= gt;
                vals.push(v);
                mark_valid(valid);
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } if !gt => {
                vals.push(v as f64);
                mark_valid(valid);
                let wi = was_int.get_or_insert_with(|| ValidityBitmap::all_null(row_idx));
                wi.push(true);
            }
            Self::Variant { packer, valid } => {
                packer.views.push(variant_enc::int64_view(v));
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, growth, budget)?;
                if let Self::Variant { packer, valid } = self {
                    packer.views.push(variant_enc::int64_view(v));
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    /// Appends a 64-bit float, promoting `Int64 -> Float64` only when `!has_gt_2p53` and
    /// otherwise directly to `Variant`.
    #[inline]
    pub(crate) fn push_float(
        &mut self,
        row_idx: usize,
        f: f64,
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.assert_aligned(row_idx);
        match self {
            Self::AllNull => {
                let mut vals = Vec::with_capacity(cap.max(row_idx + 1));
                vals.resize(row_idx, 0.0);
                vals.push(f);
                *self = Self::Float64 {
                    vals,
                    valid: all_null_then_valid(row_idx),
                    was_int: None,
                };
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                vals.push(f);
                mark_valid(valid);
                if let Some(w) = was_int.as_mut() {
                    w.push(false);
                }
            }
            Self::Int64 {
                has_gt_2p53: false, ..
            } => {
                self.promote_i64_to_f64_and_push(row_idx, f);
            }
            Self::Variant { packer, valid } => {
                packer.views.push(variant_enc::f64_view(f));
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, growth, budget)?;
                if let Self::Variant { packer, valid } = self {
                    packer.views.push(variant_enc::f64_view(f));
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    #[inline(never)]
    fn promote_i64_to_f64_and_push(&mut self, row_idx: usize, f: f64) {
        let Self::Int64 {
            vals, mut valid, ..
        } = core::mem::replace(self, Self::AllNull)
        else {
            unreachable!()
        };
        let mut fvals = Vec::with_capacity(vals.capacity().max(row_idx + 1));
        for (i, &v) in vals.iter().enumerate() {
            if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                fvals.push(v as f64);
            } else {
                fvals.push(0.0);
            }
        }
        fvals.push(f);
        let mut wi = match valid.as_ref() {
            Some(bm) => bm.clone(),
            None => ValidityBitmap::all_valid(vals.len()),
        };
        wi.push(false);
        mark_valid(&mut valid);
        *self = Self::Float64 {
            vals: fvals,
            valid,
            was_int: Some(wi),
        };
    }

    /// Appends a UTF-8 string payload, promoting to `Variant` on type drift.
    #[inline]
    pub(crate) fn push_str(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.assert_aligned(row_idx);
        match self {
            Self::AllNull => {
                let mut packer = StringViewPacker::with_capacity(cap.max(row_idx + 1), growth);
                packer.views.resize(row_idx, StringView::EMPTY);
                packer.push_bytes(bytes, budget)?;
                *self = Self::Utf8 {
                    packer,
                    valid: all_null_then_valid(row_idx),
                };
            }
            Self::Utf8 { packer, valid } => {
                packer.push_bytes(bytes, budget)?;
                mark_valid(valid);
            }
            Self::Variant { packer, valid } => {
                packer.push_variant_str(bytes, budget)?;
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, growth, budget)?;
                if let Self::Variant { packer, valid } = self {
                    packer.push_variant_str(bytes, budget)?;
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    /// Appends a raw binary payload, promoting to `Variant` on type drift.
    #[inline]
    pub(crate) fn push_blob(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.assert_aligned(row_idx);
        match self {
            Self::AllNull => {
                let mut packer = StringViewPacker::with_capacity(cap.max(row_idx + 1), growth);
                packer.views.resize(row_idx, StringView::EMPTY);
                packer.push_bytes(bytes, budget)?;
                *self = Self::Binary {
                    packer,
                    valid: all_null_then_valid(row_idx),
                };
            }
            Self::Binary { packer, valid } => {
                packer.push_bytes(bytes, budget)?;
                mark_valid(valid);
            }
            Self::Variant { packer, valid } => {
                packer.push_variant_binary(bytes, budget)?;
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, growth, budget)?;
                if let Self::Variant { packer, valid } = self {
                    packer.push_variant_binary(bytes, budget)?;
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    /// Finalizes this accumulator into a [`ColumnVector<'static>`].
    pub(crate) fn finish(
        self,
        rows: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        self.assert_aligned(rows);
        match self {
            Self::AllNull => Ok(ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: rows,
                },
            )),
            Self::Int64 { vals, valid, .. } => Ok(ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vals),
                valid,
            )),
            Self::Float64 { vals, valid, .. } => Ok(ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vals),
                valid,
            )),
            Self::Utf8 { packer, valid } => {
                packer.into_column_vector(LogicalType::Utf8, valid, budget)
            }
            Self::Binary { packer, valid } => {
                packer.into_column_vector(LogicalType::Binary, valid, budget)
            }
            Self::Variant { packer, valid } => packer.into_variant_column(valid, budget),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inlined_view_all_lengths_0_to_12() {
        let src = b"0123456789ab";
        for len in 0..=12 {
            let slice = &src[..len];
            let sv = try_new_inlined_view_fast(slice).expect("inline <= 12");
            assert!(sv.is_inline());
            assert_eq!(sv.inline_bytes(), Some(slice));
            assert_eq!(sv, StringView::new_inline(slice));
        }
        assert!(try_new_inlined_view_fast(b"0123456789abc").is_none());
    }

    #[test]
    fn string_view_packer_fixed_chunk_and_oversized_variant() {
        let growth = PackGrowth::fixed(16);
        let mut packer = StringViewPacker::with_capacity(5, growth);
        packer.push_bytes(b"short", None).unwrap();
        packer.push_bytes(b"0123456789abcdef", None).unwrap();
        packer.push_bytes(b"fedcba9876543210x", None).unwrap();
        let big = alloc::vec![b'z'; 40];
        packer.push_variant_str(&big, None).unwrap();
        packer.push_variant_binary(&big, None).unwrap();
        let col = packer
            .into_column_vector(LogicalType::Utf8, None, None)
            .unwrap();
        let ColumnData::StringView { views, buffers } = col.data else {
            panic!("expected StringView");
        };
        assert_eq!(views.len(), 5);
        assert_eq!(views[0].as_bytes(buffers.as_slice()), b"short");
        assert_eq!(views[1].as_bytes(buffers.as_slice()), b"0123456789abcdef");
        assert_eq!(views[2].as_bytes(buffers.as_slice()), b"fedcba9876543210x");
        let mut exp_str = Vec::new();
        variant_enc::encode_str(&mut exp_str, &big);
        let mut exp_bin = Vec::new();
        variant_enc::encode_binary(&mut exp_bin, &big);
        assert_eq!(views[3].as_bytes(buffers.as_slice()), exp_str.as_slice());
        assert_eq!(views[4].as_bytes(buffers.as_slice()), exp_bin.as_slice());
        let b3 = views[3].buf_idx().unwrap() as usize;
        let b4 = views[4].buf_idx().unwrap() as usize;
        assert_ne!(b3, b4);
        assert_eq!(buffers.as_slice()[b3].as_slice().len(), exp_str.len());
        assert_eq!(buffers.as_slice()[b4].as_slice().len(), exp_bin.len());
    }

    #[test]
    fn adaptive_col_storage_preserves_gt_2p53() {
        use crate::model::columnar::VariantRef;

        // Exact ±2^53 boundaries still widen losslessly to Float64 (both int->float and float->int).
        for boundary in [1i64 << 53, -(1i64 << 53)] {
            let mut col = AdaptiveColStorage::AllNull;
            col.push_null(0);
            col.push_int(1, boundary, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            col.push_float(2, 1.5, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            let out = col.finish(3, None).unwrap();
            assert_eq!(out.logical_type, LogicalType::Float64);
            assert!(!out.is_valid(0));
            assert!(out.is_valid(1));
            assert!(out.is_valid(2));
            let ColumnData::FlatF64(vals) = &out.data else {
                panic!("expected FlatF64 for boundary {boundary}");
            };
            assert_eq!(vals[1], boundary as f64);
            assert_eq!(vals[2], 1.5);

            let mut rev = AdaptiveColStorage::AllNull;
            rev.push_float(0, 1.5, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            rev.push_int(1, boundary, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            let rev_out = rev.finish(2, None).unwrap();
            assert_eq!(rev_out.logical_type, LogicalType::Float64);
            let ColumnData::FlatF64(vals) = &rev_out.data else {
                panic!("expected FlatF64 for reverse boundary {boundary}");
            };
            assert_eq!(vals[0], 1.5);
            assert_eq!(vals[1], boundary as f64);
        }

        // Magnitudes > 2^53 (positive, negative, and i64::MIN) promote directly to Variant.
        for large in [(1i64 << 53) + 1, -(1i64 << 53) - 1, i64::MIN] {
            let mut col = AdaptiveColStorage::AllNull;
            col.push_null(0);
            col.push_int(1, large, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            col.push_float(2, 1.5, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            let out = col.finish(3, None).unwrap();
            assert_eq!(out.logical_type, LogicalType::Variant);
            assert!(!out.is_valid(0));
            assert!(out.is_valid(1));
            assert!(out.is_valid(2));
            assert!(matches!(
                out.variant_ref_at(1),
                Some(VariantRef::Int64(v)) if v == large
            ));
            assert!(matches!(
                out.variant_ref_at(2),
                Some(VariantRef::Float64(f)) if f == 1.5
            ));

            let mut rev = AdaptiveColStorage::AllNull;
            rev.push_float(0, 1.5, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            rev.push_int(1, large, 4, PackGrowth::DEFAULT_FIXED_1M, None)
                .unwrap();
            let rev_out = rev.finish(2, None).unwrap();
            assert_eq!(rev_out.logical_type, LogicalType::Variant);
            assert!(matches!(
                rev_out.variant_ref_at(0),
                Some(VariantRef::Float64(f)) if f == 1.5
            ));
            assert!(matches!(
                rev_out.variant_ref_at(1),
                Some(VariantRef::Int64(v)) if v == large
            ));
        }
    }

    #[test]
    fn string_view_packer_denies_oversized_before_allocating() {
        use core::sync::atomic::{AtomicBool, Ordering};

        let budget_impl = Arc::new(RecordingBudget::new(32));
        let budget: Arc<dyn BudgetAccount> = budget_impl.clone();

        let mut packer = StringViewPacker::with_capacity(2, PackGrowth::fixed(16));
        packer
            .push_bytes(b"0123456789abcdef", Some(&budget))
            .unwrap();
        let encode_called = AtomicBool::new(false);
        let err = packer.push_long_encoded(
            64,
            |dst| {
                encode_called.store(true, Ordering::Relaxed);
                dst.resize(64, b'x');
            },
            Some(&budget),
        );
        assert_eq!(err, Err(PackError::OutOfMemory));
        assert!(budget_impl.was_denied());
        assert!(!encode_called.load(Ordering::Relaxed));
        assert_eq!(budget_impl.used(), 0);
        // Existing in-flight chunk was not flushed on denial.
        assert_eq!(packer.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);
    }

    struct RecordingBudget {
        cap: usize,
        used: core::sync::atomic::AtomicUsize,
        denied: core::sync::atomic::AtomicBool,
    }

    impl RecordingBudget {
        fn new(cap: usize) -> Self {
            Self {
                cap,
                used: core::sync::atomic::AtomicUsize::new(0),
                denied: core::sync::atomic::AtomicBool::new(false),
            }
        }

        fn used(&self) -> usize {
            self.used.load(core::sync::atomic::Ordering::Relaxed)
        }

        fn was_denied(&self) -> bool {
            self.denied.load(core::sync::atomic::Ordering::Relaxed)
        }
    }

    impl BudgetAccount for RecordingBudget {
        fn try_reserve(&self, bytes: usize) -> bool {
            use core::sync::atomic::Ordering;
            let mut cur = self.used.load(Ordering::Relaxed);
            loop {
                let Some(next) = cur.checked_add(bytes) else {
                    self.denied.store(true, Ordering::Relaxed);
                    return false;
                };
                if next > self.cap {
                    self.denied.store(true, Ordering::Relaxed);
                    return false;
                }
                match self.used.compare_exchange_weak(
                    cur,
                    next,
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => return true,
                    Err(actual) => cur = actual,
                }
            }
        }

        fn release(&self, bytes: usize) {
            self.used
                .fetch_sub(bytes, core::sync::atomic::Ordering::Relaxed);
        }
    }

    #[test]
    fn budget_guard_reconcile_shrink_grow_accept_and_deny() {
        let budget_impl = Arc::new(RecordingBudget::new(64));
        let budget: Arc<dyn BudgetAccount> = budget_impl.clone();

        {
            let mut guard = BudgetGuard::reserve(Some(&budget), 40).unwrap();
            assert_eq!(budget_impl.used(), 40);

            // Shrink: releases excess immediately.
            assert!(guard.reconcile(16));
            assert_eq!(guard.bytes, 16);
            assert_eq!(budget_impl.used(), 16);

            // Grow accepted within cap.
            assert!(guard.reconcile(48));
            assert_eq!(guard.bytes, 48);
            assert_eq!(budget_impl.used(), 48);

            // Grow denied beyond cap leaves prior reservation intact.
            assert!(!guard.reconcile(80));
            assert!(budget_impl.was_denied());
            assert_eq!(guard.bytes, 48);
            assert_eq!(budget_impl.used(), 48);
        }
        // Drop releases the remaining 48 bytes.
        assert_eq!(budget_impl.used(), 0);
    }

    #[test]
    fn push_long_encoded_rolls_back_when_flush_denied() {
        let budget_impl = Arc::new(RecordingBudget::new(50));
        let budget: Arc<dyn BudgetAccount> = budget_impl.clone();

        let mut packer = StringViewPacker::with_capacity(4, PackGrowth::fixed(32));
        let in_flight = b"0123456789abcdefghij";
        assert_eq!(in_flight.len(), 20);
        packer.push_bytes(in_flight, Some(&budget)).unwrap();
        assert_eq!(budget_impl.used(), 0);
        assert_eq!(packer.pack.len(), 20);
        assert_eq!(packer.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);

        // `owned` reservation (40 <= 50) succeeds, but flushing the 20 B `pack` chunk
        // (40 + 20 = 60 > 50) is denied; `owned` must be released and packer state untouched.
        let err = packer.push_long_encoded(40, |dst| dst.resize(40, b'q'), Some(&budget));
        assert_eq!(err, Err(PackError::OutOfMemory));
        assert!(budget_impl.was_denied());
        assert_eq!(budget_impl.used(), 0);
        assert_eq!(packer.pack.as_slice(), in_flight);
        assert_eq!(packer.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);
        assert_eq!(
            resolve_view_bytes(&packer.views[0], &packer.pack, &packer.buffers),
            in_flight
        );
    }

    #[test]
    fn adaptive_col_storage_restores_was_int_on_variant_promotion() {
        use crate::model::columnar::VariantRef;

        // Path 1: Int64(<= 2^53) -> Float64 -> Int64(> 2^53)
        let mut c1 = AdaptiveColStorage::AllNull;
        c1.push_null(0);
        c1.push_int(1, 42, 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        c1.push_float(2, 3.5, 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        let big = (1i64 << 53) + 7;
        c1.push_int(3, big, 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        c1.push_null(4);
        let out1 = c1.finish(5, None).unwrap();
        assert_eq!(out1.logical_type, LogicalType::Variant);
        assert!(!out1.is_valid(0));
        assert!(matches!(
            out1.variant_ref_at(1),
            Some(VariantRef::Int64(42))
        ));
        assert!(matches!(out1.variant_ref_at(2), Some(VariantRef::Float64(f)) if f == 3.5));
        assert!(matches!(
            out1.variant_ref_at(3),
            Some(VariantRef::Int64(v)) if v == big
        ));
        assert!(!out1.is_valid(4));

        // Path 2: Float64 -> Int64(<= 2^53) -> Utf8
        let mut c2 = AdaptiveColStorage::AllNull;
        c2.push_float(0, 2.25, 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        c2.push_null(1);
        c2.push_int(2, -99, 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        c2.push_str(3, b"hello", 5, PackGrowth::DEFAULT_FIXED_1M, None)
            .unwrap();
        let out2 = c2.finish(4, None).unwrap();
        assert_eq!(out2.logical_type, LogicalType::Variant);
        assert!(matches!(out2.variant_ref_at(0), Some(VariantRef::Float64(f)) if f == 2.25));
        assert!(!out2.is_valid(1));
        assert!(matches!(
            out2.variant_ref_at(2),
            Some(VariantRef::Int64(-99))
        ));
        assert!(matches!(
            out2.variant_ref_at(3),
            Some(VariantRef::Str(b"hello"))
        ));
    }

    #[test]
    fn adaptive_col_storage_promotes_utf8_and_binary_all_view_locations_and_preserves_on_error() {
        use crate::model::columnar::VariantRef;

        let growth = PackGrowth::fixed(32);
        let inline = b"short";
        let flushed = b"0123456789abcdefghij";
        let in_pack = b"ABCDEFGHIJ0123456789";

        // Helper populates: row 0 = inline, row 1 = null, row 2 = flushed buffer, row 3 = in-flight pack.
        let populate = |is_utf8: bool| -> AdaptiveColStorage {
            let mut col = AdaptiveColStorage::AllNull;
            if is_utf8 {
                col.push_str(0, inline, 6, growth, None).unwrap();
                col.push_null(1);
                col.push_str(2, flushed, 6, growth, None).unwrap();
                col.push_str(3, in_pack, 6, growth, None).unwrap();
            } else {
                col.push_blob(0, inline, 6, growth, None).unwrap();
                col.push_null(1);
                col.push_blob(2, flushed, 6, growth, None).unwrap();
                col.push_blob(3, in_pack, 6, growth, None).unwrap();
            }
            match &col {
                AdaptiveColStorage::Utf8 { packer, .. }
                | AdaptiveColStorage::Binary { packer, .. } => {
                    assert_eq!(packer.buffers.len(), 1);
                    assert_eq!(packer.pack.as_slice(), in_pack);
                    assert!(packer.views[0].is_inline());
                }
                _ => panic!("expected Utf8/Binary before promotion"),
            }
            col
        };

        for is_utf8 in [true, false] {
            let mut col = populate(is_utf8);

            // Deny promotion (flushing 20 B pack + 20 B variant payload fails against cap = 10).
            let tight_budget: Arc<dyn BudgetAccount> = Arc::new(RecordingBudget::new(10));
            let err = col.promote_to_variant(4, growth, Some(&tight_budget));
            assert_eq!(err, Err(PackError::OutOfMemory));

            // Prior state must be fully preserved (never replaced with `AllNull`).
            match &col {
                AdaptiveColStorage::Utf8 { packer, valid } if is_utf8 => {
                    assert_eq!(packer.views.len(), 4);
                    assert_eq!(packer.buffers.len(), 1);
                    assert_eq!(packer.pack.as_slice(), in_pack);
                    assert!(!valid.as_ref().unwrap().is_valid(1));
                }
                AdaptiveColStorage::Binary { packer, valid } if !is_utf8 => {
                    assert_eq!(packer.views.len(), 4);
                    assert_eq!(packer.buffers.len(), 1);
                    assert_eq!(packer.pack.as_slice(), in_pack);
                    assert!(!valid.as_ref().unwrap().is_valid(1));
                }
                _ => panic!("state clobbered on failed promote_to_variant"),
            }

            // Now promote with sufficient budget and verify every row.
            col.push_int(4, 7, 6, growth, None).unwrap();
            let out = col.finish(5, None).unwrap();
            assert_eq!(out.logical_type, LogicalType::Variant);
            assert!(!out.is_valid(1));
            assert!(matches!(out.variant_ref_at(4), Some(VariantRef::Int64(7))));
            if is_utf8 {
                assert!(matches!(
                    out.variant_ref_at(0),
                    Some(VariantRef::Str(b)) if b == inline
                ));
                assert!(matches!(
                    out.variant_ref_at(2),
                    Some(VariantRef::Str(b)) if b == flushed
                ));
                assert!(matches!(
                    out.variant_ref_at(3),
                    Some(VariantRef::Str(b)) if b == in_pack
                ));
            } else {
                assert!(matches!(
                    out.variant_ref_at(0),
                    Some(VariantRef::Binary(b)) if b == inline
                ));
                assert!(matches!(
                    out.variant_ref_at(2),
                    Some(VariantRef::Binary(b)) if b == flushed
                ));
                assert!(matches!(
                    out.variant_ref_at(3),
                    Some(VariantRef::Binary(b)) if b == in_pack
                ));
            }
        }
    }

    #[test]
    fn budget_guard_into_backing_transfers_and_releases_on_column_drop() {
        let budget_impl = Arc::new(RecordingBudget::new(128));
        let budget: Arc<dyn BudgetAccount> = budget_impl.clone();

        let mut packer = StringViewPacker::with_capacity(2, PackGrowth::fixed(32));
        let s1 = b"0123456789abcdefghij";
        let s2 = b"ABCDEFGHIJ0123456789";
        packer.push_bytes(s1, Some(&budget)).unwrap();
        packer.push_bytes(s2, Some(&budget)).unwrap();
        // First chunk (20 B) flushed into tracked backing; second chunk (20 B) still in-flight.
        assert_eq!(budget_impl.used(), s1.len());

        let col = packer
            .into_column_vector(LogicalType::Utf8, None, Some(&budget))
            .unwrap();
        assert_eq!(budget_impl.used(), s1.len() + s2.len());
        drop(col);
        assert_eq!(budget_impl.used(), 0);
    }

    #[test]
    fn adaptive_col_storage_all_null_finish_empty_and_non_empty() {
        let empty = AdaptiveColStorage::AllNull.finish(0, None).unwrap();
        assert_eq!(empty.logical_type, LogicalType::Null);
        assert_eq!(empty.len(), 0);
        assert!(empty.validity().is_none());

        let mut non_empty = AdaptiveColStorage::AllNull;
        non_empty.push_null(0);
        non_empty.push_null(1);
        non_empty.push_null(2);
        let out = non_empty.finish(3, None).unwrap();
        assert_eq!(out.logical_type, LogicalType::Null);
        assert_eq!(out.len(), 3);
        assert!(out.validity().is_some());
        for i in 0..3 {
            assert!(!out.is_valid(i));
        }
    }

    #[test]
    fn prepare_pack_buf_with_limit_rejects_i32_max_overflow() {
        let mut buf = Vec::new();
        let mut buffers = BufferBackingList::Empty;
        let res = prepare_pack_buf_with_limit(
            (i32::MAX as usize) + 1,
            i32::MAX as usize,
            &mut buf,
            &mut buffers,
            None,
        );
        assert_eq!(res, Err(PackError::LimitExceeded));
    }
}
