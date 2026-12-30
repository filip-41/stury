//! Vectorized hash-join probe engine, `PipelineGraph` build/probe/right-emit integration,
//! residual predicate evaluation, and output batch materialization.

use alloc::boxed::Box;
use alloc::collections::VecDeque;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::any::Any;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{JoinKind, JoinSpec};
use crate::model::columnar::hash::{hash_numeric_i64, hash_string_view, mix64};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, DictKeys, DynamicFilter,
    DynamicFilterSlot, LogicalType, OwnedBatch, SelectivityGate, ValidityBitmap, VectorBatch,
    prefetch_read,
};

use super::super::EngineError;
use super::super::budget::{DEFAULT_SPILL_FLOOR_BYTES, MemoryReservation};
use super::super::eval_ops::{extract_col_bool, hash_batch_key_cols};
use super::super::filter::eval_expr_arena;
use super::super::pipeline::{
    BatchSink, OpStatus, PipelineSink, PushOperator, SinkContext, StageArtifact, WorkerSink,
};
use super::super::row_store::{RowBlockStore, RowId, RowLayout};
use super::super::sort::{
    DictOwnedCache, col_row_is_null, gather_to_owned_batch_cached, gather_to_owned_batch_ex,
    push_default_slot,
};
use super::super::unwrap_dict_type;
use super::table::{
    BuildKeyStats, JoinHashTable, JoinTableKind, PerfectArrayTable, PerfectLayout, PrimaryIndex,
    StrKeyEntry, UnchainedPayload, UnchainedTable, bloom_tag,
};
use crate::model::columnar::MorselSource;

#[inline]
fn allows_dynamic_filter(spec: &JoinSpec) -> bool {
    matches!(
        spec.kind,
        JoinKind::Inner | JoinKind::Right | JoinKind::Semi
    ) && !spec.key_null_eq(0)
}

#[inline]
fn track_i64_key_col(spec: &JoinSpec, schema: &[LogicalType]) -> Option<usize> {
    (spec.right_keys.len() == 1
        && !spec.key_null_eq(0)
        && matches!(
            unwrap_dict_type(&schema[spec.right_keys[0]]),
            LogicalType::Int32 | LogicalType::Int64
        ))
    .then_some(spec.right_keys[0])
}

/// Shared immutable build-side artifact published into [`super::super::ArtifactStore`] by
/// [`HashJoinBuildSink`] and consumed lock-free by parallel [`HashJoinProbeOp`]s and
/// [`HashJoinRightEmitSource`].
pub struct JoinBuildArtifact {
    pub(crate) store: RowBlockStore,
    pub(crate) table: JoinHashTable,
    pub(crate) spec: JoinSpec,
    pub(crate) build_schema: Vec<LogicalType>,
    /// Unique per-artifact identity token used by worker-local dictionary probe caches.
    pub(crate) artifact_tag: Arc<()>,
    /// Pre-materialized sealed build-side string/binary columns for low- to medium-cardinality
    /// builds (`<= 262,144` rows), emitted as zero-copy `DictKeys::U16`/`U32` during probe gather.
    pub(crate) right_dict_cols: Vec<Option<Arc<ColumnVector<'static>>>>,
    pub(crate) dynamic_filter: Option<Arc<DynamicFilter>>,
    pub(crate) df_pushed_to_scan: bool,
    pub(crate) left_delim: Option<SyncLock<Option<LeftDelimDedup>>>,
    pub(crate) _pinned_res: MemoryReservation,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<JoinBuildArtifact>();
};

impl JoinBuildArtifact {
    crate::model::ref_getters! {
        /// Returns the number of rows stored on the build side.
        fn build_rows -> usize = |s| s.table.total_build_rows;
        /// Returns the 4-tier [`DynamicFilter`] built from this build side, if enabled.
        fn dynamic_filter -> Option<&Arc<DynamicFilter>> = |s| s.dynamic_filter.as_ref();
    }

    /// Returns which hash table strategy (`PerfectArray` or `Unchained`) was selected.
    #[inline]
    #[must_use]
    pub const fn table_kind(&self) -> JoinTableKind {
        self.table.kind()
    }

    /// Shared builder used by both [`Self::build_from_batches`] and [`HashJoinBuildSink::finalize`].
    #[allow(clippy::too_many_arguments)]
    fn build_from_batch_refs(
        refs: &[&VectorBatch<'_>],
        flat_schema: Vec<LogicalType>,
        spec: &JoinSpec,
        seed: u64,
        want_df: bool,
        precomputed_stats: Option<&BuildKeyStats>,
        mut res: MemoryReservation,
        exec: Option<&dyn Executor>,
        cancel: Option<&dyn CancelToken>,
        df_pushed_to_scan: bool,
    ) -> Result<(Self, Option<Arc<DynamicFilter>>), EngineError> {
        let (store, table, df_opt) = if let Some(st) = precomputed_stats
            && let Some(layout) =
                JoinHashTable::can_build_inline_from_batches(&flat_schema, spec, st)
            && layout.matches_batches(refs)
        {
            let (table, df_opt) = JoinHashTable::build_inline_from_batches(
                refs, layout, st, spec, seed, want_df, exec, cancel,
            )?;
            res.set_usage(table.index_memory_bytes())?;
            (
                RowBlockStore::new(RowLayout::new(&flat_schema)),
                table,
                df_opt,
            )
        } else {
            let store = RowBlockStore::from_batches_parallel(
                RowLayout::new(&flat_schema),
                refs,
                exec,
                cancel,
                |bytes| res.set_usage(bytes),
            )?;
            let (table, df_opt) = JoinHashTable::build_with_stats_and_batches(
                &store,
                Some(refs),
                spec,
                seed,
                want_df,
                exec,
                cancel,
                precomputed_stats,
            )?;
            res.set_usage(
                store
                    .estimated_bytes()
                    .saturating_add(table.index_memory_bytes()),
            )?;
            (store, table, df_opt)
        };
        const MAX_BUILD_DICT_COL_BYTES: usize = 16 * 1024 * 1024;
        let mut right_dict_cols = Vec::new();
        if !table.has_inline_payload()
            && !spec.has_residual()
            && !store.is_empty()
            && store.len() <= DICT_PROBE_MAX_CARD
            && store.estimated_bytes() <= MAX_BUILD_DICT_COL_BYTES
            && !matches!(spec.kind, JoinKind::Semi | JoinKind::Anti | JoinKind::Mark)
        {
            let mut any_dict = false;
            let mut dict_bytes_total = 0usize;
            let mut cols = Vec::with_capacity(flat_schema.len());
            let min_col_views_bytes = store.len().saturating_mul(16);
            for (c, ty) in flat_schema.iter().enumerate() {
                let live = spec
                    .right_output_live
                    .as_deref()
                    .is_none_or(|l| l.get(c).copied().unwrap_or(true));
                let avail = res.pool().limit().saturating_sub(res.pool().used());
                if live
                    && matches!(ty, LogicalType::Utf8 | LogicalType::Binary)
                    && !store.col_has_nulls(c)
                    && avail >= min_col_views_bytes
                    && dict_bytes_total.saturating_add(min_col_views_bytes)
                        <= MAX_BUILD_DICT_COL_BYTES
                    && let Ok(materialized) = store.materialize_col_all(c, None)
                {
                    let bytes = materialized.estimated_bytes();
                    if dict_bytes_total.saturating_add(bytes) <= MAX_BUILD_DICT_COL_BYTES
                        && res.track_add(bytes).is_ok()
                    {
                        dict_bytes_total = dict_bytes_total.saturating_add(bytes);
                        cols.push(Some(ColumnVector::seal_dict_arc(materialized)));
                        any_dict = true;
                        continue;
                    }
                }
                cols.push(None);
            }
            if any_dict {
                right_dict_cols = cols;
            }
        }
        let df_arc = df_opt.map(Arc::new);
        let art = Self {
            store,
            table,
            spec: spec.clone(),
            build_schema: flat_schema,
            artifact_tag: Arc::new(()),
            right_dict_cols,
            dynamic_filter: df_arc.clone(),
            df_pushed_to_scan: df_pushed_to_scan && df_arc.is_some(),
            left_delim: (spec.kind == JoinKind::LeftDelim).then(|| SyncLock::new(None)),
            _pinned_res: res,
        };
        Ok((art, df_arc))
    }

    /// Builds a [`JoinBuildArtifact`] directly from in-memory right-side batches.
    pub fn build_from_batches(
        build_batches: &[VectorBatch<'_>],
        build_schema: &[LogicalType],
        spec: &JoinSpec,
        seed: u64,
        budget: &super::super::BudgetPool,
        exec: Option<&dyn Executor>,
    ) -> Result<Self, EngineError> {
        let flat_schema: Vec<LogicalType> = build_schema.iter().map(unwrap_dict_type).collect();
        let refs: Vec<&VectorBatch<'_>> = build_batches.iter().collect();
        let want_df = allows_dynamic_filter(spec) && spec.dynamic_filter.enabled;
        let track_kc = track_i64_key_col(spec, &flat_schema);
        let mut stats = BuildKeyStats::empty();
        if track_kc.is_some() {
            for &b in &refs {
                stats.record_batch(b, track_kc);
            }
        }
        let (art, _) = Self::build_from_batch_refs(
            &refs,
            flat_schema,
            spec,
            seed,
            want_df,
            track_kc.is_some().then_some(&stats),
            budget.register_pinned_reservation(),
            exec,
            None,
            false,
        )?;
        Ok(art)
    }
}

/// Probe-side deduplication state (`htProj` on left side) for [`JoinKind::LeftDelim`].
pub(crate) struct LeftDelimDedup {
    store: RowBlockStore,
    buckets: Vec<u32>,
    mask: usize,
    seed: u64,
}

impl LeftDelimDedup {
    pub(crate) fn new(left_schema: &[LogicalType], seed: u64) -> Self {
        Self {
            store: RowBlockStore::new(RowLayout::new(left_schema)),
            buckets: vec![u32::MAX; 64],
            mask: 63,
            seed,
        }
    }

    pub(crate) fn insert_if_new(
        &mut self,
        batch: &VectorBatch<'_>,
        phys: usize,
        left_keys: &[usize],
        null_eq: &[bool],
    ) -> Result<bool, EngineError> {
        if self.store.len() * 2 >= self.buckets.len() {
            let new_cap = (self.buckets.len() * 2).max(64);
            let new_mask = new_cap - 1;
            let mut next = vec![u32::MAX; new_cap];
            for r in 0..self.store.len() {
                let rid = RowId(r as u32);
                let mut slot =
                    (self.store.hash_row_cols(rid, left_keys, self.seed) as usize) & new_mask;
                while next[slot] != u32::MAX {
                    slot = (slot + 1) & new_mask;
                }
                next[slot] = rid.0;
            }
            self.buckets = next;
            self.mask = new_mask;
        }
        let mut slot =
            (hash_batch_key_cols(batch, phys, left_keys, self.seed) as usize) & self.mask;
        while self.buckets[slot] != u32::MAX {
            if self.store.eq_row_vs_batch_mapped(
                RowId(self.buckets[slot]),
                batch,
                phys,
                left_keys,
                left_keys,
                null_eq,
                true,
            ) {
                return Ok(false);
            }
            slot = (slot + 1) & self.mask;
        }
        self.buckets[slot] = self.store.append_row(batch, phys)?.0;
        Ok(true)
    }
}

/// Gathers non-empty `rows` (`<= BATCH_SIZE`) from `batch` into a dense [`OwnedBatch`].
#[inline]
pub(crate) fn gather_to_owned_batch(batch: &VectorBatch<'_>, rows: &[u32]) -> OwnedBatch {
    debug_assert!(!rows.is_empty() && rows.len() <= BATCH_SIZE);
    gather_to_owned_batch_ex(batch, rows, false)
}

/// Builds a 3VL nullable `Bool` column from `marks` (`Some(true)`, `Some(false)`, `None`).
pub(crate) fn build_mark_column(marks: &[Option<bool>]) -> ColumnVector<'static> {
    let n = marks.len();
    let mut vals = Vec::with_capacity(n);
    let mut bm = ValidityBitmap::all_valid(n);
    let mut any_null = false;
    for (i, &m) in marks.iter().enumerate() {
        match m {
            Some(true) => vals.push(1),
            Some(false) => vals.push(0),
            None => {
                vals.push(0);
                bm.set_null(i);
                any_null = true;
            }
        }
    }
    ColumnVector::with_validity(
        LogicalType::Bool,
        ColumnData::FlatBool(vals),
        any_null.then_some(bm),
    )
}

/// Appends all-NULL columns matching `schema` onto `batch`.
pub(crate) fn append_null_cols(batch: &mut OwnedBatch, schema: &[LogicalType]) {
    let n = batch.len();
    for ty in schema {
        let mut nc = ColumnVector::new_empty(unwrap_dict_type(ty), n);
        for _ in 0..n {
            push_default_slot(&mut nc.data);
        }
        nc.set_arrow_validity(Some(ValidityBitmap::all_null(n)));
        batch.columns.push(nc);
    }
}

#[inline]
fn attach_right_cols(
    left_batch: &VectorBatch<'_>,
    left_rows: &[u32],
    left_identity: bool,
    left_live: Option<&[bool]>,
    dict_cache: Option<&mut DictOwnedCache>,
    right_cols: Vec<ColumnVector<'static>>,
    batch_seq: u64,
) -> OwnedBatch {
    let mut left_part =
        gather_to_owned_batch_cached(left_batch, left_rows, left_identity, left_live, dict_cache);
    left_part.columns.extend(right_cols);
    left_part.batch_seq = batch_seq;
    left_part
}

/// Materializes a `(left_batch[left_rows], right_store[right_rows])` chunk.
#[inline]
pub(crate) fn materialize_join_chunk(
    left_batch: &VectorBatch<'_>,
    left_rows: &[u32],
    right_store: &RowBlockStore,
    right_rows: &[Option<RowId>],
    batch_seq: u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<OwnedBatch, EngineError> {
    let right = right_store.gather_optional_to_batch(right_rows, batch_seq, budget)?;
    Ok(attach_right_cols(
        left_batch,
        left_rows,
        false,
        None,
        None,
        right.columns,
        batch_seq,
    ))
}

const DICT_PROBE_MAX_CARD: usize = 262_144;
const MAX_DICT_EXTRA_RIDS: usize = 1 << 20;
const DICT_UNPROBED: u32 = u32::MAX;
const DICT_UNCACHED_MULTI: u32 = u32::MAX - 1;

#[inline]
fn can_use_dict_probe(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    active_len: usize,
    cache: &DictProbeCache,
) -> bool {
    let spec = &artifact.spec;
    if spec.left_keys.len() != 1
        || spec.has_residual()
        || spec.key_null_eq(0)
        || artifact.left_delim.is_some()
        || artifact.table.has_inline_payload()
        || !matches!(
            spec.kind,
            JoinKind::Inner
                | JoinKind::Left
                | JoinKind::Right
                | JoinKind::Full
                | JoinKind::Semi
                | JoinKind::Anti
        )
    {
        return false;
    }
    let ColumnData::Dictionary { values, .. } = &probe_batch.columns[spec.left_keys[0]].data else {
        return false;
    };
    let dict_len = values.len();
    if dict_len == 0 || dict_len > DICT_PROBE_MAX_CARD {
        return false;
    }
    if let Some(tag) = values.dict_identity() {
        dict_len <= 16_384 || active_len >= 64 || cache.matches_tag(artifact, tag, dict_len)
    } else {
        dict_len <= 256 || dict_len <= active_len / 2
    }
}

#[derive(Clone, Copy)]
struct DictMatchEntry {
    val: u32,
    count: u32,
}

impl DictMatchEntry {
    const UNPROBED: Self = Self {
        val: 0,
        count: DICT_UNPROBED,
    };
}

/// Worker-local lazy cache mapping dictionary codes to matching build [`RowId`]s across batches
/// sharing an immutable dictionary identity token.
#[derive(Default)]
struct DictProbeCache {
    tag: Option<Arc<()>>,
    artifact_tag: Option<Arc<()>>,
    entries: Vec<DictMatchEntry>,
    touched: Vec<u32>,
    touched_cap: usize,
    touched_overflow: bool,
    extra_rids: Vec<RowId>,
    scratch_rids: Vec<RowId>,
    track_touched: bool,
}

impl DictProbeCache {
    #[inline]
    fn matches_tag(&self, artifact: &JoinBuildArtifact, tag: &Arc<()>, dict_len: usize) -> bool {
        self.artifact_tag
            .as_ref()
            .is_some_and(|a| Arc::ptr_eq(a, &artifact.artifact_tag))
            && self.tag.as_ref().is_some_and(|t| Arc::ptr_eq(t, tag))
            && self.entries.len() == dict_len
    }

    #[inline]
    fn prepare(&mut self, values: &ColumnVector<'_>, artifact: &JoinBuildArtifact) {
        let dict_len = values.len();
        let tag = values.dict_identity();
        if let Some(t) = tag
            && self.matches_tag(artifact, t, dict_len)
        {
            return;
        }
        if self.track_touched && !self.touched_overflow && self.entries.len() >= dict_len {
            for &c in &self.touched {
                self.entries[c as usize] = DictMatchEntry::UNPROBED;
            }
            self.entries.truncate(dict_len);
            self.touched.clear();
        } else {
            self.touched.clear();
            if self.entries.len() >= dict_len {
                self.entries[..dict_len].fill(DictMatchEntry::UNPROBED);
                self.entries.truncate(dict_len);
            } else {
                self.entries.clear();
                self.entries.resize(dict_len, DictMatchEntry::UNPROBED);
            }
        }
        self.tag = tag.cloned();
        self.artifact_tag = Some(Arc::clone(&artifact.artifact_tag));
        self.extra_rids.clear();
        self.track_touched = dict_len > 2048;
        self.touched_cap = dict_len / 8;
        self.touched_overflow = false;
    }

    #[inline(never)]
    fn resolve_code<const MARK: bool, const SAVE_MULTI: bool>(
        &mut self,
        code: usize,
        values: &ColumnVector<'_>,
        artifact: &JoinBuildArtifact,
    ) -> DictMatchEntry {
        artifact.table.probe_single_col_matches(
            &artifact.store,
            values,
            code,
            &artifact.spec,
            &mut self.scratch_rids,
        );
        if MARK {
            for &rid in &self.scratch_rids {
                artifact.table.mark_matched(rid);
            }
        }
        let ent = match self.scratch_rids.as_slice() {
            [] => DictMatchEntry { val: 0, count: 0 },
            &[rid] => DictMatchEntry {
                val: rid.0,
                count: 1,
            },
            _ if !SAVE_MULTI => DictMatchEntry { val: 0, count: 1 },
            many => {
                let remaining = MAX_DICT_EXTRA_RIDS.saturating_sub(self.extra_rids.len());
                if many.len() <= remaining && many.len() < DICT_UNCACHED_MULTI as usize {
                    let off = self.extra_rids.len() as u32;
                    self.extra_rids.extend_from_slice(many);
                    DictMatchEntry {
                        val: off,
                        count: many.len() as u32,
                    }
                } else {
                    return DictMatchEntry {
                        val: 0,
                        count: DICT_UNCACHED_MULTI,
                    };
                }
            }
        };
        self.entries[code] = ent;
        if self.track_touched && !self.touched_overflow {
            if self.touched.len() < self.touched_cap {
                self.touched.push(code as u32);
            } else {
                self.touched_overflow = true;
                self.touched.clear();
            }
        }
        ent
    }

    #[inline(always)]
    fn lookup<const MARK: bool, const SAVE_MULTI: bool>(
        &mut self,
        code: usize,
        values: &ColumnVector<'_>,
        artifact: &JoinBuildArtifact,
    ) -> DictMatchEntry {
        let ent = self.entries[code];
        if ent.count == DICT_UNPROBED {
            self.resolve_code::<MARK, SAVE_MULTI>(code, values, artifact)
        } else {
            ent
        }
    }

    #[inline(always)]
    fn multi_rids(&self, ent: DictMatchEntry) -> &[RowId] {
        if ent.count == DICT_UNCACHED_MULTI {
            &self.scratch_rids
        } else {
            let s = ent.val as usize;
            &self.extra_rids[s..s + ent.count as usize]
        }
    }
}

/// Reusable worker-local scratch buffers for [`HashJoinProbeOp`].
#[derive(Default)]
pub(crate) struct ProbeScratch {
    amq_sel: Vec<u32>,
    out_l: Vec<u32>,
    out_r: Vec<RowId>,
    out_r_opt: Vec<Option<RowId>>,
    out_pack8: Vec<(i64, u64)>,
    out_pack24: Vec<(i64, [u8; 24])>,
    out_nulls: Option<ValidityBitmap>,
    dict_probe: DictProbeCache,
    dict_col_cache: DictOwnedCache,
}

const PROBE_CHUNK: usize = 64;

#[derive(Clone, Copy)]
struct ProbeCtx<'a> {
    artifact: &'a JoinBuildArtifact,
    probe_batch: &'a VectorBatch<'a>,
    active_rows: Option<&'a [u32]>,
    active_len: usize,
    budget: Option<&'a Arc<dyn BudgetAccount>>,
}

impl ProbeCtx<'_> {
    #[inline(always)]
    fn eq_build_row(self, rid: RowId, prow: u32) -> bool {
        let spec = &self.artifact.spec;
        self.artifact.store.eq_row_vs_batch_mapped(
            rid,
            self.probe_batch,
            prow as usize,
            &spec.right_keys,
            &spec.left_keys,
            &spec.null_eq,
            false,
        )
    }

