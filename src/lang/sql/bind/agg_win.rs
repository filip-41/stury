//! Aggregation, `GROUPING SETS` / `ROLLUP` / `CUBE`, window lowering, and post-aggregate stages.

use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    AggOp, AggregateSpec, BinaryOp, ColId, ExprId, ExprNode, PlanId, PlanOp, SortKey, UnaryOp,
    WindowFrame, WindowOp, WindowSpec,
};
use crate::model::columnar::{LogicalType, ScalarValue};

use super::super::SqlError;
use super::super::ast::*;
use super::expr::{
    canonical_expr, expand_select_aliases, ident_expr, infer_expr_name, map_sql_expr,
    visit_sql_expr,
};
use super::{AliasedExpr, Binder, BoundCol, Scope, sem, unbounded_rows_frame};

const AGG_NAMES: &str = "\
count sum avg mean min max approx_count_distinct approx_distinct \
approx_quantile approx_percentile approx_quantile_rel grouping \
string_agg array_agg list arg_min arg_max any_value \
bool_and every bool_or bit_and bit_or bit_xor \
stddev stddev_samp stddev_pop var_samp variance var_pop \
median quantile_cont quantile_disc";

const ARG_WIN_FNS: &str = "count avg mean sum min max first_value last_value nth_value lag lead";
const FRAMED_AGG_WIN_FNS: &str = "count avg mean sum min max";

const MAX_GROUPING_SETS: usize = 4096;

pub(super) fn is_agg_name(name: &str) -> bool {
    AGG_NAMES.split(' ').any(|a| name.eq_ignore_ascii_case(a))
}

pub(super) fn bind_standard_agg_op(
    lname: &str,
    col: usize,
    distinct: bool,
    arg_ty: &LogicalType,
) -> Option<(AggOp, LogicalType)> {
    let sum_ty = sum_output_type(arg_ty);
    Some(match (lname, distinct) {
        ("count", false) => (AggOp::Count(col), LogicalType::Int64),
        ("count", true) => (AggOp::CountDistinct(col), LogicalType::Int64),
        ("sum", false) => (AggOp::Sum(col), sum_ty),
        ("sum", true) => (AggOp::SumDistinct(col), sum_ty),
        ("avg" | "mean", false) => (AggOp::Avg(col), LogicalType::Float64),
        ("avg" | "mean", true) => (AggOp::AvgDistinct(col), LogicalType::Float64),
        ("min", _) => (AggOp::Min(col), arg_ty.clone()),
        ("max", _) => (AggOp::Max(col), arg_ty.clone()),
        _ => return None,
    })
}

fn sum_output_type(arg_ty: &LogicalType) -> LogicalType {
    match arg_ty.unwrap_dict() {
        LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64 => LogicalType::Decimal {
            precision: 38,
            scale: 0,
        },
        LogicalType::Decimal { scale, .. } => LogicalType::Decimal {
            precision: 38,
            scale: *scale,
        },
        _ => LogicalType::Float64,
    }
}

fn bit_output_type(arg_ty: &LogicalType) -> LogicalType {
    match arg_ty.unwrap_dict() {
        t @ (LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64) => t.clone(),
        _ => LogicalType::Int64,
    }
}

pub(super) fn expr_contains_agg(expr: &SqlExpr) -> bool {
    let mut found = false;
    visit_sql_expr(expr, &mut |e| {
        if !found
            && let ExprKind::Call {
                name, over: None, ..
            } = &e.kind
            && is_agg_name(name)
        {
            found = true;
        }
        !found
    });
    found
}

fn collect_agg_exprs(expr: &SqlExpr, out: &mut Vec<(SqlExpr, SqlExpr)>) {
    visit_sql_expr(expr, &mut |e| {
        if let ExprKind::Call {
            name, over: None, ..
        } = &e.kind
            && is_agg_name(name)
        {
            let sig = canonical_expr(e);
            if !out.iter().any(|(k, _)| k == &sig) {
                out.push((sig, e.clone()));
            }
            return false;
        }
        true
    });
}

fn push_uniq(v: &mut Vec<usize>, x: usize) {
    if !v.contains(&x) {
        v.push(x);
    }
}

fn win_sig_key(e: &SqlExpr, resolved: &WindowClause) -> SqlExpr {
    let mut call = e.clone();
    if let ExprKind::Call { over, .. } = &mut call.kind {
        *over = Some(resolved.clone());
    }
    canonical_expr(&call)
}

fn collect_win_exprs(
    expr: &SqlExpr,
    named: &[NamedWindow],
    out: &mut Vec<(SqlExpr, SqlExpr, WindowClause)>,
) -> Result<(), SqlError> {
    let mut err: Option<SqlError> = None;
    visit_sql_expr(expr, &mut |e| {
        if err.is_some() {
            return false;
        }
        if let ExprKind::Call {
            name,
            distinct,
            filter,
            over: Some(ov),
            ..
        } = &e.kind
        {
            let lname = name.to_ascii_lowercase();
            if *distinct {
                err = Some(sem(
                    e.offset,
                    "DISTINCT is not supported in window functions",
                ));
            } else if filter.is_some() && !FRAMED_AGG_WIN_FNS.split(' ').any(|f| f == lname) {
                err = Some(sem(
                    e.offset,
                    format!(
                        "FILTER clause is not supported on non-aggregate window function '{name}'"
                    ),
                ));
            } else {
                match resolve_window_clause(ov, named, e.offset) {
                    Ok(over) => {
                        let sig = win_sig_key(e, &over);
                        if !out.iter().any(|(k, _, _)| k == &sig) {
                            out.push((sig, e.clone(), over));
                        }
                    }
                    Err(er) => err = Some(er),
                }
            }
            return false;
        }
        true
    });
    err.map_or(Ok(()), Err)
}

