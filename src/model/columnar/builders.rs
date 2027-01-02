//! Canonical non-generic columnar builders shared across formats (`no_std + alloc`, zero `unsafe`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec::Vec;

use super::variant::{VariantColumn, VariantMeta, variant_enc};
use super::{
    BudgetAccount, BudgetLease, BufferBackingList, ColumnData, ColumnVector, LogicalType,
    ScalarValue, StringView, ValidityBitmap,
};

/// Exact IEEE-754 `f64` integer magnitude limit (`2^53`).
pub(crate) const F64_EXACT_INT_LIMIT: u64 = 1u64 << 53;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub(crate) enum PackError {
    LimitExceeded,
    OutOfMemory,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub(crate) struct PackGrowth(pub(crate) usize);

#[allow(dead_code)]
impl PackGrowth {
    pub(crate) const DEFAULT_FIXED_1M: Self = Self::fixed(1 << 20);
    #[inline]
    pub(crate) const fn fixed(max_chunk: usize) -> Self {
        Self(max_chunk)
    }
    #[inline]
    fn limit_for(self) -> usize {
        self.0.min(i32::MAX as usize)
    }
}

#[inline(always)]
#[allow(dead_code)]
fn make_inlined_view<const LEN: usize>(bytes: &[u8]) -> StringView {
    const { assert!(LEN <= 12) };
    debug_assert_eq!(bytes.len(), LEN);
    let (mut lo, mut hi) = ([0u8; 4], [0u8; 8]);
    if LEN <= 4 {
        lo[..LEN].copy_from_slice(&bytes[..LEN]);
    } else {
        lo.copy_from_slice(&bytes[..4]);
        hi[..LEN - 4].copy_from_slice(&bytes[4..LEN]);
    }
    StringView::from_inline_masked(LEN as u32, u32::from_le_bytes(lo), u64::from_le_bytes(hi))
}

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

/// Reusable chunked byte-buffer packer producing Arrow [`StringView`] handles with fallible
/// `try_reserve` allocations and [`BudgetLease`] accounting.
#[allow(dead_code)]
pub(crate) struct ChunkPacker<'src> {
    cur: Vec<u8>,
    buffers: BufferBackingList<'src>,
    limit: usize,
}

#[allow(dead_code)]
impl<'src> ChunkPacker<'src> {
    #[inline]
    pub(crate) fn new(limit: usize) -> Self {
        Self::from_buffers(BufferBackingList::Empty, limit)
    }

    #[inline]
    pub(crate) fn from_buffers(buffers: BufferBackingList<'src>, limit: usize) -> Self {
        Self {
            cur: Vec::new(),
            buffers,
            limit: limit.min(i32::MAX as usize),
        }
    }