    #[inline(always)]
    fn flush_non_null(
        self,
        ident: bool,
        scratch: &mut ProbeScratch,
        out_batches: &mut VecDeque<OwnedBatch>,
    ) -> Result<(), EngineError> {
        flush_non_null_chunks(
            self.probe_batch,
            ident,
            self.artifact,
            self.budget,
            &mut scratch.out_l,
            &mut scratch.out_r,
            &mut scratch.dict_col_cache,
            out_batches,
        )
    }

    #[inline(always)]
    fn flush_opt(
        self,
        ident: bool,
        scratch: &mut ProbeScratch,
        out_batches: &mut VecDeque<OwnedBatch>,
    ) -> Result<(), EngineError> {
        flush_opt_chunks(
            self.probe_batch,
            ident,
            self.artifact,
            self.budget,
            &mut scratch.out_l,
            &mut scratch.out_r_opt,
            &mut scratch.dict_col_cache,
            out_batches,
        )
    }

    #[inline(always)]
    fn flush_semi_anti(self, scratch: &mut ProbeScratch, out_batches: &mut VecDeque<OwnedBatch>) {
        flush_semi_anti_rows(
            self.probe_batch,
            self.active_rows,
            self.artifact.spec.left_output_live.as_deref(),
            &mut scratch.out_l,
            &mut scratch.dict_col_cache,
            out_batches,
        );
    }

    #[inline(always)]
    fn push_inner_rid<const MARK: bool>(
        self,
        prow: u32,
        rid: RowId,
        scratch: &mut ProbeScratch,
        out_batches: &mut VecDeque<OwnedBatch>,
    ) -> Result<(), EngineError> {
        if MARK {
            self.artifact.table.mark_matched(rid);
        }
        scratch.out_l.push(prow);
        scratch.out_r.push(rid);
        if scratch.out_l.len() >= BATCH_SIZE {
            self.flush_non_null(false, scratch, out_batches)?;
        }
        Ok(())
    }

    #[inline(always)]
    fn push_opt_rid<const MARK: bool>(
        self,
        prow: u32,
        rid: Option<RowId>,
        ident: bool,
        scratch: &mut ProbeScratch,
        out_batches: &mut VecDeque<OwnedBatch>,
    ) -> Result<bool, EngineError> {
        if MARK && let Some(r) = rid {
            self.artifact.table.mark_matched(r);
        }
        scratch.out_l.push(prow);
        scratch.out_r_opt.push(rid);
        if scratch.out_l.len() >= BATCH_SIZE {
            self.flush_opt(ident, scratch, out_batches)?;
            return Ok(true);
        }
        Ok(false)
    }
}

struct ChunkBufs {
    row: [u32; PROBE_CHUNK],
    slot: [usize; PROBE_CHUNK],
    tag: [u16; PROBE_CHUNK],
}

impl ChunkBufs {
    #[inline(always)]
    const fn new() -> Self {
        Self {
            row: [0; PROBE_CHUNK],
            slot: [0; PROBE_CHUNK],
            tag: [0; PROBE_CHUNK],
        }
    }
}

#[derive(Clone, Copy)]
enum IntKeySlice<'a> {
    I64(&'a [i64]),
    I32(&'a [i32]),
}

const MODE_INNER: u8 = 0;
const MODE_RIGHT: u8 = 1;
const MODE_LEFT: u8 = 2;
const MODE_FULL: u8 = 3;
const MODE_SEMI: u8 = 4;
const MODE_ANTI: u8 = 5;

#[inline(always)]
const fn full_chunk_mask(clen: usize) -> u64 {
    if clen == 64 {
        u64::MAX
    } else {
        (1u64 << clen) - 1
    }
}

#[inline(always)]
fn set_dir_slot_prefetch(dir: &[u64], shift: u32, h: u64, slot_out: &mut usize, tag_out: &mut u16) {
    let slot = (h >> shift) as usize;
    *slot_out = slot;
    *tag_out = bloom_tag(h);
    if let Some(p) = dir.get(slot) {
        prefetch_read(p);
    }
    if let Some(p) = dir.get(slot + 1) {
        prefetch_read(p);
    }
}

#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn flush_non_null_chunks(
    probe_batch: &VectorBatch<'_>,
    ident: bool,
    artifact: &JoinBuildArtifact,
    budget: Option<&Arc<dyn BudgetAccount>>,
    out_l: &mut Vec<u32>,
    out_r: &mut Vec<RowId>,
    dict_cache: &mut DictOwnedCache,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    if out_l.is_empty() {
        return Ok(());
    }
    let left_live = artifact.spec.left_output_live.as_deref();
    let right_live = artifact.spec.right_output_live.as_deref();
    for (lc, rc) in out_l.chunks(BATCH_SIZE).zip(out_r.chunks(BATCH_SIZE)) {
        let right = artifact.store.gather_to_batch_projected(
            rc,
            0,
            budget,
            right_live,
            &artifact.right_dict_cols,
        )?;
        out_batches.push_back(attach_right_cols(
            probe_batch,
            lc,
            ident && out_l.len() <= BATCH_SIZE,
            left_live,
            Some(dict_cache),
            right.columns,
            0,
        ));
    }
    out_l.clear();
    out_r.clear();
    Ok(())
}

#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn flush_opt_chunks(
    probe_batch: &VectorBatch<'_>,
    ident: bool,
    artifact: &JoinBuildArtifact,
    budget: Option<&Arc<dyn BudgetAccount>>,
    out_l: &mut Vec<u32>,
    out_r_opt: &mut Vec<Option<RowId>>,
    dict_cache: &mut DictOwnedCache,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    if out_l.is_empty() {
        return Ok(());
    }
    let left_live = artifact.spec.left_output_live.as_deref();
    let right_live = artifact.spec.right_output_live.as_deref();
    let right = artifact.store.gather_optional_to_batch_projected(
        out_r_opt,
        0,
        budget,
        right_live,
        &artifact.right_dict_cols,
    )?;
    out_batches.push_back(attach_right_cols(
        probe_batch,
        out_l,
        ident,
        left_live,
        Some(dict_cache),
        right.columns,
        0,
    ));
    out_l.clear();
    out_r_opt.clear();
    Ok(())
}

#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn flush_pack_chunk<P>(
    probe_batch: &VectorBatch<'_>,
    ident: bool,
    left_live: Option<&[bool]>,
    dict_cache: &mut DictOwnedCache,
    out_l: &mut Vec<u32>,
    out_e: &mut Vec<(i64, P)>,
    out_nulls: &mut Option<ValidityBitmap>,
    out_batches: &mut VecDeque<OwnedBatch>,
    materialize: impl FnOnce(&[(i64, P)], Option<&ValidityBitmap>) -> Vec<ColumnVector<'static>>,
) {
    if out_l.is_empty() {
        return;
    }
    let bm = out_nulls.take();
    let right_cols = materialize(out_e, bm.as_ref());
    out_batches.push_back(attach_right_cols(
        probe_batch,
        out_l,
        ident,
        left_live,
        Some(dict_cache),
        right_cols,
        0,
    ));
    out_l.clear();
    out_e.clear();
}

#[inline(never)]
fn flush_semi_anti_rows(
    probe_batch: &VectorBatch<'_>,
    active_rows: Option<&[u32]>,
    left_live: Option<&[bool]>,
    out_l: &mut Vec<u32>,
    dict_cache: &mut DictOwnedCache,
    out_batches: &mut VecDeque<OwnedBatch>,
) {
    let ident = active_rows.is_none() && out_l.len() == probe_batch.raw_len;
    for chunk in out_l.chunks(BATCH_SIZE) {
        out_batches.push_back(gather_to_owned_batch_cached(
            probe_batch,
            chunk,
            ident && out_l.len() <= BATCH_SIZE,
            left_live,
            Some(dict_cache),
        ));
    }
    out_l.clear();
}

/// Evaluates directory bloom-tag filters over a `PROBE_CHUNK` and collects matching lane indices.
#[inline(always)]
fn bloom_filter_chunk(
    clen: usize,
    valid_key_mask: u64,
    dir: &[u64],
    chunk_slot: &[usize; PROBE_CHUNK],
    chunk_tag: &[u16; PROBE_CHUNK],
    chunk_entry: &mut [u64; PROBE_CHUNK],
    cand_idx: &mut [u8; PROBE_CHUNK + 1],
) -> (u64, usize) {
    let mut bloom_mask = 0u64;
    let mut n_cand = 0usize;
    for j in 0..clen {
        if ((valid_key_mask >> j) & 1) == 0 {
            continue;
        }
        let entry = dir[chunk_slot[j] + 1];
        chunk_entry[j] = entry;
        let hit = (!entry & u64::from(chunk_tag[j])) == 0;
        bloom_mask |= u64::from(hit) << j;
        cand_idx[n_cand] = j as u8;
        n_cand += usize::from(hit);
    }
    (bloom_mask, n_cand)
}

/// Tiny chunk loader widening `FlatI32` -> `i64` (or loading `FlatI64`) into stack registers so
/// all downstream MLP hash-probe and `PerfectArray` cores share ONE non-generic `i64` body.
#[inline(always)]
fn load_i64_chunk(
    keys: IntKeySlice<'_>,
    active_rows: Option<&[u32]>,
    pos: usize,
    clen: usize,
    chunk_row: &mut [u32; PROBE_CHUNK],
    chunk_key: &mut [i64; PROBE_CHUNK],
) {
    #[inline(always)]
    fn load<T: Copy>(
        ks: &[T],
        active_rows: Option<&[u32]>,
        pos: usize,
        clen: usize,
        chunk_row: &mut [u32; PROBE_CHUNK],
        chunk_key: &mut [i64; PROBE_CHUNK],
        to_i64: impl Fn(T) -> i64,
    ) {
        match active_rows {
            None => {
                for j in 0..clen {
                    chunk_row[j] = (pos + j) as u32;
                    chunk_key[j] = to_i64(ks[pos + j]);
                }
            }
            Some(sel) => {
                for j in 0..clen {
                    let r = sel[pos + j];
                    chunk_row[j] = r;
                    chunk_key[j] = to_i64(ks[r as usize]);
                }
            }
        }
    }
    match keys {
        IntKeySlice::I64(ks) => load(ks, active_rows, pos, clen, chunk_row, chunk_key, |x| x),
        IntKeySlice::I32(ks) => load(ks, active_rows, pos, clen, chunk_row, chunk_key, i64::from),
    }
}

#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn hash_and_prefetch_i64_chunk(
    keys: IntKeySlice<'_>,
    active_rows: Option<&[u32]>,
    pos: usize,
    clen: usize,
    seed: u64,
    shift: u32,
    dir: &[u64],
    bufs: &mut ChunkBufs,
    chunk_key: &mut [i64; PROBE_CHUNK],
) {
    load_i64_chunk(keys, active_rows, pos, clen, &mut bufs.row, chunk_key);
    for (j, &key) in chunk_key[..clen].iter().enumerate() {
        let h = hash_numeric_i64(key, seed);
        set_dir_slot_prefetch(dir, shift, h, &mut bufs.slot[j], &mut bufs.tag[j]);
    }
}

#[inline(always)]
fn for_each_i64_chunk(
    keys: IntKeySlice<'_>,
    active_rows: Option<&[u32]>,
    active_len: usize,
    mut on_chunk: impl FnMut(
        usize,
        usize,
        &[u32; PROBE_CHUNK],
        &[i64; PROBE_CHUNK],
    ) -> Result<(), EngineError>,
) -> Result<(), EngineError> {
    let (mut chunk_row, mut chunk_key) = ([0u32; PROBE_CHUNK], [0i64; PROBE_CHUNK]);
    let mut pos = 0usize;
    while pos < active_len {
        let clen = (active_len - pos).min(PROBE_CHUNK);
        load_i64_chunk(keys, active_rows, pos, clen, &mut chunk_row, &mut chunk_key);
        on_chunk(pos, clen, &chunk_row, &chunk_key)?;
        pos += clen;
    }
    Ok(())
}

/// Shared Stage 1+2 `PROBE_CHUNK` unchained MLP driver: runs `prepare_chunk`, `bloom_filter_chunk`,
/// and entry prefetches into `entries`, then invokes `on_chunk`.
#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn for_unchained_mlp_chunks<A, T, E>(
    active_len: usize,
    dir: &[u64],
    entries: &[T],
    mut aux: A,
    mut prepare_chunk: impl FnMut(&mut A, usize, usize, &mut ChunkBufs) -> u64,
    mut on_chunk: impl FnMut(
        &A,
        usize,
        usize,
        u64,
        &[u8],
        &[u32; PROBE_CHUNK],
        &[usize; PROBE_CHUNK + 1],
        &[u64; PROBE_CHUNK],
    ) -> Result<(), E>,
) -> Result<(), E> {
    let (mut bufs, mut chunk_entry) = (ChunkBufs::new(), [0u64; PROBE_CHUNK]);
    let (mut cand_idx, mut cand_start) = ([0u8; PROBE_CHUNK + 1], [0usize; PROBE_CHUNK + 1]);
    let mut pos = 0usize;
    while pos < active_len {
        let clen = (active_len - pos).min(PROBE_CHUNK);
        let valid_key_mask = prepare_chunk(&mut aux, pos, clen, &mut bufs);
        let (bloom_mask, n_cand) = bloom_filter_chunk(
            clen,
            valid_key_mask,
            dir,
            &bufs.slot,
            &bufs.tag,
            &mut chunk_entry,
            &mut cand_idx,
        );
        for &j_u8 in &cand_idx[..n_cand] {
            let j = j_u8 as usize;
            let s = (dir[bufs.slot[j]] >> 16) as usize;
            cand_start[j] = s;
            if let Some(p) = entries.get(s) {
                prefetch_read(p);
            }
        }
        on_chunk(
            &aux,
            pos,
            clen,
            bloom_mask,
            &cand_idx[..n_cand],
            &bufs.row,
            &cand_start,
            &chunk_entry,
        )?;
        pos += clen;
    }
    Ok(())
}