fn rewrite_win_expr(
    expr: &SqlExpr,
    named: &[NamedWindow],
    win_map: &[(SqlExpr, String)],
) -> SqlExpr {
    map_sql_expr(expr, &mut |e| {
        if let ExprKind::Call { over: Some(ov), .. } = &e.kind
            && let Ok(resolved) = resolve_window_clause(ov, named, e.offset)
        {
            let sig = win_sig_key(e, &resolved);
            if let Some((_, col_name)) = win_map.iter().find(|(k, _)| k == &sig) {
                return Some(ident_expr(col_name, e.offset));
            }
        }
        None
    })
}

fn resolve_window_clause(
    clause: &WindowClause,
    named: &[NamedWindow],
    offset: usize,
) -> Result<WindowClause, SqlError> {
    let mut chain: Vec<&WindowClause> = vec![clause];
    let mut seen: Vec<&str> = Vec::new();
    let mut cur = clause;
    while let Some(base_name) = &cur.base_name {
        if seen.iter().any(|s| s.eq_ignore_ascii_case(base_name)) {
            return Err(sem(
                offset,
                format!("cyclic named window reference '{base_name}'"),
            ));
        }
        seen.push(base_name.as_str());
        let base = named
            .iter()
            .find(|w| w.name.eq_ignore_ascii_case(base_name))
            .ok_or_else(|| sem(offset, format!("named window '{base_name}' not found")))?;
        chain.push(&base.spec);
        cur = &base.spec;
    }
    let mut merged = chain.pop().unwrap().clone();
    merged.base_name = None;
    for child in chain.into_iter().rev() {
        if !child.partition_by.is_empty() {
            merged.partition_by = child.partition_by.clone();
        }
        if !child.order_by.is_empty() {
            merged.order_by = child.order_by.clone();
        }
        if child.frame.is_some() {
            merged.frame = child.frame;
        }
    }
    Ok(merged)
}

fn cross_grouping_sets(
    existing: &[Vec<usize>],
    added: &[Vec<usize>],
) -> Result<Vec<Vec<usize>>, SqlError> {
    const ERR: &str = "GROUPING SETS / CUBE / ROLLUP exceeds maximum of 4096 grouping sets";
    if existing.is_empty() {
        return (added.len() <= MAX_GROUPING_SETS)
            .then(|| added.to_vec())
            .ok_or_else(|| sem(0, ERR));
    }
    let total = existing
        .len()
        .checked_mul(added.len())
        .filter(|&n| n <= MAX_GROUPING_SETS)
        .ok_or_else(|| sem(0, ERR))?;
    let mut out = Vec::with_capacity(total);
    for a in existing {
        for b in added {
            let mut m = a.clone();
            for &x in b {
                push_uniq(&mut m, x);
            }
            out.push(m);
        }
    }
    Ok(out)
}

fn extract_const_f64(e: &SqlExpr) -> Option<f64> {
    match &e.kind {
        ExprKind::Lit(ScalarValue::Float64(f)) => Some(*f),
        ExprKind::Lit(ScalarValue::Int64(i)) => Some(*i as f64),
        ExprKind::Lit(ScalarValue::Int32(i)) => Some(f64::from(*i)),
        _ => None,
    }
}

fn extract_const_scalar(e: &SqlExpr) -> Option<ScalarValue> {
    match &e.kind {
        ExprKind::Lit(v) => Some(v.clone()),
        ExprKind::Unary(UnaryOp::Neg, arg) => Some(match extract_const_scalar(arg)? {
            ScalarValue::Int32(n) => ScalarValue::Int32(n.checked_neg()?),
            ScalarValue::Int64(n) => ScalarValue::Int64(n.checked_neg()?),
            ScalarValue::Int128(n) => ScalarValue::Int128(n.checked_neg()?),
            ScalarValue::Float64(f) => ScalarValue::Float64(-f),
            ScalarValue::Decimal128 {
                value,
                precision,
                scale,
            } => ScalarValue::Decimal128 {
                value: value.checked_neg()?,
                precision,
                scale,
            },
            _ => return None,
        }),
        _ => None,
    }
}

fn expect_win_i64(e: &SqlExpr, name: &str, what: &str) -> Result<i64, SqlError> {
    match extract_const_scalar(e) {
        Some(ScalarValue::Int64(i)) => Ok(i),
        Some(ScalarValue::Int32(i)) => Ok(i64::from(i)),
        _ => Err(sem(
            e.offset,
            format!("window function '{name}' {what} must be a constant integer"),
        )),
    }
}

struct GroupExpr {
    expr: SqlExpr,
    name: String,
    key: SqlExpr,
    col_idx: Option<usize>,
}

fn find_group(ge: &[GroupExpr], expr: &SqlExpr, in_scope: &Scope) -> Option<usize> {
    let (key, col_idx) = (canonical_expr(expr), in_scope.find_expr_col(expr));
    ge.iter()
        .position(|g| g.key == key || (col_idx.is_some() && g.col_idx == col_idx))
}

