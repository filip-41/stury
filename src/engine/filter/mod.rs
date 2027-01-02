//! Vectorized expression evaluation, transient [`ErrorPolicy`] / [`ErrorMask`] error handling,
//! and selection-vector filtering.
//!
//! No [`ColumnVector`] or [`VectorBatch`] ever stores an unthrown error state. Default expression
//! evaluation ([`eval_expr_arena`], [`apply_filter_arena`]) runs under [`ErrorPolicy::FailFast`]
//! and immediately propagates any active-row runtime error (`DivisionByZero`, `Overflow`, strict
//! `Sq` `absent` arithmetic/ordering, invalid non-bool `Sq` filter predicates). Scoped `try ... catch`
//! ([`ExprNode::TryCatch`] and [`eval_expr_arena_capturing`]) evaluates under
//! [`ErrorPolicy::Capture`] into a transient [`ErrorMask`] and resolves errored rows before
//! returning a clean [`ColumnVector`].

mod arith;
mod builtin;
mod case;
mod cast;
mod cmp;
mod dict;
mod error;
mod logic;
mod path;
mod row;
#[cfg(test)]
mod tests;

use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::ir::{
    BinaryOp, EvalDialect, ExprArena, ExprId, ExprNode, SortKey, UnaryOp,
    try_lower_arena_conjunct_with,
};
use crate::model::columnar::{
    CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp, ScalarValue, VectorBatch,
    eval_column_predicate,
};

use super::EngineError;
use super::sort::cmp_scalars;
use super::stdlib::row_bytes;

pub(crate) use arith::decimal_binop_type;
pub use error::{ErrorMask, ErrorPolicy, EvalErrorCode};
use error::{policy_for, propagate_arg_errors};
pub(crate) use logic::FilterRegexCache;
pub(crate) use row::const_col_for_scalar;
use row::{
    NumKind, RowKind, base_logical_type, col_row_as_variant_ref, col_row_kind,
    combine_binary_validity, materialize_flat_if_needed, null_const_col, num_kind, promote_num,
    push_col_row_as_variant, record_row_validity,
};

/// Evaluates arena-indexed predicate `expr` inside `arena` over `batch` under
/// [`ErrorPolicy::FailFast`], updating `batch.sel` and compacting sparse batches and dead buffers.
pub fn apply_filter_arena(
    batch: &mut VectorBatch<'_>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
    sel_scratch: &mut Vec<u32>,
) -> Result<(), EngineError> {
    let mut re_cache = FilterRegexCache::default();
    apply_filter_arena_cached(batch, arena, expr, dialect, sel_scratch, &mut re_cache)
}

pub(crate) fn apply_filter_arena_cached(
    batch: &mut VectorBatch<'_>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
    sel_scratch: &mut Vec<u32>,
    re_cache: &mut FilterRegexCache,
) -> Result<(), EngineError> {
    if batch.is_empty() {
        return Ok(());
    }
    apply_filter_arena_inner(batch, arena, expr, dialect, sel_scratch, re_cache)?;
    batch.compact_if_sparse(1, 4);
    batch.compact_dead_buffers(None);
    Ok(())
}

#[inline]
fn apply_sel_scratch(batch: &mut VectorBatch<'_>, sel_scratch: &mut Vec<u32>) {
    match &mut batch.sel {
        Some(dst) => core::mem::swap(dst, sel_scratch),
        None => batch.apply_selection(core::mem::take(sel_scratch)),
    }
}

fn pred_has_bad_bytes(ty: &LogicalType, op: &PredicateOp) -> bool {
    let base = base_logical_type(ty);
    let bad = |v: &ScalarValue| {
        matches!(
            (base, v),
            (LogicalType::Binary, ScalarValue::Utf8(_))
                | (LogicalType::Utf8, ScalarValue::Binary(_))
        )
    };
    match op {
        PredicateOp::Cmp(_, v) => bad(v),
        PredicateOp::Between { lo, hi, .. } => bad(lo) || bad(hi),
        PredicateOp::InList(vs) => vs.iter().any(bad),
        PredicateOp::Or(ops) => ops.iter().any(|p| pred_has_bad_bytes(ty, p)),
        _ => false,
    }
}