    /// Flushes `buf` into `buffers` with [`BudgetLease`] accounting (`#[inline(never)]`, non-cold).
    #[inline(never)]
    pub(crate) fn flush_into(
        buf: &mut Vec<u8>,
        buffers: &mut BufferBackingList<'src>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        if buf.is_empty() {
            return Ok(());
        }
        let lease = BudgetLease::try_acquire(budget, buf.len()).ok_or(PackError::OutOfMemory)?;
        let _ = buffers.push(lease.into_backing(core::mem::take(buf)));
        Ok(())
    }

    #[inline(always)]
    pub(crate) fn prepare_buf_into(
        needed: usize,
        limit: usize,
        buf: &mut Vec<u8>,
        buffers: &mut BufferBackingList<'src>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(u32, u32), PackError> {
        let limit = limit.min(i32::MAX as usize);
        if needed > i32::MAX as usize {
            return Err(PackError::LimitExceeded);
        }
        let will_flush = !buf.is_empty() && buf.len().saturating_add(needed) > limit;
        let next_bidx = buffers
            .len()
            .checked_add(usize::from(will_flush))
            .filter(|&i| i <= i32::MAX as usize)
            .ok_or(PackError::LimitExceeded)?;
        let next_off = if will_flush { 0 } else { buf.len() };
        if next_off > i32::MAX as usize {
            return Err(PackError::LimitExceeded);
        }
        if will_flush {
            Self::flush_into(buf, buffers, budget)?;
        }
        buf.try_reserve(needed)
            .map_err(|_| PackError::OutOfMemory)?;
        Ok((next_bidx as u32, next_off as u32))
    }

    #[inline(always)]
    fn append_encoded_into(
        needed: usize,
        limit: usize,
        buf: &mut Vec<u8>,
        buffers: &mut BufferBackingList<'src>,
        encode: impl FnOnce(&mut Vec<u8>),
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<StringView, PackError> {
        let (bidx, off) = Self::prepare_buf_into(needed, limit, buf, buffers, budget)?;
        let start = buf.len();
        encode(buf);
        match StringView::try_new_outline(&buf[start..], bidx, off) {
            Some(sv) => Ok(sv),
            None => {
                buf.truncate(start);
                Err(PackError::LimitExceeded)
            }
        }
    }

    #[inline(always)]
    pub(crate) fn pack_into(
        bytes: &[u8],
        limit: usize,
        buf: &mut Vec<u8>,
        buffers: &mut BufferBackingList<'src>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<StringView, PackError> {
        if let Some(sv) = try_new_inlined_view_fast(bytes) {
            return Ok(sv);
        }
        let limit = limit.min(i32::MAX as usize);
        if bytes.len() > limit {
            return Err(PackError::LimitExceeded);
        }
        let (bidx, off) = Self::prepare_buf_into(bytes.len(), limit, buf, buffers, budget)?;
        buf.extend_from_slice(bytes);
        Ok(StringView::new_outline(bytes, bidx, off))
    }

    #[inline]
    pub(crate) fn pack_bytes(
        &mut self,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<StringView, PackError> {
        if let Some(sv) = try_new_inlined_view_fast(bytes) {
            return Ok(sv);
        }
        self.pack_long_encoded(bytes.len(), |dst| dst.extend_from_slice(bytes), budget)
    }

    #[inline(never)]
    pub(crate) fn pack_long_encoded(
        &mut self,
        needed: usize,
        encode: impl FnOnce(&mut Vec<u8>),
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<StringView, PackError> {
        if needed > i32::MAX as usize {
            return Err(PackError::LimitExceeded);
        }
        if needed > self.limit {
            let next_idx = self
                .buffers
                .len()
                .checked_add(usize::from(!self.cur.is_empty()))
                .filter(|&i| i <= i32::MAX as usize)
                .ok_or(PackError::LimitExceeded)? as u32;
            let mut lease =
                BudgetLease::try_acquire(budget, needed).ok_or(PackError::OutOfMemory)?;
            let mut owned = Vec::new();
            owned
                .try_reserve_exact(needed)
                .map_err(|_| PackError::OutOfMemory)?;
            encode(&mut owned);
            if !lease.try_reconcile(owned.len()) {
                return Err(PackError::OutOfMemory);
            }
            let sv =
                StringView::try_new_outline(&owned, next_idx, 0).ok_or(PackError::LimitExceeded)?;
            Self::flush_into(&mut self.cur, &mut self.buffers, budget)?;
            let idx = self.buffers.push(lease.into_backing(owned));
            debug_assert_eq!(idx, next_idx);
            return Ok(sv);
        }
        Self::append_encoded_into(
            needed,
            self.limit,
            &mut self.cur,
            &mut self.buffers,
            encode,
            budget,
        )
    }

    #[inline]
    pub(crate) fn flush(
        &mut self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        Self::flush_into(&mut self.cur, &mut self.buffers, budget)
    }

    #[inline]
    pub(crate) fn finish(
        mut self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<BufferBackingList<'src>, PackError> {
        self.flush(budget)?;
        Ok(self.buffers)
    }
}

#[inline]
#[allow(dead_code)]
pub(crate) fn prepare_pack_buf_with_limit(
    needed: usize,
    limit: usize,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(u32, u32), PackError> {
    ChunkPacker::prepare_buf_into(needed, limit, buf, buffers, budget)
}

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
    let (bidx, off, len) = (
        view.buf_idx().unwrap() as usize,
        view.offset().unwrap() as usize,
        view.len(),
    );
    if bidx < buffers.len() {
        &buffers.as_slice()[bidx].as_slice()[off..off + len]
    } else {
        debug_assert_eq!(bidx, buffers.len());
        &cur_buf[off..off + len]
    }
}

#[allow(dead_code)]
pub(crate) struct StringViewPacker {
    pub(crate) views: Vec<StringView>,
    chunk: ChunkPacker<'static>,
}

#[allow(dead_code)]
impl StringViewPacker {
    #[inline]
    pub(crate) fn with_capacity(cap: usize, growth: PackGrowth) -> Self {
        Self {
            views: Vec::with_capacity(cap),
            chunk: ChunkPacker::new(growth.limit_for()),
        }
    }

    #[inline]
    pub(crate) fn try_with_capacity(cap: usize, growth: PackGrowth) -> Result<Self, PackError> {
        let mut views = Vec::new();
        views
            .try_reserve_exact(cap)
            .map_err(|_| PackError::OutOfMemory)?;
        Ok(Self {
            views,
            chunk: ChunkPacker::new(growth.limit_for()),
        })
    }

    #[inline]
    pub(crate) fn push_empty(&mut self) {
        self.views.push(StringView::EMPTY);
    }

    #[inline]
    pub(crate) fn push_bytes(
        &mut self,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        let sv = self.chunk.pack_bytes(bytes, budget)?;
        self.views.push(sv);
        Ok(())
    }

    #[inline]
    fn push_long_encoded(
        &mut self,
        needed: usize,
        encode: impl FnOnce(&mut Vec<u8>),
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        let sv = self.chunk.pack_long_encoded(needed, encode, budget)?;
        self.views.push(sv);
        Ok(())
    }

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
        let needed = (if bytes.len() <= 63 { 1usize } else { 5usize })
            .checked_add(bytes.len())
            .ok_or(PackError::LimitExceeded)?;
        self.push_long_encoded(needed, |dst| variant_enc::encode_str(dst, bytes), budget)
    }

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

    pub(crate) fn into_column_vector(
        self,
        lt: LogicalType,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        let buffers = self.chunk.finish(budget)?;
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::StringView {
                views: self.views,
                buffers,
            },
            validity,
        ))
    }

    pub(crate) fn into_variant_column(
        self,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        self.into_variant_column_with_meta(VariantMeta::empty(), validity, budget)
    }

    pub(crate) fn into_variant_column_with_meta(
        self,
        meta: VariantMeta,
        validity: Option<ValidityBitmap>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, PackError> {
        let buffers = self.chunk.finish(budget)?;
        Ok(ColumnVector::with_validity(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                meta, self.views, buffers,
            ))),
            validity,
        ))
    }
}

