//! Parallel morsel Parquet reader with coalesced [`ReadAt`] fetches, dictionary predicate
//! pushdown, late materialization, and zero-copy [`StringView`] page sharing.

mod cursor;
mod metadata;
mod nested;
mod page;
mod schema;

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, ReadAt, SyncLock};
use crate::io::compress::BlockDecompressor;
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnPredicate, DynamicFilter, DynamicFilterSlot, LogicalType,
    OwnedBatch, ScalarValue, ScanPredicate, SelectivityGate, ValidityBitmap, VectorBatch,
    eval_column_predicate,
};

use super::DEFAULT_MAX_PAGE_BYTES;
use super::ParquetError;
use super::prune::{
    ColumnMeta, RowGroupColumnStats, RowRange, extract_min_max, intersect_row_ranges,
    prune_column_pages, row_group_between_is_tautology, row_group_may_match, split_row_ranges,
};
use super::thrift::{CompressionCodec, FileMetaData, OffsetIndex, PhysicalType};

use cursor::{ColumnCursor, SharedDictEntry};
use metadata::{
    FetchedSpan, MorselBytes, column_chunk_bounds, fetch_coalesced_ranges, for_each_offset_page,
    load_offset_index, load_page_indexes, pos_u64, read_footer,
};
use nested::NestedColState;
use page::{PageReadCtx, format_uuid_rfc4122, is_uuid_col};
use schema::{SchemaTree, build_schema_tree};

const SUB_MORSEL_ROWS_SMALL: u64 = 65_536;
const SUB_MORSEL_ROWS_LARGE: u64 = 131_072;
const MAX_SUB_MORSELS_PER_RG: u64 = 1024;

/// Configuration options for [`ParquetSource::with_options`].
#[derive(Clone)]
pub struct ParquetReadOptions {
    /// Optional list of zero-based file leaf column indices to project (`None` = all columns).
    pub projection: Option<Vec<usize>>,
    /// Filter predicates pushed down to RowGroup stats, Page Index, dictionary codes, and batches.
    pub predicates: Vec<ScanPredicate>,
    /// Optional memory-budget account attached to owned page allocations.
    pub budget: Option<Arc<dyn BudgetAccount>>,
    /// Maximum allowed decompressed page size in bytes.
    pub max_page_bytes: usize,
    /// Target worker parallelism used to decide sub-morsel splitting.
    pub target_parallelism: usize,
    /// Optional runtime [`DynamicFilterSlot`] polled for dynamic RowGroup pruning and batch filtering.
    pub dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

impl core::fmt::Debug for ParquetReadOptions {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("ParquetReadOptions")
            .field("projection", &self.projection)
            .field("predicates", &self.predicates)
            .field("budget", &self.budget.is_some())
            .field("max_page_bytes", &self.max_page_bytes)
            .field("target_parallelism", &self.target_parallelism)
            .finish()
    }
}

impl Default for ParquetReadOptions {
    fn default() -> Self {
        Self {
            projection: None,
            predicates: Vec::new(),
            budget: None,
            max_page_bytes: DEFAULT_MAX_PAGE_BYTES,
            target_parallelism: 16,
            dynamic_filter: None,
        }
    }
}

/// Pruning counters accumulated while opening and planning a [`ParquetSource`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ParquetScanStats {
    /// Total row groups declared in the Parquet footer.
    pub row_groups_total: u64,
    /// Row groups skipped via RowGroup statistics or Page Index pruning.
    pub row_groups_pruned: u64,
    /// Total data pages inspected in Page Index pruning.
    pub pages_total: u64,
    /// Data pages skipped via Page Index pruning without reading or decompressing them.
    pub pages_pruned: u64,
}

/// O(1) metadata summary for one column chunk inside a Parquet row group.
#[derive(Debug, Clone, PartialEq)]
pub struct ParquetColumnChunkMeta {
    /// Column name from the Parquet file schema.
    pub name: String,
    /// Zero-based file leaf column index.
    pub file_col_idx: usize,
    /// Underlying Parquet physical storage type.
    pub physical_type: PhysicalType,
    /// Compression codec applied to pages in this column chunk.
    pub codec: CompressionCodec,
    /// Total compressed byte size of this column chunk.
    pub compressed_size: u64,
    /// Starting byte offset of data pages in the file.
    pub data_page_offset: u64,
    /// Optional dictionary page byte offset in the file.
    pub dictionary_page_offset: Option<u64>,
    /// Whether a Split Block Bloom Filter is attached.
    pub has_bloom_filter: bool,
    /// Whether a Page Index (`ColumnIndex` + `OffsetIndex`) is attached.
    pub has_page_index: bool,
    /// Decoded column-chunk min/max/null statistics, if present.
    pub stats: Option<RowGroupColumnStats>,
}

/// O(1) metadata summary for one Parquet row group (for `stury inspect` and tooling).
#[derive(Debug, Clone, PartialEq)]
pub struct ParquetRowGroupMeta {
    /// Zero-based row group index.
    pub index: usize,
    /// Number of rows declared in this row group.
    pub num_rows: u64,
    /// Sum of compressed byte sizes across decoded column chunks in this row group.
    pub total_compressed_size: u64,
    /// Per-column-chunk metadata in file schema order (for decoded columns).
    pub columns: Vec<ParquetColumnChunkMeta>,
}

fn extract_col_stats(
    stats: &super::thrift::Statistics,
    col: &ColumnMeta,
    row_count: u64,
) -> RowGroupColumnStats {
    let (min, max) = if is_uuid_col(col) {
        let fmt = |b: &Option<Vec<u8>>| -> Option<ScalarValue> {
            let arr: [u8; 16] = b.as_deref()?.try_into().ok()?;
            let mut buf = [0u8; 36];
            format_uuid_rfc4122(&arr, &mut buf);
            core::str::from_utf8(&buf)
                .ok()
                .map(|s| ScalarValue::Utf8(String::from(s)))
        };
        (fmt(&stats.min_value), fmt(&stats.max_value))
    } else {
        extract_min_max(stats, col)
    };
    let null_count = stats.null_count.and_then(|c| u64::try_from(c).ok());
    RowGroupColumnStats {
        min,
        max,
        null_count,
        row_count,
    }
}

fn filter_stat_prunable_preds(
    predicates: &[ScanPredicate],
    projected_schema: &[ColumnMeta],
    is_flat_proj: &[bool],
) -> Vec<ScanPredicate> {
    predicates
        .iter()
        .filter(|p| {
            is_flat_proj.get(p.col).copied().unwrap_or(false)
                && !projected_schema.get(p.col).is_some_and(is_uuid_col)
        })
        .cloned()
        .collect()
}

#[derive(Debug, Default)]
struct MorselDynState {
    dict_applied_gen: u64,
    cache_gen: u64,
    filter_cols: Vec<usize>,
    payload_cols: Vec<usize>,
    col_has_df: Vec<bool>,
    applied_cols: Vec<bool>,
    tautological_preds: Vec<bool>,
    filters_cache: Option<Arc<[Arc<DynamicFilter>]>>,
    filter_cache: Option<Arc<ColumnPredicate>>,
    pred_from_filters: bool,
}

impl MorselDynState {
    #[inline]
    fn skip_dyn_pred(&self, col: usize, pi: usize) -> bool {
        (self.pred_from_filters && self.col_has_df.get(col).copied().unwrap_or(false))
            || self.tautological_preds.get(pi).copied().unwrap_or(false)
    }

    #[inline]
    fn col_has_dyn_filter(&self, col: usize) -> bool {
        self.col_has_df.get(col).copied().unwrap_or(false)
            || self
                .filter_cache
                .as_deref()
                .is_some_and(|pred| pred.predicates().iter().any(|p| p.col == col))
    }
}

struct RgSharedDicts {
    remaining: AtomicUsize,
    slots: alloc::boxed::Box<[SyncLock<Option<SharedDictEntry>>]>,
}

impl RgSharedDicts {
    fn new(num_cols: usize, num_morsels: usize) -> Self {
        Self {
            remaining: AtomicUsize::new(num_morsels),
            slots: (0..num_cols).map(|_| SyncLock::new(None)).collect(),
        }
    }

    #[inline]
    fn slot(&self, col: usize) -> Option<&SyncLock<Option<SharedDictEntry>>> {
        self.slots.get(col)
    }

    #[inline]
    fn is_populated(&self, col: usize) -> bool {
        self.slots.get(col).is_some_and(|s| s.with(|g| g.is_some()))
    }

    fn release_one(&self) {
        if self.remaining.fetch_sub(1, Ordering::AcqRel) == 1 {
            for slot in &self.slots {
                slot.with(|g| *g = None);
            }
        }
    }
}

impl core::fmt::Debug for RgSharedDicts {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("RgSharedDicts")
            .field("remaining", &self.remaining.load(Ordering::Relaxed))
            .field("cols", &self.slots.len())
            .finish()
    }
}

/// Claimed unit of parallel work inside a [`ParquetSource`].
#[derive(Debug)]
pub struct ParquetMorsel {
    morsel_idx: usize,
    rg_idx: usize,
    row_ranges: Vec<RowRange>,
    range_idx: usize,
    cur_row: u64,
    local_batch_idx: u32,
    initialized: bool,
    fetched: Vec<FetchedSpan>,
    cursors: Vec<ColumnCursor>,
    mixed_cursors: Vec<Option<ColumnCursor>>,
    nested_cols: Vec<Option<NestedColState>>,
    tautological_preds: Vec<bool>,
    dyn_state: MorselDynState,
    shared_dicts: Option<Arc<RgSharedDicts>>,
}

impl Drop for ParquetMorsel {
    fn drop(&mut self) {
        if let Some(sd) = self.shared_dicts.take() {
            sd.release_one();
        }
    }
}

impl ParquetMorsel {
    /// Returns the zero-based Parquet row group index this morsel belongs to.
    #[inline]
    #[must_use]
    pub const fn row_group_idx(&self) -> usize {
        self.rg_idx
    }
}

#[derive(Debug, Default)]
struct WorkerDynState {
    filter_gen: u64,
    filter_cache: Option<Arc<ColumnPredicate>>,
    filters_cache: Option<Arc<[Arc<DynamicFilter>]>>,
    always_false: bool,
    pred_from_filters: bool,
    gates: Vec<SelectivityGate>,
}