fn apply_filter_arena_inner(
    batch: &mut VectorBatch<'_>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
    sel_scratch: &mut Vec<u32>,
    re_cache: &mut FilterRegexCache,
) -> Result<(), EngineError> {
    if batch.is_empty() {
        return Ok(());
    }
    let node = arena
        .node(expr)
        .ok_or(EngineError::InvalidPlan("ExprId out of bounds"))?;
    if let ExprNode::Binary(BinaryOp::And, lhs, rhs) = node {
        apply_filter_arena_inner(batch, arena, lhs, dialect, sel_scratch, re_cache)?;
        if !batch.is_empty() {
            apply_filter_arena_inner(batch, arena, rhs, dialect, sel_scratch, re_cache)?;
        }
        return Ok(());
    }

    let preserve_outliers =
        batch.has_outliers() && matches!(dialect, EvalDialect::Jq2vl | EvalDialect::Sq);

    // Fast path 1: tight column predicate when semantics match SQL 3VL `eval_column_predicate`.
    if !preserve_outliers
        && let Some(pred) = try_lower_arena_conjunct_with(
            arena,
            expr,
            |idx| batch.columns.get(idx).map(|c| &c.logical_type),
            dialect,
        )
    {
        let col = &batch.columns[pred.col];
        let has_abs = col.has_absent()
            || matches!(
                col.data,
                ColumnData::Constant {
                    value: ScalarValue::Absent,
                    ..
                }
            )
            || matches!(&col.data, ColumnData::Dictionary { values, .. } if values.has_absent());
        let skip_sq = dialect == EvalDialect::Sq
            && has_abs
            && !matches!(
                pred.op,
                PredicateOp::IsNotNull | PredicateOp::Cmp(CmpOp::Eq | CmpOp::Ne, _)
            );
        if !skip_sq && !pred_has_bad_bytes(&col.logical_type, &pred.op) {
            eval_column_predicate(
                col,
                &pred.op,
                batch.sel.as_deref(),
                batch.raw_len,
                sel_scratch,
            );
            apply_sel_scratch(batch, sel_scratch);
            return Ok(());
        }
    }

    // Fast path 2: Direct flat non-null `Col op Col` comparison.
    if !preserve_outliers
        && let ExprNode::Binary(op, lhs, rhs) = node
        && let Some(cmp) = op.to_cmp_op()
        && let (Some(ExprNode::Col(l)), Some(ExprNode::Col(r))) = (arena.node(lhs), arena.node(rhs))
        && cmp::try_fast_col_col_cmp(batch, l.0 as usize, r.0 as usize, cmp, dialect, sel_scratch)
    {
        apply_sel_scratch(batch, sel_scratch);
        return Ok(());
    }

    // Fast path 3: Direct UTF-8 `Col =~ Lit(spec)` regex test without materializing `FlatBool`.
    if !preserve_outliers
        && let ExprNode::Binary(BinaryOp::RegexMatch, lhs, rhs) = node
        && let (Some(ExprNode::Col(c)), Some(ExprNode::Lit(li))) =
            (arena.node(lhs), arena.node(rhs))
        && let Some(ScalarValue::Utf8(spec)) = arena.lit(li)
        && let Some(col) = batch.columns.get(c.0 as usize)
        && col.logical_type == LogicalType::Utf8
        && let ColumnData::StringView { views, buffers } = &col.data
    {
        let (re, scratch) = re_cache.get_or_compile(spec)?;
        let n = batch.len();
        let sel = batch.sel.as_deref();
        let bufs = buffers.as_slice();
        sel_scratch.clear();
        sel_scratch.reserve(n);
        if col.is_fast_all_valid() {
            for i in 0..n {
                let phys = sel.map_or(i as u32, |s| s[i]);
                if re.is_match(views[phys as usize].as_bytes(bufs), scratch) {
                    sel_scratch.push(phys);
                }
            }
        } else {
            for i in 0..n {
                let phys = sel.map_or(i as u32, |s| s[i]);
                match col_row_kind(col, phys as usize) {
                    RowKind::Valid if re.is_match(views[phys as usize].as_bytes(bufs), scratch) => {
                        sel_scratch.push(phys);
                    }
                    RowKind::Null | RowKind::Absent if dialect == EvalDialect::Jq2vl => {
                        return Err(EngineError::TypeMismatch(
                            "cannot be matched, as it is not a string",
                        ));
                    }
                    RowKind::Absent if dialect == EvalDialect::Sq => {
                        return Err(EvalErrorCode::AbsentInStrictOp.into_engine_error());
                    }
                    _ => {}
                }
            }
        }
        apply_sel_scratch(batch, sel_scratch);
        return Ok(());
    }

    let n = batch.len();
    let mut err_mask = ErrorMask::new(n);
    let re_cell = core::cell::RefCell::new(core::mem::take(re_cache));
    let evaluated_res = EvalEnv {
        batch,
        arena,
        dialect,
        len: n,
        re_cache: Some(&re_cell),
    }
    .eval(expr, policy_for(preserve_outliers, &mut err_mask));
    *re_cache = re_cell.into_inner();
    let evaluated = evaluated_res?;
    sel_scratch.clear();
    let sel = batch.sel.as_deref();
    if !preserve_outliers && let ColumnData::Constant { value, .. } = &evaluated.data {
        if logic::eval_const_truthy(value, dialect)? {
            let Some(bm) = evaluated.validity() else {
                return Ok(());
            };
            if bm.count_valid() > 0 {
                sel_scratch.reserve(n);
                for i in 0..n {
                    if bm.is_valid(i) {
                        sel_scratch.push(sel.map_or(i as u32, |s| s[i]));
                    }
                }
            }
        }
        apply_sel_scratch(batch, sel_scratch);
        return Ok(());
    }
    sel_scratch.reserve(n);
    for i in 0..n {
        let phys = sel.map_or(i as u32, |s| s[i]);
        if preserve_outliers && batch.is_outlier(phys as usize) {
            sel_scratch.push(phys);
            continue;
        }
        if preserve_outliers && let Some(code) = err_mask.code_at(i) {
            return Err(code.into_engine_error());
        }
        let keep = evaluated.is_valid(i)
            && match &evaluated.data {
                ColumnData::FlatBool(vals) => vals[i] != 0,
                ColumnData::Constant { value, .. } => logic::eval_const_truthy(value, dialect)?,
                _ => logic::col_as_bool(&evaluated, i, dialect)?,
            };
        if keep {
            sel_scratch.push(phys);
        }
    }
    apply_sel_scratch(batch, sel_scratch);
    Ok(())
}