/// Fixed-width primitive column builder with fallible reservation, [`BudgetLease`], and elidable validity.
#[cfg(any(feature = "fmt-sheet", feature = "fmt-avro", feature = "fmt-markdown"))]
pub(crate) struct PrimColBuilder<T: Default> {
    vals: Vec<T>,
    val: ValidityBitmap,
    has_null: bool,
    lease: BudgetLease,
}

#[cfg(any(feature = "fmt-sheet", feature = "fmt-avro", feature = "fmt-markdown"))]
impl<T: Default> PrimColBuilder<T> {
    #[inline]
    pub(crate) fn new(
        cap: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<Self, PackError> {
        let need = cap
            .checked_mul(core::mem::size_of::<T>())
            .and_then(|n| n.checked_add(cap.div_ceil(64).saturating_mul(8)))
            .ok_or(PackError::OutOfMemory)?;
        let mut lease = BudgetLease::new(budget);
        lease.try_grow_or(need, PackError::OutOfMemory)?;
        let mut vals = Vec::new();
        vals.try_reserve_exact(cap)
            .map_err(|_| PackError::OutOfMemory)?;
        Ok(Self {
            vals,
            val: ValidityBitmap::with_capacity(cap),
            has_null: false,
            lease,
        })
    }

    #[inline(always)]
    pub(crate) fn push(&mut self, v: T) {
        self.vals.push(v);
        self.val.push(true);
    }

    #[inline(always)]
    pub(crate) fn push_null(&mut self) {
        self.vals.push(T::default());
        self.val.push(false);
        self.has_null = true;
    }

    #[inline]
    pub(crate) fn finish(
        self,
        lt: LogicalType,
        wrap: impl FnOnce(Vec<T>) -> ColumnData<'static>,
    ) -> ColumnVector<'static> {
        let Self {
            vals,
            val,
            has_null,
            lease,
        } = self;
        drop(lease);
        ColumnVector::with_validity(lt, wrap(vals), has_null.then_some(val))
    }
}

/// Variable-length `Utf8` / `Binary` column builder pairing [`StringViewPacker`] with [`ValidityBitmap`].
#[allow(dead_code)]
pub(crate) struct BytesColBuilder {
    packer: StringViewPacker,
    val: ValidityBitmap,
    has_null: bool,
    budget: Option<Arc<dyn BudgetAccount>>,
}

#[allow(dead_code)]
impl BytesColBuilder {
    #[inline]
    pub(crate) fn new(
        cap: usize,
        growth: PackGrowth,
        budget: Option<Arc<dyn BudgetAccount>>,
    ) -> Result<Self, PackError> {
        Ok(Self {
            packer: StringViewPacker::try_with_capacity(cap, growth)?,
            val: ValidityBitmap::with_capacity(cap),
            has_null: false,
            budget,
        })
    }