fn build_group_exprs(
    group_by: &GroupByClause,
    in_scope: &Scope,
    items: &[AliasedExpr],
) -> Result<(Vec<GroupExpr>, Vec<Vec<usize>>), SqlError> {
    let (mut ge, mut gsets, mut plain_prefix) = (Vec::new(), Vec::<Vec<usize>>::new(), Vec::new());
    let mut add_ge = |e: &SqlExpr| -> usize {
        let resolved = if let ExprKind::Lit(ScalarValue::Int64(ord)) = e.kind
            && let Ok(ord_u) = usize::try_from(ord)
            && (1..=items.len()).contains(&ord_u)
        {
            &items[ord_u - 1].0
        } else {
            e
        };
        if let Some(pos) = find_group(&ge, resolved, in_scope) {
            return pos;
        }
        let base = infer_expr_name(resolved);
        let name = if ge
            .iter()
            .any(|g: &GroupExpr| g.name.eq_ignore_ascii_case(&base))
        {
            format!("_grp_{}", ge.len())
        } else {
            base
        };
        ge.push(GroupExpr {
            expr: resolved.clone(),
            name,
            key: canonical_expr(resolved),
            col_idx: in_scope.find_expr_col(resolved),
        });
        ge.len() - 1
    };

    match group_by {
        GroupByClause::None => {}
        GroupByClause::All => {
            for (e, _) in items {
                if !expr_contains_agg(e) {
                    add_ge(e);
                }
            }
        }
        GroupByClause::Items(gitems) => {
            for gi in gitems {
                if let GroupByItem::Expr(e) = gi {
                    let idx = add_ge(e);
                    if gsets.is_empty() {
                        push_uniq(&mut plain_prefix, idx);
                    } else {
                        for s in &mut gsets {
                            push_uniq(s, idx);
                        }
                    }
                    continue;
                }
                let added = match gi {
                    GroupByItem::Rollup(list) | GroupByItem::Cube(list) => {
                        let idxs: Vec<usize> = list.iter().map(&mut add_ge).collect();
                        if matches!(gi, GroupByItem::Cube(_)) {
                            if idxs.len() > 12 {
                                return Err(sem(
                                    0,
                                    "CUBE exceeds maximum of 4096 grouping sets (at most 12 columns)",
                                ));
                            }
                            AggregateSpec::cube(idxs, Vec::new()).grouping_sets
                        } else {
                            if idxs.len() >= MAX_GROUPING_SETS {
                                return Err(sem(0, "ROLLUP exceeds maximum of 4096 grouping sets"));
                            }
                            AggregateSpec::rollup(idxs, Vec::new()).grouping_sets
                        }
                    }
                    GroupByItem::GroupingSets(sets) => sets
                        .iter()
                        .map(|s| s.iter().map(&mut add_ge).collect())
                        .collect(),
                    GroupByItem::Expr(_) => unreachable!(),
                };
                if gsets.is_empty() && !plain_prefix.is_empty() {
                    gsets.push(core::mem::take(&mut plain_prefix));
                }
                gsets = cross_grouping_sets(&gsets, &added)?;
            }
        }
    }
    Ok((ge, gsets))
}

