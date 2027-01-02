//! Columnar Parquet VARIANT storage ([`VariantColumn`]) and shared/per-row metadata ([`VariantMeta`]).

use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

#[allow(unused_imports)]
use super::super::BudgetLease;
use super::super::builders::ChunkPacker;
use super::super::hash::hash_null_key;
use super::super::vector;
use super::super::{
    BudgetAccount, BufferBacking, BufferBackingList, MAX_BUFFER_CHUNK_BYTES, ScalarValue,
    StringView,
};
use super::promote::pad_slice;
use super::{VARIANT_EMPTY_METADATA, VARIANT_NULL_BYTE, VariantRef};

/// Parquet VARIANT v1 metadata storage for [`VariantColumn`]: either one shared dictionary
/// across all rows (`O(1)` `Arc::ptr_eq` uniform fast path) or per-row views enabling `O(rows)`
/// zero-rewrite heterogeneous merges without recursive `field_id` remapping.
#[derive(Debug, Clone)]
pub enum VariantMeta {
    /// Uniform Parquet VARIANT v1 metadata dictionary shared by every row in the column.
    Shared(Arc<[u8]>),
    /// Per-row Parquet VARIANT v1 metadata slices backed by shared metadata buffers.
    PerRow {
        /// One [`StringView`] per row resolving to that row's Parquet VARIANT v1 metadata.
        views: Vec<StringView>,
        /// Shared owned buffers storing distinct out-of-line (`> 12 B`) metadata dictionaries.
        buffers: BufferBackingList<'static>,
    },
}

impl Default for VariantMeta {
    #[inline]
    fn default() -> Self {
        Self::empty()
    }
}

#[inline]
fn intern_meta_view_tracked(
    meta: &[u8],
    buffers: &mut BufferBackingList<'static>,
) -> (StringView, usize) {
    let m = if meta.is_empty() {
        &VARIANT_EMPTY_METADATA[..]
    } else {
        meta
    };
    if let Some(sv) = StringView::try_new_inline(m) {
        return (sv, 0);
    }
    if let Some(pos) = buffers
        .as_slice()
        .iter()
        .enumerate()
        .rev()
        .take(8)
        .find_map(|(i, b)| (b.as_slice() == m).then_some(i as u32))
    {
        return (StringView::new_outline(m, pos, 0), 0);
    }
    let idx = buffers.push(BufferBacking::from_vec(m.to_vec(), None).unwrap());
    (StringView::new_outline(m, idx, 0), m.len())
}

#[inline]
fn intern_meta_view(meta: &[u8], buffers: &mut BufferBackingList<'static>) -> StringView {
    intern_meta_view_tracked(meta, buffers).0
}

#[allow(dead_code)]
#[inline]
fn intern_meta_view_with_budget(
    meta: &[u8],
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    let m = if meta.is_empty() {
        &VARIANT_EMPTY_METADATA[..]
    } else {
        meta
    };
    if let Some(sv) = StringView::try_new_inline(m) {
        return Some(sv);
    }
    if m.len() > i32::MAX as usize {
        return None;
    }
    if let Some(pos) = buffers
        .as_slice()
        .iter()
        .enumerate()
        .rev()
        .take(8)
        .find_map(|(i, b)| (b.as_slice() == m).then_some(i as u32))
    {
        return StringView::try_new_outline(m, pos, 0);
    }
    if buffers.len() > i32::MAX as usize {
        return None;
    }
    let lease = BudgetLease::try_acquire(budget, m.len())?;
    let mut owned = Vec::new();
    owned.try_reserve_exact(m.len()).ok()?;
    owned.extend_from_slice(m);
    let idx = buffers.push(lease.into_backing(owned));
    StringView::try_new_outline(m, idx, 0)
}

impl VariantMeta {
    /// Creates uniform empty Parquet VARIANT v1 metadata (`[0x01, 0x00, 0x00]`).
    #[inline]
    #[must_use]
    pub fn empty() -> Self {
        Self::Shared(Arc::from(&VARIANT_EMPTY_METADATA[..]))
    }

    /// Wraps a uniform Parquet VARIANT v1 metadata blob (substituting empty metadata if empty).
    #[inline]
    #[must_use]
    pub fn from_shared(meta: impl Into<Arc<[u8]>>) -> Self {
        let arc: Arc<[u8]> = meta.into();
        if arc.is_empty() {
            Self::empty()
        } else {
            Self::Shared(arc)
        }
    }