/// Reusable worker-local scratch buffers shared across morsels and batches.
#[derive(Debug, Default)]
pub struct ParquetWorkerState {
    decompress_scratch: Vec<u8>,
    decompressor: BlockDecompressor,
    code_scratch: Vec<u32>,
    sel_a: Vec<u32>,
    sel_b: Vec<u32>,
    deferred_dicts: Vec<Option<DeferredDictCol>>,
    dyn_state: WorkerDynState,
}

#[derive(Debug)]
struct DeferredDictCol {
    codes: Vec<u32>,
    validity: Option<ValidityBitmap>,
    raw_len: usize,
}

#[derive(Clone)]
struct PlannedMorsel {
    morsel_idx: usize,
    rg_idx: usize,
    row_ranges: Vec<RowRange>,
    offset_indices: Arc<[Option<OffsetIndex>]>,
    shared_dicts: Option<Arc<RgSharedDicts>>,
}

/// Pre-parsed Parquet footer metadata and validated hierarchical schema, shareable across opens.
#[derive(Debug)]
pub struct ParquetFileMeta {
    file_meta: FileMetaData,
    schema_tree: SchemaTree,
    /// Sorted, deduplicated top-level column indices whose `ColumnChunk::meta_data` were decoded
    /// when parsing the footer (`None` means all columns were decoded).
    projected_cols: Option<Vec<usize>>,
}

impl ParquetFileMeta {
    fn read(reader: &dyn ReadAt, footer_proj: Option<&[usize]>) -> Result<Self, ParquetError> {
        let file_meta = read_footer(reader, footer_proj, true)?;
        let declared_rows = u64::try_from(file_meta.num_rows)
            .map_err(|_| ParquetError::Corrupt("negative Parquet file_meta num_rows"))?;
        let mut rg_rows_sum = 0u64;
        for rg in &file_meta.row_groups {
            let r = u64::try_from(rg.num_rows)
                .map_err(|_| ParquetError::Corrupt("negative Parquet RowGroup num_rows"))?;
            rg_rows_sum = rg_rows_sum
                .checked_add(r)
                .ok_or(ParquetError::Corrupt("Parquet row count overflow"))?;
        }
        if declared_rows != rg_rows_sum {
            return Err(ParquetError::Corrupt(
                "Parquet file_meta.num_rows does not match sum of row group num_rows",
            ));
        }
        let schema_tree = build_schema_tree(&file_meta.schema)?;
        let projected_cols = footer_proj.map(|cols| {
            let mut v = cols.to_vec();
            v.sort_unstable();
            v.dedup();
            v
        });
        Ok(Self {
            file_meta,
            schema_tree,
            projected_cols,
        })
    }

    #[inline]
    fn covers_projection(&self, projection: &[usize]) -> bool {
        match &self.projected_cols {
            None => true,
            Some(parsed) => projection.iter().all(|c| parsed.binary_search(c).is_ok()),
        }
    }
}

/// `Send + Sync` parallel morsel Apache Parquet reader.
pub struct ParquetSource {
    reader: Arc<dyn ReadAt>,
    meta: Arc<ParquetFileMeta>,
    projection: Vec<usize>,
    /// Physical leaf index per projected column (valid for all flat projected columns).
    flat_leaf_proj: Vec<usize>,
    /// Per-projected-column flag indicating whether the column is a flat single-leaf column.
    is_flat_proj: Vec<bool>,
    /// `true` when at least one projected column is nested (`Struct`, `List`, `Map`, `Repeated`).
    has_nested: bool,
    projected_schema: Vec<ColumnMeta>,
    predicates: Vec<ScanPredicate>,
    filter_cols: Vec<usize>,
    payload_cols: Vec<usize>,
    preds_by_col: Vec<Vec<usize>>,
    budget: Option<Arc<dyn BudgetAccount>>,
    max_page_bytes: usize,
    morsels: Vec<PlannedMorsel>,
    next_morsel: AtomicUsize,
    stats: ParquetScanStats,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

impl core::fmt::Debug for ParquetSource {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("ParquetSource")
            .field("num_rows", &self.meta.file_meta.num_rows)
            .field("num_row_groups", &self.meta.file_meta.row_groups.len())
            .field("num_morsels", &self.morsels.len())
            .field("projected_cols", &self.projected_schema.len())
            .finish()
    }
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<ParquetSource>();
};

impl ParquetSource {
    /// Opens a Parquet file via a single 64 KiB tail footer read and plans parallel morsels.
    pub fn new(
        reader: Arc<dyn ReadAt>,
        projection: Option<&[usize]>,
        predicates: Vec<ScanPredicate>,
        budget: Option<Arc<dyn BudgetAccount>>,
    ) -> Result<Self, ParquetError> {
        Self::with_options(
            reader,
            ParquetReadOptions {
                projection: projection.map(<[usize]>::to_vec),
                predicates,
                budget,
                ..Default::default()
            },
        )
    }

    /// Opens a Parquet file with full [`ParquetReadOptions`].
    pub fn with_options(
        reader: Arc<dyn ReadAt>,
        options: ParquetReadOptions,
    ) -> Result<Self, ParquetError> {
        const SAFE_FOOTER_PROJ_LIMIT: usize = 65_536;
        let footer_proj = options
            .projection
            .as_deref()
            .filter(|p| p.iter().all(|&c| c < SAFE_FOOTER_PROJ_LIMIT));
        let meta = Arc::new(ParquetFileMeta::read(&*reader, footer_proj)?);
        Self::with_file_meta(reader, meta, options)
    }

    /// Opens a Parquet file reusing pre-parsed [`ParquetFileMeta`] without re-reading the footer
    /// when `meta` covers all requested projected columns (automatically re-reading the full
    /// footer if `options.projection` requests columns omitted from a projection-filtered `meta`).
    pub fn with_file_meta(
        reader: Arc<dyn ReadAt>,
        meta: Arc<ParquetFileMeta>,
        options: ParquetReadOptions,
    ) -> Result<Self, ParquetError> {
        let projection: Vec<usize> = options
            .projection
            .unwrap_or_else(|| (0..meta.schema_tree.top_schema.len()).collect());
        for &tc in &projection {
            if tc >= meta.schema_tree.top_schema.len() {
                return Err(ParquetError::InvalidArgument(
                    "projection column index out of bounds",
                ));
            }
        }
        let meta = if meta.covers_projection(&projection) {
            meta
        } else {
            Arc::new(ParquetFileMeta::read(&*reader, None)?)
        };
        let file_meta = &meta.file_meta;
        let tree = &meta.schema_tree;

        let mut projected_schema = Vec::with_capacity(projection.len());
        let mut flat_leaf_proj = Vec::with_capacity(projection.len());
        let mut is_flat_proj = Vec::with_capacity(projection.len());
        let mut has_nested = false;
        for &tc in &projection {
            let col_meta = tree
                .top_schema
                .get(tc)
                .ok_or(ParquetError::InvalidArgument(
                    "projection column index out of bounds",
                ))?;
            let (leaf_lo, leaf_hi) =
                tree.top_col_leaf_range(tc)
                    .ok_or(ParquetError::InvalidArgument(
                        "projection column index out of bounds",
                    ))?;
            for leaf in &tree.leaves[leaf_lo..leaf_hi] {
                if leaf.physical_type == PhysicalType::Int96 {
                    return Err(ParquetError::Unsupported(
                        "deprecated INT96 physical type is not supported",
                    ));
                }
            }
            let is_flat = tree.is_flat_top_col(tc);
            has_nested |= !is_flat;
            is_flat_proj.push(is_flat);
            flat_leaf_proj.push(col_meta.file_col_idx);
            projected_schema.push(col_meta.clone());
        }

        let mut preds_by_col = vec![Vec::new(); projection.len()];
        for (pi, pred) in options.predicates.iter().enumerate() {
            preds_by_col
                .get_mut(pred.col)
                .ok_or(ParquetError::InvalidArgument(
                    "ScanPredicate column index out of projected bounds",
                ))?
                .push(pi);
        }
        let (filter_cols, payload_cols): (Vec<usize>, Vec<usize>) =
            (0..projection.len()).partition(|&c| !preds_by_col[c].is_empty());

        let mut stats = ParquetScanStats {
            row_groups_total: file_meta.row_groups.len() as u64,
            ..Default::default()
        };
        let prunable_preds =
            filter_stat_prunable_preds(&options.predicates, &projected_schema, &is_flat_proj);
        let mut surviving_rgs = Vec::new();
        for (rg_idx, rg) in file_meta.row_groups.iter().enumerate() {
            if rg.num_rows <= 0
                || (!prunable_preds.is_empty()
                    && !row_group_may_match(rg, &tree.leaves, &flat_leaf_proj, &prunable_preds))
            {
                stats.row_groups_pruned += 1;
                continue;
            }
            for &tc in &projection {
                let (leaf_lo, leaf_hi) = tree.top_col_leaf_range(tc).unwrap();
                for li in leaf_lo..leaf_hi {
                    let chunk = rg
                        .columns
                        .get(li)
                        .ok_or(ParquetError::Corrupt("RowGroup missing projected column"))?;
                    if chunk.file_path.as_deref().is_some_and(|p| !p.is_empty()) {
                        return Err(ParquetError::Unsupported(
                            "external ColumnChunk file_path is not supported",
                        ));
                    }
                    if chunk.meta_data.is_none() {
                        return Err(ParquetError::Corrupt("ColumnChunk missing meta_data"));
                    }
                }
            }

            let rg_rows = rg.num_rows as u64;
            let mut surviving = vec![RowRange {
                start: 0,
                end: rg_rows,
            }];
            let mut offset_indices = vec![None; projection.len()];
            if !has_nested && !options.predicates.is_empty() {
                let preds_per_col: Vec<Vec<&ScanPredicate>> = (0..projection.len())
                    .map(|p| {
                        preds_by_col[p]
                            .iter()
                            .map(|&pi| &options.predicates[pi])
                            .collect()
                    })
                    .collect();
                prune_rg_page_indexes(
                    &*reader,
                    rg,
                    &flat_leaf_proj,
                    &projected_schema,
                    &preds_per_col,
                    &mut surviving,
                    &mut offset_indices,
                    Some(&mut stats),
                )?;
                if surviving.is_empty() {
                    stats.row_groups_pruned += 1;
                    continue;
                }
                if surviving.iter().map(|r| r.len()).sum::<u64>() < rg_rows {
                    for &p_col in &payload_cols {
                        offset_indices[p_col] =
                            load_offset_index(&*reader, &rg.columns[flat_leaf_proj[p_col]])?;
                    }
                }
            }
            surviving_rgs.push((rg_idx, surviving, offset_indices));
        }

        let target_par = options.target_parallelism.max(1);
        let num_rgs = surviving_rgs.len();
        let need_sub = !has_nested && num_rgs < 2 * target_par;
        let splits_per_rg = if need_sub && num_rgs > 0 {
            (2 * target_par).div_ceil(num_rgs).max(2) as u64
        } else {
            1
        };
        let mut morsels = Vec::new();
        for (rg_idx, surviving, mut offset_indices) in surviving_rgs {
            let total_rows: u64 = surviving.iter().map(|r| r.len()).sum();
            let rg = &file_meta.row_groups[rg_idx];
            let sub_chunks = if need_sub && total_rows > SUB_MORSEL_ROWS_SMALL {
                let mut any_oi = offset_indices.iter().any(Option::is_some);
                if !any_oi {
                    for (p_col, &fc) in flat_leaf_proj.iter().enumerate() {
                        if let Some(oi) = load_offset_index(&*reader, &rg.columns[fc])? {
                            offset_indices[p_col] = Some(oi);
                            any_oi = true;
                        }
                    }
                }
                (any_oi || total_rows > SUB_MORSEL_ROWS_LARGE).then(|| {
                    let max_sub =
                        (target_par.saturating_mul(8) as u64).clamp(16, MAX_SUB_MORSELS_PER_RG);
                    let mut target_chunk = total_rows
                        .div_ceil(splits_per_rg)
                        .max(SUB_MORSEL_ROWS_SMALL)
                        .max(total_rows.div_ceil(max_sub));
                    if reader.as_slice().is_none() {
                        target_chunk = target_chunk.min(1_048_576);
                    }
                    split_row_ranges(&surviving, target_chunk)
                })
            } else {
                None
            };
            let shared_offset_indices: Arc<[Option<OffsetIndex>]> = Arc::from(offset_indices);
            let chunks = sub_chunks.unwrap_or_else(|| vec![surviving]);
            let shared_dicts = (chunks.len() > 1)
                .then(|| Arc::new(RgSharedDicts::new(projection.len(), chunks.len())));
            for row_ranges in chunks {
                morsels.push(PlannedMorsel {
                    morsel_idx: morsels.len(),
                    rg_idx,
                    row_ranges,
                    offset_indices: Arc::clone(&shared_offset_indices),
                    shared_dicts: shared_dicts.clone(),
                });
            }
        }

        Ok(Self {
            reader,
            meta,
            projection,
            flat_leaf_proj,
            is_flat_proj,
            has_nested,
            projected_schema,
            predicates: options.predicates,
            filter_cols,
            payload_cols,
            preds_by_col,
            budget: options.budget,
            max_page_bytes: options.max_page_bytes,
            morsels,
            next_morsel: AtomicUsize::new(0),
            stats,
            dynamic_filter: options.dynamic_filter,
        })
    }

