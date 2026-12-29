//! Streaming sort-merge join over pre-sorted left and right batch streams.
//!
//! Uses `O(1)` working memory on 1:1 joins and a bounded equal-key group buffer on N:M duplicate
//! groups, supporting `Inner`, `Left`, `Right`, `Full`, `Semi`, `Anti`, `Mark`, `Single`,
//! `LeftDelim`, and `RightDelim` with `null_eq` (`IS NOT DISTINCT FROM`) and residual predicates.

use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::host::{CancelToken, Executor};
use crate::ir::{AsofCmp, AsofTolerance, CmpMode, JoinKind, JoinSpec, RangeJoinSpec, SortKey};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnVector, LogicalType, OwnedBatch, ScalarValue, VectorBatch,
    cmp_decimal_vs_f64, cmp_decimal128_exact, timestamp_to_nanos,
};

use super::super::EngineError;
use super::super::budget::BudgetPool;
use super::super::eval_ops::cmp_scalars;
use super::super::filter::eval_expr_arena;
use super::super::pipeline::BatchSink;
use super::super::row_store::{RowBlockStore, RowId, RowLayout};
use super::super::sort::col_row_is_null;
use super::super::unwrap_dict_type;
use super::super::window::shift_nanos_by_interval;
use super::probe::{build_mark_column, eval_residual_3vl};
use super::table::{JoinHashTable, row_may_match_3vl};

struct StreamCursor<'a> {
    batches: &'a [VectorBatch<'a>],
    b_idx: usize,
    r_idx: usize,
}

impl<'a> StreamCursor<'a> {
    fn new(batches: &'a [VectorBatch<'a>]) -> Self {
        let mut c = Self {
            batches,
            b_idx: 0,
            r_idx: 0,
        };
        c.skip_empty();
        c
    }

    fn skip_empty(&mut self) {
        while self.b_idx < self.batches.len() && self.r_idx >= self.batches[self.b_idx].len() {
            self.b_idx += 1;
            self.r_idx = 0;
        }
    }

    #[inline]
    fn current(&self) -> Option<(&'a VectorBatch<'a>, usize)> {
        let b = self.batches.get(self.b_idx)?;
        Some((
            b,
            b.sel
                .as_ref()
                .map_or(self.r_idx, |s| s[self.r_idx] as usize),
        ))
    }

    #[inline]
    fn advance(&mut self) {
        self.r_idx += 1;
        self.skip_empty();
    }
}

fn cmp_join_keys(
    lb: &VectorBatch<'_>,
    lp: usize,
    rb: &VectorBatch<'_>,
    rp: usize,
    spec: &JoinSpec,
    cmp_mode: CmpMode,
) -> Ordering {
    let asc = SortKey::asc(0);
    for (&lc, &rc) in spec.left_keys.iter().zip(&spec.right_keys) {
        let ord = cmp_scalars(
            &lb.columns[lc].slice_row_typed_scalar(lp),
            &rb.columns[rc].slice_row_typed_scalar(rp),
            &asc,
            cmp_mode,
        );
        if ord != Ordering::Equal {
            return ord;
        }
    }
    Ordering::Equal
}

#[inline]
fn has_disqualifying_null(
    b: &VectorBatch<'_>,
    phys: usize,
    keys: &[usize],
    spec: &JoinSpec,
) -> bool {
    keys.iter()
        .enumerate()
        .any(|(i, &c)| !spec.key_null_eq(i) && col_row_is_null(&b.columns[c], phys))
}

fn gather_store_pair(
    l_store: &RowBlockStore,
    l_ids: &[Option<RowId>],
    r_store: &RowBlockStore,
    r_ids: &[Option<RowId>],
    seq: u64,
) -> Result<OwnedBatch, EngineError> {
    let mut left_b = l_store.gather_optional_to_batch(l_ids, seq, None)?;
    left_b
        .columns
        .extend(r_store.gather_optional_to_batch(r_ids, seq, None)?.columns);
    left_b.raw_len = l_ids.len();
    left_b.sel = None;
    left_b.batch_seq = seq;
    Ok(left_b)
}

struct MergeOut {
    kind: JoinKind,
    l_store: RowBlockStore,
    r_store: RowBlockStore,
    l_ids: Vec<Option<RowId>>,
    r_ids: Vec<Option<RowId>>,
    marks: Vec<Option<bool>>,
    seq: u64,
}

impl MergeOut {
    fn new(kind: JoinKind, flat_left: &[LogicalType], flat_right: &[LogicalType]) -> Self {
        Self {
            kind,
            l_store: RowBlockStore::new(RowLayout::new(flat_left)),
            r_store: RowBlockStore::new(RowLayout::new(flat_right)),
            l_ids: Vec::with_capacity(BATCH_SIZE),
            r_ids: Vec::with_capacity(BATCH_SIZE),
            marks: Vec::with_capacity(BATCH_SIZE),
            seq: 0,
        }
    }

    fn push_ids(
        &mut self,
        lid: Option<RowId>,
        rid: Option<RowId>,
        mark: Option<bool>,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.l_ids.push(lid);
        self.r_ids.push(rid);
        if self.kind == JoinKind::Mark {
            self.marks.push(mark);
        }
        if self.l_ids.len() >= BATCH_SIZE {
            self.flush(sink)?;
        }
        Ok(())
    }

    fn push_left_only(
        &mut self,
        b: &VectorBatch<'_>,
        phys: usize,
        mark: Option<bool>,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        let lid = self.l_store.append_row(b, phys)?;
        self.push_ids(Some(lid), None, mark, sink)
    }

    fn push_right_only(
        &mut self,
        b: &VectorBatch<'_>,
        phys: usize,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        let rid = self.r_store.append_row(b, phys)?;
        self.push_ids(None, Some(rid), None, sink)
    }

    fn push_pair(
        &mut self,
        lb: &VectorBatch<'_>,
        lp: usize,
        rb: &VectorBatch<'_>,
        rp: usize,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        let lid = self.l_store.append_row(lb, lp)?;
        let rid = self.r_store.append_row(rb, rp)?;
        self.push_ids(Some(lid), Some(rid), None, sink)
    }

    fn flush(&mut self, sink: &mut dyn BatchSink) -> Result<(), EngineError> {
        if self.l_ids.is_empty() {
            return Ok(());
        }
        let batch = match self.kind {
            JoinKind::Semi | JoinKind::Anti => {
                let ids: Vec<RowId> = self.l_ids.iter().map(|o| o.unwrap()).collect();
                self.l_store.gather_to_batch(&ids, self.seq, None)?
            }
            JoinKind::Mark => {
                let ids: Vec<RowId> = self.l_ids.iter().map(|o| o.unwrap()).collect();
                let mut b = self.l_store.gather_to_batch(&ids, self.seq, None)?;
                b.columns.push(build_mark_column(&self.marks));
                b
            }
            _ => gather_store_pair(
                &self.l_store,
                &self.l_ids,
                &self.r_store,
                &self.r_ids,
                self.seq,
            )?,
        };
        self.seq += 1;
        sink.push_batch(batch)?;
        self.l_store.clear();
        self.r_store.clear();
        self.l_ids.clear();
        self.r_ids.clear();
        self.marks.clear();
        Ok(())
    }
}

fn collect_equal_group(
    cur: &mut StreamCursor<'_>,
    store: &mut RowBlockStore,
    keys: &[usize],
    spec: &JoinSpec,
    dedup: bool,
) -> Result<OwnedBatch, EngineError> {
    store.clear();
    let (b0, p0) = cur.current().unwrap();
    let first = store.append_row(b0, p0)?;
    cur.advance();
    let delim_null_eq = matches!(spec.kind, JoinKind::LeftDelim | JoinKind::RightDelim);
    while let Some((nb, np)) = cur.current() {
        if !has_disqualifying_null(nb, np, keys, spec)
            && store.eq_row_vs_batch_mapped(first, nb, np, keys, keys, &spec.null_eq, delim_null_eq)
        {
            if !dedup {
                let _ = store.append_row(nb, np)?;
            }
            cur.advance();
        } else {
            break;
        }
    }
    let ids: Vec<RowId> = (0..store.len() as u32).map(RowId).collect();
    store.gather_to_batch(&ids, 0, None)
}

fn batch_rows_may_match_3vl(
    lb: &VectorBatch<'_>,
    lp: usize,
    rb: &VectorBatch<'_>,
    rp: usize,
    spec: &JoinSpec,
    cmp_mode: CmpMode,
) -> bool {
    let asc = SortKey::asc(0);
    for (ki, (&lc, &rc)) in spec.left_keys.iter().zip(&spec.right_keys).enumerate() {
        let (ln, rn) = (
            col_row_is_null(&lb.columns[lc], lp),
            col_row_is_null(&rb.columns[rc], rp),
        );
        if ln || rn {
            if spec.key_null_eq(ki) && (ln != rn) {
                return false;
            }
            continue;
        }
        if cmp_scalars(
            &lb.columns[lc].slice_row_typed_scalar(lp),
            &rb.columns[rc].slice_row_typed_scalar(rp),
            &asc,
            cmp_mode,
        ) != Ordering::Equal
        {
            return false;
        }
    }
    true
}