    #[inline]
    pub(crate) fn push_bytes(&mut self, bytes: &[u8]) -> Result<(), PackError> {
        self.packer.push_bytes(bytes, self.budget.as_ref())?;
        self.val.push(true);
        Ok(())
    }

    #[inline]
    pub(crate) fn push_null(&mut self) {
        self.packer.push_empty();
        self.val.push(false);
        self.has_null = true;
    }

    #[inline]
    pub(crate) fn finish(self, lt: LogicalType) -> Result<ColumnVector<'static>, PackError> {
        self.packer
            .into_column_vector(lt, self.has_null.then_some(self.val), self.budget.as_ref())
    }
}

#[inline]
#[allow(dead_code)]
pub(crate) fn mark_null(valid: &mut Option<ValidityBitmap>, row_idx: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(row_idx));
    debug_assert_eq!(bm.len(), row_idx);
    bm.push(false);
}

#[inline]
#[allow(dead_code)]
pub(crate) fn mark_valid(valid: &mut Option<ValidityBitmap>) {
    if let Some(bm) = valid.as_mut() {
        bm.push(true);
    }
}

#[inline]
#[allow(dead_code)]
fn all_null_then_valid(null_prefix: usize) -> Option<ValidityBitmap> {
    (null_prefix > 0).then(|| {
        let mut bm = ValidityBitmap::all_null(null_prefix);
        bm.push(true);
        bm
    })
}