    /// Returns the Parquet VARIANT v1 metadata bytes governing physical `row`.
    #[inline]
    #[must_use]
    pub fn meta_for_row(&self, row: usize) -> &[u8] {
        match self {
            Self::Shared(arc) => arc.as_ref(),
            Self::PerRow { views, buffers } => {
                views.get(row).map_or(&VARIANT_EMPTY_METADATA[..], |sv| {
                    sv.as_bytes(buffers.as_slice())
                })
            }
        }
    }

    /// Returns `true` when all rows share a single uniform metadata dictionary.
    #[inline]
    #[must_use]
    pub const fn is_shared(&self) -> bool {
        matches!(self, Self::Shared(_))
    }

    fn push_per_row_view(
        views: &mut Vec<StringView>,
        buffers: &mut BufferBackingList<'static>,
        other: &VariantMeta,
        other_rows: usize,
    ) {
        match other {
            Self::Shared(b) => {
                let sv = intern_meta_view(b, buffers);
                views.resize(views.len() + other_rows, sv);
            }
            Self::PerRow {
                views: ov,
                buffers: ob,
            } => StringView::append_shifted_views(
                views,
                buffers,
                &ov[..other_rows.min(ov.len())],
                ob,
            ),
        }
    }

    /// Appends one row's metadata `meta` onto `self` (currently covering `self_rows`).
    #[inline]
    pub fn push_row_meta(&mut self, self_rows: usize, meta: &[u8]) {
        let _ = self.push_row_meta_tracked(self_rows, meta);
    }

    /// Appends one row's metadata `meta` onto `self` (currently covering `self_rows`), returning
    /// the newly added estimated metadata bytes in amortized O(1) (O(self_rows) on the first
    /// `Shared -> PerRow` transition).
    #[inline]
    pub(crate) fn push_row_meta_tracked(&mut self, self_rows: usize, meta: &[u8]) -> usize {
        let m = if meta.is_empty() {
            &VARIANT_EMPTY_METADATA[..]
        } else {
            meta
        };
        if let Self::Shared(a) = &*self
            && (a.as_ref() == m || m == VARIANT_EMPTY_METADATA)
        {
            return 0;
        }
        self.push_row_meta_tracked_slow(self_rows, m)
    }

    #[inline(never)]
    fn push_row_meta_tracked_slow(&mut self, self_rows: usize, m: &[u8]) -> usize {
        if let Self::Shared(a) = &*self
            && (self_rows == 0 || a.as_ref() == VARIANT_EMPTY_METADATA)
        {
            let prev = a.len();
            *self = Self::from_shared(m);
            return m.len().saturating_sub(prev);
        }
        if self_rows == 0 {
            let prev = self.estimated_bytes();
            *self = Self::from_shared(m);
            return m.len().saturating_sub(prev);
        }
        let (views, buffers, added) = self.ensure_per_row_tracked(self_rows);
        let (sv, m_bytes) = intern_meta_view_tracked(m, buffers);
        views.push(sv);
        added.saturating_add(16).saturating_add(m_bytes)
    }