struct MarkRightInfo<'a> {
    right_batches: &'a [VectorBatch<'a>],
    right_non_empty: bool,
    right_has_null: bool,
    right_null_store: RowBlockStore,
    right_all_store: Option<RowBlockStore>,
}

impl<'a> MarkRightInfo<'a> {
    fn build(
        right_batches: &'a [VectorBatch<'a>],
        flat_right: &[LogicalType],
        spec: &JoinSpec,
    ) -> Result<Self, EngineError> {
        let right_non_empty = right_batches.iter().any(|b| !b.is_empty());
        let mut right_has_null = false;
        let need_detail = spec.left_keys.len() > 1 || spec.has_residual();
        let mut right_null_store = RowBlockStore::new(RowLayout::new(flat_right));
        let mut right_all_store = (spec.has_residual() && right_non_empty)
            .then(|| RowBlockStore::new(RowLayout::new(flat_right)));

        for rb in right_batches {
            let sel = rb.sel.as_deref();
            for i in 0..rb.len() {
                let rp = sel.map_or(i, |s| s[i] as usize);
                if let Some(all_s) = right_all_store.as_mut() {
                    let _ = all_s.append_row(rb, rp)?;
                }
                if has_disqualifying_null(rb, rp, &spec.right_keys, spec) {
                    right_has_null = true;
                    if need_detail {
                        let _ = right_null_store.append_row(rb, rp)?;
                    }
                }
            }
        }
        Ok(Self {
            right_batches,
            right_non_empty,
            right_has_null,
            right_null_store,
            right_all_store,
        })
    }

    fn eval_unmatched_mark(
        &self,
        lb: &VectorBatch<'_>,
        lp: usize,
        l_null: bool,
        saw_null_res: bool,
        spec: &JoinSpec,
        cmp_mode: CmpMode,
    ) -> Result<Option<bool>, EngineError> {
        if saw_null_res {
            return Ok(None);
        }
        if !self.right_non_empty {
            return Ok(Some(false));
        }
        if spec.left_keys.len() == 1 && !spec.has_residual() {
            if !spec.key_null_eq(0) && (l_null || self.right_has_null) {
                return Ok(None);
            }
            return Ok(Some(false));
        }
        let check_store = |store: &RowBlockStore| -> Result<bool, EngineError> {
            if store.is_empty() {
                return Ok(false);
            }
            let mut cands = Vec::new();
            for r in 0..store.len() {
                let rid = RowId(r as u32);
                if row_may_match_3vl(store, rid, lb, lp, spec) {
                    if !spec.has_residual() {
                        return Ok(true);
                    }
                    cands.push(rid);
                }
            }
            JoinHashTable::any_cand_residual_not_false(store, lb, lp, &cands, spec, None)
        };

        let unknown = if l_null {
            if let Some(all_s) = &self.right_all_store {
                check_store(all_s)?
            } else {
                let mut found = false;
                'scan: for rb in self.right_batches {
                    let sel = rb.sel.as_deref();
                    for i in 0..rb.len() {
                        let rp = sel.map_or(i, |s| s[i] as usize);
                        if batch_rows_may_match_3vl(lb, lp, rb, rp, spec, cmp_mode) {
                            found = true;
                            break 'scan;
                        }
                    }
                }
                found
            }
        } else {
            check_store(&self.right_null_store)?
        };
        Ok(if unknown { None } else { Some(false) })
    }
}