    /// Returns a shared handle to the parsed [`ParquetFileMeta`] for footer-cached re-opens.
    #[inline]
    #[must_use]
    pub fn file_meta(&self) -> Arc<ParquetFileMeta> {
        Arc::clone(&self.meta)
    }

    /// Returns the projected column metadata.
    #[inline]
    #[must_use]
    pub fn schema(&self) -> &[ColumnMeta] {
        &self.projected_schema
    }
    /// Returns all top-level columns in the Parquet file schema.
    #[inline]
    #[must_use]
    pub fn file_schema(&self) -> &[ColumnMeta] {
        &self.meta.schema_tree.top_schema
    }
    /// Returns the projected [`LogicalType`] schema.
    #[must_use]
    pub fn logical_schema(&self) -> Vec<LogicalType> {
        self.projected_schema
            .iter()
            .map(|c| c.logical_type.clone())
            .collect()
    }
    /// Returns the total declared row count in the Parquet footer.
    #[inline]
    #[must_use]
    pub fn num_rows(&self) -> u64 {
        u64::try_from(self.meta.file_meta.num_rows).unwrap_or(0)
    }
    /// Returns the total number of row groups in the Parquet file.
    #[inline]
    #[must_use]
    pub fn num_row_groups(&self) -> usize {
        self.meta.file_meta.row_groups.len()
    }
    /// Returns the number of planned parallel morsels.
    #[inline]
    #[must_use]
    pub fn num_morsels(&self) -> usize {
        self.morsels.len()
    }
    /// Returns pruning statistics collected during planning.
    #[inline]
    #[must_use]
    pub const fn stats(&self) -> ParquetScanStats {
        self.stats
    }

    /// Allocates a reusable worker-local scratch state for [`ParquetSource::next_batch`].
    #[must_use]
    pub fn new_worker_state(&self) -> ParquetWorkerState {
        let mut deferred_dicts = Vec::with_capacity(self.projection.len());
        deferred_dicts.resize_with(self.projection.len(), || None);
        ParquetWorkerState {
            decompressor: BlockDecompressor::new(),
            sel_a: Vec::with_capacity(BATCH_SIZE),
            sel_b: Vec::with_capacity(BATCH_SIZE),
            deferred_dicts,
            ..Default::default()
        }
    }

    /// Returns decoded column-chunk statistics for row group `rg_idx` and projected column `proj_col`.
    #[must_use]
    pub fn row_group_column_stats(
        &self,
        rg_idx: usize,
        proj_col: usize,
    ) -> Option<RowGroupColumnStats> {
        if !self.is_flat_proj.get(proj_col).copied().unwrap_or(false) {
            return None;
        }
        let rg = self.meta.file_meta.row_groups.get(rg_idx)?;
        let row_count = u64::try_from(rg.num_rows).ok()?;
        let (col_meta, stats) = super::prune::rg_col_stats(
            rg,
            &self.meta.schema_tree.leaves,
            &self.flat_leaf_proj,
            proj_col,
        )?;
        Some(extract_col_stats(stats, col_meta, row_count))
    }

    /// Returns O(1) metadata summary for row group `rg_idx` directly from the cached footer.
    #[must_use]
    pub fn row_group_meta(&self, rg_idx: usize) -> Option<ParquetRowGroupMeta> {
        let rg = self.meta.file_meta.row_groups.get(rg_idx)?;
        let num_rows = u64::try_from(rg.num_rows).unwrap_or(0);
        let mut total_compressed_size = 0u64;
        let mut columns = Vec::new();
        for (fc, chunk) in rg.columns.iter().enumerate() {
            let Some(md) = chunk.meta_data.as_ref() else {
                continue;
            };
            let Some(col_meta) = self.meta.schema_tree.leaves.get(fc) else {
                continue;
            };
            let comp_sz = u64::try_from(md.total_compressed_size).unwrap_or(0);
            total_compressed_size = total_compressed_size.saturating_add(comp_sz);
            let stats = md
                .statistics
                .as_ref()
                .map(|s| extract_col_stats(s, col_meta, num_rows));
            columns.push(ParquetColumnChunkMeta {
                name: col_meta.name.clone(),
                file_col_idx: fc,
                physical_type: md.physical_type,
                codec: md.codec,
                compressed_size: comp_sz,
                data_page_offset: u64::try_from(md.data_page_offset).unwrap_or(0),
                dictionary_page_offset: md
                    .dictionary_page_offset
                    .and_then(|o| u64::try_from(o).ok()),
                has_bloom_filter: md.bloom_filter_offset.is_some_and(|o| o > 0),
                has_page_index: chunk.column_index_offset.is_some_and(|o| o > 0)
                    && chunk.offset_index_offset.is_some_and(|o| o > 0),
                stats,
            });
        }
        Some(ParquetRowGroupMeta {
            index: rg_idx,
            num_rows,
            total_compressed_size,
            columns,
        })
    }

    /// Returns O(1) metadata summaries for every row group declared in the Parquet footer.
    #[must_use]
    pub fn row_groups_meta(&self) -> Vec<ParquetRowGroupMeta> {
        (0..self.num_row_groups())
            .filter_map(|i| self.row_group_meta(i))
            .collect()
    }

    /// Evaluates runtime `predicates` against row group `rg_idx`'s retained statistics.
    #[must_use]
    pub fn row_group_may_match(&self, rg_idx: usize, predicates: &[ScanPredicate]) -> bool {
        let Some(rg) = self.meta.file_meta.row_groups.get(rg_idx) else {
            return false;
        };
        let prunable =
            filter_stat_prunable_preds(predicates, &self.projected_schema, &self.is_flat_proj);
        if prunable.is_empty() {
            rg.num_rows > 0
        } else {
            row_group_may_match(
                rg,
                &self.meta.schema_tree.leaves,
                &self.flat_leaf_proj,
                &prunable,
            )
        }
    }

    /// Attaches a runtime [`DynamicFilterSlot`] used for dynamic RowGroup pruning and batch
    /// pushdown.
    #[inline]
    #[must_use]
    pub fn with_dynamic_filter(mut self, slot: Arc<DynamicFilterSlot>) -> Self {
        self.dynamic_filter = Some(slot);
        self
    }

    /// Lock-free claims the next parallel [`ParquetMorsel`], applying any published
    /// [`DynamicFilterSlot`] predicates to prune non-matching RowGroups.
    pub fn claim_morsel(&self) -> Option<ParquetMorsel> {
        if let Some(slot) = &self.dynamic_filter {
            if slot.is_always_false() {
                return None;
            }
            if let Some(pred) = slot.snapshot() {
                return self.claim_morsel_with_filter(pred.predicates());
            }
        }
        self.claim_morsel_with_filter(&[])
    }

    /// Lock-free claims the next [`ParquetMorsel`] whose row group passes `runtime_predicates`.
    pub fn claim_morsel_with_filter(
        &self,
        runtime_predicates: &[ScanPredicate],
    ) -> Option<ParquetMorsel> {
        loop {
            let planned = self
                .morsels
                .get(self.next_morsel.fetch_add(1, Ordering::Relaxed))?;
            if !runtime_predicates.is_empty()
                && !self.row_group_may_match(planned.rg_idx, runtime_predicates)
            {
                if let Some(sd) = &planned.shared_dicts {
                    sd.release_one();
                }
                continue;
            }
            return Some(ParquetMorsel {
                morsel_idx: planned.morsel_idx,
                rg_idx: planned.rg_idx,
                cur_row: planned.row_ranges.first().map_or(0, |r| r.start),
                row_ranges: planned.row_ranges.clone(),
                range_idx: 0,
                local_batch_idx: 0,
                initialized: false,
                fetched: Vec::new(),
                cursors: Vec::new(),
                mixed_cursors: Vec::new(),
                nested_cols: Vec::new(),
                tautological_preds: Vec::new(),
                dyn_state: MorselDynState {
                    col_has_df: vec![false; self.projection.len()],
                    applied_cols: vec![false; self.projection.len()],
                    ..Default::default()
                },
                shared_dicts: planned.shared_dicts.clone(),
            });
        }
    }