impl<'a> Binder<'a> {
    fn bind_agg_call(
        &mut self,
        call_expr: &SqlExpr,
        ai: usize,
        in_scope: &Scope,
        group_exprs: &[GroupExpr],
        pre_exprs: &mut Vec<ExprId>,
        pre_cols: &mut Vec<BoundCol>,
    ) -> Result<(AggOp, LogicalType), SqlError> {
        let ExprKind::Call {
            name,
            args,
            star,
            distinct,
            filter,
            ..
        } = &call_expr.kind
        else {
            unreachable!()
        };
        let (lname, offset) = (name.to_ascii_lowercase(), call_expr.offset);
        if lname == "grouping" {
            let (mut mask, mut arr, mut len, mut fits) = (0u64, [0u8; 22], 0usize, true);
            for arg in args {
                if let Some(gpos) = find_group(group_exprs, arg, in_scope) {
                    if gpos < 64 {
                        mask |= 1u64 << gpos;
                    }
                    if len < arr.len()
                        && let Ok(b) = u8::try_from(gpos)
                    {
                        arr[len] = b;
                        len += 1;
                    } else {
                        fits = false;
                    }
                }
            }
            let op = if fits && len > 0 {
                AggOp::GroupingOrdered {
                    args: arr,
                    len: len as u8,
                }
            } else {
                AggOp::Grouping(mask)
            };
            return Ok((op, LogicalType::Int64));
        }
        if lname == "count" && *star && filter.is_none() && !*distinct {
            return Ok((AggOp::CountStar, LogicalType::Int64));
        }
        // Explicit `filter_col` for aggregates that must NOT lower FILTER via CASE WHEN
        // (ARRAY_AGG preserves explicit NULLs; ARG_MIN/ARG_MAX must never let filtered rows win).
        if matches!(lname.as_str(), "array_agg" | "list") {
            if *distinct {
                return Err(sem(
                    offset,
                    format!("DISTINCT is not supported for aggregate '{name}'"),
                ));
            }
            if *star || args.len() != 1 {
                return Err(sem(
                    offset,
                    format!("aggregate '{lname}' requires 1 argument"),
                ));
            }
            let (arg_eid, arg_ty) = self.bind_expr(&args[0], in_scope)?;
            let col_i = pre_exprs.len();
            pre_exprs.push(arg_eid);
            pre_cols.push(BoundCol::bare(format!("_agg_in_{ai}"), arg_ty.clone()));
            let filter_col = if let Some(flt) = filter {
                let (mut f_id, f_ty) = self.bind_expr(flt, in_scope)?;
                if !matches!(f_ty.unwrap_dict(), LogicalType::Bool | LogicalType::Null) {
                    f_id = self.plan.exprs_mut().cast(f_id, LogicalType::Bool);
                }
                let fi = pre_exprs.len();
                pre_exprs.push(f_id);
                pre_cols.push(BoundCol::bare(format!("_agg_flt_{ai}"), LogicalType::Bool));
                Some(fi)
            } else {
                None
            };
            return Ok((
                AggOp::ArrayAgg {
                    col: col_i,
                    filter_col,
                },
                LogicalType::List(alloc::boxed::Box::new(arg_ty.unwrap_dict().clone())),
            ));
        }
        if matches!(lname.as_str(), "arg_min" | "arg_max") {
            if *distinct {
                return Err(sem(
                    offset,
                    format!("DISTINCT is not supported for aggregate '{name}'"),
                ));
            }
            if *star || args.len() != 2 {
                return Err(sem(
                    offset,
                    format!("aggregate '{lname}' requires 2 arguments (val, ord)"),
                ));
            }
            let (val_eid, val_ty) = self.bind_expr(&args[0], in_scope)?;
            let (ord_eid, ord_ty) = self.bind_expr(&args[1], in_scope)?;
            let val_i = pre_exprs.len();
            pre_exprs.push(val_eid);
            pre_cols.push(BoundCol::bare(format!("_agg_in_{ai}"), val_ty.clone()));
            let ord_i = pre_exprs.len();
            pre_exprs.push(ord_eid);
            pre_cols.push(BoundCol::bare(format!("_agg_ord_{ai}"), ord_ty));
            let filter_col = if let Some(flt) = filter {
                let (mut f_id, f_ty) = self.bind_expr(flt, in_scope)?;
                if !matches!(f_ty.unwrap_dict(), LogicalType::Bool | LogicalType::Null) {
                    f_id = self.plan.exprs_mut().cast(f_id, LogicalType::Bool);
                }
                let fi = pre_exprs.len();
                pre_exprs.push(f_id);
                pre_cols.push(BoundCol::bare(format!("_agg_flt_{ai}"), LogicalType::Bool));
                Some(fi)
            } else {
                None
            };
            let op = if lname == "arg_max" {
                AggOp::ArgMax {
                    val: val_i,
                    ord: ord_i,
                    filter_col,
                }
            } else {
                AggOp::ArgMin {
                    val: val_i,
                    ord: ord_i,
                    filter_col,
                }
            };
            return Ok((op, val_ty.unwrap_dict().clone()));
        }
        if lname == "string_agg" {
            if *distinct {
                return Err(sem(
                    offset,
                    "DISTINCT is not supported for aggregate 'string_agg'",
                ));
            }
            if *star || args.len() != 2 {
                return Err(sem(
                    offset,
                    "aggregate 'string_agg' requires 2 arguments (val, sep)",
                ));
            }
            let (val_eid, val_ty) = self.bind_expr(&args[0], in_scope)?;
            let (sep_eid, sep_ty) = self.bind_expr(&args[1], in_scope)?;
            let eff = if let Some(flt) = filter {
                let (f_id, _) = self.bind_expr(flt, in_scope)?;
                self.plan.exprs_mut().case_expr(&[(f_id, val_eid)], None)
            } else {
                val_eid
            };
            let val_i = pre_exprs.len();
            pre_exprs.push(eff);
            pre_cols.push(BoundCol::bare(format!("_agg_in_{ai}"), val_ty));
            let sep_i = pre_exprs.len();
            pre_exprs.push(sep_eid);
            pre_cols.push(BoundCol::bare(format!("_agg_sep_{ai}"), sep_ty));
            return Ok((
                AggOp::StringAgg {
                    col: val_i,
                    sep: sep_i,
                },
                LogicalType::Utf8,
            ));
        }
        let (arg_eid, arg_ty) = if *star {
            if lname != "count" {
                return Err(sem(
                    offset,
                    format!("'*' is only supported for COUNT(*) (not '{name}')"),
                ));
            }
            (
                self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1)),
                LogicalType::Int64,
            )
        } else {
            let first = args
                .first()
                .ok_or_else(|| sem(offset, format!("aggregate '{lname}' requires an argument")))?;
            self.bind_expr(first, in_scope)?
        };
        let eff = if let Some(flt) = filter {
            let (f_id, _) = self.bind_expr(flt, in_scope)?;
            self.plan.exprs_mut().case_expr(&[(f_id, arg_eid)], None)
        } else {
            arg_eid
        };
        let pi = pre_exprs.len();
        pre_exprs.push(eff);
        pre_cols.push(BoundCol::bare(format!("_agg_in_{ai}"), arg_ty.clone()));
        if let Some(res) = bind_standard_agg_op(&lname, pi, *distinct, &arg_ty) {
            return Ok(res);
        }
        match (lname.as_str(), *distinct) {
            ("any_value", false) => Ok((AggOp::AnyValue(pi), arg_ty.unwrap_dict().clone())),
            ("bool_and" | "every", false) => Ok((AggOp::BoolAnd(pi), LogicalType::Bool)),
            ("bool_or", false) => Ok((AggOp::BoolOr(pi), LogicalType::Bool)),
            ("bit_and", false) => Ok((AggOp::BitAnd(pi), bit_output_type(&arg_ty))),
            ("bit_or", false) => Ok((AggOp::BitOr(pi), bit_output_type(&arg_ty))),
            ("bit_xor", false) => Ok((AggOp::BitXor(pi), bit_output_type(&arg_ty))),
            ("stddev" | "stddev_samp", false) => Ok((AggOp::StddevSamp(pi), LogicalType::Float64)),
            ("stddev_pop", false) => Ok((AggOp::StddevPop(pi), LogicalType::Float64)),
            ("var_samp" | "variance", false) => Ok((AggOp::VarSamp(pi), LogicalType::Float64)),
            ("var_pop", false) => Ok((AggOp::VarPop(pi), LogicalType::Float64)),
            ("median", false) => Ok((AggOp::Median(pi), LogicalType::Float64)),
            ("quantile_cont", false) => {
                let q = args
                    .get(1)
                    .and_then(extract_const_f64)
                    .filter(|x| x.is_finite() && (0.0..=1.0).contains(x))
                    .ok_or_else(|| {
                        sem(
                            offset,
                            "QUANTILE_CONT requires a constant quantile q in [0.0, 1.0]",
                        )
                    })?;
                Ok((AggOp::QuantileCont { col: pi, q }, LogicalType::Float64))
            }
            ("quantile_disc", false) => {
                let q = args
                    .get(1)
                    .and_then(extract_const_f64)
                    .filter(|x| x.is_finite() && (0.0..=1.0).contains(x))
                    .ok_or_else(|| {
                        sem(
                            offset,
                            "QUANTILE_DISC requires a constant quantile q in [0.0, 1.0]",
                        )
                    })?;
                Ok((
                    AggOp::QuantileDisc { col: pi, q },
                    arg_ty.unwrap_dict().clone(),
                ))
            }
            ("approx_count_distinct" | "approx_distinct", _) => {
                Ok((AggOp::ApproxCountDistinct(pi), LogicalType::Int64))
            }
            ("approx_quantile" | "approx_percentile", false) => {
                let q = args
                    .get(1)
                    .and_then(extract_const_f64)
                    .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
                    .ok_or_else(|| {
                        sem(
                            offset,
                            "APPROX_QUANTILE requires a numeric quantile in [0, 1]",
                        )
                    })?;
                Ok((AggOp::ApproxQuantile { col: pi, q }, LogicalType::Float64))
            }
            ("approx_quantile_rel", false) => {
                let q = match args.get(1) {
                    Some(arg) => extract_const_f64(arg)
                        .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
                        .ok_or_else(|| {
                            sem(
                                offset,
                                "APPROX_QUANTILE_REL requires a numeric quantile in [0, 1]",
                            )
                        })?,
                    None => 0.5,
                };
                let alpha = match args.get(2) {
                    Some(arg) => extract_const_f64(arg)
                        .filter(|v| v.is_finite() && *v > 0.0)
                        .ok_or_else(|| {
                            sem(
                                offset,
                                "APPROX_QUANTILE_REL requires a finite positive alpha > 0",
                            )
                        })?,
                    None => 0.01,
                };
                Ok((
                    AggOp::ApproxQuantileRel { col: pi, q, alpha },
                    LogicalType::Float64,
                ))
            }
            (_, true) => Err(sem(
                offset,
                format!("DISTINCT is not supported for aggregate '{name}'"),
            )),
            _ => Err(sem(offset, format!("unsupported aggregate '{name}'"))),
        }
    }

    #[allow(clippy::type_complexity)]
    pub(super) fn bind_aggregation(
        &mut self,
        input: PlanId,
        in_scope: &Scope,
        sel: &SelectStmt,
        items: &[AliasedExpr],
    ) -> Result<
        (
            PlanId,
            Scope,
            Vec<AliasedExpr>,
            Option<SqlExpr>,
            Vec<OrderByItem>,
            Option<SqlExpr>,
        ),
        SqlError,
    > {
        let (group_exprs, gsets) = build_group_exprs(&sel.group_by, in_scope, items)?;
        let is_in_or_group = |name: &str| {
            in_scope.has_col(name)
                || group_exprs
                    .iter()
                    .any(|g| g.name.eq_ignore_ascii_case(name))
        };
        let having_resolved = sel
            .having
            .as_ref()
            .map(|h| expand_select_aliases(h, items, &is_in_or_group));
        let qualify_resolved = sel
            .qualify
            .as_ref()
            .map(|q| expand_select_aliases(q, items, &is_in_or_group));

        let mut agg_calls = Vec::new();
        for e in items
            .iter()
            .map(|(e, _)| e)
            .chain(&having_resolved)
            .chain(&qualify_resolved)
            .chain(sel.order_by.iter().map(|o| &o.expr))
        {
            collect_agg_exprs(e, &mut agg_calls);
        }

        let (mut pre_exprs, mut pre_cols, mut post_cols, mut gb_cols) = (
            Vec::new(),
            Vec::new(),
            Vec::new(),
            Vec::with_capacity(group_exprs.len()),
        );
        for g in &group_exprs {
            let (eid, ty) = self.bind_expr(&g.expr, in_scope)?;
            gb_cols.push(pre_exprs.len());
            pre_exprs.push(eid);
            pre_cols.push(BoundCol::bare(g.name.clone(), ty.clone()));
            let mut pc = BoundCol::bare(g.name.clone(), ty);
            if let Some(sc) = g.col_idx.and_then(|ci| in_scope.cols.get(ci)) {
                pc.inherit_tables(sc);
            }
            post_cols.push(pc);
        }

        let (mut agg_ops, mut agg_sigs) = (
            Vec::with_capacity(agg_calls.len()),
            Vec::with_capacity(agg_calls.len()),
        );
        for (ai, (sig_key, call_expr)) in agg_calls.iter().enumerate() {
            let (op, out_ty) = self.bind_agg_call(
                call_expr,
                ai,
                in_scope,
                &group_exprs,
                &mut pre_exprs,
                &mut pre_cols,
            )?;
            let col_name = format!("_agg_{ai}");
            agg_sigs.push((sig_key.clone(), col_name.clone()));
            post_cols.push(BoundCol::bare(col_name, out_ty));
            agg_ops.push(op);
        }

        let pre_id = if pre_exprs.is_empty() {
            input
        } else {
            self.add_project(input, pre_exprs, &Scope { cols: pre_cols })
        };
        let spec = if gsets.is_empty() {
            AggregateSpec::new(gb_cols, agg_ops)
        } else {
            let mapped = gsets
                .into_iter()
                .map(|s| s.into_iter().map(|i| gb_cols[i]).collect())
                .collect();
            AggregateSpec::with_grouping_sets(gb_cols, agg_ops, mapped)
        };
        let post_scope = Scope { cols: post_cols };
        let agg_id = self.add(
            PlanOp::HashAggregate {
                input: pre_id,
                spec,
            },
            &post_scope,
        );
        let rewrite_post = |expr: &SqlExpr| -> SqlExpr {
            map_sql_expr(expr, &mut |sub| {
                if !expr_contains_agg(sub)
                    && let Some(pos) = find_group(&group_exprs, sub, in_scope)
                {
                    return Some(ident_expr(&group_exprs[pos].name, sub.offset));
                }
                if let ExprKind::Call {
                    name, over: None, ..
                } = &sub.kind
                    && is_agg_name(name)
                {
                    let sig = canonical_expr(sub);
                    if let Some((_, col_name)) = agg_sigs.iter().find(|(k, _)| k == &sig) {
                        return Some(ident_expr(col_name, sub.offset));
                    }
                }
                None
            })
        };
        let post_items = items
            .iter()
            .map(|(e, a)| {
                (
                    rewrite_post(e),
                    a.clone().or_else(|| Some(infer_expr_name(e))),
                )
            })
            .collect();
        let post_order = sel
            .order_by
            .iter()
            .map(|oi| OrderByItem {
                expr: rewrite_post(&oi.expr),
                descending: oi.descending,
                nulls_first: oi.nulls_first,
            })
            .collect();
        Ok((
            agg_id,
            post_scope,
            post_items,
            having_resolved.as_ref().map(rewrite_post),
            post_order,
            qualify_resolved.as_ref().map(rewrite_post),
        ))
    }

    fn resolve_distinct_on_col(
        &mut self,
        e: &SqlExpr,
        rewritten: &SqlExpr,
        scope: &Scope,
        proj_exprs: &[ExprId],
        out_cols: &[BoundCol],
    ) -> Result<Result<usize, (ExprId, LogicalType)>, SqlError> {
        let in_res = self.with_suppress_null_missing(|this| this.bind_expr(rewritten, scope));
        if let Ok((eid, ty)) = in_res {
            if let Some(ExprNode::Col(cid)) = self.plan.exprs().node(eid)
                && let Some(pos) = proj_exprs.iter().position(|&pe| {
                    matches!(self.plan.exprs().node(pe), Some(ExprNode::Col(pc)) if pc == cid)
                })
            {
                return Ok(Ok(pos));
            }
            return Ok(Err((eid, ty)));
        }
        let cur_out = Scope {
            cols: out_cols.to_vec(),
        };
        if let Ok((eid, _)) = self.bind_expr(e, &cur_out)
            && let Some(ExprNode::Col(ColId(c))) = self.plan.exprs().node(eid)
        {
            return Ok(Ok(c as usize));
        }
        Ok(Err(self.bind_expr(rewritten, scope)?))
    }

    pub(super) fn bind_post_agg_stages(
        &mut self,
        mut cur: PlanId,
        mut scope: Scope,
        sel: &SelectStmt,
        items: &[(SqlExpr, Option<String>)],
        order_by: &[OrderByItem],
        qualify: Option<&SqlExpr>,
    ) -> Result<(PlanId, Scope), SqlError> {
        let qualify_resolved =
            qualify.map(|q| expand_select_aliases(q, items, &|name| scope.has_col(name)));

        let mut win_calls = Vec::new();
        for e in items
            .iter()
            .map(|(e, _)| e)
            .chain(&qualify_resolved)
            .chain(order_by.iter().map(|o| &o.expr))
        {
            collect_win_exprs(e, &sel.windows, &mut win_calls)?;
        }
        let mut win_map: Vec<(SqlExpr, String)> = Vec::new();
        for (wi, (sig_key, call_expr, clause)) in win_calls.iter().enumerate() {
            let (mut extra_exprs, mut extra_cols) = (Vec::new(), Vec::new());
            let mut part_cols = Vec::with_capacity(clause.partition_by.len());
            for pe in &clause.partition_by {
                part_cols.push(
                    self.bind_and_materialize(pe, &scope, &mut extra_exprs, &mut extra_cols)?
                        .0,
                );
            }
            let mut order_keys = Vec::with_capacity(clause.order_by.len());
            for oi in &clause.order_by {
                let col = self
                    .bind_and_materialize(&oi.expr, &scope, &mut extra_exprs, &mut extra_cols)?
                    .0;
                order_keys.push(SortKey {
                    col,
                    descending: oi.descending,
                    nulls_first: oi.nulls_first.unwrap_or(oi.descending),
                });
            }
            let (win_op, win_ty) =
                self.build_window_op(call_expr, &scope, &mut extra_exprs, &mut extra_cols)?;
            (cur, scope) = self.append_extra_proj(cur, &scope, extra_exprs, extra_cols);
            let frame = clause.frame.unwrap_or_else(|| {
                if order_keys.is_empty() {
                    unbounded_rows_frame()
                } else {
                    WindowFrame::default()
                }
            });
            let wname = format!("_win_{wi}");
            scope.cols.push(BoundCol::bare(wname.clone(), win_ty));
            cur = self.add(
                PlanOp::Window {
                    input: cur,
                    spec: WindowSpec::new(part_cols, order_keys, frame, vec![win_op]),
                },
                &scope,
            );
            win_map.push((sig_key.clone(), wname));
        }

        if let Some(q) = &qualify_resolved {
            let (pred, _) = self.bind_expr(&rewrite_win_expr(q, &sel.windows, &win_map), &scope)?;
            cur = self.add_filter(cur, pred, &scope);
        }

        let (mut proj_exprs, mut out_cols) = (
            Vec::with_capacity(items.len()),
            Vec::with_capacity(items.len()),
        );
        for (e, alias) in items {
            let (eid, ty) = self.bind_expr(&rewrite_win_expr(e, &sel.windows, &win_map), &scope)?;
            proj_exprs.push(eid);
            let mut bc = BoundCol::bare(alias.clone().unwrap_or_else(|| infer_expr_name(e)), ty);
            if let Some(ExprNode::Col(ColId(c))) = self.plan.exprs().node(eid)
                && let Some(sc) = scope.cols.get(c as usize)
            {
                bc.inherit_tables(sc);
            }
            out_cols.push(bc);
        }
        let visible_count = proj_exprs.len();
        let visible_scope = Scope {
            cols: out_cols.clone(),
        };
        let (mut hidden_order_cols, mut has_hidden) = (Vec::with_capacity(order_by.len()), false);
        for oi in order_by {
            if matches!(oi.expr.kind, ExprKind::Lit(ScalarValue::Int64(_)))
                || self.bind_expr_probe(&oi.expr, &visible_scope).is_ok()
            {
                hidden_order_cols.push(None);
                continue;
            }
            if matches!(sel.distinct, DistinctClause::All) {
                let ok_key = canonical_expr(&oi.expr);
                if let Some(pos) = items.iter().position(|(e, _)| canonical_expr(e) == ok_key) {
                    hidden_order_cols.push(Some(pos));
                    continue;
                }
                return Err(sem(
                    oi.expr.offset,
                    "for SELECT DISTINCT, ORDER BY expressions must appear in select list",
                ));
            }
            let rewritten = rewrite_win_expr(&oi.expr, &sel.windows, &win_map);
            let hcol =
                match self.with_suppress_null_missing(|this| this.bind_expr(&rewritten, &scope)) {
                    Ok((eid, ty)) => {
                        let idx = proj_exprs.len();
                        proj_exprs.push(eid);
                        out_cols.push(BoundCol::bare(format!("_ord_{idx}"), ty));
                        has_hidden = true;
                        Some(idx)
                    }
                    Err(e) if e.message.contains("not found") => None,
                    Err(e) => return Err(e),
                };
            hidden_order_cols.push(hcol);
        }

        let distinct_on_cols = if let DistinctClause::On(exprs) = &sel.distinct {
            let mut on_cols = Vec::with_capacity(exprs.len());
            for e in exprs {
                let rewritten = rewrite_win_expr(e, &sel.windows, &win_map);
                let col = match self.resolve_distinct_on_col(
                    e,
                    &rewritten,
                    &scope,
                    &proj_exprs,
                    &out_cols,
                )? {
                    Ok(pos) => pos,
                    Err((eid, ty)) => {
                        let idx = proj_exprs.len();
                        proj_exprs.push(eid);
                        out_cols.push(BoundCol::bare(format!("_don_{idx}"), ty));
                        has_hidden = true;
                        idx
                    }
                };
                on_cols.push(col);
            }
            Some(on_cols)
        } else {
            None
        };

        let proj_scope = Scope {
            cols: out_cols.clone(),
        };
        cur = self.add_project(cur, proj_exprs, &proj_scope);

        let expanded_all: Vec<OrderByItem>;
        let eff_order_by = if let Some((descending, nulls_first)) = sel.order_by_all {
            expanded_all = (1..=visible_count)
                .map(|pos| OrderByItem {
                    expr: SqlExpr {
                        kind: ExprKind::Lit(ScalarValue::Int64(pos as i64)),
                        offset: 0,
                    },
                    descending,
                    nulls_first,
                })
                .collect();
            &expanded_all[..]
        } else {
            order_by
        };

        match &sel.distinct {
            DistinctClause::None => {}
            DistinctClause::All => cur = self.add_distinct(cur, &proj_scope),
            DistinctClause::On(_) => {
                let on_cols = distinct_on_cols.unwrap_or_default();
                let (win_keys, extra_exprs, extra_cols) = self.resolve_order_keys(
                    &proj_scope,
                    eff_order_by,
                    &hidden_order_cols,
                    visible_count,
                )?;
                let (next_cur, mut wscope) =
                    self.append_extra_proj(cur, &proj_scope, extra_exprs, extra_cols);
                let rn_col = wscope.cols.len();
                wscope
                    .cols
                    .push(BoundCol::bare("_don_rn", LogicalType::Int64));
                cur = self.add(
                    PlanOp::Window {
                        input: next_cur,
                        spec: WindowSpec::new(
                            on_cols,
                            win_keys,
                            unbounded_rows_frame(),
                            vec![WindowOp::RowNumber],
                        ),
                    },
                    &wscope,
                );
                let rn_ref = self.plan.exprs_mut().col(ColId(rn_col as u32));
                let one = self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1));
                let pred = self.plan.exprs_mut().binary(BinaryOp::Eq, rn_ref, one);
                cur = self.add_filter(cur, pred, &wscope);
                cur = self.add_col_project(cur, 0..proj_scope.cols.len(), &proj_scope);
            }
        }
        cur = self.apply_order_limit(
            cur,
            &proj_scope,
            eff_order_by,
            None,
            sel.limit,
            sel.offset,
            &hidden_order_cols,
            visible_count,
        )?;

        if has_hidden {
            let trimmed = Scope {
                cols: out_cols[..visible_count].to_vec(),
            };
            cur = self.add_col_project(cur, 0..visible_count, &trimmed);
            Ok((cur, trimmed))
        } else {
            Ok((cur, proj_scope))
        }
    }

    fn build_window_op(
        &mut self,
        call_expr: &SqlExpr,
        scope: &Scope,
        extra_exprs: &mut Vec<ExprId>,
        extra_cols: &mut Vec<BoundCol>,
    ) -> Result<(WindowOp, LogicalType), SqlError> {
        let ExprKind::Call {
            name,
            args,
            star,
            null_treatment: nt,
            filter,
            ..
        } = &call_expr.kind
        else {
            unreachable!()
        };
        let (lname, offset, nt) = (name.to_ascii_lowercase(), call_expr.offset, *nt);
        if let Some(pair) = match lname.as_str() {
            "row_number" => Some((WindowOp::RowNumber, LogicalType::Int64)),
            "rank" => Some((WindowOp::Rank, LogicalType::Int64)),
            "dense_rank" => Some((WindowOp::DenseRank, LogicalType::Int64)),
            "percent_rank" => Some((WindowOp::PercentRank, LogicalType::Float64)),
            "cume_dist" => Some((WindowOp::CumeDist, LogicalType::Float64)),
            _ => None,
        } {
            if !args.is_empty() || *star {
                return Err(sem(
                    offset,
                    format!("window function '{name}' takes no arguments"),
                ));
            }
            return Ok(pair);
        }
        if lname == "count" && *star {
            if let Some(flt) = filter {
                let (f_id, _) = self.bind_expr(flt, scope)?;
                let one = self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1));
                let ce = self.plan.exprs_mut().case_expr(&[(f_id, one)], None);
                let col = super::expr::materialize_col(
                    &self.plan,
                    ce,
                    LogicalType::Int64,
                    scope,
                    extra_exprs,
                    extra_cols,
                );
                return Ok((WindowOp::Count(col), LogicalType::Int64));
            }
            return Ok((WindowOp::CountStar, LogicalType::Int64));
        }
        if !ARG_WIN_FNS.split(' ').any(|f| f == lname) {
            return Err(sem(offset, format!("unsupported window function '{name}'")));
        }
        let arg = args.first().ok_or_else(|| {
            sem(
                offset,
                format!("window function '{name}' requires an argument"),
            )
        })?;
        let (col, ty) = if let Some(flt) = filter {
            let (f_id, _) = self.bind_expr(flt, scope)?;
            let (a_id, a_ty) = self.bind_expr(arg, scope)?;
            let ce = self.plan.exprs_mut().case_expr(&[(f_id, a_id)], None);
            let col = super::expr::materialize_col(
                &self.plan,
                ce,
                a_ty.clone(),
                scope,
                extra_exprs,
                extra_cols,
            );
            (col, a_ty)
        } else {
            self.bind_and_materialize(arg, scope, extra_exprs, extra_cols)?
        };
        Ok(match lname.as_str() {
            "count" => (WindowOp::Count(col), LogicalType::Int64),
            "avg" | "mean" => (WindowOp::Avg(col), LogicalType::Float64),
            "sum" => (WindowOp::Sum(col), sum_output_type(&ty)),
            "min" => (WindowOp::Min(col), ty),
            "max" => (WindowOp::Max(col), ty),
            "first_value" => (
                WindowOp::FirstValue {
                    col,
                    null_treatment: nt,
                },
                ty,
            ),
            "last_value" => (
                WindowOp::LastValue {
                    col,
                    null_treatment: nt,
                },
                ty,
            ),
            "nth_value" => {
                let arg1 = args.get(1).ok_or_else(|| {
                    sem(offset, "window function 'nth_value' requires 2 arguments")
                })?;
                let n = usize::try_from(expect_win_i64(arg1, "nth_value", "position")?.max(0))
                    .unwrap_or(usize::MAX);
                (
                    WindowOp::NthValue {
                        col,
                        n,
                        null_treatment: nt,
                    },
                    ty,
                )
            }
            "lag" | "lead" => {
                let mut is_lag = lname == "lag";
                let off_n = match args.get(1) {
                    None => 1usize,
                    Some(arg1) => {
                        let raw = expect_win_i64(arg1, name, "offset")?;
                        if raw < 0 {
                            is_lag = !is_lag;
                        }
                        usize::try_from(raw.unsigned_abs()).unwrap_or(usize::MAX)
                    }
                };
                let default = args
                    .get(2)
                    .map(|arg2| {
                        extract_const_scalar(arg2).ok_or_else(|| {
                            sem(
                                arg2.offset,
                                format!("window function '{name}' default value must be a constant expression"),
                            )
                        })
                    })
                    .transpose()?;
                let op = if is_lag {
                    WindowOp::Lag {
                        col,
                        offset: off_n,
                        default,
                        null_treatment: nt,
                    }
                } else {
                    WindowOp::Lead {
                        col,
                        offset: off_n,
                        default,
                        null_treatment: nt,
                    }
                };
                (op, ty)
            }
            _ => unreachable!("checked above"),
        })
    }
}