/// Executes a streaming sort-merge join over pre-sorted `left_batches` and `right_batches`
/// (sorted ascending, nulls last on `left_keys` / `right_keys`), streaming output into `sink`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_sort_merge_join(
    left_batches: &[VectorBatch<'_>],
    left_schema: &[LogicalType],
    right_batches: &[VectorBatch<'_>],
    right_schema: &[LogicalType],
    spec: &JoinSpec,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let flat_left: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
    let flat_right: Vec<LogicalType> = right_schema.iter().map(unwrap_dict_type).collect();
    let (cmp_mode, kind) = (spec.dialect.cmp_mode(), spec.kind);
    let preserve_left = matches!(kind, JoinKind::Left | JoinKind::Full | JoinKind::Single);
    let preserve_right = matches!(kind, JoinKind::Right | JoinKind::Full);
    let emit_unmatched_left = preserve_left || matches!(kind, JoinKind::Anti | JoinKind::Mark);
    let mark_info = (kind == JoinKind::Mark)
        .then(|| MarkRightInfo::build(right_batches, &flat_right, spec))
        .transpose()?;

    let (mut l_cur, mut r_cur) = (
        StreamCursor::new(left_batches),
        StreamCursor::new(right_batches),
    );
    let mut out = MergeOut::new(kind, &flat_left, &flat_right);
    let mut l_grp = RowBlockStore::new(RowLayout::new(&flat_left));
    let mut r_grp = RowBlockStore::new(RowLayout::new(&flat_right));

    let emit_unmatched_l = |out: &mut MergeOut,
                            lb: &VectorBatch<'_>,
                            lp: usize,
                            l_null: bool,
                            sink: &mut dyn BatchSink|
     -> Result<(), EngineError> {
        if !emit_unmatched_left {
            return Ok(());
        }
        let mark = match &mark_info {
            Some(mi) => mi.eval_unmatched_mark(lb, lp, l_null, false, spec, cmp_mode)?,
            None => None,
        };
        out.push_left_only(lb, lp, mark, sink)
    };

    while let (Some((lb, lp)), Some((rb, rp))) = (l_cur.current(), r_cur.current()) {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if has_disqualifying_null(lb, lp, &spec.left_keys, spec) {
            emit_unmatched_l(&mut out, lb, lp, true, sink)?;
            l_cur.advance();
            continue;
        }
        if has_disqualifying_null(rb, rp, &spec.right_keys, spec) {
            if preserve_right {
                out.push_right_only(rb, rp, sink)?;
            }
            r_cur.advance();
            continue;
        }

        match cmp_join_keys(lb, lp, rb, rp, spec, cmp_mode) {
            Ordering::Less => {
                emit_unmatched_l(&mut out, lb, lp, false, sink)?;
                l_cur.advance();
            }
            Ordering::Greater => {
                if preserve_right {
                    out.push_right_only(rb, rp, sink)?;
                }
                r_cur.advance();
            }
            Ordering::Equal => {
                let l_batch = collect_equal_group(
                    &mut l_cur,
                    &mut l_grp,
                    &spec.left_keys,
                    spec,
                    kind == JoinKind::LeftDelim,
                )?;
                let r_batch = collect_equal_group(
                    &mut r_cur,
                    &mut r_grp,
                    &spec.right_keys,
                    spec,
                    kind == JoinKind::RightDelim,
                )?;
                let (nl, nr) = (l_grp.len(), r_grp.len());
                let mut r_matched = vec![false; nr];

                for li in 0..nl {
                    let mut matches = Vec::new();
                    let mut saw_null_res = false;
                    if !spec.has_residual() {
                        matches.extend(0..nr);
                    } else {
                        let l_rep = vec![Some(RowId(li as u32)); nr];
                        let r_all: Vec<Option<RowId>> =
                            (0..nr as u32).map(|x| Some(RowId(x))).collect();
                        let comb = gather_store_pair(&l_grp, &l_rep, &r_grp, &r_all, 0)?;
                        for (ri, flag) in eval_residual_3vl(&comb, spec)?.into_iter().enumerate() {
                            match flag {
                                Some(true) => matches.push(ri),
                                None => saw_null_res = true,
                                Some(false) => {}
                            }
                        }
                    }

                    match kind {
                        JoinKind::Semi => {
                            if !matches.is_empty() {
                                out.push_left_only(&l_batch, li, None, sink)?;
                            }
                        }
                        JoinKind::Anti => {
                            if matches.is_empty() {
                                out.push_left_only(&l_batch, li, None, sink)?;
                            }
                        }
                        JoinKind::Mark => {
                            let m = if !matches.is_empty() {
                                Some(true)
                            } else if let Some(mi) = &mark_info {
                                mi.eval_unmatched_mark(
                                    &l_batch,
                                    li,
                                    false,
                                    saw_null_res,
                                    spec,
                                    cmp_mode,
                                )?
                            } else if saw_null_res {
                                None
                            } else {
                                Some(false)
                            };
                            out.push_left_only(&l_batch, li, m, sink)?;
                        }
                        JoinKind::Single => {
                            if matches.len() > 1 {
                                return Err(EngineError::CardinalityViolation(
                                    "single join matched more than one build row",
                                ));
                            }
                            if let Some(&ri) = matches.first() {
                                out.push_pair(&l_batch, li, &r_batch, ri, sink)?;
                            } else {
                                out.push_left_only(&l_batch, li, None, sink)?;
                            }
                        }
                        _ => {
                            if matches.is_empty() {
                                if preserve_left {
                                    out.push_left_only(&l_batch, li, None, sink)?;
                                }
                            } else {
                                for &ri in &matches {
                                    r_matched[ri] = true;
                                    out.push_pair(&l_batch, li, &r_batch, ri, sink)?;
                                }
                            }
                        }
                    }
                }
                if preserve_right {
                    for (ri, &m) in r_matched.iter().enumerate() {
                        if !m {
                            out.push_right_only(&r_batch, ri, sink)?;
                        }
                    }
                }
            }
        }
    }

    while let Some((lb, lp)) = l_cur.current() {
        let l_null = has_disqualifying_null(lb, lp, &spec.left_keys, spec);
        emit_unmatched_l(&mut out, lb, lp, l_null, sink)?;
        l_cur.advance();
    }
    if preserve_right {
        while let Some((rb, rp)) = r_cur.current() {
            out.push_right_only(rb, rp, sink)?;
            r_cur.advance();
        }
    }
    out.flush(sink)
}

// ---------------------------------------------------------------------------
// ASOF & Range / Inequality merge joins (`O(N+M)` forward scan + min-heap)
// ---------------------------------------------------------------------------

const NANOS_PER_DAY: i128 = 86_400_000_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OrderKeyCategory {
    Numeric,
    Temporal,
    Utf8,
}

#[derive(Debug, Clone)]
enum OrderKey {
    /// Exact integer (`Int32`, `Int64`, `UInt64`, `Int128`).
    Int(i128),
    /// Exact decimal (`value`, `scale`).
    Dec(i128, i8),
    /// Finite or infinite non-`NaN` floating-point key.
    Float(f64),
    /// `Date32` (days or nanos when normalized with `Timestamp64` / `Interval`)
    /// or `Timestamp64` normalized to nanoseconds.
    Temporal(i128),
    /// UTF-8 string key.
    Utf8(alloc::string::String),
}

impl OrderKey {
    #[inline]
    const fn category(&self) -> OrderKeyCategory {
        match self {
            Self::Int(_) | Self::Dec(_, _) | Self::Float(_) => OrderKeyCategory::Numeric,
            Self::Temporal(_) => OrderKeyCategory::Temporal,
            Self::Utf8(_) => OrderKeyCategory::Utf8,
        }
    }

    #[inline]
    const fn category_rank(&self) -> u8 {
        match self.category() {
            OrderKeyCategory::Numeric => 0,
            OrderKeyCategory::Temporal => 1,
            OrderKeyCategory::Utf8 => 2,
        }
    }
}

fn cmp_order_key(a: &OrderKey, b: &OrderKey) -> Ordering {
    match (a, b) {
        (OrderKey::Int(x), OrderKey::Int(y)) => x.cmp(y),
        (OrderKey::Dec(x, sx), OrderKey::Dec(y, sy)) => cmp_decimal128_exact(*x, *sx, *y, *sy),
        (OrderKey::Int(x), OrderKey::Dec(y, sy)) => cmp_decimal128_exact(*x, 0, *y, *sy),
        (OrderKey::Dec(x, sx), OrderKey::Int(y)) => cmp_decimal128_exact(*x, *sx, *y, 0),
        (OrderKey::Float(x), OrderKey::Float(y)) => x.partial_cmp(y).unwrap_or(Ordering::Equal),
        (OrderKey::Int(x), OrderKey::Float(y)) => {
            cmp_decimal_vs_f64(*x, 0, *y).unwrap_or(Ordering::Equal)
        }
        (OrderKey::Float(x), OrderKey::Int(y)) => cmp_decimal_vs_f64(*y, 0, *x)
            .unwrap_or(Ordering::Equal)
            .reverse(),
        (OrderKey::Dec(x, sx), OrderKey::Float(y)) => {
            cmp_decimal_vs_f64(*x, *sx, *y).unwrap_or(Ordering::Equal)
        }
        (OrderKey::Float(x), OrderKey::Dec(y, sy)) => cmp_decimal_vs_f64(*y, *sy, *x)
            .unwrap_or(Ordering::Equal)
            .reverse(),
        (OrderKey::Temporal(x), OrderKey::Temporal(y)) => x.cmp(y),
        (OrderKey::Utf8(x), OrderKey::Utf8(y)) => x.cmp(y),
        _ => {
            debug_assert!(
                false,
                "cmp_order_key called on mismatched OrderKey categories: {a:?} vs {b:?}"
            );
            a.category_rank().cmp(&b.category_rank())
        }
    }
}

/// Extracts an `OrderKey` (plus optional `Timestamp64` timezone ID), returning `None` for `NULL`,
/// `Absent`, and **`NaN`** (explicitly excluded so `f64_to_sortable_u64`'s `NaN < -inf` ordering
/// can never corrupt `ASOF` or range comparisons).
fn extract_order_key(
    col: &ColumnVector<'_>,
    phys: usize,
    date_as_nanos: bool,
) -> Result<(Option<OrderKey>, Option<u16>, usize), EngineError> {
    let val = col.slice_row_typed_scalar(phys);
    let out = match val {
        ScalarValue::Null | ScalarValue::Absent => (None, None, 0),
        ScalarValue::Int32(v) => (Some(OrderKey::Int(i128::from(v))), None, 0),
        ScalarValue::Int64(v) => (Some(OrderKey::Int(i128::from(v))), None, 0),
        ScalarValue::UInt64(v) => (Some(OrderKey::Int(i128::from(v))), None, 0),
        ScalarValue::Int128(v) => (Some(OrderKey::Int(v)), None, 0),
        ScalarValue::Decimal128 { value, scale, .. } => {
            (Some(OrderKey::Dec(value, scale)), None, 0)
        }
        ScalarValue::Float64(f) => {
            if f.is_nan() {
                (None, None, 0)
            } else {
                (Some(OrderKey::Float(f)), None, 0)
            }
        }
        ScalarValue::Date32(d) => {
            let v = if date_as_nanos {
                i128::from(d).saturating_mul(NANOS_PER_DAY)
            } else {
                i128::from(d)
            };
            (Some(OrderKey::Temporal(v)), None, 0)
        }
        ScalarValue::Timestamp64 { ticks, unit, tz_id } => (
            Some(OrderKey::Temporal(timestamp_to_nanos(ticks, unit))),
            Some(tz_id),
            0,
        ),
        ScalarValue::Utf8(s) => {
            let cap = s.len();
            (Some(OrderKey::Utf8(s)), None, cap)
        }
        _ => {
            return Err(EngineError::InvalidPlan(
                "ASOF/range join key type is not orderable",
            ));
        }
    };
    Ok(out)
}

fn validate_asof_tolerance(tol: Option<AsofTolerance>) -> Result<(), EngineError> {
    match tol {
        None => Ok(()),
        Some(AsofTolerance::Int(v)) if v < 0 => Err(EngineError::InvalidPlan(
            "ASOF tolerance must be non-negative",
        )),
        Some(AsofTolerance::Float(v)) if v.is_nan() || v.is_infinite() || v < 0.0 => Err(
            EngineError::InvalidPlan("ASOF tolerance must be finite and non-negative"),
        ),
        Some(AsofTolerance::Interval(iv)) if iv.months < 0 || iv.days < 0 || iv.nanos < 0 => Err(
            EngineError::InvalidPlan("ASOF tolerance interval must be non-negative"),
        ),
        _ => Ok(()),
    }
}

fn validate_asof_tolerance_category(
    tol: Option<AsofTolerance>,
    cat: Option<OrderKeyCategory>,
) -> Result<(), EngineError> {
    match (tol, cat) {
        (Some(AsofTolerance::Interval(_)), Some(c)) if c != OrderKeyCategory::Temporal => {
            Err(EngineError::InvalidPlan(
                "ASOF interval tolerance requires Date32 or Timestamp64 columns",
            ))
        }
        (Some(AsofTolerance::Int(_) | AsofTolerance::Float(_)), Some(OrderKeyCategory::Utf8)) => {
            Err(EngineError::InvalidPlan(
                "ASOF numeric tolerance is not supported on Utf8 columns",
            ))
        }
        _ => Ok(()),
    }
}

/// Validates static logical types of ordering columns for `ASOF` and range joins.
///
/// Returns `(static_category, static_tz_id)`. `LogicalType::Variant` and `LogicalType::Null`
/// defer category resolution to runtime extracted key checking.
fn validate_order_key_types(
    tys: &[&LogicalType],
) -> Result<(Option<OrderKeyCategory>, Option<u16>), EngineError> {
    let mut cat: Option<OrderKeyCategory> = None;
    let mut tz: Option<u16> = None;
    for ty in tys {
        let u = unwrap_dict_type(ty);
        let c = match u {
            LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Float64
            | LogicalType::Decimal { .. } => Some(OrderKeyCategory::Numeric),
            LogicalType::Date32 => Some(OrderKeyCategory::Temporal),
            LogicalType::Timestamp64 { tz_id, .. } => {
                if let Some(prev_tz) = tz
                    && prev_tz != tz_id
                {
                    return Err(EngineError::InvalidPlan(
                        "ASOF/range join timestamp timezone mismatch",
                    ));
                }
                tz = Some(tz_id);
                Some(OrderKeyCategory::Temporal)
            }
            LogicalType::Utf8 => Some(OrderKeyCategory::Utf8),
            LogicalType::Variant | LogicalType::Null => None,
            _ => {
                return Err(EngineError::InvalidPlan(
                    "ASOF/range join key type is not orderable",
                ));
            }
        };
        if let Some(cur) = c {
            if let Some(prev) = cat
                && prev != cur
            {
                return Err(EngineError::InvalidPlan(
                    "ASOF/range join ordering columns must share a compatible type category",
                ));
            }
            cat = Some(cur);
        }
    }
    Ok((cat, tz))
}

#[inline]
fn is_timestamp_type(ty: &LogicalType) -> bool {
    matches!(unwrap_dict_type(ty), LogicalType::Timestamp64 { .. })
}

#[inline]
fn is_variant_type(ty: &LogicalType) -> bool {
    matches!(unwrap_dict_type(ty), LogicalType::Variant)
}

#[inline]
fn key_to_f64(k: &OrderKey) -> Option<f64> {
    match k {
        OrderKey::Int(v) | OrderKey::Temporal(v) => Some(*v as f64),
        OrderKey::Float(f) => Some(*f),
        OrderKey::Dec(v, s) => {
            if *s == 0 {
                Some(*v as f64)
            } else {
                let p = libm::pow(10.0, f64::from(s.unsigned_abs()));
                if *s > 0 {
                    Some((*v as f64) / p)
                } else {
                    Some((*v as f64) * p)
                }
            }
        }
        OrderKey::Utf8(_) => None,
    }
}

/// Checks `hi - lo <= tol` assuming `hi >= lo` (both non-`NULL` and non-`NaN`).
fn within_asof_tolerance(hi: &OrderKey, lo: &OrderKey, tol: Option<AsofTolerance>) -> bool {
    let Some(tol) = tol else {
        return true;
    };
    match tol {
        AsofTolerance::Int(max_diff) => match (hi, lo) {
            (OrderKey::Int(h), OrderKey::Int(l))
            | (OrderKey::Temporal(h), OrderKey::Temporal(l)) => {
                h.checked_sub(*l).is_some_and(|d| d <= max_diff)
            }
            (OrderKey::Dec(h, sh), OrderKey::Dec(l, sl)) if sh == sl => h
                .checked_sub(*l)
                .is_some_and(|d| cmp_decimal128_exact(d, *sh, max_diff, 0) != Ordering::Greater),
            _ => match (key_to_f64(hi), key_to_f64(lo)) {
                (Some(h), Some(l)) => {
                    let d = h - l;
                    !d.is_nan() && d <= (max_diff as f64)
                }
                _ => false,
            },
        },
        AsofTolerance::Float(max_diff) => match (key_to_f64(hi), key_to_f64(lo)) {
            (Some(h), Some(l)) => {
                let d = h - l;
                !d.is_nan() && d <= max_diff
            }
            _ => false,
        },
        AsofTolerance::Interval(iv) => match (hi, lo) {
            (OrderKey::Temporal(h), OrderKey::Temporal(l)) => {
                *h <= shift_nanos_by_interval(*l, iv, true)
            }
            _ => false,
        },
    }
}

fn load_store(
    batches: &[OwnedBatch],
    schema: &[LogicalType],
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<RowBlockStore, EngineError> {
    let refs: Vec<&VectorBatch<'_>> = batches.iter().collect();
    RowBlockStore::from_batches_parallel(
        RowLayout::new(schema),
        &refs,
        Some(exec),
        Some(cancel),
        |_| Ok(()),
    )
}

fn extract_store_order_keys(
    store: &RowBlockStore,
    col_idx: usize,
    date_as_nanos: bool,
    expected_cat: &mut Option<OrderKeyCategory>,
    expected_tz: &mut Option<u16>,
    cancel: &dyn CancelToken,
) -> Result<(Vec<Option<OrderKey>>, usize), EngineError> {
    let n = store.len();
    let mut keys = Vec::with_capacity(n);
    let mut heap = 0usize;
    let mut start = 0usize;
    while start < n {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let end = (start + BATCH_SIZE).min(n);
        let ids: Vec<RowId> = (start as u32..end as u32).map(RowId).collect();
        let b = store.gather_to_batch(&ids, 0, None)?;
        let col = &b.columns[col_idx];
        for r in 0..b.len() {
            let (k, tz_opt, h) = extract_order_key(col, r, date_as_nanos)?;
            if let Some(ref ok) = k {
                let cat = ok.category();
                if let Some(prev) = *expected_cat {
                    if prev != cat {
                        return Err(EngineError::InvalidPlan(
                            "ASOF/range join ordering columns have incompatible runtime types",
                        ));
                    }
                } else {
                    *expected_cat = Some(cat);
                }
            }
            if let Some(tz) = tz_opt {
                if let Some(prev_tz) = *expected_tz {
                    if prev_tz != tz {
                        return Err(EngineError::InvalidPlan(
                            "ASOF/range join timestamp timezone mismatch",
                        ));
                    }
                } else {
                    *expected_tz = Some(tz);
                }
            }
            heap = heap.saturating_add(h);
            keys.push(k);
        }
        start = end;
    }
    Ok((keys, heap))
}

fn extract_store_eq_disqualifying_null(
    store: &RowBlockStore,
    keys: &[usize],
    spec: &JoinSpec,
    cancel: &dyn CancelToken,
) -> Result<Vec<bool>, EngineError> {
    let n = store.len();
    if keys.is_empty() || (0..keys.len()).all(|i| spec.key_null_eq(i)) {
        return Ok(vec![false; n]);
    }
    let mut bad = Vec::with_capacity(n);
    let mut start = 0usize;
    while start < n {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let end = (start + BATCH_SIZE).min(n);
        let ids: Vec<RowId> = (start as u32..end as u32).map(RowId).collect();
        let b = store.gather_to_batch(&ids, 0, None)?;
        for r in 0..b.len() {
            bad.push(has_disqualifying_null(&b, r, keys, spec));
        }
        start = end;
    }
    Ok(bad)
}

fn extract_store_left_gate(
    store: &RowBlockStore,
    spec: &JoinSpec,
    cancel: &dyn CancelToken,
) -> Result<Option<Vec<bool>>, EngineError> {
    let Some((arena, rid)) = &spec.residual else {
        return Ok(None);
    };
    let n = store.len();
    let mut gate = Vec::with_capacity(n);
    let mut start = 0usize;
    while start < n {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let end = (start + BATCH_SIZE).min(n);
        let ids: Vec<RowId> = (start as u32..end as u32).map(RowId).collect();
        let b = store.gather_to_batch(&ids, 0, None)?;
        let flags = eval_expr_arena(&b, arena, *rid, spec.dialect)?;
        for r in 0..b.len() {
            gate.push(matches!(flags.slice_row_scalar(r), ScalarValue::Bool(true)));
        }
        start = end;
    }
    Ok(Some(gate))
}

/// Pre-extracts flattened equality-key scalar tuples for fast, allocation-light sorting and group
/// partitioning (zero per-comparison `gather_to_batch` calls).
fn extract_eq_key_table(
    store: &RowBlockStore,
    cols: &[usize],
    cancel: &dyn CancelToken,
) -> Result<(Vec<Vec<ScalarValue>>, usize), EngineError> {
    if cols.is_empty() {
        return Ok((Vec::new(), 0));
    }
    let n = store.len();
    let mut rows = Vec::with_capacity(n);
    let mut bytes = 0usize;
    let mut start = 0usize;
    while start < n {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let end = (start + BATCH_SIZE).min(n);
        let ids: Vec<RowId> = (start as u32..end as u32).map(RowId).collect();
        let b = store.gather_to_batch(&ids, 0, None)?;
        for r in 0..b.len() {
            let mut k = Vec::with_capacity(cols.len());
            for &c in cols {
                let sv = b.columns[c].slice_row_typed_scalar(r);
                bytes = bytes.saturating_add(core::mem::size_of::<ScalarValue>());
                if let ScalarValue::Utf8(ref s) = sv {
                    bytes = bytes.saturating_add(s.len());
                } else if let ScalarValue::Binary(ref bb) = sv {
                    bytes = bytes.saturating_add(bb.len());
                }
                k.push(sv);
            }
            rows.push(k);
        }
        start = end;
    }
    Ok((rows, bytes))
}

#[inline]
fn cmp_eq_key_slices(a: &[ScalarValue], b: &[ScalarValue], cmp_mode: CmpMode) -> Ordering {
    let asc = SortKey::asc(0);
    for (av, bv) in a.iter().zip(b) {
        let ord = match (av.is_null_or_absent(), bv.is_null_or_absent()) {
            (true, true) => Ordering::Equal,
            (true, false) => Ordering::Greater,
            (false, true) => Ordering::Less,
            _ => cmp_scalars(av, bv, &asc, cmp_mode),
        };
        if ord != Ordering::Equal {
            return ord;
        }
    }
    Ordering::Equal
}

struct PairFlusher<'a> {
    l_store: &'a RowBlockStore,
    r_store: &'a RowBlockStore,
    l_ids: Vec<Option<RowId>>,
    r_ids: Vec<Option<RowId>>,
    seq: u64,
    acct: Option<Arc<dyn BudgetAccount>>,
}

impl<'a> PairFlusher<'a> {
    fn new(
        l_store: &'a RowBlockStore,
        r_store: &'a RowBlockStore,
        acct: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        Self {
            l_store,
            r_store,
            l_ids: Vec::with_capacity(BATCH_SIZE),
            r_ids: Vec::with_capacity(BATCH_SIZE),
            seq: 0,
            acct,
        }
    }

    #[inline]
    fn push(
        &mut self,
        lid: Option<RowId>,
        rid: Option<RowId>,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.l_ids.push(lid);
        self.r_ids.push(rid);
        if self.l_ids.len() >= BATCH_SIZE {
            self.flush(sink)?;
        }
        Ok(())
    }

    fn flush(&mut self, sink: &mut dyn BatchSink) -> Result<(), EngineError> {
        if self.l_ids.is_empty() {
            return Ok(());
        }
        let mut lb =
            self.l_store
                .gather_optional_to_batch(&self.l_ids, self.seq, self.acct.as_ref())?;
        let rb =
            self.r_store
                .gather_optional_to_batch(&self.r_ids, self.seq, self.acct.as_ref())?;
        lb.columns.extend(rb.columns);
        lb.raw_len = self.l_ids.len();
        lb.sel = None;
        lb.batch_seq = self.seq;
        self.seq += 1;
        sink.push_batch(lb)?;
        self.l_ids.clear();
        self.r_ids.clear();
        Ok(())
    }
}

/// Executes an `ASOF [INNER | LEFT] JOIN` using a forward `O(N + M)` / `O(1)` extra-memory
/// two-pointer scan per equality-key group across all four comparators (`>=`, `>`, `<=`, `<`).
///
/// Explicitly skips `NULL` and `NaN` ordering keys on both sides and breaks ties deterministically
/// on duplicate right timestamps using input row ordinal (stable sort).
#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_asof_merge_join(
    left_batches: &[OwnedBatch],
    left_schema: &[LogicalType],
    right_batches: &[OwnedBatch],
    right_schema: &[LogicalType],
    spec: &JoinSpec,
    budget: &BudgetPool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    let Some(asof) = spec.asof else {
        return Err(EngineError::InvalidPlan("ASOF JOIN missing AsofSpec"));
    };
    if !matches!(spec.kind, JoinKind::AsofInner | JoinKind::AsofLeft) {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN requires AsofInner or AsofLeft kind",
        ));
    }
    if spec.left_keys.len() != spec.right_keys.len() {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN equality keys must have matching arity",
        ));
    }
    if spec.left_keys.iter().any(|&c| c >= left_schema.len())
        || spec.right_keys.iter().any(|&c| c >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN equality key column out of bounds",
        ));
    }
    if asof.left_col >= left_schema.len() || asof.right_col >= right_schema.len() {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN ordering column out of bounds",
        ));
    }
    let (mut runtime_cat, mut runtime_tz) =
        validate_order_key_types(&[&left_schema[asof.left_col], &right_schema[asof.right_col]])?;
    validate_asof_tolerance(asof.tolerance)?;
    validate_asof_tolerance_category(asof.tolerance, runtime_cat)?;

    let flat_left: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
    let flat_right: Vec<LogicalType> = right_schema.iter().map(unwrap_dict_type).collect();
    let l_store = load_store(left_batches, &flat_left, exec, cancel)?;
    let r_store = load_store(right_batches, &flat_right, exec, cancel)?;
    let preserve_left = spec.kind == JoinKind::AsofLeft;
    if l_store.is_empty() {
        return Ok(());
    }

    let date_as_nanos = is_timestamp_type(&flat_left[asof.left_col])
        || is_timestamp_type(&flat_right[asof.right_col])
        || is_variant_type(&flat_left[asof.left_col])
        || is_variant_type(&flat_right[asof.right_col])
        || matches!(asof.tolerance, Some(AsofTolerance::Interval(_)));

    let (l_keys, l_kh) = extract_store_order_keys(
        &l_store,
        asof.left_col,
        date_as_nanos,
        &mut runtime_cat,
        &mut runtime_tz,
        cancel,
    )?;
    let (r_keys, r_kh) = extract_store_order_keys(
        &r_store,
        asof.right_col,
        date_as_nanos,
        &mut runtime_cat,
        &mut runtime_tz,
        cancel,
    )?;
    validate_asof_tolerance_category(asof.tolerance, runtime_cat)?;
    let l_bad_eq = extract_store_eq_disqualifying_null(&l_store, &spec.left_keys, spec, cancel)?;
    let r_bad_eq = extract_store_eq_disqualifying_null(&r_store, &spec.right_keys, spec, cancel)?;
    let l_gate = extract_store_left_gate(&l_store, spec, cancel)?;
    let (l_eq_rows, l_eq_b) = extract_eq_key_table(&l_store, &spec.left_keys, cancel)?;
    let (r_eq_rows, r_eq_b) = extract_eq_key_table(&r_store, &spec.right_keys, cancel)?;

    let mut res = budget.register_pinned_reservation();
    let base_bytes = l_store
        .estimated_bytes()
        .saturating_add(r_store.estimated_bytes())
        .saturating_add(
            l_store
                .len()
                .saturating_add(r_store.len())
                .saturating_mul(core::mem::size_of::<Option<OrderKey>>() + 8),
        )
        .saturating_add(l_kh)
        .saturating_add(r_kh)
        .saturating_add(l_eq_b)
        .saturating_add(r_eq_b);
    res.set_usage(base_bytes)?;

    let cmp_mode = spec.dialect.cmp_mode();
    let has_eq = !spec.left_keys.is_empty();
    let mut l_order: Vec<u32> = Vec::with_capacity(l_store.len());
    let mut unmatched_left: Vec<u32> = Vec::new();
    for li in 0..l_store.len() {
        let gate_ok = l_gate.as_ref().is_none_or(|g| g[li]);
        if gate_ok && !l_bad_eq[li] && l_keys[li].is_some() {
            l_order.push(li as u32);
        } else if preserve_left {
            unmatched_left.push(li as u32);
        }
    }
    let mut r_order: Vec<u32> = (0..r_store.len() as u32)
        .filter(|&ri| !r_bad_eq[ri as usize] && r_keys[ri as usize].is_some())
        .collect();

    l_order.sort_by(|&a, &b| {
        let eq = if has_eq {
            cmp_eq_key_slices(&l_eq_rows[a as usize], &l_eq_rows[b as usize], cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| {
            cmp_order_key(
                l_keys[a as usize].as_ref().unwrap(),
                l_keys[b as usize].as_ref().unwrap(),
            )
        })
        .then_with(|| a.cmp(&b))
    });
    r_order.sort_by(|&a, &b| {
        let eq = if has_eq {
            cmp_eq_key_slices(&r_eq_rows[a as usize], &r_eq_rows[b as usize], cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| {
            cmp_order_key(
                r_keys[a as usize].as_ref().unwrap(),
                r_keys[b as usize].as_ref().unwrap(),
            )
        })
        .then_with(|| a.cmp(&b))
    });

    let acct: Option<Arc<dyn BudgetAccount>> =
        (budget.limit() >= 4096).then(|| Arc::new(budget.clone()) as Arc<dyn BudgetAccount>);
    let mut out = PairFlusher::new(&l_store, &r_store, acct);

    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_order.len() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        // Find equality-key group [li..l_end]
        let mut l_end = li + 1;
        if has_eq {
            while l_end < l_order.len()
                && cmp_eq_key_slices(
                    &l_eq_rows[l_order[li] as usize],
                    &l_eq_rows[l_order[l_end] as usize],
                    cmp_mode,
                ) == Ordering::Equal
            {
                l_end += 1;
            }
        } else {
            l_end = l_order.len();
        }

        // Advance right cursor to matching equality-key group
        let mut r_end;
        if has_eq {
            while ri < r_order.len()
                && cmp_eq_key_slices(
                    &r_eq_rows[r_order[ri] as usize],
                    &l_eq_rows[l_order[li] as usize],
                    cmp_mode,
                ) == Ordering::Less
            {
                ri += 1;
            }
            r_end = ri;
            if ri < r_order.len()
                && cmp_eq_key_slices(
                    &r_eq_rows[r_order[ri] as usize],
                    &l_eq_rows[l_order[li] as usize],
                    cmp_mode,
                ) == Ordering::Equal
            {
                while r_end < r_order.len()
                    && cmp_eq_key_slices(
                        &r_eq_rows[r_order[ri] as usize],
                        &r_eq_rows[r_order[r_end] as usize],
                        cmp_mode,
                    ) == Ordering::Equal
                {
                    r_end += 1;
                }
            }
        } else {
            r_end = r_order.len();
        }

        if ri >= r_end {
            if preserve_left {
                for &l_row in &l_order[li..l_end] {
                    out.push(Some(RowId(l_row)), None, sink)?;
                }
            }
            li = l_end;
            continue;
        }

        // Strictly forward O(N + M) / O(1)-mem two-pointer scan for all 4 comparators.
        let mut rp = ri;
        for &l_row in &l_order[li..l_end] {
            let lk = l_keys[l_row as usize].as_ref().unwrap();
            let matched = match asof.cmp {
                AsofCmp::Ge => {
                    while rp + 1 < r_end
                        && cmp_order_key(r_keys[r_order[rp + 1] as usize].as_ref().unwrap(), lk)
                            != Ordering::Greater
                    {
                        rp += 1;
                    }
                    let rk = r_keys[r_order[rp] as usize].as_ref().unwrap();
                    (cmp_order_key(rk, lk) != Ordering::Greater
                        && within_asof_tolerance(lk, rk, asof.tolerance))
                    .then_some(r_order[rp])
                }
                AsofCmp::Gt => {
                    while rp + 1 < r_end
                        && cmp_order_key(r_keys[r_order[rp + 1] as usize].as_ref().unwrap(), lk)
                            == Ordering::Less
                    {
                        rp += 1;
                    }
                    let rk = r_keys[r_order[rp] as usize].as_ref().unwrap();
                    (cmp_order_key(rk, lk) == Ordering::Less
                        && within_asof_tolerance(lk, rk, asof.tolerance))
                    .then_some(r_order[rp])
                }
                AsofCmp::Le => {
                    while rp < r_end
                        && cmp_order_key(r_keys[r_order[rp] as usize].as_ref().unwrap(), lk)
                            == Ordering::Less
                    {
                        rp += 1;
                    }
                    (rp < r_end)
                        .then(|| r_keys[r_order[rp] as usize].as_ref().unwrap())
                        .filter(|rk| within_asof_tolerance(rk, lk, asof.tolerance))
                        .map(|_| r_order[rp])
                }
                AsofCmp::Lt => {
                    while rp < r_end
                        && cmp_order_key(r_keys[r_order[rp] as usize].as_ref().unwrap(), lk)
                            != Ordering::Greater
                    {
                        rp += 1;
                    }
                    (rp < r_end)
                        .then(|| r_keys[r_order[rp] as usize].as_ref().unwrap())
                        .filter(|rk| within_asof_tolerance(rk, lk, asof.tolerance))
                        .map(|_| r_order[rp])
                }
            };
            if let Some(r_row) = matched {
                out.push(Some(RowId(l_row)), Some(RowId(r_row)), sink)?;
            } else if preserve_left {
                out.push(Some(RowId(l_row)), None, sink)?;
            }
        }
        ri = r_end;
        li = l_end;
    }

    if preserve_left {
        for l_row in unmatched_left {
            out.push(Some(RowId(l_row)), None, sink)?;
        }
    }
    out.flush(sink)?;
    drop(res);
    Ok(())
}