/// Compacted-candidate 3-stage `PROBE_CHUNK` MLP inner loop shared across `InlineI64`,
/// `InlinePack8`, and `InlinePack24` `Inner`/`Right` joins.
#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn probe_unchained_i64_inner_loop<P: Copy, E>(
    ctx: ProbeCtx<'_>,
    keys: IntKeySlice<'_>,
    shift: u32,
    dir: &[u64],
    entries: &[(i64, P)],
    mut on_match: impl FnMut(i64, P, u32) -> Result<(), E>,
) -> Result<(), E> {
    let (mut bufs, mut chunk_key) = (ChunkBufs::new(), [0i64; PROBE_CHUNK]);
    let (mut cand_row, mut cand_key, mut cand_slot, mut cand_start, mut cand_entry) = (
        [0u32; PROBE_CHUNK + 1],
        [0i64; PROBE_CHUNK + 1],
        [0usize; PROBE_CHUNK + 1],
        [0usize; PROBE_CHUNK + 1],
        [0u64; PROBE_CHUNK + 1],
    );
    let seed = ctx.artifact.table.seed;
    let mut pos = 0usize;
    while pos < ctx.active_len {
        let clen = (ctx.active_len - pos).min(PROBE_CHUNK);
        hash_and_prefetch_i64_chunk(
            keys,
            ctx.active_rows,
            pos,
            clen,
            seed,
            shift,
            dir,
            &mut bufs,
            &mut chunk_key,
        );
        let mut n_cand = 0usize;
        for (j, &key) in chunk_key[..clen].iter().enumerate() {
            let slot = bufs.slot[j];
            let entry = dir[slot + 1];
            cand_row[n_cand] = bufs.row[j];
            cand_key[n_cand] = key;
            cand_slot[n_cand] = slot;
            cand_entry[n_cand] = entry;
            n_cand += usize::from((!entry & u64::from(bufs.tag[j])) == 0);
        }
        for c in 0..n_cand {
            let s = (dir[cand_slot[c]] >> 16) as usize;
            cand_start[c] = s;
            if let Some(p) = entries.get(s) {
                prefetch_read(p);
            }
        }
        for c in 0..n_cand {
            let (pk, s, e, prow) = (
                cand_key[c],
                cand_start[c],
                (cand_entry[c] >> 16) as usize,
                cand_row[c],
            );
            for &(k, p) in &entries[s..e] {
                if k == pk {
                    on_match(k, p, prow)?;
                }
            }
        }
        pos += clen;
    }
    Ok(())
}

/// Hot monomorphized `Inner` MLP probe for self-contained `InlinePack8` / `InlinePack24` tables.
#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn probe_unchained_i64_inner_pack<P: Copy>(
    ctx: ProbeCtx<'_>,
    keys: IntKeySlice<'_>,
    shift: u32,
    dir: &[u64],
    entries: &[(i64, P)],
    out_l: &mut Vec<u32>,
    out_e: &mut Vec<(i64, P)>,
    out_nulls: &mut Option<ValidityBitmap>,
    dict_cache: &mut DictOwnedCache,
    out_batches: &mut VecDeque<OwnedBatch>,
    materialize: impl Fn(&[(i64, P)], Option<&ValidityBitmap>) -> Vec<ColumnVector<'static>> + Copy,
) {
    out_l.clear();
    out_e.clear();
    *out_nulls = None;
    let left_live = ctx.artifact.spec.left_output_live.as_deref();
    let Ok(()) = probe_unchained_i64_inner_loop::<P, core::convert::Infallible>(
        ctx,
        keys,
        shift,
        dir,
        entries,
        |k, p, prow| {
            out_l.push(prow);
            out_e.push((k, p));
            if out_l.len() >= BATCH_SIZE {
                flush_pack_chunk(
                    ctx.probe_batch,
                    false,
                    left_live,
                    dict_cache,
                    out_l,
                    out_e,
                    out_nulls,
                    out_batches,
                    materialize,
                );
            }
            Ok(())
        },
    );
    flush_pack_chunk(
        ctx.probe_batch,
        false,
        left_live,
        dict_cache,
        out_l,
        out_e,
        out_nulls,
        out_batches,
        materialize,
    );
}

/// Hot monomorphized `Inner`/`Right` MLP probe for `InlineI64` `(i64, RowId)` tables.
#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn probe_unchained_i64_inner_rids<const MARK_BUILD: bool>(
    ctx: ProbeCtx<'_>,
    keys: IntKeySlice<'_>,
    shift: u32,
    dir: &[u64],
    pairs: &[(i64, RowId)],
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    scratch.out_l.clear();
    scratch.out_r.clear();
    probe_unchained_i64_inner_loop(ctx, keys, shift, dir, pairs, |_k, rid, prow| {
        ctx.push_inner_rid::<MARK_BUILD>(prow, rid, scratch, out_batches)
    })?;
    ctx.flush_non_null(false, scratch, out_batches)
}

/// Outlined monomorphized `Left` MLP probe for self-contained `InlinePack8` / `InlinePack24`.
#[cold]
#[inline(never)]
#[allow(clippy::too_many_arguments)]
fn probe_unchained_i64_pack_left<P: Copy + Default>(
    ctx: ProbeCtx<'_>,
    keys: IntKeySlice<'_>,
    shift: u32,
    dir: &[u64],
    entries: &[(i64, P)],
    out_l: &mut Vec<u32>,
    out_e: &mut Vec<(i64, P)>,
    out_nulls: &mut Option<ValidityBitmap>,
    dict_cache: &mut DictOwnedCache,
    out_batches: &mut VecDeque<OwnedBatch>,
    materialize: impl Fn(&[(i64, P)], Option<&ValidityBitmap>) -> Vec<ColumnVector<'static>> + Copy,
) {
    out_l.clear();
    out_e.clear();
    *out_nulls = None;
    let seed = ctx.artifact.table.seed;
    let left_live = ctx.artifact.spec.left_output_live.as_deref();
    let mut all_1to1 = ctx.active_rows.is_none();
    let Ok(()) = for_unchained_mlp_chunks::<[i64; PROBE_CHUNK], _, core::convert::Infallible>(
        ctx.active_len,
        dir,
        entries,
        [0i64; PROBE_CHUNK],
        |chunk_key, pos, clen, bufs| {
            hash_and_prefetch_i64_chunk(
                keys,
                ctx.active_rows,
                pos,
                clen,
                seed,
                shift,
                dir,
                bufs,
                chunk_key,
            );
            full_chunk_mask(clen)
        },
        |chunk_key, pos, clen, bloom_mask, _, chunk_row, cand_start, chunk_entry| {
            for j in 0..clen {
                let (prow, mut matched) = (chunk_row[j], 0usize);
                if ((bloom_mask >> j) & 1) != 0 {
                    let (pk, s, e) = (chunk_key[j], cand_start[j], (chunk_entry[j] >> 16) as usize);
                    for &(k, p) in &entries[s..e] {
                        if k == pk {
                            matched += 1;
                            all_1to1 &= matched == 1;
                            out_l.push(prow);
                            out_e.push((k, p));
                            if let Some(bm) = out_nulls.as_mut() {
                                bm.push(true);
                            }
                            if out_l.len() >= BATCH_SIZE {
                                let ident = all_1to1
                                    && pos + j + 1 == ctx.active_len
                                    && out_l.len() == ctx.probe_batch.raw_len;
                                flush_pack_chunk(
                                    ctx.probe_batch,
                                    ident,
                                    left_live,
                                    dict_cache,
                                    out_l,
                                    out_e,
                                    out_nulls,
                                    out_batches,
                                    materialize,
                                );
                                all_1to1 = false;
                            }
                        }
                    }
                }
                if matched == 0 {
                    let row_pos = out_l.len();
                    out_l.push(prow);
                    out_e.push((0, P::default()));
                    out_nulls
                        .get_or_insert_with(|| ValidityBitmap::all_valid(row_pos))
                        .push(false);
                    if out_l.len() >= BATCH_SIZE {
                        flush_pack_chunk(
                            ctx.probe_batch,
                            false,
                            left_live,
                            dict_cache,
                            out_l,
                            out_e,
                            out_nulls,
                            out_batches,
                            materialize,
                        );
                        all_1to1 = false;
                    }
                }
            }
            Ok(())
        },
    );
    flush_pack_chunk(
        ctx.probe_batch,
        all_1to1 && out_l.len() == ctx.probe_batch.raw_len,
        left_live,
        dict_cache,
        out_l,
        out_e,
        out_nulls,
        out_batches,
        materialize,
    );
}