    /// Appends one row's metadata `meta` onto `self` (currently covering `self_rows`), charging
    /// any newly allocated out-of-line metadata buffer to `budget` via a `Drop`-guarded
    /// [`crate::model::columnar::TrackedBuf`] so bytes are released automatically when this
    /// [`VariantMeta`] drops. Returns `false` if `budget` denies the reservation.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn push_row_meta_with_budget(
        &mut self,
        self_rows: usize,
        meta: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if budget.is_none() {
            self.push_row_meta(self_rows, meta);
            return true;
        }
        let m = if meta.is_empty() {
            &VARIANT_EMPTY_METADATA[..]
        } else {
            meta
        };
        if let Self::Shared(a) = &*self
            && (a.as_ref() == m || m == VARIANT_EMPTY_METADATA)
        {
            return true;
        }
        self.push_row_meta_with_budget_slow(self_rows, m, budget)
    }

    #[allow(dead_code)]
    #[inline(never)]
    fn push_row_meta_with_budget_slow(
        &mut self,
        self_rows: usize,
        m: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if self_rows == 0 {
            if m.len() <= 12 {
                *self = Self::from_shared(m);
                return true;
            }
            let mut views = Vec::new();
            if views.try_reserve(1).is_err() {
                return false;
            }
            let mut buffers = BufferBackingList::Empty;
            let Some(sv) = intern_meta_view_with_budget(m, &mut buffers, budget) else {
                return false;
            };
            views.push(sv);
            *self = Self::PerRow { views, buffers };
            return true;
        }
        if let Self::Shared(a) = &*self
            && a.as_ref() == VARIANT_EMPTY_METADATA
            && m.len() <= 12
        {
            *self = Self::from_shared(m);
            return true;
        }
        let Some((views, buffers)) = self.ensure_per_row_with_budget(self_rows, budget) else {
            return false;
        };
        if views.try_reserve(1).is_err() {
            return false;
        }
        let Some(sv) = intern_meta_view_with_budget(m, buffers, budget) else {
            return false;
        };
        views.push(sv);
        true
    }

    #[allow(dead_code)]
    fn ensure_per_row_with_budget(
        &mut self,
        self_rows: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<(&mut Vec<StringView>, &mut BufferBackingList<'static>)> {
        if let Self::Shared(a) = self {
            let mut buffers = BufferBackingList::Empty;
            let sv_a = intern_meta_view_with_budget(a, &mut buffers, budget)?;
            let mut views = Vec::new();
            views.try_reserve_exact(self_rows.saturating_add(1)).ok()?;
            views.resize(self_rows, sv_a);
            *self = Self::PerRow { views, buffers };
        }
        match self {
            Self::PerRow { views, buffers } => Some((views, buffers)),
            Self::Shared(_) => unreachable!(),
        }
    }

    fn ensure_per_row_tracked(
        &mut self,
        self_rows: usize,
    ) -> (&mut Vec<StringView>, &mut BufferBackingList<'static>, usize) {
        let mut added = 0usize;
        if let Self::Shared(a) = self {
            let mut buffers = BufferBackingList::Empty;
            let (sv_a, a_bytes) = intern_meta_view_tracked(a, &mut buffers);
            added = self_rows
                .saturating_mul(16)
                .saturating_add(a_bytes)
                .saturating_sub(a.len());
            *self = Self::PerRow {
                views: vec![sv_a; self_rows],
                buffers,
            };
        }
        match self {
            Self::PerRow { views, buffers } => (views, buffers, added),
            Self::Shared(_) => unreachable!(),
        }
    }

    /// Appends metadata for `other_rows` onto `self` (currently covering `self_rows`).
    ///
    /// Takes an O(1) `Arc::ptr_eq` / equality fast path when uniform and transitions in O(rows)
    /// to [`VariantMeta::PerRow`] on heterogeneous merges without rewriting object field IDs.
    pub fn append(&mut self, self_rows: usize, other: &Self, other_rows: usize) {
        if other_rows == 0 {
            return;
        }
        if let (Self::Shared(a), Self::Shared(b)) = (&*self, other) {
            if Arc::ptr_eq(a, b) || a.as_ref() == b.as_ref() || b.as_ref() == VARIANT_EMPTY_METADATA
            {
                return;
            }
            if self_rows == 0 || a.as_ref() == VARIANT_EMPTY_METADATA {
                *self = Self::Shared(Arc::clone(b));
                return;
            }
        }
        if self_rows == 0 {
            *self = other.clone();
            return;
        }
        let (views, buffers, _) = self.ensure_per_row_tracked(self_rows);
        Self::push_per_row_view(views, buffers, other, other_rows);
    }

    /// Compacts per-row metadata against `sel` (O(1) no-op for `Shared`).
    pub(crate) fn compact_by_sel(&mut self, sel: &[u32]) {
        if let Self::PerRow { views, .. } = self {
            vector::compact_vec_by_sel(views, sel);
        }
    }

    pub(crate) fn pad_null_rows(&mut self, null_len: usize, null_first: bool) {
        if let Self::PerRow { views, .. } = self {
            let empty_sv = StringView::new_inline(&VARIANT_EMPTY_METADATA);
            *views = pad_slice(views, empty_sv, null_len, null_first);
        }
    }

    pub(crate) fn estimated_bytes(&self) -> usize {
        match self {
            Self::Shared(a) => a.len(),
            Self::PerRow { views, buffers } => views
                .len()
                .saturating_mul(16)
                .saturating_add(buffers.untracked_bytes()),
        }
    }

    pub(crate) fn tracked_bytes(&self) -> usize {
        match self {
            Self::Shared(_) => 0,
            Self::PerRow { buffers, .. } => buffers.tracked_bytes(),
        }
    }
}