/// Compact binary min-heap of right row indices keyed by `hi_keys[r_idx]` (zero `String` cloning).
struct MinHeapByHi<'a> {
    data: Vec<u32>,
    hi_keys: &'a [Option<OrderKey>],
}

impl<'a> MinHeapByHi<'a> {
    fn new(hi_keys: &'a [Option<OrderKey>]) -> Self {
        Self {
            data: Vec::new(),
            hi_keys,
        }
    }

    #[inline]
    fn key(&self, idx: u32) -> &OrderKey {
        self.hi_keys[idx as usize].as_ref().unwrap()
    }

    #[inline]
    fn peek(&self) -> Option<u32> {
        self.data.first().copied()
    }

    fn push(&mut self, val: u32) {
        let mut i = self.data.len();
        self.data.push(val);
        while i > 0 {
            let p = (i - 1) / 2;
            if cmp_order_key(self.key(self.data[i]), self.key(self.data[p])) == Ordering::Less {
                self.data.swap(i, p);
                i = p;
            } else {
                break;
            }
        }
    }

    fn pop(&mut self) -> Option<u32> {
        if self.data.is_empty() {
            return None;
        }
        let top = self.data.swap_remove(0);
        let n = self.data.len();
        let mut i = 0;
        loop {
            let (l, r) = (2 * i + 1, 2 * i + 2);
            let mut sm = i;
            if l < n
                && cmp_order_key(self.key(self.data[l]), self.key(self.data[sm])) == Ordering::Less
            {
                sm = l;
            }
            if r < n
                && cmp_order_key(self.key(self.data[r]), self.key(self.data[sm])) == Ordering::Less
            {
                sm = r;
            }
            if sm == i {
                break;
            }
            self.data.swap(i, sm);
            i = sm;
        }
        Some(top)
    }
}