    #[inline]
    fn eval_dyn_filters_into(
        md: &MorselDynState,
        gates: &mut Vec<SelectivityGate>,
        only_col: Option<usize>,
        cols: &[crate::model::columnar::ColumnVector<'static>],
        raw_len: usize,
        sel: (&mut bool, &mut Vec<u32>, &mut Vec<u32>),
    ) -> bool {
        let (have_sel, sel_a, sel_b) = sel;
        macro_rules! commit {
            () => {
                core::mem::swap(sel_a, sel_b);
                *have_sel = true;
                if sel_a.is_empty() {
                    return true;
                }
            };
        }
        let skip_col = |c: usize| {
            only_col.map_or_else(
                || md.applied_cols.get(c).copied().unwrap_or(false),
                |f| c != f,
            )
        };
        if let Some(dfs) = md.filters_cache.as_deref() {
            if gates.len() != dfs.len() {
                gates.resize(dfs.len(), SelectivityGate::new());
            }
            for (di, df) in dfs.iter().enumerate() {
                if skip_col(df.col()) {
                    continue;
                }
                if only_col.is_none() && df.is_always_false() {
                    return true;
                }
                if let Some(col) = cols.get(df.col()) {
                    df.eval_column(
                        col,
                        have_sel.then_some(sel_a.as_slice()),
                        raw_len,
                        sel_b,
                        Some(&mut gates[di]),
                    );
                    commit!();
                }
            }
        }
        if let Some(pred) = md.filter_cache.as_deref() {
            for (pi, p) in pred.predicates().iter().enumerate() {
                if md.skip_dyn_pred(p.col, pi) || skip_col(p.col) {
                    continue;
                }
                if let Some(col) = cols.get(p.col) {
                    eval_column_predicate(
                        col,
                        &p.op,
                        have_sel.then_some(sel_a.as_slice()),
                        raw_len,
                        sel_b,
                    );
                    commit!();
                }
            }
        }
        false
    }

    #[inline]
    fn eval_static_col_preds(
        &self,
        col_vec: &crate::model::columnar::ColumnVector<'static>,
        col: usize,
        tautological: &[bool],
        batch_rows: usize,
        sel: (&mut bool, &mut Vec<u32>, &mut Vec<u32>),
    ) -> bool {
        let (have_sel, sel_a, sel_b) = sel;
        for &pi in &self.preds_by_col[col] {
            if tautological.get(pi).copied().unwrap_or(false) {
                continue;
            }
            eval_column_predicate(
                col_vec,
                &self.predicates[pi].op,
                have_sel.then_some(sel_a.as_slice()),
                batch_rows,
                sel_b,
            );
            core::mem::swap(sel_a, sel_b);
            *have_sel = true;
            if sel_a.is_empty() {
                return true;
            }
        }
        false
    }

    /// Decodes the next non-empty batch of up to 2,048 rows from `morsel` into `out`.
    pub fn next_batch(
        &self,
        morsel: &mut ParquetMorsel,
        state: &mut ParquetWorkerState,
        out: &mut VectorBatch<'static>,
    ) -> Result<bool, ParquetError> {
        if !morsel.initialized {
            self.init_morsel(morsel, state)?;
        }
        if out.columns.len() != self.projected_schema.len() {
            *out = VectorBatch::new_with_schema(&self.logical_schema(), BATCH_SIZE);
        }

        loop {
            while morsel.range_idx < morsel.row_ranges.len()
                && morsel.cur_row >= morsel.row_ranges[morsel.range_idx].end
            {
                morsel.range_idx += 1;
                if let Some(r) = morsel.row_ranges.get(morsel.range_idx) {
                    morsel.cur_row = r.start;
                }
            }
            if morsel.range_idx >= morsel.row_ranges.len() {
                return Ok(false);
            }
            let row_start = morsel.cur_row;
            let batch_rows = (morsel.row_ranges[morsel.range_idx].end - row_start)
                .min(BATCH_SIZE as u64) as usize;
            morsel.cur_row += batch_rows as u64;
            out.clear_for_reuse_keep_shared_dicts();
            out.batch_seq = ((morsel.morsel_idx as u64) << 32) | u64::from(morsel.local_batch_idx);
            morsel.local_batch_idx = morsel.local_batch_idx.wrapping_add(1);
            if self.projection.is_empty() {
                out.raw_len = batch_rows;
                return Ok(true);
            }
            let has_dyn_late = self.refresh_dyn_state(state);
            if state.dyn_state.always_false {
                morsel.range_idx = morsel.row_ranges.len();
                return Ok(false);
            }
            if has_dyn_late && morsel.dyn_state.cache_gen != state.dyn_state.filter_gen {
                self.sync_morsel_dyn_cache(morsel, state);
            }

            let view = MorselBytes {
                full: self.reader.as_slice(),
                spans: &morsel.fetched,
            };
            let mut ctx = PageReadCtx {
                view: &view,
                scratch: &mut state.decompress_scratch,
                decompressor: &mut state.decompressor,
                budget: &self.budget,
                max_page_bytes: self.max_page_bytes,
            };

            if self.predicates.is_empty() && !has_dyn_late {
                for c in 0..self.projection.len() {
                    if !self.has_nested {
                        morsel.cursors[c].advance_to(row_start, &mut ctx)?;
                        morsel.cursors[c].decode_rows(batch_rows, &mut ctx, &mut out.columns[c])?;
                    } else if let Some(cur) = morsel.mixed_cursors[c].as_mut() {
                        cur.advance_to(row_start, &mut ctx)?;
                        cur.decode_rows(batch_rows, &mut ctx, &mut out.columns[c])?;
                    } else if let Some(nc) = morsel.nested_cols[c].as_mut() {
                        nc.assemble_rows(&self.meta.schema_tree, batch_rows, &mut out.columns[c])?;
                    }
                }
                out.raw_len = batch_rows;
                return Ok(true);
            }

            let mut have_sel = false;
            morsel.dyn_state.applied_cols.fill(false);
            state.sel_a.clear();

            if self.has_nested {
                let mut decoded = vec![false; self.projection.len()];
                for (c, dec_slot) in decoded.iter_mut().enumerate() {
                    let is_filter =
                        !self.preds_by_col[c].is_empty() || morsel.dyn_state.col_has_dyn_filter(c);
                    if !is_filter || !self.is_flat_proj[c] {
                        continue;
                    }
                    let cur = morsel.mixed_cursors[c].as_mut().unwrap();
                    cur.advance_to(row_start, &mut ctx)?;
                    cur.decode_rows(batch_rows, &mut ctx, &mut out.columns[c])?;
                    *dec_slot = true;
                    if self.eval_static_col_preds(
                        &out.columns[c],
                        c,
                        &morsel.tautological_preds,
                        batch_rows,
                        (&mut have_sel, &mut state.sel_a, &mut state.sel_b),
                    ) {
                        break;
                    }
                }
                if have_sel && state.sel_a.is_empty() {
                    for (c, &is_dec) in decoded.iter().enumerate() {
                        if !is_dec {
                            if let Some(cur) = morsel.mixed_cursors[c].as_mut() {
                                cur.advance_to(row_start + batch_rows as u64, &mut ctx)?;
                            } else if let Some(nc) = morsel.nested_cols[c].as_mut() {
                                nc.skip_rows(batch_rows)?;
                            }
                        }
                    }
                    continue;
                }
                for (c, &is_dec) in decoded.iter().enumerate() {
                    if !is_dec {
                        if let Some(cur) = morsel.mixed_cursors[c].as_mut() {
                            cur.advance_to(row_start, &mut ctx)?;
                            cur.decode_rows(batch_rows, &mut ctx, &mut out.columns[c])?;
                        } else if let Some(nc) = morsel.nested_cols[c].as_mut() {
                            nc.assemble_rows(
                                &self.meta.schema_tree,
                                batch_rows,
                                &mut out.columns[c],
                            )?;
                        }
                        let _ = self.eval_static_col_preds(
                            &out.columns[c],
                            c,
                            &[],
                            batch_rows,
                            (&mut have_sel, &mut state.sel_a, &mut state.sel_b),
                        );
                    }
                }
                if have_sel && state.sel_a.is_empty() {
                    continue;
                }
                let all_survived = !have_sel || state.sel_a.len() == batch_rows;
                if !all_survived {
                    for col in &mut out.columns {
                        col.compact_by_sel(&state.sel_a);
                    }
                }
                out.raw_len = if all_survived {
                    batch_rows
                } else {
                    state.sel_a.len()
                };
                out.sel = None;
                if has_dyn_late && self.apply_pending_dynamic_filters(out, morsel, state) {
                    continue;
                }
                return Ok(true);
            }

            state.deferred_dicts.fill_with(|| None);
            if state.deferred_dicts.len() < self.projection.len() {
                state
                    .deferred_dicts
                    .resize_with(self.projection.len(), || None);
            }
            let (active_filter_cols, active_payload_cols): (&[usize], &[usize]) = if has_dyn_late {
                (
                    &morsel.dyn_state.filter_cols,
                    &morsel.dyn_state.payload_cols,
                )
            } else {
                (&self.filter_cols, &self.payload_cols)
            };

            let mut decoded_filters = 0usize;
            let dyn_gen_matches = morsel.dyn_state.dict_applied_gen == state.dyn_state.filter_gen;
            let dict_valid = morsel.dyn_state.dict_applied_gen == 0 || dyn_gen_matches;

            for &fcol in active_filter_cols {
                morsel.cursors[fcol].advance_to(row_start, &mut ctx)?;
                decoded_filters += 1;
                let has_static_for_col = !self.preds_by_col[fcol].is_empty();
                let dyn_already_in_dict =
                    dyn_gen_matches && morsel.dyn_state.col_has_dyn_filter(fcol);
                if dict_valid
                    && (has_static_for_col || dyn_already_in_dict)
                    && (morsel.cursors[fcol].will_emit_dict()
                        || (active_filter_cols.len() == 1 && !have_sel))
                    && morsel.cursors[fcol].is_dict_filter_tautology(batch_rows, &mut ctx)?
                {
                    morsel.cursors[fcol].decode_rows(
                        batch_rows,
                        &mut ctx,
                        &mut out.columns[fcol],
                    )?;
                    if dyn_gen_matches {
                        morsel.dyn_state.applied_cols[fcol] = true;
                    }
                } else if dict_valid
                    && (has_static_for_col || dyn_already_in_dict)
                    && morsel.cursors[fcol].can_filter_dict_codes(batch_rows, &mut ctx)?
                {
                    let (mut codes, mut validity) = (Vec::new(), None);
                    morsel.cursors[fcol].decode_dict_codes_and_filter(
                        batch_rows,
                        have_sel.then_some(state.sel_a.as_slice()),
                        &mut state.sel_b,
                        &mut codes,
                        &mut validity,
                        &mut state.code_scratch,
                        ctx.scratch,
                    )?;
                    if dyn_gen_matches {
                        morsel.dyn_state.applied_cols[fcol] = true;
                    }
                    core::mem::swap(&mut state.sel_a, &mut state.sel_b);
                    have_sel = true;
                    if state.sel_a.is_empty() {
                        break;
                    }
                    state.deferred_dicts[fcol] = Some(DeferredDictCol {
                        codes,
                        validity,
                        raw_len: batch_rows,
                    });
                } else {
                    morsel.cursors[fcol].decode_rows(
                        batch_rows,
                        &mut ctx,
                        &mut out.columns[fcol],
                    )?;
                    if self.eval_static_col_preds(
                        &out.columns[fcol],
                        fcol,
                        &morsel.tautological_preds,
                        batch_rows,
                        (&mut have_sel, &mut state.sel_a, &mut state.sel_b),
                    ) || Self::eval_dyn_filters_into(
                        &morsel.dyn_state,
                        &mut state.dyn_state.gates,
                        Some(fcol),
                        &out.columns,
                        batch_rows,
                        (&mut have_sel, &mut state.sel_a, &mut state.sel_b),
                    ) {
                        morsel.dyn_state.applied_cols[fcol] = true;
                        break;
                    }
                    morsel.dyn_state.applied_cols[fcol] = true;
                }
            }

            if have_sel && state.sel_a.is_empty() {
                for &c in active_filter_cols[decoded_filters..]
                    .iter()
                    .chain(active_payload_cols)
                {
                    morsel.cursors[c].advance_to(row_start + batch_rows as u64, &mut ctx)?;
                }
                continue;
            }

            let all_survived = !have_sel || state.sel_a.len() == batch_rows;
            let sel_slice = (!all_survived).then_some(state.sel_a.as_slice());
            for &fcol in active_filter_cols {
                if let Some(def) = state.deferred_dicts[fcol].take() {
                    morsel.cursors[fcol].materialize_dict_codes(
                        &def.codes,
                        def.validity.as_ref(),
                        def.raw_len,
                        sel_slice,
                        &mut out.columns[fcol],
                    )?;
                } else if !all_survived {
                    out.columns[fcol].compact_by_sel(&state.sel_a);
                }
            }
            for &pcol in active_payload_cols {
                morsel.cursors[pcol].advance_to(row_start, &mut ctx)?;
                if !all_survived
                    && morsel.cursors[pcol].try_decode_rows_selected(
                        batch_rows,
                        &state.sel_a,
                        &mut ctx,
                        &mut out.columns[pcol],
                    )?
                {
                    continue;
                }
                morsel.cursors[pcol].decode_rows(batch_rows, &mut ctx, &mut out.columns[pcol])?;
                if !all_survived {
                    out.columns[pcol].compact_by_sel(&state.sel_a);
                }
            }
            out.raw_len = if all_survived {
                batch_rows
            } else {
                state.sel_a.len()
            };
            out.sel = None;
            if morsel.dyn_state.dict_applied_gen != state.dyn_state.filter_gen
                && self.apply_pending_dynamic_filters(out, morsel, state)
            {
                continue;
            }
            return Ok(true);
        }
    }

    #[inline]
    fn refresh_dyn_state(&self, state: &mut ParquetWorkerState) -> bool {
        let Some(slot) = &self.dynamic_filter else {
            return false;
        };
        let ds = &mut state.dyn_state;
        if slot.refresh_all_with_origin(
            &mut ds.filter_gen,
            &mut ds.filter_cache,
            &mut ds.filters_cache,
            &mut ds.always_false,
            &mut ds.pred_from_filters,
        ) {
            ds.gates.clear();
        }
        ds.always_false || ds.filters_cache.is_some() || ds.filter_cache.is_some()
    }

    fn sync_morsel_dyn_cache(&self, morsel: &mut ParquetMorsel, state: &ParquetWorkerState) {
        let ncols = self.projection.len();
        let (md, wd) = (&mut morsel.dyn_state, &state.dyn_state);
        md.filters_cache = wd.filters_cache.clone();
        md.filter_cache = wd.filter_cache.clone();
        md.pred_from_filters = wd.pred_from_filters;
        md.col_has_df.resize(ncols, false);
        md.col_has_df.fill(false);
        let mut is_filter = vec![false; ncols];
        for &c in &self.filter_cols {
            is_filter[c] = true;
        }
        if let Some(dfs) = md.filters_cache.as_deref() {
            for df in dfs {
                if df.col() < ncols {
                    md.col_has_df[df.col()] = true;
                    is_filter[df.col()] = true;
                }
            }
        }
        md.tautological_preds.clear();
        if let Some(pred) = md.filter_cache.as_deref() {
            let rg = &self.meta.file_meta.row_groups[morsel.rg_idx];
            for p in pred.predicates() {
                let taut = self.is_flat_proj.get(p.col).copied().unwrap_or(false)
                    && row_group_between_is_tautology(
                        rg,
                        &self.meta.schema_tree.leaves,
                        &self.flat_leaf_proj,
                        p,
                    );
                md.tautological_preds.push(taut);
                if p.col < ncols && !taut {
                    is_filter[p.col] = true;
                }
            }
        }
        (md.filter_cols, md.payload_cols) = (0..ncols).partition(|&c| is_filter[c]);
        md.cache_gen = wd.filter_gen;
    }

    #[inline]
    fn apply_pending_dynamic_filters(
        &self,
        out: &mut VectorBatch<'static>,
        morsel: &ParquetMorsel,
        state: &mut ParquetWorkerState,
    ) -> bool {
        let mut have_sel = false;
        state.sel_a.clear();
        if Self::eval_dyn_filters_into(
            &morsel.dyn_state,
            &mut state.dyn_state.gates,
            None,
            &out.columns,
            out.raw_len,
            (&mut have_sel, &mut state.sel_a, &mut state.sel_b),
        ) {
            return true;
        }
        if have_sel && state.sel_a.len() < out.raw_len {
            for col in &mut out.columns {
                col.compact_by_sel(&state.sel_a);
            }
            out.raw_len = state.sel_a.len();
        }
        out.sel = None;
        false
    }

    fn init_morsel(
        &self,
        morsel: &mut ParquetMorsel,
        state: &mut ParquetWorkerState,
    ) -> Result<(), ParquetError> {
        let planned = &self.morsels[morsel.morsel_idx];
        let rg = &self.meta.file_meta.row_groups[morsel.rg_idx];
        let rg_rows = rg.num_rows as u64;

        let _ = self.refresh_dyn_state(state);
        if state.dyn_state.always_false {
            morsel.row_ranges.clear();
            morsel.initialized = true;
            return Ok(());
        }

        // Dynamic PageIndex pruning when runtime predicates were published after `ParquetSource::new`.
        let mut owned_oi: Option<Vec<Option<OffsetIndex>>> = None;
        if !self.has_nested
            && let Some(dyn_pred) = &state.dyn_state.filter_cache
        {
            let mut dyn_by_col: Vec<Vec<&ScanPredicate>> = vec![Vec::new(); self.projection.len()];
            for p in dyn_pred.predicates() {
                if let Some(slot) = dyn_by_col.get_mut(p.col) {
                    slot.push(p);
                }
            }
            let oi_vec = owned_oi.insert(planned.offset_indices.to_vec());
            prune_rg_page_indexes(
                &*self.reader,
                rg,
                &self.flat_leaf_proj,
                &self.projected_schema,
                &dyn_by_col,
                &mut morsel.row_ranges,
                oi_vec,
                None,
            )?;
            if morsel.row_ranges.is_empty() {
                morsel.initialized = true;
                return Ok(());
            }
            morsel.cur_row = morsel.row_ranges.first().map_or(0, |r| r.start);
        }
        let eff_offset_indices: &[Option<OffsetIndex>] =
            owned_oi.as_deref().unwrap_or(&planned.offset_indices);

        morsel.tautological_preds = self
            .predicates
            .iter()
            .map(|p| {
                self.is_flat_proj.get(p.col).copied().unwrap_or(false)
                    && row_group_between_is_tautology(
                        rg,
                        &self.meta.schema_tree.leaves,
                        &self.flat_leaf_proj,
                        p,
                    )
            })
            .collect();

        if self.reader.as_slice().is_none() {
            let mut ranges = Vec::new();
            for (p_col, &tc) in self.projection.iter().enumerate() {
                if self.is_flat_proj[p_col] {
                    let fc = self.flat_leaf_proj[p_col];
                    let meta = rg.columns[fc]
                        .meta_data
                        .as_ref()
                        .ok_or(ParquetError::Corrupt("missing ColumnMetaData"))?;
                    let (chunk_start, chunk_end) = column_chunk_bounds(meta)?;
                    if let Some(oi) = &eff_offset_indices[p_col]
                        && !oi.page_locations.is_empty()
                    {
                        let first_off =
                            pos_u64(oi.page_locations[0].offset, "negative page offset")?;
                        if chunk_start < first_off
                            && !planned
                                .shared_dicts
                                .as_ref()
                                .is_some_and(|sd| sd.is_populated(p_col))
                        {
                            ranges.push((chunk_start, first_off));
                        }
                        for_each_offset_page(
                            oi,
                            rg_rows,
                            &morsel.row_ranges,
                            false,
                            |loc, _, _| {
                                let off = pos_u64(loc.offset, "negative page offset")?;
                                let sz = pos_u64(
                                    i64::from(loc.compressed_page_size),
                                    "negative page size",
                                )?;
                                ranges.push((
                                    off,
                                    off.checked_add(sz)
                                        .ok_or(ParquetError::Corrupt("page byte range overflow"))?,
                                ));
                                Ok(())
                            },
                        )?;
                    } else {
                        ranges.push((chunk_start, chunk_end));
                    }
                } else {
                    let (leaf_lo, leaf_hi) = self.meta.schema_tree.top_col_leaf_range(tc).unwrap();
                    for col in &rg.columns[leaf_lo..leaf_hi] {
                        let meta = col
                            .meta_data
                            .as_ref()
                            .ok_or(ParquetError::Corrupt("missing ColumnMetaData"))?;
                        ranges.push(column_chunk_bounds(meta)?);
                    }
                }
            }
            morsel.fetched = fetch_coalesced_ranges(
                &*self.reader,
                &mut ranges,
                self.max_page_bytes,
                &self.budget,
            )?;
        }

        if state.dyn_state.filter_gen != 0 {
            self.sync_morsel_dyn_cache(morsel, state);
        }
        let view = MorselBytes {
            full: self.reader.as_slice(),
            spans: &morsel.fetched,
        };
        let mut ctx = PageReadCtx {
            view: &view,
            scratch: &mut state.decompress_scratch,
            decompressor: &mut state.decompressor,
            budget: &self.budget,
            max_page_bytes: self.max_page_bytes,
        };
        morsel.dyn_state.dict_applied_gen = state.dyn_state.filter_gen;
        let build_flat_cursor = |p_col: usize, ctx: &mut PageReadCtx<'_, '_>| {
            let meta = rg.columns[self.flat_leaf_proj[p_col]]
                .meta_data
                .as_ref()
                .ok_or(ParquetError::Corrupt("missing ColumnMetaData"))?;
            let mut col_preds: Vec<&ScanPredicate> = self.preds_by_col[p_col]
                .iter()
                .filter(|&&pi| !morsel.tautological_preds[pi])
                .map(|&pi| &self.predicates[pi])
                .collect();
            if let Some(dp) = morsel.dyn_state.filter_cache.as_deref() {
                col_preds.extend(
                    dp.predicates()
                        .iter()
                        .enumerate()
                        .filter(|&(pi, p)| {
                            p.col == p_col && !morsel.dyn_state.skip_dyn_pred(p_col, pi)
                        })
                        .map(|(_, p)| p),
                );
            }
            let col_dyn: Vec<&DynamicFilter> = morsel
                .dyn_state
                .filters_cache
                .as_deref()
                .map(|dfs| {
                    dfs.iter()
                        .filter(|df| df.col() == p_col)
                        .map(Arc::as_ref)
                        .collect()
                })
                .unwrap_or_default();
            ColumnCursor::new(
                self.projected_schema[p_col].clone(),
                meta,
                rg_rows,
                eff_offset_indices[p_col].as_ref(),
                &morsel.row_ranges,
                &col_preds,
                &col_dyn,
                planned
                    .shared_dicts
                    .as_deref()
                    .and_then(|sd| sd.slot(p_col)),
                morsel.dyn_state.dict_applied_gen,
                ctx,
            )
        };
        if !self.has_nested {
            morsel.cursors = (0..self.projection.len())
                .map(|p_col| build_flat_cursor(p_col, &mut ctx))
                .collect::<Result<Vec<_>, _>>()?;
        } else {
            let mut mixed = Vec::with_capacity(self.projection.len());
            let mut nested = Vec::with_capacity(self.projection.len());
            for (p_col, &tc) in self.projection.iter().enumerate() {
                if self.is_flat_proj[p_col] {
                    mixed.push(Some(build_flat_cursor(p_col, &mut ctx)?));
                    nested.push(None);
                } else {
                    let node_idx = self.meta.schema_tree.top_node_idx(tc).unwrap();
                    mixed.push(None);
                    nested.push(Some(NestedColState::decode_for_rg(
                        &self.meta.schema_tree,
                        node_idx,
                        rg,
                        &mut ctx,
                    )?));
                }
            }
            morsel.mixed_cursors = mixed;
            morsel.nested_cols = nested;
        }
        morsel.initialized = true;
        Ok(())
    }
}

#[allow(clippy::too_many_arguments)]
fn prune_rg_page_indexes(
    reader: &dyn ReadAt,
    rg: &super::thrift::RowGroup,
    projection: &[usize],
    projected_schema: &[ColumnMeta],
    preds_per_col: &[Vec<&ScanPredicate>],
    surviving: &mut Vec<RowRange>,
    offset_indices: &mut [Option<OffsetIndex>],
    mut stats: Option<&mut ParquetScanStats>,
) -> Result<(), ParquetError> {
    let rg_rows = rg.num_rows as u64;
    for (p_col, col_preds) in preds_per_col.iter().enumerate() {
        if col_preds.is_empty() || is_uuid_col(&projected_schema[p_col]) {
            continue;
        }
        if let Some((ci, oi)) = load_page_indexes(reader, &rg.columns[projection[p_col]])? {
            if let Some((col_ranges, pt, pp)) =
                prune_column_pages(&ci, &oi, rg_rows, &projected_schema[p_col], col_preds)
            {
                if let Some(st) = stats.as_deref_mut() {
                    st.pages_total += pt;
                    st.pages_pruned += pp;
                }
                *surviving = intersect_row_ranges(surviving, &col_ranges);
            }
            offset_indices[p_col] = Some(oi);
            if surviving.is_empty() {
                break;
            }
        }
    }
    Ok(())
}

/// Convenience helper that reads all surviving batches from `reader` in parallel using `exec`.
pub fn read_parquet_batches(
    reader: Arc<dyn ReadAt>,
    projection: Option<&[usize]>,
    predicates: Vec<ScanPredicate>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<OwnedBatch>, ParquetError> {
    if cancel.is_cancelled() {
        return Err(ParquetError::Cancelled);
    }
    let source = ParquetSource::with_options(
        reader,
        ParquetReadOptions {
            projection: projection.map(<[usize]>::to_vec),
            predicates,
            target_parallelism: exec.parallelism(),
            ..Default::default()
        },
    )?;

    let schema = source.logical_schema();
    <dyn crate::model::columnar::DynMorselSource<'static>>::drain_parallel(
        &schema,
        source.num_morsels(),
        exec,
        cancel,
        || ParquetError::Cancelled,
        || source.new_worker_state(),
        || source.claim_morsel().map(|m| (0, m)),
        |m, s, b| source.next_batch(m, s, b),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{NeverCancel, OwnedReadAt};
    use crate::model::columnar::ColumnData;

    fn varint(out: &mut Vec<u8>, mut v: u64) {
        while v >= 0x80 {
            out.push((v as u8 & 0x7F) | 0x80);
            v >>= 7;
        }
        out.push(v as u8);
    }
    fn zigzag(out: &mut Vec<u8>, v: i64) {
        varint(out, ((v << 1) ^ (v >> 63)) as u64);
    }
    fn fhdr(out: &mut Vec<u8>, last: &mut i16, id: i16, ty: u8) {
        let d = id - *last;
        if (1..=15).contains(&d) {
            out.push(((d as u8) << 4) | ty);
        } else {
            out.push(ty);
            zigzag(out, i64::from(id));
        }
        *last = id;
    }
    fn encode_v1_page(vals: &[i64]) -> Vec<u8> {
        let mut payload = Vec::with_capacity(vals.len() * 8);
        for &v in vals {
            payload.extend_from_slice(&v.to_le_bytes());
        }
        let mut hdr = Vec::new();
        let mut l = 0;
        fhdr(&mut hdr, &mut l, 1, 5);
        zigzag(&mut hdr, 0); // DATA_PAGE
        fhdr(&mut hdr, &mut l, 2, 5);
        zigzag(&mut hdr, payload.len() as i64);
        fhdr(&mut hdr, &mut l, 3, 5);
        zigzag(&mut hdr, payload.len() as i64);
        fhdr(&mut hdr, &mut l, 5, 12);
        {
            let mut dl = 0;
            fhdr(&mut hdr, &mut dl, 1, 5);
            zigzag(&mut hdr, vals.len() as i64);
            fhdr(&mut hdr, &mut dl, 2, 5);
            zigzag(&mut hdr, 0); // PLAIN
            fhdr(&mut hdr, &mut dl, 3, 5);
            zigzag(&mut hdr, 3); // RLE
            fhdr(&mut hdr, &mut dl, 4, 5);
            zigzag(&mut hdr, 3); // RLE
            hdr.push(0);
        }
        hdr.push(0);
        hdr.extend_from_slice(&payload);
        hdr
    }
    fn build_two_i64_col_parquet(c0: &[i64], c1: &[i64]) -> Vec<u8> {
        assert_eq!(c0.len(), c1.len());
        let nrows = c0.len() as i64;
        let p0 = encode_v1_page(c0);
        let p1 = encode_v1_page(c1);
        let mut file = Vec::from(&b"PAR1"[..]);
        let off0 = file.len() as i64;
        file.extend_from_slice(&p0);
        let off1 = file.len() as i64;
        file.extend_from_slice(&p1);

        let mut footer = Vec::new();
        let mut l = 0;
        fhdr(&mut footer, &mut l, 1, 5);
        zigzag(&mut footer, 1); // version
        // schema: list<SchemaElement> of 3 (root, c0, c1)
        fhdr(&mut footer, &mut l, 2, 9);
        footer.push((3u8 << 4) | 12);
        // root
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 4, 8);
            varint(&mut footer, 4);
            footer.extend_from_slice(b"root");
            fhdr(&mut footer, &mut sl, 5, 5);
            zigzag(&mut footer, 2);
            footer.push(0);
        }
        // leaf cols
        for name in [b"c0", b"c1"] {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 1, 5);
            zigzag(&mut footer, 2); // INT64
            fhdr(&mut footer, &mut sl, 3, 5);
            zigzag(&mut footer, 0); // REQUIRED
            fhdr(&mut footer, &mut sl, 4, 8);
            varint(&mut footer, name.len() as u64);
            footer.extend_from_slice(name);
            footer.push(0);
        }
        fhdr(&mut footer, &mut l, 3, 6);
        zigzag(&mut footer, nrows);
        // row_groups: list<RowGroup> of 1
        fhdr(&mut footer, &mut l, 4, 9);
        footer.push((1u8 << 4) | 12);
        {
            let mut rl = 0;
            fhdr(&mut footer, &mut rl, 1, 9);
            footer.push((2u8 << 4) | 12);
            for (name, off, page_len) in [
                (&b"c0"[..], off0, p0.len() as i64),
                (&b"c1"[..], off1, p1.len() as i64),
            ] {
                let mut cl = 0;
                fhdr(&mut footer, &mut cl, 2, 6);
                zigzag(&mut footer, off);
                fhdr(&mut footer, &mut cl, 3, 12);
                {
                    let mut ml = 0;
                    fhdr(&mut footer, &mut ml, 1, 5);
                    zigzag(&mut footer, 2); // INT64
                    fhdr(&mut footer, &mut ml, 2, 9);
                    footer.push((1u8 << 4) | 5);
                    zigzag(&mut footer, 0); // PLAIN
                    fhdr(&mut footer, &mut ml, 3, 9);
                    footer.push((1u8 << 4) | 8);
                    varint(&mut footer, name.len() as u64);
                    footer.extend_from_slice(name);
                    fhdr(&mut footer, &mut ml, 4, 5);
                    zigzag(&mut footer, 0); // UNCOMPRESSED
                    fhdr(&mut footer, &mut ml, 5, 6);
                    zigzag(&mut footer, nrows);
                    fhdr(&mut footer, &mut ml, 6, 6);
                    zigzag(&mut footer, page_len);
                    fhdr(&mut footer, &mut ml, 7, 6);
                    zigzag(&mut footer, page_len);
                    fhdr(&mut footer, &mut ml, 9, 6);
                    zigzag(&mut footer, off);
                    footer.push(0);
                }
                footer.push(0);
            }
            fhdr(&mut footer, &mut rl, 2, 6);
            zigzag(&mut footer, (p0.len() + p1.len()) as i64);
            fhdr(&mut footer, &mut rl, 3, 6);
            zigzag(&mut footer, nrows);
            footer.push(0);
        }
        footer.push(0);