/// Parquet VARIANT v1 columnar array stored inside [`ColumnData::Variant`], owning its own
/// metadata ([`VariantMeta`]) and backing buffers ([`BufferBackingList`]).
#[derive(Debug, Clone)]
pub struct VariantColumn<'src> {
    /// Parquet VARIANT v1 metadata dictionary (`Shared` uniform fast path or `PerRow`).
    pub metadata: VariantMeta,
    /// Per-row Parquet VARIANT v1 binary values backed by [`Self::buffers`].
    pub values: Vec<StringView>,
    /// Per-column backing buffers referenced by out-of-line [`StringView`] values.
    pub buffers: BufferBackingList<'src>,
}

impl Default for VariantColumn<'_> {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl<'src> VariantColumn<'src> {
    /// Returns the inline 1-byte Parquet VARIANT v1 `null` [`StringView`].
    #[inline]
    #[must_use]
    pub fn null_view() -> StringView {
        StringView::new_inline(&[VARIANT_NULL_BYTE])
    }

    /// Creates an empty [`VariantColumn`] with minimal empty metadata `[0x01, 0x00, 0x00]`.
    #[inline]
    #[must_use]
    pub fn new() -> Self {
        Self::with_capacity(0)
    }

    /// Creates an empty [`VariantColumn`] with reserved row capacity and minimal metadata.
    #[inline]
    #[must_use]
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            metadata: VariantMeta::empty(),
            values: Vec::with_capacity(capacity),
            buffers: BufferBackingList::Empty,
        }
    }

    /// Creates a [`VariantColumn`] from uniform `metadata`, `values`, and per-column `buffers`.
    #[inline]
    #[must_use]
    pub fn from_parts(
        metadata: impl Into<Arc<[u8]>>,
        values: Vec<StringView>,
        buffers: BufferBackingList<'src>,
    ) -> Self {
        Self {
            metadata: VariantMeta::from_shared(metadata),
            values,
            buffers,
        }
    }

    /// Creates a [`VariantColumn`] from explicit [`VariantMeta`], `values`, and `buffers`.
    #[inline]
    #[must_use]
    pub fn from_meta_parts(
        metadata: VariantMeta,
        values: Vec<StringView>,
        buffers: BufferBackingList<'src>,
    ) -> Self {
        Self {
            metadata,
            values,
            buffers,
        }
    }

    crate::model::ref_getters! {
        /// Returns the number of physical rows stored in this column.
        fn len -> usize = |s| s.values.len();
        /// Returns `true` if this column contains zero physical rows.
        fn is_empty -> bool = |s| s.values.is_empty();
    }

    /// Returns the Parquet VARIANT v1 metadata slice governing physical `row`.
    #[inline]
    #[must_use]
    pub fn meta_for_row(&self, row: usize) -> &[u8] {
        self.metadata.meta_for_row(row)
    }

    /// Appends a NULL variant row with empty metadata.
    #[inline]
    pub(crate) fn push_null_row(&mut self) {
        self.metadata
            .push_row_meta(self.values.len(), &VARIANT_EMPTY_METADATA);
        self.values.push(Self::null_view());
    }

    /// Returns a zero-allocation [`VariantRef`] cursor for physical row `row`.
    #[doc(hidden)]
    #[inline]
    #[must_use]
    pub fn value_ref(&self, row: usize) -> Option<VariantRef<'_>> {
        VariantRef::decode(
            self.metadata.meta_for_row(row),
            self.values.get(row)?.as_bytes(self.buffers.as_slice()),
        )
    }

    /// Returns the raw VARIANT value byte slice for physical row `row`.
    #[inline]
    #[must_use]
    pub fn raw_value(&self, row: usize) -> &[u8] {
        self.values
            .get(row)
            .map_or(&[], |sv| sv.as_bytes(self.buffers.as_slice()))
    }

    #[inline]
    fn row_scalar_inner(&self, row: usize, typed: bool) -> ScalarValue {
        let raw = self.raw_value(row);
        VariantRef::decode(self.metadata.meta_for_row(row), raw)
            .map_or(ScalarValue::Null, |v| v.to_scalar(raw, typed))
    }

    /// Materializes a valid row `row` as a [`ScalarValue`].
    #[inline]
    #[must_use]
    pub fn slice_row_scalar(&self, row: usize) -> ScalarValue {
        self.row_scalar_inner(row, false)
    }

    /// Materializes a valid row `row` preserving logical metadata (`Date32`/`Timestamp64`/`Decimal128`).
    #[inline]
    #[must_use]
    pub fn slice_row_typed_scalar(&self, row: usize) -> ScalarValue {
        self.row_scalar_inner(row, true)
    }

    /// Hashes a valid row `row` in the unified cross-type hash space without allocating.
    #[inline]
    #[must_use]
    pub fn hash_valid_row(&self, row: usize, seed: u64) -> u64 {
        self.value_ref(row)
            .map_or_else(|| hash_null_key(seed), |v| v.hash(seed))
    }

    /// Appends all rows from `other` into `self` with zero recursive `field_id` remapping.
    pub fn append(&mut self, other: &VariantColumn<'src>) {
        self.metadata
            .append(self.values.len(), &other.metadata, other.values.len());
        StringView::append_shifted_views(
            &mut self.values,
            &mut self.buffers,
            &other.values,
            &other.buffers,
        );
    }

    /// Converts all borrowed backing buffers into owned `'static` buffers.
    #[must_use]
    pub fn into_owned(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<VariantColumn<'static>> {
        Some(VariantColumn {
            metadata: self.metadata,
            values: self.values,
            buffers: self.buffers.into_owned(budget)?,
        })
    }

    pub(crate) fn compact_by_sel(&mut self, sel: &[u32]) {
        vector::compact_vec_by_sel(&mut self.values, sel);
        self.metadata.compact_by_sel(sel);
    }

    pub(crate) fn clear_for_reuse(&mut self) {
        self.values.clear();
        self.buffers.clear();
        self.metadata = VariantMeta::empty();
    }

    pub(crate) fn estimated_bytes(&self) -> usize {
        self.metadata
            .estimated_bytes()
            .saturating_add(self.values.len().saturating_mul(16))
            .saturating_add(self.buffers.untracked_bytes())
    }
}