struct RangeEmitBuf<'a> {
    kind: JoinKind,
    l_store: &'a RowBlockStore,
    r_store: &'a RowBlockStore,
    pl: Vec<RowId>,
    pr: Vec<RowId>,
    l_hit: Vec<bool>,
    r_hit: Vec<bool>,
    seq: u64,
    acct: Option<Arc<dyn BudgetAccount>>,
    spec: &'a JoinSpec,
}

impl<'a> RangeEmitBuf<'a> {
    fn new(
        l_store: &'a RowBlockStore,
        r_store: &'a RowBlockStore,
        spec: &'a JoinSpec,
        acct: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        Self {
            kind: spec.kind,
            l_store,
            r_store,
            pl: Vec::with_capacity(BATCH_SIZE),
            pr: Vec::with_capacity(BATCH_SIZE),
            l_hit: vec![false; l_store.len()],
            r_hit: vec![false; r_store.len()],
            seq: 0,
            acct,
            spec,
        }
    }

    #[inline]
    fn emit_pairs(&self) -> bool {
        !matches!(self.kind, JoinKind::Semi | JoinKind::Anti)
    }

    fn push_pair(&mut self, li: u32, ri: u32, sink: &mut dyn BatchSink) -> Result<(), EngineError> {
        if !self.spec.has_residual() && !self.emit_pairs() {
            self.l_hit[li as usize] = true;
            self.r_hit[ri as usize] = true;
            return Ok(());
        }
        self.pl.push(RowId(li));
        self.pr.push(RowId(ri));
        if self.pl.len() >= BATCH_SIZE {
            self.flush(sink)?;
        }
        Ok(())
    }