        let flen = footer.len() as u32;
        file.extend_from_slice(&footer);
        file.extend_from_slice(&flen.to_le_bytes());
        file.extend_from_slice(b"PAR1");
        file
    }

    #[test]
    fn with_file_meta_rereads_footer_when_projection_exceeds_cached_cols() {
        let bytes = build_two_i64_col_parquet(&[10, 20, 30], &[100, 200, 300]);
        let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes));

        // Open projecting only column 0; its cached `file_meta()` only parsed col 0 metadata.
        let src0 = ParquetSource::new(Arc::clone(&reader), Some(&[0]), Vec::new(), None).unwrap();
        let meta0 = src0.file_meta();
        assert_eq!(meta0.projected_cols.as_deref(), Some(&[0usize][..]));

        // Re-open with `with_file_meta` projecting column 1: must auto-reread footer instead of
        // failing with `Corrupt("ColumnChunk missing meta_data")`.
        let src1 = ParquetSource::with_file_meta(
            Arc::clone(&reader),
            Arc::clone(&meta0),
            ParquetReadOptions {
                projection: Some(vec![1]),
                ..Default::default()
            },
        )
        .unwrap();
        let mut st = src1.new_worker_state();
        let mut m = src1.claim_morsel().unwrap();
        let mut batch = VectorBatch::new_with_schema(&src1.logical_schema(), BATCH_SIZE);
        assert!(src1.next_batch(&mut m, &mut st, &mut batch).unwrap());
        assert_eq!(batch.len(), 3);
        assert!(matches!(
            &batch.columns[0].data,
            ColumnData::FlatI64(v) if v[..3] == [100, 200, 300]
        ));

        // Re-open with `projection: None` (all columns) also works cleanly.
        let src_all = ParquetSource::with_file_meta(
            reader,
            meta0,
            ParquetReadOptions {
                projection: None,
                ..Default::default()
            },
        )
        .unwrap();
        let mut st_all = src_all.new_worker_state();
        let mut m_all = src_all.claim_morsel().unwrap();
        let mut b_all = VectorBatch::new_with_schema(&src_all.logical_schema(), BATCH_SIZE);
        assert!(
            src_all
                .next_batch(&mut m_all, &mut st_all, &mut b_all)
                .unwrap()
        );
        assert_eq!(b_all.columns.len(), 2);
        assert!(matches!(
            &b_all.columns[0].data,
            ColumnData::FlatI64(v) if v[..3] == [10, 20, 30]
        ));
        assert!(matches!(
            &b_all.columns[1].data,
            ColumnData::FlatI64(v) if v[..3] == [100, 200, 300]
        ));

        // O(1) metadata inspection getters for `stury inspect`.
        let rgs = src_all.row_groups_meta();
        assert_eq!(rgs.len(), 1);
        assert_eq!(rgs[0].num_rows, 3);
        assert_eq!(rgs[0].columns.len(), 2);
        assert_eq!(rgs[0].columns[0].codec, CompressionCodec::Uncompressed);
        assert!(rgs[0].columns[0].compressed_size > 0);
        assert_eq!(src_all.row_group_meta(0), Some(rgs[0].clone()));
        let _ = NeverCancel;
    }

    #[test]
    fn parquet_uuid_logical_type_formats_canonical_rfc4122() {
        let u0 = [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54,
            0x32, 0x10,
        ];
        let u1 = [0u8; 16];
        let mut payload = Vec::with_capacity(32);
        payload.extend_from_slice(&u0);
        payload.extend_from_slice(&u1);
        let mut page = Vec::new();
        let mut l = 0;
        fhdr(&mut page, &mut l, 1, 5);
        zigzag(&mut page, 0); // DATA_PAGE
        fhdr(&mut page, &mut l, 2, 5);
        zigzag(&mut page, payload.len() as i64);
        fhdr(&mut page, &mut l, 3, 5);
        zigzag(&mut page, payload.len() as i64);
        fhdr(&mut page, &mut l, 5, 12);
        {
            let mut dl = 0;
            fhdr(&mut page, &mut dl, 1, 5);
            zigzag(&mut page, 2);
            fhdr(&mut page, &mut dl, 2, 5);
            zigzag(&mut page, 0); // PLAIN
            fhdr(&mut page, &mut dl, 3, 5);
            zigzag(&mut page, 3);
            fhdr(&mut page, &mut dl, 4, 5);
            zigzag(&mut page, 3);
            page.push(0);
        }
        page.push(0);
        page.extend_from_slice(&payload);

        let mut file = Vec::from(&b"PAR1"[..]);
        let off = file.len() as i64;
        file.extend_from_slice(&page);

        let mut footer = Vec::new();
        let mut l = 0;
        fhdr(&mut footer, &mut l, 1, 5);
        zigzag(&mut footer, 1);
        fhdr(&mut footer, &mut l, 2, 9);
        footer.push((2u8 << 4) | 12);
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 4, 8);
            varint(&mut footer, 4);
            footer.extend_from_slice(b"root");
            fhdr(&mut footer, &mut sl, 5, 5);
            zigzag(&mut footer, 1);
            footer.push(0);
        }
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 1, 5);
            zigzag(&mut footer, 7); // FIXED_LEN_BYTE_ARRAY
            fhdr(&mut footer, &mut sl, 2, 5);
            zigzag(&mut footer, 16); // type_length = 16
            fhdr(&mut footer, &mut sl, 3, 5);
            zigzag(&mut footer, 0); // REQUIRED
            fhdr(&mut footer, &mut sl, 4, 8);
            varint(&mut footer, 2);
            footer.extend_from_slice(b"id");
            fhdr(&mut footer, &mut sl, 10, 12); // logicalType = UUID (field 14)
            {
                let mut ll = 0;
                fhdr(&mut footer, &mut ll, 14, 12);
                footer.push(0);
                footer.push(0);
            }
            footer.push(0);
        }
        fhdr(&mut footer, &mut l, 3, 6);
        zigzag(&mut footer, 2);
        fhdr(&mut footer, &mut l, 4, 9);
        footer.push((1u8 << 4) | 12);
        {
            let mut rl = 0;
            fhdr(&mut footer, &mut rl, 1, 9);
            footer.push((1u8 << 4) | 12);
            {
                let mut cl = 0;
                fhdr(&mut footer, &mut cl, 2, 6);
                zigzag(&mut footer, off);
                fhdr(&mut footer, &mut cl, 3, 12);
                {
                    let mut ml = 0;
                    fhdr(&mut footer, &mut ml, 1, 5);
                    zigzag(&mut footer, 7);
                    fhdr(&mut footer, &mut ml, 2, 9);
                    footer.push((1u8 << 4) | 5);
                    zigzag(&mut footer, 0);
                    fhdr(&mut footer, &mut ml, 3, 9);
                    footer.push((1u8 << 4) | 8);
                    varint(&mut footer, 2);
                    footer.extend_from_slice(b"id");
                    fhdr(&mut footer, &mut ml, 4, 5);
                    zigzag(&mut footer, 0);
                    fhdr(&mut footer, &mut ml, 5, 6);
                    zigzag(&mut footer, 2);
                    fhdr(&mut footer, &mut ml, 6, 6);
                    zigzag(&mut footer, page.len() as i64);
                    fhdr(&mut footer, &mut ml, 7, 6);
                    zigzag(&mut footer, page.len() as i64);
                    fhdr(&mut footer, &mut ml, 9, 6);
                    zigzag(&mut footer, off);
                    footer.push(0);
                }
                footer.push(0);
            }
            fhdr(&mut footer, &mut rl, 2, 6);
            zigzag(&mut footer, page.len() as i64);
            fhdr(&mut footer, &mut rl, 3, 6);
            zigzag(&mut footer, 2);
            footer.push(0);
        }
        footer.push(0);
        let flen = footer.len() as u32;
        file.extend_from_slice(&footer);
        file.extend_from_slice(&flen.to_le_bytes());
        file.extend_from_slice(b"PAR1");

        let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(file));
        let src = ParquetSource::new(reader, None, Vec::new(), None).unwrap();
        assert_eq!(src.logical_schema(), vec![LogicalType::Utf8]);
        let mut st = src.new_worker_state();
        let mut m = src.claim_morsel().unwrap();
        let mut batch = VectorBatch::new_with_schema(&src.logical_schema(), BATCH_SIZE);
        assert!(src.next_batch(&mut m, &mut st, &mut batch).unwrap());
        assert_eq!(batch.len(), 2);
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("01234567-89ab-cdef-fedc-ba9876543210"))
        );
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("00000000-0000-0000-0000-000000000000"))
        );
    }

    #[test]
    fn parquet_large_nullable_dictionary_emits_sealed_u16_dict_across_row_groups() {
        use crate::formats::parquet::{CompressionCodec, ParquetBatchWriter, ParquetWriteOptions};
        use crate::model::columnar::ColumnVector;
        use crate::model::write::FormatBatchWriter;
        let n_distinct = if cfg!(miri) { 32usize } else { 1_500usize };
        let rg_rows = n_distinct * 3;
        let total_rows = rg_rows * 2;
        let mut buf = Vec::new();
        let mut writer = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Uncompressed,
            row_group_rows: rg_rows,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        writer
            .begin(
                &["k", "v"],
                &[LogicalType::Utf8, LogicalType::Int64],
                &mut buf,
            )
            .unwrap();
        let mut expected_keys = Vec::with_capacity(total_rows);
        for chunk_start in (0..total_rows).step_by(BATCH_SIZE) {
            let len = (total_rows - chunk_start).min(BATCH_SIZE);
            let mut k_scalars = Vec::with_capacity(len);
            let mut v_vals = Vec::with_capacity(len);
            for i in chunk_start..chunk_start + len {
                if i % 17 == 0 {
                    k_scalars.push(ScalarValue::Null);
                    expected_keys.push(None);
                } else {
                    // Repeat each key twice consecutively so the writer's initial dictionary
                    // probe sees <= 50% distinct keys while still populating all `n_distinct` entries.
                    let s = alloc::format!("key_{:05}", (i / 2) % n_distinct);
                    expected_keys.push(Some(s.clone()));
                    k_scalars.push(ScalarValue::Utf8(s));
                }
                v_vals.push(i as i64);
            }
            let batch = VectorBatch::dense(
                vec![
                    ColumnVector::try_from_scalars(LogicalType::Utf8, &k_scalars).unwrap(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v_vals)),
                ],
                len,
                (chunk_start / BATCH_SIZE) as u64,
            );
            writer.write_batch(&batch, &mut buf).unwrap();
        }
        writer.finish(&mut buf).unwrap();

        let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(buf));
        let src = ParquetSource::new(reader, None, Vec::new(), None).unwrap();
        let mut st = src.new_worker_state();
        let mut batch = VectorBatch::new_with_schema(&src.logical_schema(), BATCH_SIZE);
        let mut seen_tags = Vec::new();
        let mut decoded_rows = 0usize;
        while let Some(mut m) = src.claim_morsel() {
            let mut rg_tag: Option<Arc<()>> = None;
            while src.next_batch(&mut m, &mut st, &mut batch).unwrap() {
                if let ColumnData::Dictionary { keys, values } = &batch.columns[0].data {
                    assert!(matches!(keys, crate::model::columnar::DictKeys::U16(_)));
                    let tag = values
                        .dict_identity()
                        .expect("Parquet dictionary values must carry a sealed DictTag");
                    if let Some(prev) = &rg_tag {
                        assert!(
                            Arc::ptr_eq(prev, tag),
                            "batches within the same row group must share DictTag"
                        );
                    } else {
                        rg_tag = Some(Arc::clone(tag));
                    }
                } else {
                    panic!(
                        "expected zero-copy U16 Dictionary for {n_distinct}-entry nullable column"
                    );
                }
                for r in 0..batch.len() {
                    let got = match batch.columns[0].slice_row_scalar(r) {
                        ScalarValue::Utf8(s) => Some(s),
                        ScalarValue::Null => None,
                        other => panic!("unexpected scalar {other:?}"),
                    };
                    assert_eq!(got, expected_keys[decoded_rows]);
                    decoded_rows += 1;
                }
            }
            if let Some(t) = rg_tag {
                seen_tags.push(t);
            }
        }
        assert_eq!(decoded_rows, total_rows);
        assert_eq!(seen_tags.len(), 2);
        assert!(
            !Arc::ptr_eq(&seen_tags[0], &seen_tags[1]),
            "distinct row groups must have distinct DictTags"
        );
    }

    #[test]
    fn parquet_sub_morsels_share_dict_arc_and_large_dict_emits_u32() {
        use crate::formats::parquet::{CompressionCodec, ParquetBatchWriter, ParquetWriteOptions};
        use crate::model::columnar::{ColumnVector, DictKeys};
        use crate::model::write::FormatBatchWriter;

        if cfg!(miri) {
            return;
        }
        // 1. Single large row group with non-aligned `page_rows = 3_000` split into sub-morsels:
        //    - Every batch stays `Dictionary` across page boundaries (zero StringView thrashing).
        //    - All sub-morsels share ONE canonical `Arc::ptr_eq` dictionary and `DictTag`.
        //    - Every decoded scalar value matches ground truth.
        //    - `RgSharedDicts` releases TrackedBuf budget reservations once all morsels drop
        //      (even while `ParquetSource` is still alive!).
        let total_rows = 160_000usize;
        let n_distinct = 128usize;
        let mut buf = Vec::new();
        let mut writer = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Uncompressed,
            row_group_rows: total_rows,
            page_rows: 3_000,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        writer
            .begin(&["k"], &[LogicalType::Utf8], &mut buf)
            .unwrap();
        for start in (0..total_rows).step_by(BATCH_SIZE) {
            let len = (total_rows - start).min(BATCH_SIZE);
            let scalars: Vec<ScalarValue> = (start..start + len)
                .map(|i| ScalarValue::Utf8(alloc::format!("sub_long_prefix_{:04}", i % n_distinct)))
                .collect();
            let b = VectorBatch::dense(
                vec![ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap()],
                len,
                (start / BATCH_SIZE) as u64,
            );
            writer.write_batch(&b, &mut buf).unwrap();
        }
        writer.finish(&mut buf).unwrap();

        struct AtomicBudget(core::sync::atomic::AtomicUsize);
        impl BudgetAccount for AtomicBudget {
            fn try_reserve(&self, bytes: usize) -> bool {
                self.0.fetch_add(bytes, Ordering::AcqRel);
                true
            }
            fn release(&self, bytes: usize) {
                self.0.fetch_sub(bytes, Ordering::AcqRel);
            }
        }
        let budget_acct = Arc::new(AtomicBudget(core::sync::atomic::AtomicUsize::new(0)));
        let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(buf));
        let opts = ParquetReadOptions {
            target_parallelism: 4,
            budget: Some(Arc::clone(&budget_acct) as Arc<dyn BudgetAccount>),
            ..ParquetReadOptions::default()
        };
        let src = ParquetSource::with_options(reader, opts).unwrap();
        let mut st = src.new_worker_state();
        let mut batch = VectorBatch::new_with_schema(&src.logical_schema(), BATCH_SIZE);
        let mut morsel_count = 0usize;
        let mut first_vals_arc: Option<Arc<ColumnVector<'static>>> = None;
        let mut decoded = 0usize;
        while let Some(mut m) = src.claim_morsel() {
            morsel_count += 1;
            while src.next_batch(&mut m, &mut st, &mut batch).unwrap() {
                let ColumnData::Dictionary { values, .. } = &batch.columns[0].data else {
                    panic!("expected Dictionary batch even across 3,000-row page boundaries");
                };
                if let Some(prev) = &first_vals_arc {
                    assert!(
                        Arc::ptr_eq(prev, values),
                        "sub-morsels of the same row group must share the decoded dictionary Arc"
                    );
                } else {
                    first_vals_arc = Some(Arc::clone(values));
                }
                for r in 0..batch.len() {
                    let expected = alloc::format!("sub_long_prefix_{:04}", decoded % n_distinct);
                    assert_eq!(
                        batch.columns[0].slice_row_scalar(r),
                        ScalarValue::Utf8(expected)
                    );
                    decoded += 1;
                }
            }
        }
        assert!(morsel_count >= 2, "expected sub-morsel splitting");
        assert_eq!(decoded, total_rows);
        // Drop local batch & test Arc ref; `RgSharedDicts` must have cleared its slots so
        // TrackedBuf budget returns to 0 while `src` is still alive!
        drop(first_vals_arc);
        drop(batch);
        assert_eq!(
            budget_acct.0.load(Ordering::Acquire),
            0,
            "RgSharedDicts must release row-group dict buffers once all sub-morsels complete"
        );
        drop(src);

        // 2. Nullable dictionary with > 65_536 entries (`66_000`) and >= 4× reuse (`264_000` rows)
        //    emits zero-copy `DictKeys::U32` with sealed DictTag and exact scalar parity.
        let n_u32 = 66_000usize;
        let u32_rows = n_u32 * 4;
        let mut buf2 = Vec::new();
        let mut w2 = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Uncompressed,
            row_group_rows: u32_rows,
            page_rows: 30_000,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w2.begin(&["k"], &[LogicalType::Utf8], &mut buf2).unwrap();
        let vals_u32: Vec<ScalarValue> = (0..n_u32)
            .map(|i| ScalarValue::Utf8(alloc::format!("k{i:06}")))
            .collect();
        for start in (0..u32_rows).step_by(BATCH_SIZE) {
            let len = (u32_rows - start).min(BATCH_SIZE);
            let scalars: Vec<ScalarValue> = (start..start + len)
                .map(|i| {
                    if i.is_multiple_of(37) {
                        ScalarValue::Null
                    } else {
                        vals_u32[(i / 4) % n_u32].clone()
                    }
                })
                .collect();
            let b = VectorBatch::dense(
                vec![ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap()],
                len,
                (start / BATCH_SIZE) as u64,
            );
            w2.write_batch(&b, &mut buf2).unwrap();
        }
        w2.finish(&mut buf2).unwrap();

        let r2: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(buf2));
        let src2 = ParquetSource::new(r2, None, Vec::new(), None).unwrap();
        let mut st2 = src2.new_worker_state();
        let mut b2 = VectorBatch::new_with_schema(&src2.logical_schema(), BATCH_SIZE);
        let mut got_rows = 0usize;
        while let Some(mut m) = src2.claim_morsel() {
            while src2.next_batch(&mut m, &mut st2, &mut b2).unwrap() {
                let ColumnData::Dictionary { keys, values } = &b2.columns[0].data else {
                    panic!("expected zero-copy U32 Dictionary for 66k-entry nullable column");
                };
                assert!(matches!(keys, DictKeys::U32(_)));
                assert!(values.dict_identity().is_some());
                assert_eq!(values.len(), n_u32);
                for r in 0..b2.len() {
                    let expected = if got_rows.is_multiple_of(37) {
                        ScalarValue::Null
                    } else {
                        vals_u32[(got_rows / 4) % n_u32].clone()
                    };
                    assert_eq!(b2.columns[0].slice_row_scalar(r), expected);
                    got_rows += 1;
                }
            }
        }
        assert_eq!(got_rows, u32_rows);
    }
}