/// Evaluates arena-indexed `expr` inside `arena` over the active rows of `batch` under
/// [`ErrorPolicy::FailFast`], returning a clean dense [`ColumnVector`] of length `batch.len()`
/// owning its own backing buffers.
pub fn eval_expr_arena<'src>(
    batch: &VectorBatch<'src>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
) -> Result<ColumnVector<'src>, EngineError> {
    EvalEnv {
        batch,
        arena,
        dialect,
        len: batch.len(),
        re_cache: None,
    }
    .eval(expr, ErrorPolicy::FailFast)
}

/// Evaluates arena-indexed `expr` inside `arena` over the active rows of `batch` under
/// [`ErrorPolicy::Capture`], returning a clean [`ColumnVector`] and the transient [`ErrorMask`]
/// recording any errored rows.
pub fn eval_expr_arena_capturing<'src>(
    batch: &VectorBatch<'src>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
) -> Result<(ColumnVector<'src>, ErrorMask), EngineError> {
    let mut mask = ErrorMask::new(batch.len());
    let col = EvalEnv {
        batch,
        arena,
        dialect,
        len: batch.len(),
        re_cache: None,
    }
    .eval(expr, ErrorPolicy::Capture(&mut mask))?;
    Ok((col, mask))
}

#[derive(Clone, Copy)]
pub(super) struct EvalEnv<'a, 'src> {
    batch: &'a VectorBatch<'src>,
    pub(super) arena: &'a ExprArena,
    pub(super) dialect: EvalDialect,
    pub(super) len: usize,
    re_cache: Option<&'a core::cell::RefCell<FilterRegexCache>>,
}