    fn flush(&mut self, sink: &mut dyn BatchSink) -> Result<(), EngineError> {
        if self.pl.is_empty() {
            return Ok(());
        }
        let mut lb = self
            .l_store
            .gather_to_batch(&self.pl, self.seq, self.acct.as_ref())?;
        let rb = self
            .r_store
            .gather_to_batch(&self.pr, self.seq, self.acct.as_ref())?;
        lb.columns.extend(rb.columns);
        lb.raw_len = self.pl.len();
        lb.sel = None;
        lb.batch_seq = self.seq;
        self.seq += 1;

        if self.spec.has_residual() {
            let flags = eval_residual_3vl(&lb, self.spec)?;
            let mut keep = Vec::new();
            for (idx, flag) in flags.into_iter().enumerate() {
                if flag == Some(true) {
                    self.l_hit[self.pl[idx].0 as usize] = true;
                    self.r_hit[self.pr[idx].0 as usize] = true;
                    if self.emit_pairs() {
                        keep.push(idx as u32);
                    }
                }
            }
            if self.emit_pairs() && !keep.is_empty() {
                if keep.len() < lb.len() {
                    lb.sel = Some(keep);
                    lb.compact();
                }
                sink.push_batch(lb)?;
            }
        } else {
            for (&l, &r) in self.pl.iter().zip(&self.pr) {
                self.l_hit[l.0 as usize] = true;
                self.r_hit[r.0 as usize] = true;
            }
            if self.emit_pairs() {
                sink.push_batch(lb)?;
            }
        }
        self.pl.clear();
        self.pr.clear();
        Ok(())
    }