/// Shared `const MODE: u8` unchained MLP driver emitting `RowId` matches across `InlineI64`,
/// `InlineStr`, `HashedRowIds`, and `RowIds` (zero dynamic dispatch, join mode hoisted out of loop).
#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn run_rids_mlp_mode<A, T, I: Iterator<Item = RowId>, const MODE: u8, const MARK: bool>(
    ctx: ProbeCtx<'_>,
    dir: &[u64],
    entries: &[T],
    aux: A,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
    prepare_chunk: impl FnMut(&mut A, usize, usize, &mut ChunkBufs) -> u64,
    mut bucket_matches: impl FnMut(&A, usize, u32, usize, usize) -> I,
) -> Result<(), EngineError> {
    scratch.out_l.clear();
    scratch.out_r.clear();
    scratch.out_r_opt.clear();
    let mut all_1to1 = ctx.active_rows.is_none();

    for_unchained_mlp_chunks(
        ctx.active_len,
        dir,
        entries,
        aux,
        prepare_chunk,
        |aux, pos, clen, bloom_mask, cands, chunk_row, cand_start, chunk_entry| {
            if MODE == MODE_INNER || MODE == MODE_RIGHT {
                for &j_u8 in cands {
                    let j = j_u8 as usize;
                    let prow = chunk_row[j];
                    for rid in
                        bucket_matches(aux, j, prow, cand_start[j], (chunk_entry[j] >> 16) as usize)
                    {
                        ctx.push_inner_rid::<MARK>(prow, rid, scratch, out_batches)?;
                    }
                }
            } else if MODE == MODE_SEMI || MODE == MODE_ANTI {
                let mut hit_mask = 0u64;
                for &j_u8 in cands {
                    let j = j_u8 as usize;
                    if bucket_matches(
                        aux,
                        j,
                        chunk_row[j],
                        cand_start[j],
                        (chunk_entry[j] >> 16) as usize,
                    )
                    .next()
                    .is_some()
                    {
                        hit_mask |= 1u64 << j;
                    }
                }
                let mut emit = if MODE == MODE_SEMI {
                    hit_mask
                } else {
                    !hit_mask
                } & full_chunk_mask(clen);
                while emit != 0 {
                    scratch
                        .out_l
                        .push(chunk_row[emit.trailing_zeros() as usize]);
                    emit &= emit - 1;
                }
            } else {
                for j in 0..clen {
                    let (prow, mut matched) = (chunk_row[j], 0usize);
                    if ((bloom_mask >> j) & 1) != 0 {
                        for rid in bucket_matches(
                            aux,
                            j,
                            prow,
                            cand_start[j],
                            (chunk_entry[j] >> 16) as usize,
                        ) {
                            matched += 1;
                            all_1to1 &= matched == 1;
                            let ident = all_1to1
                                && pos + j + 1 == ctx.active_len
                                && scratch.out_l.len() + 1 == ctx.probe_batch.raw_len;
                            if ctx.push_opt_rid::<MARK>(
                                prow,
                                Some(rid),
                                ident,
                                scratch,
                                out_batches,
                            )? {
                                all_1to1 = false;
                            }
                        }
                    }
                    if matched == 0
                        && ctx.push_opt_rid::<false>(prow, None, false, scratch, out_batches)?
                    {
                        all_1to1 = false;
                    }
                }
            }
            Ok::<(), EngineError>(())
        },
    )?;

    if MODE == MODE_INNER || MODE == MODE_RIGHT {
        ctx.flush_non_null(false, scratch, out_batches)
    } else if MODE == MODE_SEMI || MODE == MODE_ANTI {
        ctx.flush_semi_anti(scratch, out_batches);
        Ok(())
    } else {
        ctx.flush_opt(
            all_1to1 && scratch.out_l.len() == ctx.probe_batch.raw_len,
            scratch,
            out_batches,
        )
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn dispatch_rids_mlp<A, T, I: Iterator<Item = RowId>>(
    ctx: ProbeCtx<'_>,
    dir: &[u64],
    entries: &[T],
    aux: A,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
    prepare_chunk: impl FnMut(&mut A, usize, usize, &mut ChunkBufs) -> u64,
    bucket_matches: impl FnMut(&A, usize, u32, usize, usize) -> I,
) -> Result<(), EngineError> {
    macro_rules! go {
        ($m:expr, $mark:expr) => {
            run_rids_mlp_mode::<A, T, I, $m, $mark>(
                ctx,
                dir,
                entries,
                aux,
                scratch,
                out_batches,
                prepare_chunk,
                bucket_matches,
            )
        };
    }
    match ctx.artifact.spec.kind {
        JoinKind::Inner => go!(MODE_INNER, false),
        JoinKind::Right => go!(MODE_RIGHT, true),
        JoinKind::Left => go!(MODE_LEFT, false),
        JoinKind::Full => go!(MODE_FULL, true),
        JoinKind::Semi => go!(MODE_SEMI, false),
        JoinKind::Anti => go!(MODE_ANTI, false),
        _ => unreachable!(),
    }
}

/// Outlined non-generic `PerfectArray` probe core (widens `i32` via `load_i64_chunk`).
#[inline(never)]
fn probe_perfect_i64_fast(
    ctx: ProbeCtx<'_>,
    perf: &PerfectArrayTable,
    keys: IntKeySlice<'_>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<bool, EngineError> {
    let kind = ctx.artifact.spec.kind;
    let mark_build = matches!(kind, JoinKind::Right | JoinKind::Full);
    let (min_u, range_len) = (perf.min_key as u64, perf.range_len as u64);
    scratch.out_l.clear();
    scratch.out_r.clear();
    scratch.out_r_opt.clear();

    match kind {
        JoinKind::Inner | JoinKind::Right => {
            for_each_i64_chunk(
                keys,
                ctx.active_rows,
                ctx.active_len,
                |_, clen, chunk_row, chunk_key| {
                    let mut hit =
                        |prow: u32, rid: RowId, flush_ok: bool| -> Result<(), EngineError> {
                            if mark_build {
                                ctx.artifact.table.mark_matched(rid);
                            }
                            scratch.out_l.push(prow);
                            scratch.out_r.push(rid);
                            if flush_ok && scratch.out_l.len() >= BATCH_SIZE {
                                ctx.flush_non_null(false, scratch, out_batches)?;
                            }
                            Ok(())
                        };
                    match &perf.layout {
                        PerfectLayout::DenseFull { row_ids } => {
                            for j in 0..clen {
                                let off = (chunk_key[j] as u64).wrapping_sub(min_u);
                                if off < range_len {
                                    hit(chunk_row[j], row_ids[off as usize], false)?;
                                }
                            }
                        }
                        PerfectLayout::UniqueSparse { present, row_ids } => {
                            for j in 0..clen {
                                let off = (chunk_key[j] as u64).wrapping_sub(min_u);
                                if off < range_len {
                                    let idx = off as usize;
                                    if (present[idx >> 6] & (1u64 << (idx & 63))) != 0 {
                                        hit(chunk_row[j], row_ids[idx], false)?;
                                    }
                                }
                            }
                        }
                        PerfectLayout::Multi { offsets, row_ids } => {
                            for j in 0..clen {
                                let off = (chunk_key[j] as u64).wrapping_sub(min_u);
                                if off < range_len {
                                    let idx = off as usize;
                                    for &rid in
                                        &row_ids[offsets[idx] as usize..offsets[idx + 1] as usize]
                                    {
                                        hit(chunk_row[j], rid, true)?;
                                    }
                                }
                            }
                        }
                    }
                    Ok(())
                },
            )?;
            let ident = !matches!(perf.layout, PerfectLayout::Multi { .. })
                && ctx.active_rows.is_none()
                && scratch.out_l.len() == ctx.probe_batch.raw_len;
            ctx.flush_non_null(ident, scratch, out_batches)?;
            Ok(true)
        }
        JoinKind::Semi | JoinKind::Anti => {
            probe_perfect_semi_anti(
                ctx,
                perf,
                keys,
                kind == JoinKind::Semi,
                scratch,
                out_batches,
            );
            Ok(true)
        }
        JoinKind::Left | JoinKind::Full => {
            probe_perfect_left_full(ctx, perf, keys, mark_build, scratch, out_batches)?;
            Ok(true)
        }
        _ => Ok(false),
    }
}

#[cold]
#[inline(never)]
fn probe_perfect_semi_anti(
    ctx: ProbeCtx<'_>,
    perf: &PerfectArrayTable,
    keys: IntKeySlice<'_>,
    want: bool,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) {
    let (min_u, range_len) = (perf.min_key as u64, perf.range_len as u64);
    let _ = for_each_i64_chunk(
        keys,
        ctx.active_rows,
        ctx.active_len,
        |_, clen, chunk_row, chunk_key| {
            for j in 0..clen {
                let off = (chunk_key[j] as u64).wrapping_sub(min_u);
                let hit = off < range_len
                    && match &perf.layout {
                        PerfectLayout::DenseFull { .. } => true,
                        PerfectLayout::UniqueSparse { present, .. } => {
                            let idx = off as usize;
                            (present[idx >> 6] & (1u64 << (idx & 63))) != 0
                        }
                        PerfectLayout::Multi { offsets, .. } => {
                            let idx = off as usize;
                            offsets[idx] < offsets[idx + 1]
                        }
                    };
                if hit == want {
                    scratch.out_l.push(chunk_row[j]);
                }
            }
            Ok(())
        },
    );
    ctx.flush_semi_anti(scratch, out_batches);
}

#[cold]
#[inline(never)]
fn probe_perfect_left_full(
    ctx: ProbeCtx<'_>,
    perf: &PerfectArrayTable,
    keys: IntKeySlice<'_>,
    mark_build: bool,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let mut all_1to1 = ctx.active_rows.is_none();
    for_each_i64_chunk(
        keys,
        ctx.active_rows,
        ctx.active_len,
        |pos, clen, chunk_row, chunk_key| {
            for j in 0..clen {
                let prow = chunk_row[j];
                let rids = perf.probe_i64(chunk_key[j]);
                if rids.is_empty() {
                    if ctx.push_opt_rid::<false>(prow, None, false, scratch, out_batches)? {
                        all_1to1 = false;
                    }
                } else {
                    all_1to1 &= rids.len() == 1;
                    for &rid in rids {
                        if mark_build {
                            ctx.artifact.table.mark_matched(rid);
                        }
                        let ident = all_1to1
                            && pos + j + 1 == ctx.active_len
                            && scratch.out_l.len() + 1 == ctx.probe_batch.raw_len;
                        if ctx.push_opt_rid::<false>(
                            prow,
                            Some(rid),
                            ident,
                            scratch,
                            out_batches,
                        )? {
                            all_1to1 = false;
                        }
                    }
                }
            }
            Ok::<(), EngineError>(())
        },
    )?;
    ctx.flush_opt(
        all_1to1 && scratch.out_l.len() == ctx.probe_batch.raw_len,
        scratch,
        out_batches,
    )
}

/// Non-generic batch-level probe dispatcher for single-key all-valid `FlatI64`/`FlatI32` probe
/// keys without `residual_expr` or `LeftDelim`, routing hot/cold arms to compact outlined cores.
#[inline(never)]
fn probe_batch_i64_fast(
    ctx: ProbeCtx<'_>,
    keys: IntKeySlice<'_>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<bool, EngineError> {
    let (spec, table) = (&ctx.artifact.spec, &ctx.artifact.table);
    let kind = spec.kind;
    match &table.primary {
        PrimaryIndex::Perfect(perf) => {
            probe_perfect_i64_fast(ctx, perf, keys, scratch, out_batches)
        }
        PrimaryIndex::Unchained(ut) => {
            let (seed, shift, dir) = (table.seed, ut.slot_shift, ut.dir.as_slice());
            let inline_kind = matches!(
                kind,
                JoinKind::Inner | JoinKind::Left | JoinKind::Semi | JoinKind::Anti
            );
            macro_rules! probe_pack {
                ($entries:expr, $field:ident, $mat:expr) => {{
                    match kind {
                        JoinKind::Inner => probe_unchained_i64_inner_pack(
                            ctx,
                            keys,
                            shift,
                            dir,
                            $entries,
                            &mut scratch.out_l,
                            &mut scratch.$field,
                            &mut scratch.out_nulls,
                            &mut scratch.dict_col_cache,
                            out_batches,
                            $mat,
                        ),
                        JoinKind::Left => probe_unchained_i64_pack_left(
                            ctx,
                            keys,
                            shift,
                            dir,
                            $entries,
                            &mut scratch.out_l,
                            &mut scratch.$field,
                            &mut scratch.out_nulls,
                            &mut scratch.dict_col_cache,
                            out_batches,
                            $mat,
                        ),
                        JoinKind::Semi | JoinKind::Anti => dispatch_rids_mlp(
                            ctx,
                            dir,
                            $entries,
                            [0i64; PROBE_CHUNK],
                            scratch,
                            out_batches,
                            |chunk_key, pos, clen, bufs| {
                                hash_and_prefetch_i64_chunk(
                                    keys,
                                    ctx.active_rows,
                                    pos,
                                    clen,
                                    seed,
                                    shift,
                                    dir,
                                    bufs,
                                    chunk_key,
                                );
                                full_chunk_mask(clen)
                            },
                            |chunk_key, j, _, s, e| {
                                let pk = chunk_key[j];
                                $entries[s..e]
                                    .iter()
                                    .filter_map(move |&(k, _)| (k == pk).then_some(RowId(0)))
                            },
                        )?,
                        _ => unreachable!(),
                    }
                    Ok(true)
                }};
            }
            match &ut.payload {
                UnchainedPayload::InlinePack8 { entries, layout } if inline_kind => {
                    probe_pack!(entries, out_pack8, |e, bm| layout.materialize_pack8(e, bm))
                }
                UnchainedPayload::InlinePack24 { entries, layout } if inline_kind => {
                    probe_pack!(entries, out_pack24, |e, bm| layout
                        .materialize_pack24(e, bm))
                }
                UnchainedPayload::InlineI64(pairs) => {
                    match kind {
                        JoinKind::Inner => probe_unchained_i64_inner_rids::<false>(
                            ctx,
                            keys,
                            shift,
                            dir,
                            pairs,
                            scratch,
                            out_batches,
                        )?,
                        JoinKind::Right => probe_unchained_i64_inner_rids::<true>(
                            ctx,
                            keys,
                            shift,
                            dir,
                            pairs,
                            scratch,
                            out_batches,
                        )?,
                        JoinKind::Left | JoinKind::Full | JoinKind::Semi | JoinKind::Anti => {
                            dispatch_rids_mlp(
                                ctx,
                                dir,
                                pairs,
                                [0i64; PROBE_CHUNK],
                                scratch,
                                out_batches,
                                |chunk_key, pos, clen, bufs| {
                                    hash_and_prefetch_i64_chunk(
                                        keys,
                                        ctx.active_rows,
                                        pos,
                                        clen,
                                        seed,
                                        shift,
                                        dir,
                                        bufs,
                                        chunk_key,
                                    );
                                    full_chunk_mask(clen)
                                },
                                |chunk_key, j, _prow, s, e| {
                                    let pk = chunk_key[j];
                                    pairs[s..e]
                                        .iter()
                                        .filter_map(move |&(k, rid)| (k == pk).then_some(rid))
                                },
                            )?;
                        }
                        _ => return Ok(false),
                    }
                    Ok(true)
                }
                _ => Ok(false),
            }
        }
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn emit_dict_inner_entry(
    ctx: ProbeCtx<'_>,
    prow: u32,
    ent: DictMatchEntry,
    is_last: bool,
    all_1to1: &mut bool,
    cache: &DictProbeCache,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    if ent.count == 1 {
        scratch.out_l.push(prow);
        scratch.out_r.push(RowId(ent.val));
        if scratch.out_l.len() >= BATCH_SIZE {
            let ident = *all_1to1 && is_last && scratch.out_l.len() == ctx.probe_batch.raw_len;
            ctx.flush_non_null(ident, scratch, out_batches)?;
            *all_1to1 = false;
        }
    } else {
        *all_1to1 = false;
        if ent.count > 1 {
            for &rid in cache.multi_rids(ent) {
                scratch.out_l.push(prow);
                scratch.out_r.push(rid);
                if scratch.out_l.len() >= BATCH_SIZE {
                    ctx.flush_non_null(false, scratch, out_batches)?;
                }
            }
        }
    }
    Ok(())
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn emit_dict_opt_entry(
    ctx: ProbeCtx<'_>,
    prow: u32,
    ent_opt: Option<DictMatchEntry>,
    is_last: bool,
    all_1to1: &mut bool,
    cache: &DictProbeCache,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let single_rid = match ent_opt {
        None => None,
        Some(ent) if ent.count == 0 => None,
        Some(ent) if ent.count == 1 => Some(RowId(ent.val)),
        Some(ent) => {
            *all_1to1 = false;
            for &rid in cache.multi_rids(ent) {
                let _ = ctx.push_opt_rid::<false>(prow, Some(rid), false, scratch, out_batches)?;
            }
            return Ok(());
        }
    };
    let ident = *all_1to1 && is_last && scratch.out_l.len() + 1 == ctx.probe_batch.raw_len;
    if ctx.push_opt_rid::<false>(prow, single_rid, ident, scratch, out_batches)? {
        *all_1to1 = false;
    }
    Ok(())
}

/// Dictionary-code probe core resolving each distinct code lazily at most once per dictionary
/// identity (reused across batches sharing the same sealed dictionary table) and probing by direct
/// array index on all remaining rows.
#[inline(always)]
fn run_dict_probe_mode<const MODE: u8, const MARK: bool>(
    ctx: ProbeCtx<'_>,
    key_col: &ColumnVector<'_>,
    keys: &DictKeys,
    values: &ColumnVector<'_>,
    cache: &mut DictProbeCache,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    scratch.out_l.clear();
    scratch.out_r.clear();
    scratch.out_r_opt.clear();
    let all_valid = key_col.is_fast_all_valid();
    let mut all_1to1 =
        ctx.active_rows.is_none() && (all_valid || MODE == MODE_LEFT || MODE == MODE_FULL);
    let last_pos = ctx.active_len.saturating_sub(1);

    macro_rules! run_slice {
        ($ks:expr) => {{
            let ks = $ks;
            if (MODE == MODE_INNER || MODE == MODE_RIGHT) && ctx.active_rows.is_none() && all_valid
            {
                for (r, &raw_code) in ks[..ctx.active_len].iter().enumerate() {
                    let ent = cache.lookup::<MARK, true>(raw_code as usize, values, ctx.artifact);
                    emit_dict_inner_entry(
                        ctx,
                        r as u32,
                        ent,
                        r == last_pos,
                        &mut all_1to1,
                        cache,
                        scratch,
                        out_batches,
                    )?;
                }
                return ctx.flush_non_null(
                    all_1to1 && scratch.out_l.len() == ctx.probe_batch.raw_len,
                    scratch,
                    out_batches,
                );
            }
            for pos in 0..ctx.active_len {
                let prow = ctx.active_rows.map_or(pos as u32, |s| s[pos]);
                let r = prow as usize;
                let valid = all_valid || key_col.is_valid(r);
                if MODE == MODE_INNER || MODE == MODE_RIGHT {
                    if !valid {
                        all_1to1 = false;
                        continue;
                    }
                    let ent = cache.lookup::<MARK, true>(ks[r] as usize, values, ctx.artifact);
                    emit_dict_inner_entry(
                        ctx,
                        prow,
                        ent,
                        pos == last_pos,
                        &mut all_1to1,
                        cache,
                        scratch,
                        out_batches,
                    )?;
                } else if MODE == MODE_SEMI || MODE == MODE_ANTI {
                    let hit = valid
                        && cache
                            .lookup::<false, false>(ks[r] as usize, values, ctx.artifact)
                            .count
                            > 0;
                    if hit == (MODE == MODE_SEMI) {
                        scratch.out_l.push(prow);
                    }
                } else {
                    let ent_opt = valid
                        .then(|| cache.lookup::<MARK, true>(ks[r] as usize, values, ctx.artifact));
                    emit_dict_opt_entry(
                        ctx,
                        prow,
                        ent_opt,
                        pos == last_pos,
                        &mut all_1to1,
                        cache,
                        scratch,
                        out_batches,
                    )?;
                }
            }
        }};
    }
    match keys {
        DictKeys::U16(ks) => run_slice!(ks),
        DictKeys::U32(ks) => run_slice!(ks),
    }

    if MODE == MODE_INNER || MODE == MODE_RIGHT {
        ctx.flush_non_null(
            all_1to1 && scratch.out_l.len() == ctx.probe_batch.raw_len,
            scratch,
            out_batches,
        )
    } else if MODE == MODE_SEMI || MODE == MODE_ANTI {
        ctx.flush_semi_anti(scratch, out_batches);
        Ok(())
    } else {
        ctx.flush_opt(
            all_1to1 && scratch.out_l.len() == ctx.probe_batch.raw_len,
            scratch,
            out_batches,
        )
    }
}

#[inline(never)]
fn probe_batch_dict_fast(
    ctx: ProbeCtx<'_>,
    key_col: &ColumnVector<'_>,
    keys: &DictKeys,
    values: &ColumnVector<'_>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let mut cache = core::mem::take(&mut scratch.dict_probe);
    cache.prepare(values, ctx.artifact);
    macro_rules! go {
        ($m:expr, $mark:expr) => {
            run_dict_probe_mode::<$m, $mark>(
                ctx,
                key_col,
                keys,
                values,
                &mut cache,
                scratch,
                out_batches,
            )
        };
    }
    let res = match ctx.artifact.spec.kind {
        JoinKind::Inner => go!(MODE_INNER, false),
        JoinKind::Right => go!(MODE_RIGHT, true),
        JoinKind::Left => go!(MODE_LEFT, false),
        JoinKind::Full => go!(MODE_FULL, true),
        JoinKind::Semi => go!(MODE_SEMI, false),
        JoinKind::Anti => go!(MODE_ANTI, false),
        _ => unreachable!(),
    };
    scratch.dict_probe = cache;
    res
}

/// Vectorized 2-stage MLP `CHUNK = 64` probe for single-key `StringView` (`Utf8`/`Binary`)
/// against [`UnchainedPayload::InlineStr`], verifying inline strings (`<= 12 B`) directly in
/// registers without touching [`RowBlockStore`] and pre-filtering outline strings on 128-bit
/// `(len, prefix, hash)`.
#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn probe_batch_str_mlp(
    ctx: ProbeCtx<'_>,
    key_col: &ColumnVector<'_>,
    views: &[crate::model::columnar::StringView],
    buffers: &[crate::model::columnar::BufferBacking<'_>],
    ut: &UnchainedTable,
    entries: &[StrKeyEntry],
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let (seed, shift, dir, all_valid) = (
        ctx.artifact.table.seed,
        ut.slot_shift,
        ut.dir.as_slice(),
        key_col.is_fast_all_valid(),
    );
    dispatch_rids_mlp(
        ctx,
        dir,
        entries,
        ([0u64; PROBE_CHUNK], [0u64; PROBE_CHUNK]),
        scratch,
        out_batches,
        |(chunk_lo, chunk_hi), pos, clen, bufs| {
            let mut valid_key_mask = 0u64;
            for j in 0..clen {
                let r = ctx.active_rows.map_or(pos + j, |s| s[pos + j] as usize);
                bufs.row[j] = r as u32;
                if all_valid || key_col.is_valid(r) {
                    let sv = views[r];
                    let h = hash_string_view(sv, buffers, seed);
                    let (lo, hi) = if sv.is_inline() {
                        sv.words_u64()
                    } else {
                        (sv.head_u64(), h)
                    };
                    chunk_lo[j] = lo;
                    chunk_hi[j] = hi;
                    set_dir_slot_prefetch(dir, shift, h, &mut bufs.slot[j], &mut bufs.tag[j]);
                    valid_key_mask |= 1u64 << j;
                }
            }
            valid_key_mask
        },
        |(chunk_lo, chunk_hi), j, prow, s, e| {
            let (sv_lo, sv_hi) = (chunk_lo[j], chunk_hi[j]);
            entries[s..e].iter().filter_map(move |ent| {
                (ent.lo == sv_lo
                    && ent.hi == sv_hi
                    && ((sv_lo as u32) <= 12 || ctx.eq_build_row(ent.rid, prow)))
                .then_some(ent.rid)
            })
        },
    )
}

#[inline(always)]
fn is_fast_multikey_col(col: &ColumnVector<'_>) -> bool {
    matches!(
        (&col.logical_type, &col.data),
        (LogicalType::Int64, ColumnData::FlatI64(_))
            | (LogicalType::Int32, ColumnData::FlatI32(_))
            | (
                LogicalType::Utf8 | LogicalType::Binary,
                ColumnData::StringView { .. }
            )
    )
}

/// Fast chunk hasher for multi-key / general probes, hoisting all-valid flat numeric and
/// `StringView` key columns while preserving bit-for-bit parity with `hash_batch_key_cols`.
#[inline]
fn hash_chunk_multikey(
    probe_batch: &VectorBatch<'_>,
    spec: &JoinSpec,
    seed: u64,
    all_keys_fast_valid: bool,
    chunk_row: &[u32; PROBE_CHUNK],
    clen: usize,
    out_hash: &mut [u64; PROBE_CHUNK],
) -> u64 {
    const MIX_C: u64 = 0x9e37_79b9_7f4a_7c15;
    if all_keys_fast_valid
        && spec.left_keys.len() >= 2
        && spec
            .left_keys
            .iter()
            .all(|&lc| is_fast_multikey_col(&probe_batch.columns[lc]))
    {
        out_hash[..clen].fill(seed);
        for &lc in &spec.left_keys {
            let col = &probe_batch.columns[lc];
            macro_rules! mix_col {
                ($vh:expr) => {
                    for j in 0..clen {
                        let r = chunk_row[j] as usize;
                        out_hash[j] = mix64(out_hash[j] ^ ($vh)(r).wrapping_add(MIX_C));
                    }
                };
            }
            match (&col.logical_type, &col.data) {
                (LogicalType::Int64, ColumnData::FlatI64(a)) => {
                    mix_col!(|r| hash_numeric_i64(a[r], seed));
                }
                (LogicalType::Int32, ColumnData::FlatI32(a)) => {
                    mix_col!(|r| hash_numeric_i64(i64::from(a[r]), seed));
                }
                (
                    LogicalType::Utf8 | LogicalType::Binary,
                    ColumnData::StringView { views, buffers },
                ) => {
                    let bufs = buffers.as_slice();
                    mix_col!(|r| hash_string_view(views[r], bufs, seed));
                }
                _ => unreachable!(),
            }
        }
        return full_chunk_mask(clen);
    }
    let mut valid_mask = 0u64;
    for j in 0..clen {
        let r = chunk_row[j] as usize;
        if !all_keys_fast_valid
            && spec.left_keys.iter().enumerate().any(|(ki, &lc)| {
                !spec.key_null_eq(ki) && col_row_is_null(&probe_batch.columns[lc], r)
            })
        {
            continue;
        }
        out_hash[j] = hash_batch_key_cols(probe_batch, r, &spec.left_keys, seed);
        valid_mask |= 1u64 << j;
    }
    valid_mask
}

/// Vectorized 2-stage MLP `CHUNK = 64` probe for multi-key and general unchained tables
/// (`HashedRowIds` / `RowIds`), supporting `Inner`/`Left`/`Right`/`Full`/`Semi`/`Anti` with
/// exact per-key `null_eq` and `RowBlockStore` equality semantics.
#[inline(never)]
fn probe_batch_multikey_mlp<E: Copy>(
    ctx: ProbeCtx<'_>,
    ut: &UnchainedTable,
    entries: &[E],
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
    extract: impl Fn(E, u32) -> Option<RowId> + Copy,
) -> Result<(), EngineError> {
    let (spec, seed, shift, dir) = (
        &ctx.artifact.spec,
        ctx.artifact.table.seed,
        ut.slot_shift,
        ut.dir.as_slice(),
    );
    // Require every key column to be fast-all-valid unconditionally so `IS NOT DISTINCT FROM`
    // (`null_eq`) probe NULLs fall through to canonical `hash_batch_key_cols` / `hash_null_key`.
    let all_keys_fast_valid = spec
        .left_keys
        .iter()
        .all(|&lc| ctx.probe_batch.columns[lc].is_fast_all_valid());

    dispatch_rids_mlp(
        ctx,
        dir,
        entries,
        [0u64; PROBE_CHUNK],
        scratch,
        out_batches,
        |chunk_hash, pos, clen, bufs| {
            match ctx.active_rows {
                None => {
                    for (j, slot) in bufs.row.iter_mut().enumerate().take(clen) {
                        *slot = (pos + j) as u32;
                    }
                }
                Some(sel) => bufs.row[..clen].copy_from_slice(&sel[pos..pos + clen]),
            }
            let valid_key_mask = hash_chunk_multikey(
                ctx.probe_batch,
                spec,
                seed,
                all_keys_fast_valid,
                &bufs.row,
                clen,
                chunk_hash,
            );
            for (j, &h) in chunk_hash[..clen].iter().enumerate() {
                if ((valid_key_mask >> j) & 1) != 0 {
                    set_dir_slot_prefetch(dir, shift, h, &mut bufs.slot[j], &mut bufs.tag[j]);
                }
            }
            valid_key_mask
        },
        |chunk_hash, j, prow, s, e| {
            let h32 = chunk_hash[j] as u32;
            entries[s..e].iter().filter_map(move |&ent| {
                let rid = extract(ent, h32)?;
                ctx.eq_build_row(rid, prow).then_some(rid)
            })
        },
    )
}

/// Evaluates `spec.residual` on combined `[left_cols..., right_cols...]`, returning 3VL results.
pub(crate) fn eval_residual_3vl(
    combined: &OwnedBatch,
    spec: &JoinSpec,
) -> Result<Vec<Option<bool>>, EngineError> {
    let Some((arena, expr_id)) = &spec.residual else {
        return Ok(vec![Some(true); combined.len()]);
    };
    let res_col = eval_expr_arena(combined, arena, *expr_id, spec.dialect)?;
    Ok((0..combined.len())
        .map(|i| {
            (!col_row_is_null(&res_col, i)).then(|| extract_col_bool(&res_col, i).unwrap_or(false))
        })
        .collect())
}

/// Filters `cand_rids` in place using `spec.residual`, returning `true` if any discarded
/// candidate evaluated to `NULL` (3VL unknown).
pub(crate) fn filter_residual_candidates(
    probe_batch: &VectorBatch<'_>,
    phys: usize,
    store: &RowBlockStore,
    cand_rids: &mut Vec<RowId>,
    spec: &JoinSpec,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<bool, EngineError> {
    if !spec.has_residual() || cand_rids.is_empty() {
        return Ok(false);
    }
    let mut saw_null = false;
    let mut kept = Vec::with_capacity(cand_rids.len());
    let mut l_rows = Vec::with_capacity(cand_rids.len().min(BATCH_SIZE));
    let mut r_rows = Vec::with_capacity(cand_rids.len().min(BATCH_SIZE));
    for chunk in cand_rids.chunks(BATCH_SIZE) {
        l_rows.clear();
        l_rows.resize(chunk.len(), phys as u32);
        r_rows.clear();
        r_rows.extend(chunk.iter().copied().map(Some));
        let comb = materialize_join_chunk(probe_batch, &l_rows, store, &r_rows, 0, budget)?;
        for (idx, flag) in eval_residual_3vl(&comb, spec)?.into_iter().enumerate() {
            match flag {
                Some(true) => kept.push(chunk[idx]),
                None => saw_null = true,
                Some(false) => {}
            }
        }
    }
    *cand_rids = kept;
    Ok(saw_null)
}

#[inline]
fn emit_left_chunks(
    probe_batch: &VectorBatch<'_>,
    rows: &[u32],
    null_right_schema: Option<&[LogicalType]>,
    out_batches: &mut VecDeque<OwnedBatch>,
) {
    for chunk in rows.chunks(BATCH_SIZE) {
        let mut b = gather_to_owned_batch(probe_batch, chunk);
        if let Some(rs) = null_right_schema {
            append_null_cols(&mut b, rs);
        }
        out_batches.push_back(b);
    }
}

#[inline]
fn emit_mark_rows(
    probe_batch: &VectorBatch<'_>,
    active_rows: Option<&[u32]>,
    active_len: usize,
    out_batches: &mut VecDeque<OwnedBatch>,
    mut mark_at: impl FnMut(usize, usize) -> Result<Option<bool>, EngineError>,
) -> Result<(), EngineError> {
    let (mut left_idx, mut marks) = (
        Vec::with_capacity(active_len),
        Vec::with_capacity(active_len),
    );
    for i in 0..active_len {
        let phys = active_rows.map_or(i, |s| s[i] as usize);
        left_idx.push(phys as u32);
        marks.push(mark_at(i, phys)?);
    }
    for (idx_chunk, m_chunk) in left_idx.chunks(BATCH_SIZE).zip(marks.chunks(BATCH_SIZE)) {
        let mut out = gather_to_owned_batch(probe_batch, idx_chunk);
        out.columns.push(build_mark_column(m_chunk));
        out_batches.push_back(out);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn probe_batch_with_residual(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    active_rows: Option<&[u32]>,
    active_len: usize,
    budget: Option<&Arc<dyn BudgetAccount>>,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let (spec, store, table) = (&artifact.spec, &artifact.store, &artifact.table);
    let kind = spec.kind;
    let preserve_left = matches!(kind, JoinKind::Left | JoinKind::Full | JoinKind::Single);
    let mark_build = matches!(kind, JoinKind::Right | JoinKind::Full);
    let emit_pairs = !matches!(kind, JoinKind::Semi | JoinKind::Anti | JoinKind::Mark);

    let mut row_matched = vec![false; active_len];
    let mut row_res_null = if kind == JoinKind::Mark {
        vec![false; active_len]
    } else {
        Vec::new()
    };
    let mut row_single_cnt = if kind == JoinKind::Single {
        vec![0u8; active_len]
    } else {
        Vec::new()
    };

    let mut cand_rids: Vec<RowId> = Vec::with_capacity(8);
    let mut pair_idx: Vec<usize> = Vec::with_capacity(BATCH_SIZE);
    let mut pair_l: Vec<u32> = Vec::with_capacity(BATCH_SIZE);
    let mut pair_r: Vec<Option<RowId>> = Vec::with_capacity(BATCH_SIZE);

    macro_rules! eval_pair_chunk {
        () => {
            if !pair_l.is_empty() {
                let mut comb =
                    materialize_join_chunk(probe_batch, &pair_l, store, &pair_r, 0, budget)?;
                let flags = eval_residual_3vl(&comb, spec)?;
                let mut keep_sel = if emit_pairs {
                    Vec::with_capacity(flags.len())
                } else {
                    Vec::new()
                };
                for (ci, flag) in flags.into_iter().enumerate() {
                    let ai = pair_idx[ci];
                    match flag {
                        Some(true) => {
                            if kind == JoinKind::Single {
                                let next_c = row_single_cnt[ai].saturating_add(1);
                                if next_c > 1 {
                                    return Err(EngineError::CardinalityViolation(
                                        "single join matched more than one build row",
                                    ));
                                }
                                row_single_cnt[ai] = next_c;
                            }
                            row_matched[ai] = true;
                            if mark_build && let Some(rid) = pair_r[ci] {
                                table.mark_matched(rid);
                            }
                            if emit_pairs {
                                keep_sel.push(ci as u32);
                            }
                        }
                        None => {
                            if kind == JoinKind::Mark {
                                row_res_null[ai] = true;
                            }
                        }
                        Some(false) => {}
                    }
                }
                if emit_pairs && !keep_sel.is_empty() {
                    if keep_sel.len() < comb.len() {
                        comb.sel = Some(keep_sel);
                        comb.compact();
                    }
                    out_batches.push_back(comb);
                }
                pair_idx.clear();
                pair_l.clear();
                pair_r.clear();
            }
        };
    }

    for i in 0..active_len {
        let phys = active_rows.map_or(i, |s| s[i] as usize);
        table.probe_row_matches(store, probe_batch, phys, spec, &mut cand_rids);
        for &rid in &cand_rids {
            pair_idx.push(i);
            pair_l.push(phys as u32);
            pair_r.push(Some(rid));
            if pair_l.len() >= BATCH_SIZE {
                eval_pair_chunk!();
            }
        }
    }
    eval_pair_chunk!();

    match kind {
        JoinKind::Semi | JoinKind::Anti => {
            let kept: Vec<u32> = row_matched
                .iter()
                .enumerate()
                .filter(|&(_, &m)| (kind == JoinKind::Semi) == m)
                .map(|(i, _)| active_rows.map_or(i as u32, |s| s[i]))
                .collect();
            emit_left_chunks(probe_batch, &kept, None, out_batches);
        }
        JoinKind::Mark => {
            emit_mark_rows(
                probe_batch,
                active_rows,
                active_len,
                out_batches,
                |i, phys| {
                    Ok(if row_matched[i] {
                        Some(true)
                    } else if row_res_null[i]
                        || table.probe_mark_has_null_match(
                            store,
                            probe_batch,
                            phys,
                            spec,
                            budget,
                        )?
                    {
                        None
                    } else {
                        Some(false)
                    })
                },
            )?;
        }
        _ if preserve_left => {
            let unm: Vec<u32> = row_matched
                .iter()
                .enumerate()
                .filter(|&(_, &m)| !m)
                .map(|(i, _)| active_rows.map_or(i as u32, |s| s[i]))
                .collect();
            emit_left_chunks(probe_batch, &unm, Some(&artifact.build_schema), out_batches);
        }
        _ => {}
    }
    Ok(())
}

/// Probes `probe_batch` against `artifact` and immediately drains all emitted chunks into `sink`.
#[allow(clippy::too_many_arguments)]
pub(super) fn probe_and_drain_to_sink(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    df_gate: &mut SelectivityGate,
    seq_counter: &mut u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
    scratch: &mut ProbeScratch,
    out_q: &mut VecDeque<OwnedBatch>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let start_len = out_q.len();
    let mut sub_seq = 0u32;
    probe_batch_into_chunks_with_scratch(
        artifact,
        probe_batch,
        df_gate,
        &mut sub_seq,
        budget,
        scratch,
        out_q,
    )?;
    for b in out_q.range_mut(start_len..) {
        b.batch_seq = *seq_counter;
        b.batch_sub_seq = 0;
        *seq_counter += 1;
    }
    while let Some(ob) = out_q.pop_front() {
        sink.push_batch(ob)?;
    }
    Ok(())
}

/// Probes `probe_batch` against `artifact`, preserving `probe_batch.batch_seq` and assigning
/// monotonic per-input `batch_sub_seq` values on emitted chunks.
#[allow(clippy::too_many_arguments)]
fn probe_batch_into_chunks_with_scratch(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    df_gate: &mut SelectivityGate,
    sub_seq: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let start_len = out_batches.len();
    probe_batch_into_chunks_inner(artifact, probe_batch, df_gate, budget, scratch, out_batches)?;
    let seq = probe_batch.batch_seq;
    for b in out_batches.range_mut(start_len..) {
        b.batch_seq = seq;
        b.batch_sub_seq = *sub_seq;
        *sub_seq = sub_seq.saturating_add(1);
    }
    Ok(())
}

fn probe_batch_into_chunks_inner(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    df_gate: &mut SelectivityGate,
    budget: Option<&Arc<dyn BudgetAccount>>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let n = probe_batch.len();
    if n == 0 {
        return Ok(());
    }
    let (spec, sel) = (&artifact.spec, probe_batch.sel.as_deref());
    let kind = spec.kind;

    let dict_direct = can_use_dict_probe(artifact, probe_batch, n, &scratch.dict_probe);

    // Semi-join fast path: exact Tier 0/1 DynamicFilter skips probe HT completely when types match
    // (skip on dictionary columns so `probe_batch_dict_fast` reuses its cross-batch dict cache).
    if kind == JoinKind::Semi
        && !spec.has_residual()
        && !dict_direct
        && spec.left_keys.len() == 1
        && !spec.key_null_eq(0)
        && let Some(df) = &artifact.dynamic_filter
        && df.is_exact()
    {
        let probe_ty = unwrap_dict_type(&probe_batch.columns[spec.left_keys[0]].logical_type);
        let build_ty = &artifact.build_schema[spec.right_keys[0]];
        if df.is_exact_for_types(&probe_ty, build_ty) {
            df.eval_column(
                &probe_batch.columns[spec.left_keys[0]],
                sel,
                probe_batch.raw_len,
                &mut scratch.out_l,
                None,
            );
            for chunk in scratch.out_l.chunks(BATCH_SIZE) {
                out_batches.push_back(gather_to_owned_batch_cached(
                    probe_batch,
                    chunk,
                    false,
                    spec.left_output_live.as_deref(),
                    Some(&mut scratch.dict_col_cache),
                ));
            }
            return Ok(());
        }
    }

    let use_amq = matches!(kind, JoinKind::Inner | JoinKind::Semi)
        && !spec.key_null_eq(0)
        && artifact.dynamic_filter.as_ref().is_some_and(|df| {
            df.is_always_false()
                || (!artifact.df_pushed_to_scan && !dict_direct && df_gate.is_active())
        });
    if use_amq && let Some(df) = &artifact.dynamic_filter {
        df.eval_column(
            &probe_batch.columns[spec.left_keys[0]],
            sel,
            probe_batch.raw_len,
            &mut scratch.amq_sel,
            Some(df_gate),
        );
        if scratch.amq_sel.is_empty() {
            return Ok(());
        }
    }
    let mut amq_sel_taken = use_amq.then(|| core::mem::take(&mut scratch.amq_sel));
    let res = probe_batch_after_amq(
        artifact,
        probe_batch,
        amq_sel_taken.as_deref().or(sel),
        budget,
        scratch,
        out_batches,
    );
    if let Some(buf) = amq_sel_taken.take() {
        scratch.amq_sel = buf;
    }
    res
}

fn probe_batch_after_amq(
    artifact: &JoinBuildArtifact,
    probe_batch: &VectorBatch<'_>,
    active_rows: Option<&[u32]>,
    budget: Option<&Arc<dyn BudgetAccount>>,
    scratch: &mut ProbeScratch,
    out_batches: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    let (spec, store, table) = (&artifact.spec, &artifact.store, &artifact.table);
    let kind = spec.kind;
    let mut delim_sel_buf = Vec::new();
    let active_rows = if let Some(lock) = &artifact.left_delim {
        let len = active_rows.map_or(probe_batch.raw_len, <[u32]>::len);
        delim_sel_buf.reserve(len);
        lock.with(|slot| -> Result<(), EngineError> {
            let dedup = slot.get_or_insert_with(|| {
                let left_schema: Vec<LogicalType> = probe_batch
                    .columns
                    .iter()
                    .map(|c| unwrap_dict_type(&c.logical_type))
                    .collect();
                LeftDelimDedup::new(&left_schema, table.seed)
            });
            for i in 0..len {
                let phys = active_rows.map_or(i, |s| s[i] as usize);
                if dedup.insert_if_new(probe_batch, phys, &spec.left_keys, &spec.null_eq)? {
                    delim_sel_buf.push(phys as u32);
                }
            }
            Ok(())
        })?;
        if delim_sel_buf.is_empty() {
            return Ok(());
        }
        Some(delim_sel_buf.as_slice())
    } else {
        active_rows
    };

    let active_len = active_rows.map_or(probe_batch.raw_len, <[u32]>::len);
    if spec.has_residual() {
        return probe_batch_with_residual(
            artifact,
            probe_batch,
            active_rows,
            active_len,
            budget,
            out_batches,
        );
    }

    // Hoisted vectorized MLP fast paths for standard join kinds without `LeftDelim` or residual.
    if artifact.left_delim.is_none()
        && matches!(
            kind,
            JoinKind::Inner
                | JoinKind::Left
                | JoinKind::Right
                | JoinKind::Full
                | JoinKind::Semi
                | JoinKind::Anti
        )
    {
        let ctx = ProbeCtx {
            artifact,
            probe_batch,
            active_rows,
            active_len,
            budget,
        };
        if spec.left_keys.len() == 1 {
            let key_col = &probe_batch.columns[spec.left_keys[0]];
            // Dictionary-code probe cache for any eligible single-key dictionary probe column.
            if can_use_dict_probe(artifact, probe_batch, active_len, &scratch.dict_probe)
                && let ColumnData::Dictionary { keys, values } = &key_col.data
            {
                probe_batch_dict_fast(ctx, key_col, keys, values, scratch, out_batches)?;
                return Ok(());
            }
            if key_col.is_fast_all_valid() {
                let slice_opt = match (&key_col.logical_type, &key_col.data) {
                    (LogicalType::Int64, ColumnData::FlatI64(ks)) if !table.build_key_is_date32 => {
                        Some(IntKeySlice::I64(ks))
                    }
                    (LogicalType::Int32, ColumnData::FlatI32(ks)) if !table.build_key_is_date32 => {
                        Some(IntKeySlice::I32(ks))
                    }
                    (LogicalType::Date32, ColumnData::FlatI32(ks)) if table.build_key_is_date32 => {
                        Some(IntKeySlice::I32(ks))
                    }
                    _ => None,
                };
                if let Some(ks) = slice_opt
                    && probe_batch_i64_fast(ctx, ks, scratch, out_batches)?
                {
                    return Ok(());
                }
            }
            // Vectorized `StringView` MLP probe for single-key `Utf8` / `Binary` joins.
            if !spec.key_null_eq(0)
                && let PrimaryIndex::Unchained(ut) = &table.primary
                && let UnchainedPayload::InlineStr(entries) = &ut.payload
                && matches!(
                    (table.build_key_is_binary, &key_col.logical_type),
                    (false, LogicalType::Utf8) | (true, LogicalType::Binary)
                )
                && let ColumnData::StringView { views, buffers } = &key_col.data
            {
                probe_batch_str_mlp(
                    ctx,
                    key_col,
                    views,
                    buffers.as_slice(),
                    ut,
                    entries,
                    scratch,
                    out_batches,
                )?;
                return Ok(());
            }
        }
        // Vectorized 2-stage MLP probe for multi-key and general `HashedRowIds` / `RowIds` tables.
        if let PrimaryIndex::Unchained(ut) = &table.primary {
            match &ut.payload {
                UnchainedPayload::HashedRowIds(entries) => {
                    probe_batch_multikey_mlp(
                        ctx,
                        ut,
                        entries.as_slice(),
                        scratch,
                        out_batches,
                        |(eh, rid), h32| (eh == h32).then_some(rid),
                    )?;
                    return Ok(());
                }
                UnchainedPayload::RowIds(rids) => {
                    probe_batch_multikey_mlp(
                        ctx,
                        ut,
                        rids.as_slice(),
                        scratch,
                        out_batches,
                        |rid, _| Some(rid),
                    )?;
                    return Ok(());
                }
                _ => {}
            }
        }
    }

    let mut cand_rids: Vec<RowId> = Vec::with_capacity(8);

    match kind {
        JoinKind::Semi | JoinKind::Anti => {
            let mut kept = Vec::with_capacity(active_len);
            for i in 0..active_len {
                let phys = active_rows.map_or(i, |s| s[i] as usize);
                table.probe_row_matches(store, probe_batch, phys, spec, &mut cand_rids);
                if (kind == JoinKind::Semi) != cand_rids.is_empty() {
                    kept.push(phys as u32);
                }
            }
            emit_left_chunks(probe_batch, &kept, None, out_batches);
            return Ok(());
        }
        JoinKind::Mark => {
            return emit_mark_rows(
                probe_batch,
                active_rows,
                active_len,
                out_batches,
                |_, phys| {
                    table.probe_row_matches(store, probe_batch, phys, spec, &mut cand_rids);
                    Ok(if !cand_rids.is_empty() {
                        Some(true)
                    } else if table.probe_mark_has_null_match(
                        store,
                        probe_batch,
                        phys,
                        spec,
                        budget,
                    )? {
                        None
                    } else {
                        Some(false)
                    })
                },
            );
        }
        _ => {}
    }

    let preserve_left = matches!(kind, JoinKind::Left | JoinKind::Full | JoinKind::Single);
    let mark_build = matches!(kind, JoinKind::Right | JoinKind::Full);
    let (mut out_l, mut out_r) = (
        Vec::with_capacity(BATCH_SIZE),
        Vec::with_capacity(BATCH_SIZE),
    );
    macro_rules! flush_pairs {
        () => {
            if !out_l.is_empty() {
                let b = if table.has_inline_payload() {
                    attach_right_cols(
                        probe_batch,
                        &out_l,
                        false,
                        spec.left_output_live.as_deref(),
                        Some(&mut scratch.dict_col_cache),
                        table.gather_inline_optional_cols(&out_r),
                        0,
                    )
                } else {
                    materialize_join_chunk(probe_batch, &out_l, store, &out_r, 0, budget)?
                };
                out_batches.push_back(b);
                out_l.clear();
                out_r.clear();
            }
        };
    }

    for i in 0..active_len {
        let phys = active_rows.map_or(i, |s| s[i] as usize);
        table.probe_row_matches(store, probe_batch, phys, spec, &mut cand_rids);
        if cand_rids.is_empty() {
            if preserve_left {
                out_l.push(phys as u32);
                out_r.push(None);
                if out_l.len() >= BATCH_SIZE {
                    flush_pairs!();
                }
            }
            continue;
        }
        if kind == JoinKind::Single && cand_rids.len() > 1 {
            return Err(EngineError::CardinalityViolation(
                "single join matched more than one build row",
            ));
        }
        for &rid in &cand_rids {
            if mark_build {
                table.mark_matched(rid);
            }
            out_l.push(phys as u32);
            out_r.push(Some(rid));
            if out_l.len() >= BATCH_SIZE {
                flush_pairs!();
            }
        }
    }
    flush_pairs!();
    Ok(())
}

/// Emits unmatched build rows NULL-padded on the left for `Right` / `Full` joins.
pub(crate) fn collect_unmatched_build_batches(
    artifact: &JoinBuildArtifact,
    left_schema: &[LogicalType],
    seq_counter: &mut u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<Vec<OwnedBatch>, EngineError> {
    if !matches!(artifact.spec.kind, JoinKind::Right | JoinKind::Full) {
        return Ok(Vec::new());
    }
    let unmatched: Vec<RowId> = (0..artifact.store.len())
        .map(|r| RowId(r as u32))
        .filter(|&rid| !artifact.table.is_matched(rid))
        .collect();
    let mut out = Vec::new();
    for chunk in unmatched.chunks(BATCH_SIZE) {
        out.push(build_null_left_batch(
            left_schema,
            &artifact.store,
            chunk,
            *seq_counter,
            budget,
            artifact.spec.right_output_live.as_deref(),
            &artifact.right_dict_cols,
        )?);
        *seq_counter += 1;
    }
    Ok(out)
}

pub(crate) fn build_null_left_batch(
    left_schema: &[LogicalType],
    right_store: &RowBlockStore,
    right_rids: &[RowId],
    batch_seq: u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
    right_live: Option<&[bool]>,
    right_dict_cols: &[Option<Arc<ColumnVector<'static>>>],
) -> Result<OwnedBatch, EngineError> {
    let n = right_rids.len();
    let mut out = VectorBatch::dense(
        Vec::with_capacity(left_schema.len() + right_store.schema().len()),
        n,
        batch_seq,
    );
    append_null_cols(&mut out, left_schema);
    out.columns.extend(
        right_store
            .gather_to_batch_projected(right_rids, batch_seq, budget, right_live, right_dict_cols)?
            .columns,
    );
    Ok(out)
}

// ============================================================================
// PipelineGraph Integration: HashJoinBuildSink, HashJoinProbeOp, RightEmitSource
// ============================================================================

/// [`PipelineSink`] building a [`JoinBuildArtifact`] (backed by `RowBlockStore` +
/// `JoinHashTable`) and optionally publishing a 4-tier [`DynamicFilter`] into a
/// [`DynamicFilterSlot`] before probe stages start.
pub struct HashJoinBuildSink {
    spec: JoinSpec,
    dyn_filter_slot: Option<Arc<DynamicFilterSlot>>,
}

impl HashJoinBuildSink {
    /// Creates a new [`HashJoinBuildSink`] for `spec`.
    #[inline]
    #[must_use]
    pub const fn new(spec: JoinSpec) -> Self {
        Self {
            spec,
            dyn_filter_slot: None,
        }
    }

    /// Attaches a [`DynamicFilterSlot`] that receives the 4-tier build [`DynamicFilter`] once
    /// the build barrier completes.
    #[inline]
    #[must_use]
    pub fn with_dynamic_filter_slot(mut self, slot: Arc<DynamicFilterSlot>) -> Self {
        self.dyn_filter_slot = Some(slot);
        self
    }
}

struct BuildWorker {
    batches: Vec<OwnedBatch>,
    res: MemoryReservation,
    seen_dicts: super::super::budget::SeenDictPtrs,
    track_i64_key_col: Option<usize>,
    stats: BuildKeyStats,
}

impl WorkerSink for BuildWorker {
    fn consume_borrowed(
        &mut self,
        batch: &VectorBatch<'_>,
        ctx: &SinkContext<'_>,
    ) -> Result<bool, EngineError> {
        if batch.is_empty() {
            return Ok(false);
        }
        let owned = batch
            .clone()
            .into_owned_with_budget(Some(ctx.budget_acct))
            .ok_or(EngineError::OutOfMemory)?;
        self.consume_owned(owned, ctx)
    }

    fn consume_owned(
        &mut self,
        batch: OwnedBatch,
        _ctx: &SinkContext<'_>,
    ) -> Result<bool, EngineError> {
        if !batch.is_empty() {
            self.res
                .track_add(self.seen_dicts.estimate_batch_untracked(&batch))?;
            self.stats.record_batch(&batch, self.track_i64_key_col);
            self.batches.push(batch);
        }
        Ok(false)
    }

    fn into_any(self: Box<Self>) -> Box<dyn Any + Send> {
        self
    }
}

impl PipelineSink for HashJoinBuildSink {
    #[inline]
    fn name(&self) -> &'static str {
        "HashJoinBuild"
    }

    #[inline]
    fn worker_mem_floor(&self) -> usize {
        DEFAULT_SPILL_FLOOR_BYTES
    }

    fn validate_schema(&self, schema: &[LogicalType]) -> Result<(), EngineError> {
        if self.spec.left_keys.is_empty() || self.spec.left_keys.len() != self.spec.right_keys.len()
        {
            return Err(EngineError::InvalidPlan(
                "join keys must be non-empty and have equal length on left and right",
            ));
        }
        for &rc in &self.spec.right_keys {
            super::super::check_col(rc, schema.len())?;
        }
        Ok(())
    }

    fn new_worker(
        &self,
        schema: &[LogicalType],
        ctx: &SinkContext<'_>,
    ) -> Result<Box<dyn WorkerSink>, EngineError> {
        Ok(Box::new(BuildWorker {
            batches: Vec::new(),
            res: ctx.budget.register_pinned_reservation(),
            seen_dicts: super::super::budget::SeenDictPtrs::default(),
            track_i64_key_col: track_i64_key_col(&self.spec, schema),
            stats: BuildKeyStats::empty(),
        }))
    }

    fn finalize(
        &self,
        workers: Vec<Box<dyn WorkerSink>>,
        schema: &[LogicalType],
        ctx: &SinkContext<'_>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
        _out_sink: &mut dyn BatchSink,
    ) -> Result<Option<StageArtifact>, EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let flat_schema: Vec<LogicalType> = schema.iter().map(unwrap_dict_type).collect();
        let mut all_batches = Vec::new();
        let mut build_res = Vec::with_capacity(workers.len());
        let mut merged_stats = BuildKeyStats::empty();
        let mut has_i64_stats = false;
        for w in workers {
            if let Ok(bw) = w.into_any().downcast::<BuildWorker>() {
                has_i64_stats |= bw.track_i64_key_col.is_some();
                merged_stats.merge(bw.stats);
                all_batches.extend(bw.batches);
                build_res.push(bw.res);
            }
        }
        all_batches.sort_by_key(VectorBatch::seq);
        let refs: Vec<&VectorBatch<'_>> = all_batches.iter().collect();
        let allow_df = allows_dynamic_filter(&self.spec);
        let want_df =
            allow_df && (self.spec.dynamic_filter.enabled || self.dyn_filter_slot.is_some());
        let (art, df_arc) = JoinBuildArtifact::build_from_batch_refs(
            &refs,
            flat_schema,
            &self.spec,
            ctx.hash_seed,
            want_df,
            has_i64_stats.then_some(&merged_stats),
            ctx.budget.register_pinned_reservation(),
            Some(exec),
            Some(cancel),
            allow_df && self.dyn_filter_slot.is_some(),
        )?;
        drop(all_batches);
        drop(build_res);
        if allow_df && let (Some(slot), Some(df)) = (&self.dyn_filter_slot, &df_arc) {
            slot.publish_filters(vec![Arc::clone(df)]);
        }
        Ok(Some(StageArtifact::Custom(Arc::new(art))))
    }
}

/// Push-based probe [`PushOperator`] streaming probe batches against a finalized
/// [`JoinBuildArtifact`].
pub struct HashJoinProbeOp {
    artifact: Arc<JoinBuildArtifact>,
    gate: SelectivityGate,
    scratch: ProbeScratch,
    queued: VecDeque<OwnedBatch>,
    last_seq: Option<u64>,
    next_sub_seq: u32,
    budget: Option<Arc<dyn BudgetAccount>>,
}

impl HashJoinProbeOp {
    /// Creates a new [`HashJoinProbeOp`] probing `artifact`.
    #[inline]
    #[must_use]
    pub fn new(artifact: Arc<JoinBuildArtifact>) -> Self {
        Self {
            artifact,
            gate: SelectivityGate::new(),
            scratch: ProbeScratch::default(),
            queued: VecDeque::new(),
            last_seq: None,
            next_sub_seq: 0,
            budget: None,
        }
    }

    /// Attaches an optional [`BudgetAccount`] for output string/variant backing buffers.
    #[inline]
    #[must_use]
    pub fn with_budget(mut self, budget: Arc<dyn BudgetAccount>) -> Self {
        self.budget = Some(budget);
        self
    }

    fn probe_input(&mut self, batch: &VectorBatch<'_>) -> Result<(), EngineError> {
        let mut sub_seq = if self.last_seq == Some(batch.batch_seq) {
            batch.batch_sub_seq.max(self.next_sub_seq)
        } else {
            self.last_seq = Some(batch.batch_seq);
            batch.batch_sub_seq
        };
        probe_batch_into_chunks_with_scratch(
            &self.artifact,
            batch,
            &mut self.gate,
            &mut sub_seq,
            self.budget.as_ref(),
            &mut self.scratch,
            &mut self.queued,
        )?;
        self.next_sub_seq = sub_seq;
        Ok(())
    }
    fn pop_status(&mut self, output: &mut Option<OwnedBatch>) -> OpStatus {
        *output = self.queued.pop_front();
        if self.queued.is_empty() {
            OpStatus::NeedMoreInput
        } else {
            OpStatus::HaveMoreOutput
        }
    }
}

impl PushOperator for HashJoinProbeOp {
    #[inline]
    fn name(&self) -> &'static str {
        "HashJoinProbe"
    }

    fn try_execute_borrowed(
        &mut self,
        batch: &VectorBatch<'_>,
        output: &mut Option<OwnedBatch>,
        _cancel: &dyn CancelToken,
    ) -> Option<Result<OpStatus, EngineError>> {
        if let Err(e) = self.probe_input(batch) {
            return Some(Err(e));
        }
        Some(Ok(self.pop_status(output)))
    }

    fn execute(
        &mut self,
        input: Option<OwnedBatch>,
        output: &mut Option<OwnedBatch>,
    ) -> Result<OpStatus, EngineError> {
        if let Some(batch) = input {
            self.probe_input(&batch)?;
        }
        Ok(self.pop_status(output))
    }

    fn finish(&mut self, output: &mut Option<OwnedBatch>) -> Result<OpStatus, EngineError> {
        *output = self.queued.pop_front();
        Ok(if self.queued.is_empty() {
            OpStatus::Finished
        } else {
            OpStatus::HaveMoreOutput
        })
    }
}

/// Parallel [`MorselSource`] emitting unmatched build rows (NULL-padded on the left) after a
/// `Right` or `Full` join probe stage finishes.
pub struct HashJoinRightEmitSource {
    artifact: Arc<JoinBuildArtifact>,
    left_schema: Vec<LogicalType>,
    out_schema: Vec<LogicalType>,
    next_chunk: AtomicUsize,
    num_chunks: usize,
    budget: Option<Arc<dyn BudgetAccount>>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<HashJoinRightEmitSource>();
};

impl HashJoinRightEmitSource {
    /// Creates a [`HashJoinRightEmitSource`] scanning `artifact`'s unmatched build rows.
    #[must_use]
    pub fn new(artifact: Arc<JoinBuildArtifact>, left_schema: Vec<LogicalType>) -> Self {
        let mut out_schema: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
        out_schema.extend(artifact.build_schema.iter().cloned());
        let num_chunks = if matches!(artifact.spec.kind, JoinKind::Right | JoinKind::Full) {
            artifact.store.len().div_ceil(BATCH_SIZE)
        } else {
            0
        };
        Self {
            artifact,
            left_schema,
            out_schema,
            next_chunk: AtomicUsize::new(0),
            num_chunks,
            budget: None,
        }
    }

    /// Attaches an optional [`BudgetAccount`] for materialized string/variant backing buffers.
    #[inline]
    #[must_use]
    pub fn with_budget(mut self, budget: Arc<dyn BudgetAccount>) -> Self {
        self.budget = Some(budget);
        self
    }
}

impl MorselSource<'static> for HashJoinRightEmitSource {
    type Morsel = Option<usize>;
    type WorkerState = Vec<RowId>;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.out_schema
    }

    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.num_chunks.max(1)
    }

    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_chunk.fetch_add(1, Ordering::Relaxed);
        (idx < self.num_chunks).then_some(Some(idx))
    }

    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        Vec::with_capacity(BATCH_SIZE)
    }

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        rids: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, crate::model::SourceError> {
        if cancel.is_cancelled() {
            return Err(crate::model::SourceError::new(
                "hash_join",
                crate::model::SourceErrorKind::Cancelled,
                "join cancelled",
            ));
        }
        let Some(chunk_idx) = morsel.take() else {
            return Ok(false);
        };
        let start = chunk_idx * BATCH_SIZE;
        let end = (start + BATCH_SIZE).min(self.artifact.store.len());
        rids.clear();
        for r in start..end {
            let rid = RowId(r as u32);
            if !self.artifact.table.is_matched(rid) {
                rids.push(rid);
            }
        }
        if rids.is_empty() {
            return Ok(false);
        }
        *out = build_null_left_batch(
            &self.left_schema,
            &self.artifact.store,
            rids,
            chunk_idx as u64,
            self.budget.as_ref(),
            self.artifact.spec.right_output_live.as_deref(),
            &self.artifact.right_dict_cols,
        )
        .map_err(|e| {
            crate::model::SourceError::new(
                "hash_join",
                match e {
                    EngineError::OutOfMemory => crate::model::SourceErrorKind::OutOfMemory,
                    EngineError::Cancelled => crate::model::SourceErrorKind::Cancelled,
                    EngineError::Io(io) => crate::model::SourceErrorKind::Io(io),
                    _ => crate::model::SourceErrorKind::Corrupt,
                },
                alloc::format!("{e}"),
            )
        })?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::super::hash_join_batches;
    use super::*;
    use crate::engine::BudgetPool;
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::model::columnar::{BufferBacking, BufferBackingList, ScalarValue, StringView};

    fn make_str_col(ty: LogicalType, vals: &[Option<&[u8]>]) -> ColumnVector<'static> {
        let mut arena = Vec::new();
        let mut views = Vec::with_capacity(vals.len());
        let mut bm = ValidityBitmap::all_valid(vals.len());
        let mut any_null = false;
        for (i, opt) in vals.iter().enumerate() {
            match opt {
                Some(b) => {
                    if let Some(sv) = StringView::try_new_inline(b) {
                        views.push(sv);
                    } else {
                        let off = arena.len() as u32;
                        arena.extend_from_slice(b);
                        views.push(StringView::new_outline(b, 0, off));
                    }
                }
                None => {
                    views.push(StringView::EMPTY);
                    bm.set_null(i);
                    any_null = true;
                }
            }
        }
        let buffers = if arena.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(arena))
        };
        ColumnVector::with_validity(
            ty,
            ColumnData::StringView { views, buffers },
            any_null.then_some(bm),
        )
    }

    #[test]
    fn i32_and_i64_share_mlp_probe_across_all_join_kinds() {
        // Sparse i64 build keys force UnchainedTable (not PerfectArray).
        let build_schema = vec![LogicalType::Int64, LogicalType::Float64];
        let build_batch = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 5_000_000, 5_000_000, 9_000_000]),
                ),
                ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![1.0, 2.0, 3.0, 4.0]),
                ),
            ],
            4,
            0,
        );
        // Probe with FlatI32 keys (widened in chunk loader to share i64 MLP core).
        let probe_schema = vec![LogicalType::Int32, LogicalType::Int64];
        let probe_batch = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(vec![10, 20, 5_000_000]),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![100, 200, 300])),
            ],
            3,
            0,
        );
        let budget = BudgetPool::new(usize::MAX, None);
        let expected_counts = [
            (JoinKind::Inner, 3usize),
            (JoinKind::Left, 4),
            (JoinKind::Right, 4),
            (JoinKind::Full, 5),
            (JoinKind::Semi, 2),
            (JoinKind::Anti, 1),
        ];
        for (kind, exp) in expected_counts {
            let spec = JoinSpec::new(kind, vec![0], vec![0]);
            let (out, _) = hash_join_batches(
                core::slice::from_ref(&probe_batch),
                &probe_schema,
                core::slice::from_ref(&build_batch),
                &build_schema,
                &spec,
                &budget,
                42,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            let total: usize = out.iter().map(VectorBatch::len).sum();
            assert_eq!(total, exp, "failed for {kind:?}");
        }
    }

    #[test]
    fn string_view_mlp_probe_inline_outline_nulls_and_binary_guard() {
        let long_a = b"outline_string_key_exceeding_12_bytes_alpha";
        let long_b = b"outline_string_key_exceeding_12_bytes_bravo";
        let long_miss = b"outline_string_key_exceeding_12_bytes_miss!";

        let build_schema = vec![LogicalType::Utf8, LogicalType::Int64];
        let build_batch = VectorBatch::dense(
            vec![
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"k1"), Some(long_a), Some(long_a), None, Some(long_b)],
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3, 4, 5])),
            ],
            5,
            0,
        );
        let probe_schema = vec![LogicalType::Utf8, LogicalType::Int64];
        let probe_batch = VectorBatch::dense(
            vec![
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"k1"), Some(long_a), Some(long_miss), None],
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 20, 30, 40]),
                ),
            ],
            4,
            0,
        );

        let budget = BudgetPool::new(usize::MAX, None);
        // Matches: "k1" -> 1 row, long_a -> 2 rows; unmatched probe: long_miss, None (2 rows);
        // unmatched build: None, long_b (2 rows).
        let expected_counts = [
            (JoinKind::Inner, 3usize),
            (JoinKind::Left, 5),
            (JoinKind::Right, 5),
            (JoinKind::Full, 7),
            (JoinKind::Semi, 2),
            (JoinKind::Anti, 2),
        ];
        for (kind, exp) in expected_counts {
            let spec = JoinSpec::new(kind, vec![0], vec![0]);
            let (out, _) = hash_join_batches(
                core::slice::from_ref(&probe_batch),
                &probe_schema,
                core::slice::from_ref(&build_batch),
                &build_schema,
                &spec,
                &budget,
                99,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            let total: usize = out.iter().map(VectorBatch::len).sum();
            assert_eq!(total, exp, "string MLP failed for {kind:?}");
        }

        // Binary probe vs Utf8 build must NOT match.
        let bin_probe_schema = vec![LogicalType::Binary];
        let bin_probe = VectorBatch::dense(
            vec![make_str_col(
                LogicalType::Binary,
                &[Some(b"k1"), Some(long_a)],
            )],
            2,
            0,
        );
        let (bin_out, _) = hash_join_batches(
            core::slice::from_ref(&bin_probe),
            &bin_probe_schema,
            core::slice::from_ref(&build_batch),
            &build_schema,
            &JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            &budget,
            99,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(bin_out.iter().map(VectorBatch::len).sum::<usize>(), 0);
    }

    #[test]
    fn multikey_mlp_probe_and_null_eq_semantics() {
        let schema = vec![LogicalType::Utf8, LogicalType::Int64, LogicalType::Int64];
        let build = VectorBatch::dense(
            vec![
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"a"), Some(b"a"), Some(b"b"), None],
                ),
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2, 0, 7]),
                    Some({
                        let mut bm = ValidityBitmap::all_valid(4);
                        bm.set_null(2);
                        bm
                    }),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 20, 30, 40]),
                ),
            ],
            4,
            0,
        );
        let probe = VectorBatch::dense(
            vec![
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"a"), Some(b"b"), None, Some(b"z")],
                ),
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 0, 7, 1]),
                    Some({
                        let mut bm = ValidityBitmap::all_valid(4);
                        bm.set_null(1);
                        bm
                    }),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3, 4])),
            ],
            4,
            0,
        );
        let budget = BudgetPool::new(usize::MAX, None);

        // Standard SQL NULL != NULL: only ("a", 1) matches.
        let (out1, _) = hash_join_batches(
            core::slice::from_ref(&probe),
            &schema,
            core::slice::from_ref(&build),
            &schema,
            &JoinSpec::new(JoinKind::Inner, vec![0, 1], vec![0, 1]),
            &budget,
            7,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(out1.iter().map(VectorBatch::len).sum::<usize>(), 1);
        assert_eq!(
            out1[0].columns[5].slice_row_scalar(0),
            ScalarValue::Int64(10)
        );

        // Mixed null_eq = [false, true]: ("a", 1) AND ("b", NULL) match; (NULL, 7) does NOT match.
        let (out2, _) = hash_join_batches(
            core::slice::from_ref(&probe),
            &schema,
            core::slice::from_ref(&build),
            &schema,
            &JoinSpec::new(JoinKind::Inner, vec![0, 1], vec![0, 1]).with_null_eq(vec![false, true]),
            &budget,
            7,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(out2.iter().map(VectorBatch::len).sum::<usize>(), 2);
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_64_shard_string_and_multikey_build_and_cancel() {
        struct AlwaysCancel;
        impl CancelToken for AlwaysCancel {
            fn is_cancelled(&self) -> bool {
                true
            }
        }

        let n = if cfg!(miri) { 64usize } else { 18_000usize };
        let build_schema = vec![LogicalType::Utf8, LogicalType::Int64];
        let mut build_batches = Vec::new();
        for start in (0..n).step_by(BATCH_SIZE) {
            let len = (n - start).min(BATCH_SIZE);
            let mut arena = Vec::new();
            let mut views = Vec::with_capacity(len);
            let mut ids = Vec::with_capacity(len);
            for i in start..start + len {
                let s = if (i & 1) == 0 {
                    alloc::format!("k{i}")
                } else {
                    alloc::format!("long_parallel_key_{i:08}")
                };
                if let Some(sv) = StringView::try_new_inline(s.as_bytes()) {
                    views.push(sv);
                } else {
                    let off = arena.len() as u32;
                    arena.extend_from_slice(s.as_bytes());
                    views.push(StringView::new_outline(s.as_bytes(), 0, off));
                }
                ids.push(i as i64);
            }
            let buffers = if arena.is_empty() {
                BufferBackingList::Empty
            } else {
                BufferBackingList::One(BufferBacking::from_vec(arena))
            };
            build_batches.push(VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Utf8, ColumnData::StringView { views, buffers }),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                ],
                len,
                (start / BATCH_SIZE) as u64,
            ));
        }

        let probe_batch = build_batches[0].clone();
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let budget = BudgetPool::new(usize::MAX, None);

        // 1. Parallel 64-shard single-key StringView build + MLP probe.
        let (out_str, _) = hash_join_batches(
            core::slice::from_ref(&probe_batch),
            &build_schema,
            &build_batches,
            &build_schema,
            &JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            &budget,
            123,
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            out_str.iter().map(VectorBatch::len).sum::<usize>(),
            probe_batch.len()
        );

        // 2. Parallel 64-shard multi-key (Utf8, Int64) build + MLP probe.
        let (out_mk, _) = hash_join_batches(
            core::slice::from_ref(&probe_batch),
            &build_schema,
            &build_batches,
            &build_schema,
            &JoinSpec::new(JoinKind::Inner, vec![0, 1], vec![0, 1]),
            &budget,
            456,
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            out_mk.iter().map(VectorBatch::len).sum::<usize>(),
            probe_batch.len()
        );

        // 3. CancelToken aborts cleanly.
        let cancelled = hash_join_batches(
            core::slice::from_ref(&probe_batch),
            &build_schema,
            &build_batches,
            &build_schema,
            &JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            &budget,
            123,
            &exec,
            &AlwaysCancel,
        );
        assert!(matches!(cancelled, Err(EngineError::Cancelled)));
    }

    #[test]
    fn multikey_is_not_distinct_from_matches_null_keys() {
        // Regression: 2-key `IS NOT DISTINCT FROM` (`null_eq`) with NULL probe values must fall
        // through to canonical `hash_batch_key_cols` / `hash_null_key` and never drop NULL matches.
        let schema = vec![LogicalType::Int64, LogicalType::Int64];
        let mut l_bm0 = ValidityBitmap::all_valid(4);
        l_bm0.set_null(1);
        l_bm0.set_null(3);
        let mut l_bm1 = ValidityBitmap::all_valid(4);
        l_bm1.set_null(2);
        l_bm1.set_null(3);
        // Put non-zero garbage in the NULL slots to ensure raw slot data is never hashed!
        let left = VectorBatch::dense(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 999_111, 20, 888_222]),
                    Some(l_bm0),
                ),
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2, 777_333, 666_444]),
                    Some(l_bm1),
                ),
            ],
            4,
            0,
        );

        let mut r_bm0 = ValidityBitmap::all_valid(4);
        r_bm0.set_null(1);
        r_bm0.set_null(3);
        let mut r_bm1 = ValidityBitmap::all_valid(4);
        r_bm1.set_null(2);
        r_bm1.set_null(3);
        // Different garbage in build NULL slots so hashing raw slots would fail to match.
        let right = VectorBatch::dense(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 123_456, 20, 234_567]),
                    Some(r_bm0),
                ),
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2, 345_678, 456_789]),
                    Some(r_bm1),
                ),
            ],
            4,
            0,
        );

        let mut spec = JoinSpec::new(JoinKind::Inner, vec![0, 1], vec![0, 1]);
        spec.null_eq = vec![true, true];
        let budget = BudgetPool::new(usize::MAX, None);
        let (out, _) = hash_join_batches(
            core::slice::from_ref(&left),
            &schema,
            core::slice::from_ref(&right),
            &schema,
            &spec,
            &budget,
            777,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let total_rows: usize = out.iter().map(VectorBatch::len).sum();
        assert_eq!(
            total_rows, 4,
            "all 4 rows including (NULL,2), (20,NULL), (NULL,NULL) must match"
        );
    }

    #[test]
    fn dictionary_probe_cache_all_kinds_nulls_sel_cross_batch_and_invalidation() {
        let long_a = b"outline_dict_key_longer_than_twelve_alpha";
        let long_b = b"outline_dict_key_longer_than_twelve_bravo";
        let long_miss = b"outline_dict_key_longer_than_twelve_miss!";

        let build_schema = vec![LogicalType::Utf8, LogicalType::Utf8, LogicalType::Int64];
        let build_batch = VectorBatch::dense(
            vec![
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"k1"), Some(long_a), Some(long_a), Some(long_b)],
                ),
                make_str_col(
                    LogicalType::Utf8,
                    &[Some(b"r1"), Some(b"r2a"), Some(b"r2b"), Some(b"r3")],
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 20, 30, 40]),
                ),
            ],
            4,
            0,
        );

        // Sealed dictionary 1 shared across two probe batches; batch 2 has NULLs and a selection vector.
        let dict1_vals = ColumnVector::seal_dict_arc(make_str_col(
            LogicalType::Utf8,
            &[Some(b"k1"), Some(long_a), Some(long_miss), Some(long_b)],
        ));
        assert!(dict1_vals.dict_identity().is_some());
        // Cloning a ColumnVector must drop its DictTag so mutated clones can never alias.
        assert!((*dict1_vals).clone().dict_identity().is_none());

        // Sealed dictionary 2 uses the SAME codes 0..2 but DIFFERENT string values (invalidation check).
        let dict2_vals = ColumnVector::seal_dict_arc(make_str_col(
            LogicalType::Utf8,
            &[Some(long_miss), Some(b"k1")],
        ));
        // Untagged dictionary 3 (per-batch cache path).
        let dict3_vals = Arc::new(make_str_col(LogicalType::Utf8, &[Some(long_a), Some(b"z")]));

        let probe_schema = vec![LogicalType::Utf8, LogicalType::Int64];
        // Batch 1 (sealed dict1): [k1, long_a, long_miss] -> matches: 1 + 2 + 0 = 3
        let p1 = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U16(vec![0, 1, 2]),
                        values: Arc::clone(&dict1_vals),
                    },
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3])),
            ],
            3,
            0,
        );
        // Batch 2 (same sealed dict1, nullable + sel filtering out row 2 which has code 3 = long_b):
        // Active rows: row 0 (code 0 = k1 -> 1 match), row 1 (NULL -> 0 matches).
        // Crucially, code 3 (long_b) is filtered out by sel so Right/Full MUST leave long_b unmatched!
        let mut p2_bm = ValidityBitmap::all_valid(3);
        p2_bm.set_null(1);
        let mut p2 = VectorBatch::dense(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U16(vec![0, 3, 3]),
                        values: Arc::clone(&dict1_vals),
                    },
                    Some(p2_bm),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![4, 5, 6])),
            ],
            3,
            1,
        );
        p2.sel = Some(vec![0, 1]);
        // Batch 3 (different sealed dict2, U32 keys): [long_miss, k1] -> matches: 0 + 1 = 1
        let p3 = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U32(vec![0, 1]),
                        values: Arc::clone(&dict2_vals),
                    },
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 8])),
            ],
            2,
            2,
        );
        // Batch 4 (untagged dict3): [long_a, z] -> matches: 2 + 0 = 2
        let p4 = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U16(vec![0, 1]),
                        values: Arc::clone(&dict3_vals),
                    },
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![9, 10])),
            ],
            2,
            3,
        );

        let probe_batches = [p1, p2, p3, p4];
        // Active probe rows = 3 + 2 + 2 + 2 = 9.
        // Matched pairs: 3 (p1) + 1 (p2) + 1 (p3) + 2 (p4) = 7.
        // Unmatched probe rows: 1 (p1 long_miss) + 1 (p2 NULL) + 1 (p3 long_miss) + 1 (p4 z) = 4.
        // Unmatched build rows: 1 (long_b — never hit by any active non-null probe row).
        // Semi rows: 2 (p1) + 1 (p2) + 1 (p3) + 1 (p4) = 5. Anti rows: 4.
        let expected = [
            (JoinKind::Inner, 7usize),
            (JoinKind::Left, 11),
            (JoinKind::Right, 8),
            (JoinKind::Full, 12),
            (JoinKind::Semi, 5),
            (JoinKind::Anti, 4),
        ];
        let budget = BudgetPool::new(usize::MAX, None);
        for (kind, exp_rows) in expected {
            let mut spec = JoinSpec::new(kind, vec![0], vec![0]);
            if matches!(kind, JoinKind::Inner | JoinKind::Left) {
                // Prune dead build key col 0 (`d.dept`), keep live right cols 1 and 2.
                spec.right_output_live = Some(vec![false, true, true]);
            }
            let (out, _) = hash_join_batches(
                &probe_batches,
                &probe_schema,
                core::slice::from_ref(&build_batch),
                &build_schema,
                &spec,
                &budget,
                1234,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            let got: usize = out.iter().map(VectorBatch::len).sum();
            assert_eq!(got, exp_rows, "dict probe mismatch for {kind:?}");
            if kind == JoinKind::Inner {
                // Left dict column stays Dictionary-encoded with preserved DictTag, dead right key
                // is Constant(Null), and live low-cardinality build string col 1 is Dictionary!
                match &out[0].columns[0].data {
                    ColumnData::Dictionary { values, .. } => {
                        assert!(values.dict_identity().is_some());
                    }
                    other => panic!("expected Dictionary for left key, got {other:?}"),
                }
                assert!(matches!(
                    out[0].columns[2].data,
                    ColumnData::Constant {
                        value: ScalarValue::Null,
                        ..
                    }
                ));
                assert!(matches!(
                    out[0].columns[3].data,
                    ColumnData::Dictionary { .. }
                ));
                let sum_r: i64 = out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[4].slice_row_scalar(r)))
                    .map(|s| match s {
                        ScalarValue::Int64(v) => v,
                        other => panic!("unexpected right payload {other:?}"),
                    })
                    .sum();
                // p1: 10 + 20 + 30 = 60; p2: 10; p3: 10; p4: 20 + 30 = 50 -> total 130.
                assert_eq!(sum_r, 130);
            } else if kind == JoinKind::Left {
                let null_right = out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[3].slice_row_scalar(r)))
                    .filter(|s| matches!(s, ScalarValue::Null))
                    .count();
                assert_eq!(null_right, 4);
            } else if kind == JoinKind::Right {
                let null_left = out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[0].slice_row_scalar(r)))
                    .filter(|s| matches!(s, ScalarValue::Null))
                    .count();
                assert_eq!(null_left, 1);
            } else if kind == JoinKind::Semi {
                let left_ids: Vec<i64> = out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[1].slice_row_scalar(r)))
                    .map(|s| match s {
                        ScalarValue::Int64(v) => v,
                        other => panic!("unexpected semi payload {other:?}"),
                    })
                    .collect();
                assert_eq!(left_ids, vec![1, 2, 4, 8, 9]);
            } else if kind == JoinKind::Anti {
                let left_ids: Vec<i64> = out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[1].slice_row_scalar(r)))
                    .map(|s| match s {
                        ScalarValue::Int64(v) => v,
                        other => panic!("unexpected anti payload {other:?}"),
                    })
                    .collect();
                assert_eq!(left_ids, vec![3, 5, 7, 10]);
            }
        }

        // Binary dictionary probing a Utf8 build table must NOT match.
        let bin_dict = ColumnVector::seal_dict_arc(make_str_col(
            LogicalType::Binary,
            &[Some(b"k1"), Some(long_a)],
        ));
        let bin_probe = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Binary,
                ColumnData::Dictionary {
                    keys: DictKeys::U16(vec![0, 1]),
                    values: bin_dict,
                },
            )],
            2,
            0,
        );
        let (bin_out, _) = hash_join_batches(
            core::slice::from_ref(&bin_probe),
            &[LogicalType::Binary],
            core::slice::from_ref(&build_batch),
            &build_schema,
            &JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            &budget,
            1234,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(bin_out.iter().map(VectorBatch::len).sum::<usize>(), 0);
    }

    #[test]
    fn dict_probe_budget_fallback_large_card_untagged_growth_and_right_emit() {
        use crate::model::columnar::MorselSource;

        // 1. Tight-budget JoinBuildArtifact gracefully skips right_dict_cols instead of OOMing.
        let build_schema = vec![LogicalType::Utf8, LogicalType::Utf8];
        let payload_str = "build_payload_long_string_for_tight_budget_check_0123456789";
        let n_build = 64usize;
        let build_keys: Vec<ScalarValue> = (0..n_build)
            .map(|i| ScalarValue::Utf8(alloc::format!("bk_{i:04}")))
            .collect();
        let build_vals: Vec<ScalarValue> = (0..n_build)
            .map(|i| ScalarValue::Utf8(alloc::format!("{payload_str}_{i:04}")))
            .collect();
        let build_batch = VectorBatch::dense(
            vec![
                ColumnVector::try_from_scalars(LogicalType::Utf8, &build_keys).unwrap(),
                ColumnVector::try_from_scalars(LogicalType::Utf8, &build_vals).unwrap(),
            ],
            n_build,
            0,
        );
        let spec_inner = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        let probe_art = JoinBuildArtifact::build_from_batches(
            core::slice::from_ref(&build_batch),
            &build_schema,
            &spec_inner,
            7,
            &BudgetPool::new(usize::MAX, None),
            Some(&InlineExecutor),
        )
        .unwrap();
        assert!(!probe_art.right_dict_cols.is_empty());
        let base_bytes = probe_art
            .store
            .estimated_bytes()
            .saturating_add(probe_art.table.index_memory_bytes());
        // Give enough headroom for store + table, but less than store + table + right_dict_cols.
        let tight_pool = BudgetPool::new(base_bytes + 512, None);
        let tight_art = JoinBuildArtifact::build_from_batches(
            core::slice::from_ref(&build_batch),
            &build_schema,
            &spec_inner,
            7,
            &tight_pool,
            Some(&InlineExecutor),
        )
        .unwrap();
        assert!(tight_art.right_dict_cols.is_empty());

        // 2. Untagged same-size/shrinking/growing dictionaries exercise BOTH `touched` / reuse reset
        //    (`entries.len() >= dict_len`) and resize paths. Under Miri, keep untagged sizes compact
        //    (`<= 256` still enters `probe_batch_dict_fast`) and verify `track_touched` (`> 2048`)
        //    separately with a small probe count using zero-alloc inline StringViews.
        let mk_inline_bk_col = |n_dict: usize, shift: usize| {
            let views: Vec<crate::model::columnar::StringView> = (0..n_dict)
                .map(|i| {
                    let v = (i + shift) % n_dict;
                    let bytes = [
                        b'b',
                        b'k',
                        b'_',
                        b'0' + ((v / 1000) % 10) as u8,
                        b'0' + ((v / 100) % 10) as u8,
                        b'0' + ((v / 10) % 10) as u8,
                        b'0' + (v % 10) as u8,
                    ];
                    crate::model::columnar::StringView::new_inline(&bytes)
                })
                .collect();
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: crate::model::columnar::BufferBackingList::new(),
                },
            )
        };
        let mk_untagged = |n_dict: usize, shift: usize| {
            let vals = Arc::new(mk_inline_bk_col(n_dict, shift));
            VectorBatch::dense(
                vec![ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U16((0..n_dict * 2).map(|i| (i % n_dict) as u16).collect()),
                        values: vals,
                    },
                )],
                n_dict * 2,
                shift as u64,
            )
        };
        let sizes: [(usize, usize); 4] = if cfg!(miri) {
            [(96, 0), (96, 5), (80, 11), (128, 1)]
        } else {
            [(3_000, 0), (3_000, 5), (2_500, 11), (4_000, 1)]
        };
        let pb_u = sizes.map(|(n, sh)| mk_untagged(n, sh));
        let unlimited = BudgetPool::new(usize::MAX, None);
        let (u_out, _) = hash_join_batches(
            &pb_u,
            &[LogicalType::Utf8],
            core::slice::from_ref(&build_batch),
            &build_schema,
            &spec_inner,
            &unlimited,
            7,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        // Each of the 4 batches hits bk_0000..bk_0063 twice = 128 -> total 512, with matching keys.
        assert_eq!(u_out.iter().map(VectorBatch::len).sum::<usize>(), 512);
        for b in &u_out {
            for r in 0..b.len() {
                assert_eq!(
                    b.columns[0].slice_row_scalar(r),
                    b.columns[1].slice_row_scalar(r)
                );
            }
        }
        // Also exercise `track_touched` (`dict_len > 2048`) selective clear on switching sealed dicts.
        let mk_sparse_sealed = |n_dict: usize, shift: usize| {
            let vals = ColumnVector::seal_dict_arc(mk_inline_bk_col(n_dict, shift));
            let k0 = ((n_dict - shift) % n_dict) as u16;
            let k1 = ((n_dict + 63 - shift) % n_dict) as u16;
            VectorBatch::dense(
                vec![ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Dictionary {
                        keys: DictKeys::U16(vec![k0, k1]),
                        values: vals,
                    },
                )],
                2,
                shift as u64,
            )
        };
        let pb_t = [mk_sparse_sealed(2_050, 0), mk_sparse_sealed(2_050, 7)];
        let (t_out, _) = hash_join_batches(
            &pb_t,
            &[LogicalType::Utf8],
            core::slice::from_ref(&build_batch),
            &build_schema,
            &spec_inner,
            &unlimited,
            7,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(t_out.iter().map(VectorBatch::len).sum::<usize>(), 4);

        // 3. Large U32 dictionary (`65_537` within dict-probe cap, and `262_145` above cap)
        //    both return exact matched values.
        if !cfg!(miri) {
            for big_n in [65_537usize, 262_145usize] {
                let big_vals = ColumnVector::seal_dict_arc(
                    ColumnVector::try_from_scalars(
                        LogicalType::Utf8,
                        &(0..big_n)
                            .map(|i| ScalarValue::Utf8(alloc::format!("bk_{i:04}")))
                            .collect::<Vec<_>>(),
                    )
                    .unwrap(),
                );
                let big_probe = VectorBatch::dense(
                    vec![ColumnVector::new(
                        LogicalType::Utf8,
                        ColumnData::Dictionary {
                            keys: DictKeys::U32(vec![0, 63, 64, (big_n - 1) as u32]),
                            values: big_vals,
                        },
                    )],
                    4,
                    0,
                );
                let (big_out, _) = hash_join_batches(
                    core::slice::from_ref(&big_probe),
                    &[LogicalType::Utf8],
                    core::slice::from_ref(&build_batch),
                    &build_schema,
                    &spec_inner,
                    &unlimited,
                    7,
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
                let mut matched: Vec<_> = big_out
                    .iter()
                    .flat_map(|b| (0..b.len()).map(move |r| b.columns[0].slice_row_scalar(r)))
                    .collect();
                matched.sort_by(|a, b| alloc::format!("{a:?}").cmp(&alloc::format!("{b:?}")));
                assert_eq!(
                    matched,
                    vec![
                        ScalarValue::Utf8("bk_0000".into()),
                        ScalarValue::Utf8("bk_0063".into()),
                    ]
                );
            }
        }

        // 4. Tiny selective gather from a large sealed dictionary flattens to avoid pinning RAM.
        let pin_n = if cfg!(miri) { 1_025usize } else { 2_048usize };
        let large_dict = ColumnVector::seal_dict_arc(mk_inline_bk_col(pin_n, 0));
        let large_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Dictionary {
                    keys: DictKeys::U16((0..pin_n as u16).collect()),
                    values: large_dict,
                },
            )],
            pin_n,
            0,
        );
        let mut dict_cache = DictOwnedCache::new();
        let tiny_gathered = gather_to_owned_batch_cached(
            &large_batch,
            &[3, 19],
            false,
            None,
            Some(&mut dict_cache),
        );
        assert!(matches!(
            tiny_gathered.columns[0].data,
            ColumnData::StringView { .. }
        ));
        assert_eq!(
            tiny_gathered.columns[0].slice_row_scalar(0),
            ScalarValue::Utf8("bk_0003".into())
        );

        // 5. HashJoinRightEmitSource honors right_output_live and emits right_dict_cols.
        let mut spec_right = JoinSpec::new(JoinKind::Right, vec![0], vec![0]);
        spec_right.right_output_live = Some(vec![false, true]);
        let right_art = Arc::new(
            JoinBuildArtifact::build_from_batches(
                core::slice::from_ref(&build_batch),
                &build_schema,
                &spec_right,
                7,
                &unlimited,
                Some(&InlineExecutor),
            )
            .unwrap(),
        );
        let src = HashJoinRightEmitSource::new(right_art, vec![LogicalType::Utf8]);
        let mut morsel = src.claim_morsel().unwrap();
        let mut wstate = src.new_worker_state();
        let mut out = VectorBatch::new_with_schema(src.schema(), BATCH_SIZE);
        assert!(
            src.next_batch(&mut morsel, &mut wstate, &mut out, &NeverCancel)
                .unwrap()
        );
        assert_eq!(out.len(), n_build);
        assert!(matches!(
            out.columns[1].data,
            ColumnData::Constant {
                value: ScalarValue::Null,
                ..
            }
        ));
        assert!(matches!(out.columns[2].data, ColumnData::Dictionary { .. }));

        // 6. All-NULL optional gather emits Constant(Null) without pinning right_dict_cols, and
        //    SeenDictPtrs bills shared Arc dictionary tables once across many buffered batches.
        let all_none_batch = probe_art
            .store
            .gather_optional_to_batch_projected(
                &[None, None, None],
                0,
                None,
                None,
                &probe_art.right_dict_cols,
            )
            .unwrap();
        assert!(matches!(
            all_none_batch.columns[1].data,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 3,
            }
        ));
        let mut seen = super::super::super::budget::SeenDictPtrs::default();
        let dict_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Dictionary {
                    keys: DictKeys::U16(vec![0; 16]),
                    values: Arc::clone(probe_art.right_dict_cols[1].as_ref().unwrap()),
                },
            )],
            16,
            0,
        );
        let first_b = seen.estimate_batch_untracked(&dict_batch);
        let second_b = seen.estimate_batch_untracked(&dict_batch);
        assert!(first_b > 1000 && second_b < 128);
    }
}