/// Non-generic dynamic column accumulator (`AllNull -> Int64 -> Float64 -> Variant` / `Utf8` / `Binary`).
#[allow(dead_code)]
pub(crate) enum AdaptiveColStorage {
    AllNull,
    Int64 {
        vals: Vec<i64>,
        valid: Option<ValidityBitmap>,
        has_gt_2p53: bool,
    },
    Float64 {
        vals: Vec<f64>,
        valid: Option<ValidityBitmap>,
        was_int: Option<ValidityBitmap>,
    },
    Utf8 {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    Binary {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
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

    #[inline(never)]
    fn promote_to_variant(
        &mut self,
        row_idx: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(&mut StringViewPacker, &mut Option<ValidityBitmap>), PackError> {
        if !matches!(self, Self::Variant { .. }) {
            let mut packer = StringViewPacker::with_capacity(row_idx + 1, growth);
            let is_binary = matches!(self, Self::Binary { .. });
            let valid = if let Self::Utf8 { packer: old, valid }
            | Self::Binary { packer: old, valid } = self
            {
                for (i, sv) in old.views.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        let bytes = resolve_view_bytes(sv, &old.chunk.cur, &old.chunk.buffers);
                        if is_binary {
                            packer.push_variant_binary(bytes, budget)?;
                        } else {
                            packer.push_variant_str(bytes, budget)?;
                        }
                    } else {
                        packer.views.push(VariantColumn::null_view());
                    }
                }
                core::mem::take(valid)
            } else {
                match core::mem::replace(self, Self::AllNull) {
                    Self::AllNull => {
                        packer.views.resize(row_idx, VariantColumn::null_view());
                        (row_idx > 0).then(|| ValidityBitmap::all_null(row_idx))
                    }
                    Self::Int64 { vals, valid, .. } => {
                        for (i, &v) in vals.iter().enumerate() {
                            packer
                                .views
                                .push(if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                                    variant_enc::int64_view(v)
                                } else {
                                    VariantColumn::null_view()
                                });
                        }
                        valid
                    }
                    Self::Float64 {
                        vals,
                        valid,
                        was_int,
                    } => {
                        for (i, &f) in vals.iter().enumerate() {
                            packer
                                .views
                                .push(if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                                    if was_int.as_ref().is_some_and(|w| w.is_valid(i)) {
                                        variant_enc::int64_view(f as i64)
                                    } else {
                                        variant_enc::f64_view(f)
                                    }
                                } else {
                                    VariantColumn::null_view()
                                });
                        }
                        valid
                    }
                    _ => unreachable!(),
                }
            };
            *self = Self::Variant { packer, valid };
        }
        let Self::Variant { packer, valid } = self else {
            unreachable!()
        };
        Ok((packer, valid))
    }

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
                was_int
                    .get_or_insert_with(|| ValidityBitmap::all_null(row_idx))
                    .push(true);
            }
            Self::Variant { packer, valid } => {
                packer.views.push(variant_enc::int64_view(v));
                mark_valid(valid);
            }
            _ => {
                let (packer, valid) = self.promote_to_variant(row_idx, growth, budget)?;
                packer.views.push(variant_enc::int64_view(v));
                mark_valid(valid);
            }
        }
        Ok(())
    }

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
            } => self.promote_i64_to_f64_and_push(row_idx, f),
            Self::Variant { packer, valid } => {
                packer.views.push(variant_enc::f64_view(f));
                mark_valid(valid);
            }
            _ => {
                let (packer, valid) = self.promote_to_variant(row_idx, growth, budget)?;
                packer.views.push(variant_enc::f64_view(f));
                mark_valid(valid);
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
            fvals.push(if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                v as f64
            } else {
                0.0
            });
        }
        fvals.push(f);
        let mut wi = valid
            .as_ref()
            .cloned()
            .unwrap_or_else(|| ValidityBitmap::all_valid(vals.len()));
        wi.push(false);
        mark_valid(&mut valid);
        *self = Self::Float64 {
            vals: fvals,
            valid,
            was_int: Some(wi),
        };
    }

    #[inline]
    fn push_bytes_typed<const IS_BINARY: bool>(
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
                let valid = all_null_then_valid(row_idx);
                *self = if IS_BINARY {
                    Self::Binary { packer, valid }
                } else {
                    Self::Utf8 { packer, valid }
                };
            }
            Self::Utf8 { packer, valid } if !IS_BINARY => {
                packer.push_bytes(bytes, budget)?;
                mark_valid(valid);
            }
            Self::Binary { packer, valid } if IS_BINARY => {
                packer.push_bytes(bytes, budget)?;
                mark_valid(valid);
            }
            _ => {
                let (packer, valid) = self.promote_to_variant(row_idx, growth, budget)?;
                if IS_BINARY {
                    packer.push_variant_binary(bytes, budget)?;
                } else {
                    packer.push_variant_str(bytes, budget)?;
                }
                mark_valid(valid);
            }
        }
        Ok(())
    }

    #[inline]
    pub(crate) fn push_str(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.push_bytes_typed::<false>(row_idx, bytes, cap, growth, budget)
    }

    #[inline]
    pub(crate) fn push_blob(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        growth: PackGrowth,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), PackError> {
        self.push_bytes_typed::<true>(row_idx, bytes, cap, growth, budget)
    }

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

        let g = PackGrowth::DEFAULT_FIXED_1M;
        let build = |v: i64, int_first: bool| {
            let mut c = AdaptiveColStorage::AllNull;
            if int_first {
                c.push_null(0);
                c.push_int(1, v, 4, g, None).unwrap();
                c.push_float(2, 1.5, 4, g, None).unwrap();
                let out = c.finish(3, None).unwrap();
                assert!(!out.is_valid(0) && out.is_valid(1) && out.is_valid(2));
                (out, 1, 2)
            } else {
                c.push_float(0, 1.5, 4, g, None).unwrap();
                c.push_int(1, v, 4, g, None).unwrap();
                (c.finish(2, None).unwrap(), 1, 0)
            }
        };
        let assert_f64_pair = |boundary: i64| {
            for int_first in [true, false] {
                let (out, i, f) = build(boundary, int_first);
                assert_eq!(out.logical_type, LogicalType::Float64);
                let ColumnData::FlatF64(vals) = &out.data else {
                    panic!("expected FlatF64 for boundary {boundary} (int_first={int_first})");
                };
                assert_eq!((vals[i], vals[f]), (boundary as f64, 1.5));
            }
        };
        let assert_variant_pair = |large: i64| {
            for int_first in [true, false] {
                let (out, i, f) = build(large, int_first);
                assert_eq!(out.logical_type, LogicalType::Variant);
                assert!(matches!(out.variant_ref_at(i), Some(VariantRef::Int64(v)) if v == large));
                assert!(matches!(out.variant_ref_at(f), Some(VariantRef::Float64(v)) if v == 1.5));
            }
        };

        // Exact ±2^53 boundaries still widen losslessly to Float64 (both int->float and float->int).
        for boundary in [1i64 << 53, -(1i64 << 53)] {
            assert_f64_pair(boundary);
        }
        // Magnitudes > 2^53 (positive, negative, and i64::MIN) promote directly to Variant.
        for large in [(1i64 << 53) + 1, -(1i64 << 53) - 1, i64::MIN] {
            assert_variant_pair(large);
        }
    }

    #[test]
    fn string_view_packer_denies_oversized_before_allocating() {
        use crate::model::columnar::TestBudget;
        use core::sync::atomic::{AtomicBool, Ordering};

        let budget_impl = TestBudget::with_limit(32);
        let budget = budget_impl.as_account();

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
        assert_eq!(packer.chunk.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);
    }

    #[test]
    fn budget_guard_reconcile_shrink_grow_accept_and_deny() {
        use crate::model::columnar::TestBudget;
        let budget_impl = TestBudget::with_limit(64);
        let budget = budget_impl.as_account();

        {
            let mut lease =
                crate::model::columnar::BudgetLease::try_acquire(Some(&budget), 40).unwrap();
            assert_eq!(budget_impl.used(), 40);

            // Shrink: releases excess immediately.
            assert!(lease.try_reconcile(16));
            assert_eq!(lease.bytes(), 16);
            assert_eq!(budget_impl.used(), 16);

            // Grow accepted within cap.
            assert!(lease.try_reconcile(48));
            assert_eq!(lease.bytes(), 48);
            assert_eq!(budget_impl.used(), 48);

            // Grow denied beyond cap leaves prior reservation intact.
            assert!(!lease.try_reconcile(80));
            assert!(budget_impl.was_denied());
            assert_eq!(lease.bytes(), 48);
            assert_eq!(budget_impl.used(), 48);
        }
        // Drop releases the remaining 48 bytes.
        assert_eq!(budget_impl.used(), 0);
    }

    #[test]
    fn push_long_encoded_rolls_back_when_flush_denied() {
        use crate::model::columnar::TestBudget;
        let budget_impl = TestBudget::with_limit(50);
        let budget = budget_impl.as_account();

        let mut packer = StringViewPacker::with_capacity(4, PackGrowth::fixed(32));
        let in_flight = b"0123456789abcdefghij";
        assert_eq!(in_flight.len(), 20);
        packer.push_bytes(in_flight, Some(&budget)).unwrap();
        assert_eq!(budget_impl.used(), 0);
        assert_eq!(packer.chunk.cur.len(), 20);
        assert_eq!(packer.chunk.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);

        // `owned` reservation (40 <= 50) succeeds, but flushing the 20 B `pack` chunk
        // (40 + 20 = 60 > 50) is denied; `owned` must be released and packer state untouched.
        let err = packer.push_long_encoded(40, |dst| dst.resize(40, b'q'), Some(&budget));
        assert_eq!(err, Err(PackError::OutOfMemory));
        assert!(budget_impl.was_denied());
        assert_eq!(budget_impl.used(), 0);
        assert_eq!(packer.chunk.cur.as_slice(), in_flight);
        assert_eq!(packer.chunk.buffers.len(), 0);
        assert_eq!(packer.views.len(), 1);
        assert_eq!(
            resolve_view_bytes(&packer.views[0], &packer.chunk.cur, &packer.chunk.buffers),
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
                    assert_eq!(packer.chunk.buffers.len(), 1);
                    assert_eq!(packer.chunk.cur.as_slice(), in_pack);
                    assert!(packer.views[0].is_inline());
                }
                _ => panic!("expected Utf8/Binary before promotion"),
            }
            col
        };

        for is_utf8 in [true, false] {
            let mut col = populate(is_utf8);

            // Deny promotion (flushing 20 B pack + 20 B variant payload fails against cap = 10).
            let tight_budget = crate::model::columnar::TestBudget::with_limit(10).as_account();
            assert_eq!(
                col.promote_to_variant(4, growth, Some(&tight_budget)).err(),
                Some(PackError::OutOfMemory)
            );

            // Prior state must be fully preserved (never replaced with `AllNull`).
            match &col {
                AdaptiveColStorage::Utf8 { packer, valid } if is_utf8 => {
                    assert_eq!(packer.views.len(), 4);
                    assert_eq!(packer.chunk.buffers.len(), 1);
                    assert_eq!(packer.chunk.cur.as_slice(), in_pack);
                    assert!(!valid.as_ref().unwrap().is_valid(1));
                }
                AdaptiveColStorage::Binary { packer, valid } if !is_utf8 => {
                    assert_eq!(packer.views.len(), 4);
                    assert_eq!(packer.chunk.buffers.len(), 1);
                    assert_eq!(packer.chunk.cur.as_slice(), in_pack);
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
        use crate::model::columnar::TestBudget;
        let budget_impl = TestBudget::with_limit(128);
        let budget = budget_impl.as_account();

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