    fn finish_outer(&mut self, sink: &mut dyn BatchSink) -> Result<(), EngineError> {
        self.flush(sink)?;
        match self.kind {
            JoinKind::Semi | JoinKind::Anti => {
                let want = self.kind == JoinKind::Semi;
                let ids: Vec<RowId> = self
                    .l_hit
                    .iter()
                    .enumerate()
                    .filter_map(|(i, &h)| (h == want).then_some(RowId(i as u32)))
                    .collect();
                for chunk in ids.chunks(BATCH_SIZE) {
                    let b = self
                        .l_store
                        .gather_to_batch(chunk, self.seq, self.acct.as_ref())?;
                    self.seq += 1;
                    sink.push_batch(b)?;
                }
            }
            JoinKind::Left | JoinKind::Full => {
                let ids: Vec<Option<RowId>> = self
                    .l_hit
                    .iter()
                    .enumerate()
                    .filter_map(|(i, &h)| (!h).then_some(Some(RowId(i as u32))))
                    .collect();
                for chunk in ids.chunks(BATCH_SIZE) {
                    let mut lb = self.l_store.gather_optional_to_batch(
                        chunk,
                        self.seq,
                        self.acct.as_ref(),
                    )?;
                    let nulls = vec![None; chunk.len()];
                    let rb = self.r_store.gather_optional_to_batch(
                        &nulls,
                        self.seq,
                        self.acct.as_ref(),
                    )?;
                    lb.columns.extend(rb.columns);
                    lb.raw_len = chunk.len();
                    lb.sel = None;
                    lb.batch_seq = self.seq;
                    self.seq += 1;
                    sink.push_batch(lb)?;
                }
            }
            _ => {}
        }
        if matches!(self.kind, JoinKind::Right | JoinKind::Full) {
            let ids: Vec<Option<RowId>> = self
                .r_hit
                .iter()
                .enumerate()
                .filter_map(|(i, &h)| (!h).then_some(Some(RowId(i as u32))))
                .collect();
            for chunk in ids.chunks(BATCH_SIZE) {
                let nulls = vec![None; chunk.len()];
                let mut lb =
                    self.l_store
                        .gather_optional_to_batch(&nulls, self.seq, self.acct.as_ref())?;
                let rb =
                    self.r_store
                        .gather_optional_to_batch(chunk, self.seq, self.acct.as_ref())?;
                lb.columns.extend(rb.columns);
                lb.raw_len = chunk.len();
                lb.sel = None;
                lb.batch_seq = self.seq;
                self.seq += 1;
                sink.push_batch(lb)?;
            }
        }
        Ok(())
    }
}