#[allow(dead_code)]
pub(super) fn flush_pack_buf<'src>(
    pack_buf: &mut Vec<u8>,
    dst_bufs: &mut BufferBackingList<'src>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> bool {
    ChunkPacker::flush_into(pack_buf, dst_bufs, budget).is_ok()
}

/// Interns one encoded VARIANT value slice into an inline [`StringView`] (`<= 12 B`) or appends it
/// into `pack_buf`, flushing `pack_buf` onto `dst_bufs` whenever it would exceed
/// [`MAX_BUFFER_CHUNK_BYTES`].
#[allow(dead_code)]
#[inline]
pub(crate) fn pack_variant_view<'src>(
    encoded: &[u8],
    pack_buf: &mut Vec<u8>,
    dst_bufs: &mut BufferBackingList<'src>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    ChunkPacker::pack_into(encoded, MAX_BUFFER_CHUNK_BYTES, pack_buf, dst_bufs, budget).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn variant_meta_push_row_meta_tracked_matches_estimated_bytes_delta() {
        let assert_step = |meta: &mut VariantMeta, self_rows: usize, next: &[u8]| {
            let before = meta.estimated_bytes();
            let tracked = meta.push_row_meta_tracked(self_rows, next);
            let after = meta.estimated_bytes();
            assert_eq!(tracked, after.saturating_sub(before));
        };

        // Shared(empty) -> Shared(empty) and Shared(empty) -> Shared(inline)
        let mut m_empty = VariantMeta::empty();
        assert_step(&mut m_empty, 0, &VARIANT_EMPTY_METADATA);
        assert!(m_empty.is_shared());
        let inline_a = b"abcd1234"; // 8 B (inline <= 12 B)
        let inline_b = b"efgh5678"; // 8 B (inline <= 12 B)
        assert_step(&mut m_empty, 0, inline_a);
        assert!(m_empty.is_shared());
        assert_eq!(m_empty.meta_for_row(0), inline_a);

        // Shared(empty) with existing rows -> Shared(outline)
        let outline_a = vec![b'x'; 24];
        let outline_b = vec![b'y'; 32];
        let outline_c = vec![b'z'; 40];
        let mut m_from_empty = VariantMeta::empty();
        assert_step(&mut m_from_empty, 3, &outline_a);
        assert!(m_from_empty.is_shared());

        // Shared(inline) -> PerRow (inline)
        let mut m_inline = VariantMeta::from_shared(inline_a.as_slice());
        assert_step(&mut m_inline, 4, inline_b);
        assert!(!m_inline.is_shared());
        assert_eq!(m_inline.meta_for_row(3), inline_a);
        assert_eq!(m_inline.meta_for_row(4), inline_b);

        // Shared(outline) -> PerRow (outline), then PerRow dedup hit and miss
        let mut m_outline = VariantMeta::from_shared(outline_a.clone());
        assert_step(&mut m_outline, 3, &outline_b);
        assert!(!m_outline.is_shared());
        // Dedup hit for outline_a and outline_b
        assert_step(&mut m_outline, 4, &outline_a);
        assert_step(&mut m_outline, 5, &outline_b);
        // Dedup miss for outline_c
        assert_step(&mut m_outline, 6, &outline_c);
        assert_eq!(m_outline.meta_for_row(2), outline_a.as_slice());
        assert_eq!(m_outline.meta_for_row(3), outline_b.as_slice());
        assert_eq!(m_outline.meta_for_row(4), outline_a.as_slice());
        assert_eq!(m_outline.meta_for_row(5), outline_b.as_slice());
        assert_eq!(m_outline.meta_for_row(6), outline_c.as_slice());

        // PerRow compacted down to 0 rows -> Shared: delta subtracts previous estimated_bytes.
        m_outline.compact_by_sel(&[]);
        assert!(!m_outline.is_shared());
        assert!(m_outline.estimated_bytes() > 0);
        assert_step(&mut m_outline, 0, &outline_a);
        assert!(m_outline.is_shared());
        assert_eq!(m_outline.meta_for_row(0), outline_a.as_slice());
    }

    #[test]
    fn variant_meta_push_row_meta_with_budget_releases_on_drop_and_enforces_cap() {
        use core::sync::atomic::{AtomicUsize, Ordering};

        struct CapAccount {
            used: AtomicUsize,
            limit: usize,
        }
        impl BudgetAccount for CapAccount {
            fn try_reserve(&self, bytes: usize) -> bool {
                // MSRV 1.89: AtomicUsize::try_update was added after 1.89.
                #[allow(deprecated)]
                self.used
                    .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
                        cur.checked_add(bytes).filter(|&n| n <= self.limit)
                    })
                    .is_ok()
            }
            fn release(&self, bytes: usize) {
                self.used.fetch_sub(bytes, Ordering::AcqRel);
            }
            fn budget_limit(&self) -> usize {
                self.limit
            }
        }

        let cap = Arc::new(CapAccount {
            used: AtomicUsize::new(0),
            limit: 64,
        });
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&cap) as _;
        let m1 = vec![b'a'; 32];
        let m2 = vec![b'b'; 32];
        let m3 = vec![b'c'; 32];

        {
            let mut vm = VariantMeta::empty();
            assert!(vm.push_row_meta_with_budget(0, &m1, Some(&acct)));
            assert_eq!(cap.used.load(Ordering::Acquire), 32);
            // Duplicate metadata reuses the existing TrackedBuf (0 extra bytes).
            assert!(vm.push_row_meta_with_budget(1, &m1, Some(&acct)));
            assert_eq!(cap.used.load(Ordering::Acquire), 32);
            // Distinct metadata reserves another 32 B -> hits 64 B cap.
            assert!(vm.push_row_meta_with_budget(2, &m2, Some(&acct)));
            assert_eq!(cap.used.load(Ordering::Acquire), 64);
            // Third distinct metadata exceeds cap -> returns false without leaking.
            assert!(!vm.push_row_meta_with_budget(3, &m3, Some(&acct)));
            assert_eq!(cap.used.load(Ordering::Acquire), 64);
            assert_eq!(vm.meta_for_row(0), m1.as_slice());
            assert_eq!(vm.meta_for_row(1), m1.as_slice());
            assert_eq!(vm.meta_for_row(2), m2.as_slice());

            // `ColumnVector::tracked_buffer_bytes` includes `VariantMeta::PerRow` tracked buffers.
            let vc = VariantColumn::from_meta_parts(
                vm,
                vec![VariantColumn::null_view(); 3],
                BufferBackingList::Empty,
            );
            let cv = super::super::super::ColumnVector::new(
                super::super::super::LogicalType::Variant,
                super::super::super::ColumnData::Variant(alloc::boxed::Box::new(vc)),
            );
            assert_eq!(cv.tracked_buffer_bytes(), 64);
        }
        // Dropping `VariantMeta` releases every reserved byte back to 0.
        assert_eq!(cap.used.load(Ordering::Acquire), 0);
    }
}