impl<'src> EvalEnv<'_, 'src> {
    #[inline]
    pub(super) fn child(
        &self,
        expr: ExprId,
        capture: bool,
    ) -> Result<(ColumnVector<'src>, ErrorMask), EngineError> {
        let mut err = ErrorMask::new(self.len);
        Ok((self.eval(expr, policy_for(capture, &mut err))?, err))
    }

    #[inline]
    fn cmp_rhs(
        &self,
        op: BinaryOp,
        lhs: &ColumnVector<'src>,
        l_err: &ErrorMask,
        rhs_id: ExprId,
        capture: bool,
    ) -> Result<(ColumnVector<'src>, ErrorMask), EngineError> {
        let (rhs, r_err) = self.child(rhs_id, capture)?;
        let mut err = ErrorMask::new(self.len);
        Ok((
            arith::eval_binary(
                op,
                lhs,
                l_err,
                &rhs,
                &r_err,
                self.len,
                self.dialect,
                policy_for(capture, &mut err),
            )?,
            err,
        ))
    }

    fn eval(
        &self,
        expr: ExprId,
        mut policy: ErrorPolicy<'_>,
    ) -> Result<ColumnVector<'src>, EngineError> {
        let (len, dialect, cap) = (
            self.len,
            self.dialect,
            matches!(policy, ErrorPolicy::Capture(_)),
        );
        let node = self
            .arena
            .node(expr)
            .ok_or(EngineError::InvalidPlan("ExprId out of bounds"))?;
        match node {
            ExprNode::Col(col_id) => {
                let idx = col_id.0 as usize;
                let mut out = self
                    .batch
                    .columns
                    .get(idx)
                    .ok_or(EngineError::ColumnOutOfBounds {
                        index: idx,
                        num_columns: self.batch.columns.len(),
                    })?
                    .clone();
                if let Some(sel) = &self.batch.sel {
                    out.compact_by_sel(sel);
                }
                Ok(out)
            }
            ExprNode::Lit(lit_idx) => {
                let val = self
                    .arena
                    .lit(lit_idx)
                    .ok_or(EngineError::InvalidPlan("literal index out of bounds"))?;
                Ok(const_col_for_scalar(val.clone(), len))
            }
            ExprNode::Unary(op, arg) => {
                let (v, err) = self.child(arg, cap)?;
                if let Some(out) = self.try_peel(
                    &v,
                    &err,
                    v.is_fast_all_valid() || (op == UnaryOp::Neg && !v.has_absent()),
                    dialect != EvalDialect::Sql3vl,
                    &mut policy,
                    &mut |vals, dlen, empty, de| {
                        logic::eval_unary(op, vals, empty, dlen, dialect, ErrorPolicy::Capture(de))
                    },
                )? {
                    return Ok(out);
                }
                logic::eval_unary(op, &v, &err, len, dialect, policy)
            }
            ExprNode::Binary(op, lhs, rhs) => {
                let (l, le) = self.child(lhs, cap)?;
                if matches!(op, BinaryOp::And | BinaryOp::Or) {
                    let (r, re) = self.child(rhs, true)?;
                    return logic::eval_logic_cols(op, &l, &le, &r, &re, dialect, len, policy);
                }
                let (r, re) = self.child(rhs, cap)?;
                if op == BinaryOp::RegexMatch {
                    return match self.re_cache {
                        Some(cell) => logic::eval_regex_match(
                            &l,
                            &le,
                            &r,
                            &re,
                            len,
                            dialect,
                            policy,
                            Some(&mut *cell.borrow_mut()),
                        ),
                        None => {
                            logic::eval_regex_match(&l, &le, &r, &re, len, dialect, policy, None)
                        }
                    };
                }
                if !le.any_error() && !re.any_error() {
                    let sql_valid = |c: &ColumnVector<'_>| {
                        c.is_fast_all_valid() || (!c.has_absent() && dialect == EvalDialect::Sql3vl)
                    };
                    for (dict_col, const_col, dict_on_lhs) in [(&l, &r, true), (&r, &l, false)] {
                        if dict::is_uniform_const(const_col)
                            && let Some(out) = self.try_peel(
                                dict_col,
                                &le,
                                sql_valid(dict_col),
                                dialect != EvalDialect::Sql3vl,
                                &mut policy,
                                &mut |vals, dlen, empty, de| {
                                    let c = dict::resize_const_col(const_col, dlen);
                                    let (pl, pr) =
                                        if dict_on_lhs { (vals, &c) } else { (&c, vals) };
                                    arith::eval_binary(
                                        op,
                                        pl,
                                        empty,
                                        pr,
                                        empty,
                                        dlen,
                                        dialect,
                                        ErrorPolicy::Capture(de),
                                    )
                                },
                            )?
                        {
                            return Ok(out);
                        }
                    }
                }
                arith::eval_binary(op, &l, &le, &r, &re, len, dialect, policy)
            }
            ExprNode::Between(arg, lo, hi, lo_inc, hi_inc) => {
                self.eval_between(arg, lo, hi, lo_inc, hi_inc, cap, policy)
            }
            ExprNode::InList(arg, start, n) => self.eval_in_list(arg, start, n, cap, policy),
            ExprNode::Cast(arg, ty_idx) => {
                let to = self
                    .arena
                    .logical_type(ty_idx)
                    .ok_or(EngineError::InvalidPlan("type index out of bounds"))?;
                let (v, err) = self.child(arg, cap)?;
                if let Some(out) = self.try_peel(
                    &v,
                    &err,
                    true,
                    true,
                    &mut policy,
                    &mut |vals, dlen, empty, de| {
                        cast::eval_cast(vals, empty, to, dlen, ErrorPolicy::Capture(de))
                    },
                )? {
                    return Ok(out);
                }
                cast::eval_cast(&v, &err, to, len, policy)
            }
            ExprNode::TryCatch(body, fallback) => {
                let (bcol, berr) = self.child(body, true)?;
                if !berr.any_error() {
                    return Ok(bcol);
                }
                let (fcol, ferr) = self.child(fallback, true)?;
                for &(r, _) in berr.entries() {
                    if let Some(code) = ferr.code_at(r as usize) {
                        policy.record(r as usize, code)?;
                    }
                }
                Ok(builtin::splice_try_catch(&bcol, &fcol, &berr, &ferr, len))
            }
            ExprNode::Call(builtin_id, start, n) => {
                builtin::eval_builtin(self, builtin_id, self.arena.args(start, n), policy)
            }
            ExprNode::PathGet(base, start, n) => {
                let (v, err) = self.child(base, cap)?;
                for &(r, code) in err.entries() {
                    policy.record(r as usize, code)?;
                }
                let names = self
                    .arena
                    .path(start, n)
                    .iter()
                    .map(|&s| {
                        self.arena
                            .sym(s)
                            .ok_or(EngineError::InvalidPlan("SymId out of bounds"))
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                path::eval_path_get_names(&v, &err, &names, len, dialect, policy)
            }
            ExprNode::Case(start, pair_count, else_expr) => case::eval_case_expr(
                self,
                self.arena.args(start, pair_count * 2),
                else_expr,
                policy,
            ),
            ExprNode::IsDistinctFrom(lhs, rhs, negated) => {
                let ((l, le), (r, re)) = (self.child(lhs, cap)?, self.child(rhs, cap)?);
                let (key, cmp_mode) = (SortKey::asc(0), dialect.cmp_mode());
                logic::eval_bool_rows(
                    len,
                    &mut policy,
                    &mut |i| le.code_at(i).or_else(|| re.code_at(i)),
                    &mut |i| {
                        let (ls, rs) = (l.slice_row_typed_scalar(i), r.slice_row_typed_scalar(i));
                        let eq = match (ls.is_null_or_absent(), rs.is_null_or_absent()) {
                            (true, true) => true,
                            (true, false) | (false, true) => false,
                            (false, false) => {
                                cmp_scalars(&ls, &rs, &key, cmp_mode) == Ordering::Equal
                            }
                        };
                        eq == negated
                    },
                )
            }
            ExprNode::Interval(_) => Ok(null_const_col(len)),
            ExprNode::Param(_) => Err(EngineError::InvalidPlan("unbound query parameter")),
            ExprNode::OuterCol(..) | ExprNode::Subquery(_) => Err(EngineError::InvalidPlan(
                "correlated subquery must be decorrelated before execution",
            )),
        }
    }

    #[inline(never)]
    #[allow(clippy::too_many_arguments)]
    fn eval_between(
        &self,
        arg: ExprId,
        lo: ExprId,
        hi: ExprId,
        lo_inc: bool,
        hi_inc: bool,
        cap: bool,
        mut policy: ErrorPolicy<'_>,
    ) -> Result<ColumnVector<'src>, EngineError> {
        let (a, ae) = self.child(arg, cap)?;
        let (lo_op, hi_op) = (
            if lo_inc { BinaryOp::Ge } else { BinaryOp::Gt },
            if hi_inc { BinaryOp::Le } else { BinaryOp::Lt },
        );
        let dialect = self.dialect;
        if let (Some(ExprNode::Lit(lo_i)), Some(ExprNode::Lit(hi_i))) =
            (self.arena.node(lo), self.arena.node(hi))
            && let (Some(lo_v), Some(hi_v)) = (self.arena.lit(lo_i), self.arena.lit(hi_i))
            && let Some(out) = self.try_peel(
                &a,
                &ae,
                a.is_fast_all_valid() || (!a.has_absent() && dialect == EvalDialect::Sql3vl),
                false,
                &mut policy,
                &mut |vals, dlen, empty, de| {
                    let cmp_lit = |op, lit: &ScalarValue| -> Result<_, EngineError> {
                        let mut em = ErrorMask::new(dlen);
                        let c = arith::eval_binary(
                            op,
                            vals,
                            empty,
                            &const_col_for_scalar(lit.clone(), dlen),
                            empty,
                            dlen,
                            dialect,
                            ErrorPolicy::Capture(&mut em),
                        )?;
                        Ok((c, em))
                    };
                    let (c1, e1) = cmp_lit(lo_op, lo_v)?;
                    let (c2, e2) = cmp_lit(hi_op, hi_v)?;
                    logic::eval_logic_cols(
                        BinaryOp::And,
                        &c1,
                        &e1,
                        &c2,
                        &e2,
                        dialect,
                        dlen,
                        ErrorPolicy::Capture(de),
                    )
                },
            )?
        {
            return Ok(out);
        }
        let (c1, e1) = self.cmp_rhs(lo_op, &a, &ae, lo, cap)?;
        let (c2, e2) = self.cmp_rhs(hi_op, &a, &ae, hi, true)?;
        logic::eval_logic_cols(BinaryOp::And, &c1, &e1, &c2, &e2, dialect, self.len, policy)
    }

    #[inline(never)]
    fn eval_in_list(
        &self,
        arg: ExprId,
        start: u32,
        n: u32,
        cap: bool,
        mut policy: ErrorPolicy<'_>,
    ) -> Result<ColumnVector<'src>, EngineError> {
        let items = self.arena.args(start, n);
        if items.is_empty() {
            return Ok(ColumnVector::new(
                LogicalType::Bool,
                ColumnData::FlatBool(vec![0; self.len]),
            ));
        }
        let (a, ae) = self.child(arg, cap)?;
        let dialect = self.dialect;
        let fold_or =
            |eval_item: &mut dyn FnMut(
                ExprId,
                bool,
            )
                -> Result<(ColumnVector<'src>, ErrorMask), EngineError>,
             row_len: usize,
             capture: bool|
             -> Result<(ColumnVector<'src>, ErrorMask), EngineError> {
                let (mut acc, mut acc_err) = eval_item(items[0], capture)?;
                for &id in &items[1..] {
                    let (eq, ee) = eval_item(id, true)?;
                    let mut ne = ErrorMask::new(row_len);
                    acc = logic::eval_logic_cols(
                        BinaryOp::Or,
                        &acc,
                        &acc_err,
                        &eq,
                        &ee,
                        dialect,
                        row_len,
                        policy_for(capture, &mut ne),
                    )?;
                    acc_err = ne;
                }
                Ok((acc, acc_err))
            };
        if items
            .iter()
            .all(|&id| matches!(self.arena.node(id), Some(ExprNode::Lit(_))))
            && let Some(out) = self.try_peel(
                &a,
                &ae,
                a.is_fast_all_valid() || (!a.has_absent() && dialect == EvalDialect::Sql3vl),
                false,
                &mut policy,
                &mut |vals, dlen, empty, de| {
                    let mut eval_lit = |id: ExprId, _: bool| {
                        let Some(ExprNode::Lit(li)) = self.arena.node(id) else {
                            return Err(EngineError::InvalidPlan("literal index out of bounds"));
                        };
                        let val = self
                            .arena
                            .lit(li)
                            .ok_or(EngineError::InvalidPlan("literal index out of bounds"))?;
                        let mut ee = ErrorMask::new(dlen);
                        let eq = arith::eval_binary(
                            BinaryOp::Eq,
                            vals,
                            empty,
                            &const_col_for_scalar(val.clone(), dlen),
                            empty,
                            dlen,
                            dialect,
                            ErrorPolicy::Capture(&mut ee),
                        )?;
                        Ok((eq, ee))
                    };
                    let (acc, acc_err) = fold_or(&mut eval_lit, dlen, true)?;
                    *de = acc_err;
                    Ok(acc)
                },
            )?
        {
            return Ok(out);
        }
        let mut eval_dyn = |id: ExprId, c: bool| self.cmp_rhs(BinaryOp::Eq, &a, &ae, id, c);
        let (acc, acc_err) = fold_or(&mut eval_dyn, self.len, cap)?;
        if let ErrorPolicy::Capture(dst) = policy {
            acc_err
                .entries()
                .iter()
                .for_each(|&(r, c)| dst.set_error(r as usize, c));
        }
        Ok(acc)
    }
}