/// Executes a unified keyed-or-keyless range/inequality merge join (`BETWEEN` via dense
/// swap-remove slab + min-heap keyed by `r.hi` with chunked-BNL fallback under [`BudgetPool`]
/// pressure, and single-sided inequality via monotonic boundary scan).
///
/// Explicitly skips `NULL` and `NaN` on both sides.
#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_range_merge_join(
    left_batches: &[OwnedBatch],
    left_schema: &[LogicalType],
    right_batches: &[OwnedBatch],
    right_schema: &[LogicalType],
    spec: &JoinSpec,
    range: RangeJoinSpec,
    budget: &BudgetPool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if matches!(
        spec.kind,
        JoinKind::Mark | JoinKind::Single | JoinKind::LeftDelim | JoinKind::RightDelim
    ) {
        return Err(EngineError::InvalidPlan(
            "range merge join does not support Mark/Single/Delim join kinds",
        ));
    }
    if spec.left_keys.len() != spec.right_keys.len() {
        return Err(EngineError::InvalidPlan(
            "range merge join equality keys must have matching arity",
        ));
    }
    if spec.left_keys.iter().any(|&c| c >= left_schema.len())
        || spec.right_keys.iter().any(|&c| c >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "range merge join equality key column out of bounds",
        ));
    }
    let (l_col, r_lo_col, r_hi_col, lo_inc, hi_inc, ineq_cmp) = match range {
        RangeJoinSpec::Between {
            left_col,
            right_lo,
            right_hi,
            lo_inclusive,
            hi_inclusive,
        } => (
            left_col,
            right_lo,
            Some(right_hi),
            lo_inclusive,
            hi_inclusive,
            None,
        ),
        RangeJoinSpec::Inequality {
            left_col,
            right_col,
            cmp,
        } => (left_col, right_col, None, false, false, Some(cmp)),
    };
    if l_col >= left_schema.len()
        || r_lo_col >= right_schema.len()
        || r_hi_col.is_some_and(|hc| hc >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "range merge join ordering column out of bounds",
        ));
    }
    let (mut runtime_cat, mut runtime_tz) = match r_hi_col {
        Some(hc) => validate_order_key_types(&[
            &left_schema[l_col],
            &right_schema[r_lo_col],
            &right_schema[hc],
        ])?,
        None => validate_order_key_types(&[&left_schema[l_col], &right_schema[r_lo_col]])?,
    };

    let flat_left: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
    let flat_right: Vec<LogicalType> = right_schema.iter().map(unwrap_dict_type).collect();
    let l_store = load_store(left_batches, &flat_left, exec, cancel)?;
    let r_store = load_store(right_batches, &flat_right, exec, cancel)?;
    let acct: Option<Arc<dyn BudgetAccount>> =
        (budget.limit() >= 4096).then(|| Arc::new(budget.clone()) as Arc<dyn BudgetAccount>);
    let mut emit = RangeEmitBuf::new(&l_store, &r_store, spec, acct);

    if l_store.is_empty() || r_store.is_empty() {
        return emit.finish_outer(sink);
    }

    let date_as_nanos = is_timestamp_type(&flat_left[l_col])
        || is_timestamp_type(&flat_right[r_lo_col])
        || r_hi_col.is_some_and(|c| is_timestamp_type(&flat_right[c]))
        || is_variant_type(&flat_left[l_col])
        || is_variant_type(&flat_right[r_lo_col])
        || r_hi_col.is_some_and(|c| is_variant_type(&flat_right[c]));

    let (l_keys, l_kh) = extract_store_order_keys(
        &l_store,
        l_col,
        date_as_nanos,
        &mut runtime_cat,
        &mut runtime_tz,
        cancel,
    )?;
    let (r_lo_keys, r_lo_kh) = extract_store_order_keys(
        &r_store,
        r_lo_col,
        date_as_nanos,
        &mut runtime_cat,
        &mut runtime_tz,
        cancel,
    )?;
    let (r_hi_keys, r_hi_kh) = match r_hi_col {
        Some(hc) => extract_store_order_keys(
            &r_store,
            hc,
            date_as_nanos,
            &mut runtime_cat,
            &mut runtime_tz,
            cancel,
        )?,
        None => (Vec::new(), 0),
    };
    let l_bad_eq = extract_store_eq_disqualifying_null(&l_store, &spec.left_keys, spec, cancel)?;
    let r_bad_eq = extract_store_eq_disqualifying_null(&r_store, &spec.right_keys, spec, cancel)?;
    let (l_eq_rows, l_eq_b) = extract_eq_key_table(&l_store, &spec.left_keys, cancel)?;
    let (r_eq_rows, r_eq_b) = extract_eq_key_table(&r_store, &spec.right_keys, cancel)?;

    let mut base_res = budget.register_pinned_reservation();
    let key_slots =
        l_store
            .len()
            .saturating_add(
                r_store
                    .len()
                    .saturating_mul(if r_hi_col.is_some() { 2 } else { 1 }),
            );
    let base_bytes = l_store
        .estimated_bytes()
        .saturating_add(r_store.estimated_bytes())
        .saturating_add(key_slots.saturating_mul(core::mem::size_of::<Option<OrderKey>>()))
        .saturating_add(l_kh)
        .saturating_add(r_lo_kh)
        .saturating_add(r_hi_kh)
        .saturating_add(l_eq_b)
        .saturating_add(r_eq_b);
    base_res.set_usage(base_bytes)?;

    let cmp_mode = spec.dialect.cmp_mode();
    let has_eq = !spec.left_keys.is_empty();

    let matches_pair = |l_row: u32, r_row: u32| -> bool {
        if has_eq
            && cmp_eq_key_slices(
                &l_eq_rows[l_row as usize],
                &r_eq_rows[r_row as usize],
                cmp_mode,
            ) != Ordering::Equal
        {
            return false;
        }
        let Some(lv) = l_keys[l_row as usize].as_ref() else {
            return false;
        };
        let Some(rv_lo) = r_lo_keys[r_row as usize].as_ref() else {
            return false;
        };
        if let Some(cmp) = ineq_cmp {
            let ord = cmp_order_key(lv, rv_lo);
            matches!(
                (cmp, ord),
                (AsofCmp::Ge, Ordering::Greater | Ordering::Equal)
                    | (AsofCmp::Gt, Ordering::Greater)
                    | (AsofCmp::Le, Ordering::Less | Ordering::Equal)
                    | (AsofCmp::Lt, Ordering::Less)
            )
        } else {
            let Some(rv_hi) = r_hi_keys[r_row as usize].as_ref() else {
                return false;
            };
            let lo_ord = cmp_order_key(lv, rv_lo);
            let hi_ord = cmp_order_key(lv, rv_hi);
            let lo_ok = if lo_inc {
                lo_ord != Ordering::Less
            } else {
                lo_ord == Ordering::Greater
            };
            let hi_ok = if hi_inc {
                hi_ord != Ordering::Greater
            } else {
                hi_ord == Ordering::Less
            };
            lo_ok && hi_ok
        }
    };

    // Estimate active-slab + min-heap + sort-index working set; fall back to chunked BNL on pressure.
    let mut sweep_res = budget.register_pinned_reservation();
    let sweep_est = (l_store.len() + r_store.len()).saturating_mul(16);
    if sweep_res.set_usage(sweep_est).is_err() {
        // Chunked BNL fallback under tight BudgetPool pressure (no slab/heap allocation).
        let chunk_sz = 256usize;
        let mut r_start = 0usize;
        while r_start < r_store.len() {
            let r_end = (r_start + chunk_sz).min(r_store.len());
            for li in 0..l_store.len() {
                if cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                if l_bad_eq[li] || l_keys[li].is_none() {
                    continue;
                }
                for (rj, &r_bad) in r_bad_eq.iter().enumerate().take(r_end).skip(r_start) {
                    if !r_bad && matches_pair(li as u32, rj as u32) {
                        emit.push_pair(li as u32, rj as u32, sink)?;
                    }
                }
            }
            r_start = r_end;
        }
        let res = emit.finish_outer(sink);
        drop(sweep_res);
        drop(base_res);
        return res;
    }

    let mut l_order: Vec<u32> = (0..l_store.len() as u32)
        .filter(|&li| !l_bad_eq[li as usize] && l_keys[li as usize].is_some())
        .collect();
    let mut r_order: Vec<u32> = (0..r_store.len() as u32)
        .filter(|&ri| {
            if r_bad_eq[ri as usize] || r_lo_keys[ri as usize].is_none() {
                return false;
            }
            if r_hi_col.is_some() {
                let Some(hi) = r_hi_keys[ri as usize].as_ref() else {
                    return false;
                };
                let lo = r_lo_keys[ri as usize].as_ref().unwrap();
                let ord = cmp_order_key(lo, hi);
                if ord == Ordering::Greater || (ord == Ordering::Equal && (!lo_inc || !hi_inc)) {
                    return false;
                }
            }
            true
        })
        .collect();

    l_order.sort_by(|&a, &b| {
        let eq = if has_eq {
            cmp_eq_key_slices(&l_eq_rows[a as usize], &l_eq_rows[b as usize], cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| {
            cmp_order_key(
                l_keys[a as usize].as_ref().unwrap(),
                l_keys[b as usize].as_ref().unwrap(),
            )
        })
        .then_with(|| a.cmp(&b))
    });
    r_order.sort_by(|&a, &b| {
        let eq = if has_eq {
            cmp_eq_key_slices(&r_eq_rows[a as usize], &r_eq_rows[b as usize], cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| {
            cmp_order_key(
                r_lo_keys[a as usize].as_ref().unwrap(),
                r_lo_keys[b as usize].as_ref().unwrap(),
            )
        })
        .then_with(|| a.cmp(&b))
    });

    // Dense swap-remove active slab paired with min-heap keyed by `r.hi` (reused across groups).
    let mut slab: Vec<u32> = Vec::new();
    let mut slab_pos: Vec<u32> = if r_hi_col.is_some() {
        vec![u32::MAX; r_store.len()]
    } else {
        Vec::new()
    };
    let mut heap = MinHeapByHi::new(&r_hi_keys);

    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_order.len() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut l_end = li + 1;
        if has_eq {
            while l_end < l_order.len()
                && cmp_eq_key_slices(
                    &l_eq_rows[l_order[li] as usize],
                    &l_eq_rows[l_order[l_end] as usize],
                    cmp_mode,
                ) == Ordering::Equal
            {
                l_end += 1;
            }
        } else {
            l_end = l_order.len();
        }

        let mut r_end;
        if has_eq {
            while ri < r_order.len()
                && cmp_eq_key_slices(
                    &r_eq_rows[r_order[ri] as usize],
                    &l_eq_rows[l_order[li] as usize],
                    cmp_mode,
                ) == Ordering::Less
            {
                ri += 1;
            }
            r_end = ri;
            if ri < r_order.len()
                && cmp_eq_key_slices(
                    &r_eq_rows[r_order[ri] as usize],
                    &l_eq_rows[l_order[li] as usize],
                    cmp_mode,
                ) == Ordering::Equal
            {
                while r_end < r_order.len()
                    && cmp_eq_key_slices(
                        &r_eq_rows[r_order[ri] as usize],
                        &r_eq_rows[r_order[r_end] as usize],
                        cmp_mode,
                    ) == Ordering::Equal
                {
                    r_end += 1;
                }
            }
        } else {
            r_end = r_order.len();
        }

        if ri < r_end {
            if let Some(cmp) = ineq_cmp {
                // Single-sided inequality: monotonic boundary index, zero heap.
                match cmp {
                    AsofCmp::Ge | AsofCmp::Gt => {
                        let mut rp = ri;
                        for &l_row in &l_order[li..l_end] {
                            let lv = l_keys[l_row as usize].as_ref().unwrap();
                            while rp < r_end {
                                let ord = cmp_order_key(
                                    r_lo_keys[r_order[rp] as usize].as_ref().unwrap(),
                                    lv,
                                );
                                let ok = if cmp == AsofCmp::Ge {
                                    ord != Ordering::Greater
                                } else {
                                    ord == Ordering::Less
                                };
                                if ok {
                                    rp += 1;
                                } else {
                                    break;
                                }
                            }
                            if !spec.has_residual() && !emit.emit_pairs() && rp > ri {
                                emit.l_hit[l_row as usize] = true;
                                continue;
                            }
                            for &r_row in &r_order[ri..rp] {
                                emit.push_pair(l_row, r_row, sink)?;
                            }
                        }
                    }
                    AsofCmp::Le | AsofCmp::Lt => {
                        let mut rp = ri;
                        for &l_row in &l_order[li..l_end] {
                            let lv = l_keys[l_row as usize].as_ref().unwrap();
                            while rp < r_end {
                                let ord = cmp_order_key(
                                    r_lo_keys[r_order[rp] as usize].as_ref().unwrap(),
                                    lv,
                                );
                                let skip = if cmp == AsofCmp::Le {
                                    ord == Ordering::Less
                                } else {
                                    ord != Ordering::Greater
                                };
                                if skip {
                                    rp += 1;
                                } else {
                                    break;
                                }
                            }
                            if !spec.has_residual() && !emit.emit_pairs() && rp < r_end {
                                emit.l_hit[l_row as usize] = true;
                                continue;
                            }
                            for &r_row in &r_order[rp..r_end] {
                                emit.push_pair(l_row, r_row, sink)?;
                            }
                        }
                    }
                }
            } else {
                // BETWEEN: dense swap-remove active slab + min-heap keyed by `r.hi` (`O(log K)` amortized eviction).
                for &old_r in &slab {
                    slab_pos[old_r as usize] = u32::MAX;
                }
                slab.clear();
                heap.data.clear();

                let mut rp = ri;
                for &l_row in &l_order[li..l_end] {
                    if cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let lv = l_keys[l_row as usize].as_ref().unwrap();
                    // Activate all right intervals whose `r.lo <= l.x` (or `< l.x`).
                    while rp < r_end {
                        let r_row = r_order[rp];
                        let lo = r_lo_keys[r_row as usize].as_ref().unwrap();
                        let ord = cmp_order_key(lo, lv);
                        let enter = if lo_inc {
                            ord != Ordering::Greater
                        } else {
                            ord == Ordering::Less
                        };
                        if !enter {
                            break;
                        }
                        // Skip immediately-expired intervals without even touching the heap.
                        let hi = r_hi_keys[r_row as usize].as_ref().unwrap();
                        let hi_ord = cmp_order_key(hi, lv);
                        let still_live = if hi_inc {
                            hi_ord != Ordering::Less
                        } else {
                            hi_ord == Ordering::Greater
                        };
                        if still_live {
                            let pos = slab.len() as u32;
                            slab.push(r_row);
                            slab_pos[r_row as usize] = pos;
                            heap.push(r_row);
                        }
                        rp += 1;
                    }
                    // Evict expired right intervals with smallest `r.hi` first (`O(log K)` amortized).
                    while let Some(top_r) = heap.peek() {
                        let hi = r_hi_keys[top_r as usize].as_ref().unwrap();
                        let ord = cmp_order_key(hi, lv);
                        let expired = if hi_inc {
                            ord == Ordering::Less
                        } else {
                            ord != Ordering::Greater
                        };
                        if !expired {
                            break;
                        }
                        let dead_r = heap.pop().unwrap();
                        let pos = slab_pos[dead_r as usize] as usize;
                        let last_r = slab.pop().unwrap();
                        if pos < slab.len() {
                            slab[pos] = last_r;
                            slab_pos[last_r as usize] = pos as u32;
                        }
                        slab_pos[dead_r as usize] = u32::MAX;
                    }
                    if !spec.has_residual() && !emit.emit_pairs() && !slab.is_empty() {
                        emit.l_hit[l_row as usize] = true;
                        continue;
                    }
                    for &r_row in &slab {
                        emit.push_pair(l_row, r_row, sink)?;
                    }
                }
            }
        }
        ri = r_end;
        li = l_end;
    }

    let res = emit.finish_outer(sink);
    drop(sweep_res);
    drop(base_res);
    res
}
