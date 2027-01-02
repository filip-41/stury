//! Aggregation, `GROUPING SETS` / `ROLLUP` / `CUBE`, window lowering, and post-aggregate stages.

use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    AggOp, AggregateSpec, BinaryOp, ColId, EvalDialect, ExprId, ExprNode, PlanId, PlanOp, SortKey,
    WindowFrame, WindowOp, WindowSpec,
};
use crate::model::columnar::{LogicalType, ScalarValue};

use super::super::SqlError;
use super::super::ast::*;
use super::expr::{
    canonical_expr, eval_const_f64, eval_const_scalar, expand_select_aliases, ident_expr,
    infer_expr_name, map_sql_expr,
};
use super::{
    AliasedExpr, Binder, BoundCol, Scope, expand_order_by_all, fmt_qual, sem, unbounded_rows_frame,
};

pub(super) const AGG_NAMES: &[&str] = &[
    "count",
    "sum",
    "avg",
    "mean",
    "min",
    "max",
    "approx_count_distinct",
    "approx_distinct",
    "approx_quantile",
    "approx_percentile",
    "approx_quantile_rel",
    "grouping",
    "grouping_id",
    "string_agg",
    "group_concat",
    "array_agg",
    "list",
    "arg_min",
    "arg_max",
    "any_value",
    "bool_and",
    "every",
    "bool_or",
    "bit_and",
    "bit_or",
    "bit_xor",
    "stddev",
    "stddev_samp",
    "stddev_pop",
    "var_samp",
    "variance",
    "var_pop",
    "median",
    "quantile_cont",
    "quantile_disc",
    "percentile_cont",
    "percentile_disc",
];

pub(super) const ARG_WIN_FNS: &[&str] = &[
    "count",
    "avg",
    "mean",
    "sum",
    "min",
    "max",
    "first_value",
    "last_value",
    "nth_value",
    "lag",
    "lead",
    "ntile",
];
pub(super) const RANK_WIN_FNS: &[&str] = &[
    "row_number",
    "rank",
    "dense_rank",
    "percent_rank",
    "cume_dist",
];
const FRAMED_AGG_WIN_FNS: &[&str] = &["count", "avg", "mean", "sum", "min", "max"];

const MAX_GROUPING_SETS: usize = 4096;

pub(super) fn is_agg_name(name: &str) -> bool {
    AGG_NAMES.iter().any(|a| name.eq_ignore_ascii_case(a))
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
        *over = Some(alloc::boxed::Box::new(resolved.clone()));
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
            order_by,
            filter,
            over: Some(ov),
            ..
        } = &e.kind
        {
            let lname = name.to_ascii_lowercase();
            if order_by.as_deref().is_some_and(|ob| !ob.0.is_empty()) {
                err = Some(sem(
                    e.offset,
                    format!(
                        "ORDER BY inside window function '{name}' is not supported; use OVER (ORDER BY ...)"
                    ),
                ));
            } else if *distinct && lname != "count" {
                err = Some(sem(
                    e.offset,
                    "DISTINCT is only supported for COUNT(DISTINCT ...) in window functions",
                ));
            } else if filter.is_some() && !FRAMED_AGG_WIN_FNS.contains(&lname.as_str()) {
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

fn expect_win_i64(e: &SqlExpr, name: &str, what: &str) -> Result<i64, SqlError> {
    match eval_const_scalar(e) {
        Some(ScalarValue::Int64(i)) => Ok(i),
        Some(ScalarValue::Int32(i)) => Ok(i64::from(i)),
        _ => Err(sem(
            e.offset,
            format!("window function '{name}' {what} must be a constant integer"),
        )),
    }
}

fn reject_distinct(distinct: bool, offset: usize, name: &str) -> Result<(), SqlError> {
    if distinct {
        return Err(sem(
            offset,
            format!("DISTINCT is not supported for aggregate '{name}'"),
        ));
    }
    Ok(())
}

fn parse_quantile_arg(arg: Option<&SqlExpr>, offset: usize, name: &str) -> Result<f64, SqlError> {
    arg.and_then(eval_const_f64)
        .filter(|x| x.is_finite() && (0.0..=1.0).contains(x))
        .ok_or_else(|| {
            sem(
                offset,
                format!("{name} requires a constant quantile q in [0.0, 1.0]"),
            )
        })
}

fn push_agg_input(
    pre_exprs: &mut Vec<ExprId>,
    pre_cols: &mut Vec<BoundCol>,
    prefix: &str,
    ai: usize,
    eid: ExprId,
    ty: LogicalType,
) -> usize {
    let idx = pre_exprs.len();
    pre_exprs.push(eid);
    pre_cols.push(BoundCol::bare(format!("{prefix}_{ai}"), ty));
    idx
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
    let is_in_col = |n: &str| in_scope.has_visible_col(n);
    let mut add_ge = |e: &SqlExpr| -> usize {
        let expanded: SqlExpr;
        let resolved = if let ExprKind::Lit(ScalarValue::Int64(ord)) = e.kind
            && let Ok(ord_u) = usize::try_from(ord)
            && (1..=items.len()).contains(&ord_u)
        {
            &items[ord_u - 1].0
        } else {
            expanded = expand_select_aliases(e, items, &is_in_col);
            &expanded
        };
        if let Some(pos) = find_group(&ge, resolved, in_scope) {
            return pos;
        }
        let base = match resolved.kind {
            ExprKind::BoundColIdx(idx) => in_scope
                .cols
                .get(idx)
                .map_or_else(|| infer_expr_name(resolved), |c| c.name.clone()),
            _ => infer_expr_name(resolved),
        };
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
    fn bind_agg_order_keys(
        &mut self,
        ai: usize,
        order_by: &[OrderByItem],
        in_scope: &Scope,
        pre_exprs: &mut Vec<ExprId>,
        pre_cols: &mut Vec<BoundCol>,
    ) -> Result<([(u32, u8); 4], u8), SqlError> {
        let mut order_keys = [(0u32, 0u8); 4];
        for (oi, item) in order_by.iter().enumerate() {
            let (oeid, oty) = self.bind_expr(&item.expr, in_scope)?;
            let ocol = push_agg_input(pre_exprs, pre_cols, "_agg_ord", ai * 4 + oi, oeid, oty);
            let flags = u8::from(item.descending)
                | (u8::from(item.nulls_first.unwrap_or(item.descending)) << 1);
            order_keys[oi] = (ocol as u32, flags);
        }
        Ok((order_keys, order_by.len() as u8))
    }

    fn bind_agg_filter_col(
        &mut self,
        filter: Option<&SqlExpr>,
        ai: usize,
        in_scope: &Scope,
        pre_exprs: &mut Vec<ExprId>,
        pre_cols: &mut Vec<BoundCol>,
    ) -> Result<Option<usize>, SqlError> {
        let Some(flt) = filter else {
            return Ok(None);
        };
        let (mut f_id, f_ty) = self.bind_expr(flt, in_scope)?;
        if !matches!(f_ty.unwrap_dict(), LogicalType::Bool | LogicalType::Null) {
            f_id = self.plan.exprs_mut().cast(f_id, LogicalType::Bool);
        }
        Ok(Some(push_agg_input(
            pre_exprs,
            pre_cols,
            "_agg_flt",
            ai,
            f_id,
            LogicalType::Bool,
        )))
    }

    fn wrap_filtered_expr(
        &mut self,
        filter: Option<&SqlExpr>,
        val_eid: ExprId,
        scope: &Scope,
    ) -> Result<ExprId, SqlError> {
        let Some(flt) = filter else {
            return Ok(val_eid);
        };
        let (f_id, _) = self.bind_expr(flt, scope)?;
        Ok(self.plan.exprs_mut().case_expr(&[(f_id, val_eid)], None))
    }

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
            order_by,
            filter,
            ..
        } = &call_expr.kind
        else {
            unreachable!()
        };
        let (lname, offset) = (name.to_ascii_lowercase(), call_expr.offset);
        let order_by: &[OrderByItem] = order_by.as_deref().map_or(&[], |ob| ob.0.as_slice());
        if !order_by.is_empty()
            && !matches!(
                lname.as_str(),
                "array_agg"
                    | "list"
                    | "string_agg"
                    | "group_concat"
                    | "percentile_cont"
                    | "percentile_disc"
            )
        {
            return Err(sem(
                offset,
                format!(
                    "ORDER BY inside aggregate '{name}' is only supported for ARRAY_AGG, STRING_AGG, PERCENTILE_CONT, and PERCENTILE_DISC"
                ),
            ));
        }
        if order_by.len() > 4 {
            return Err(sem(
                offset,
                format!("ORDER BY inside aggregate '{name}' supports at most 4 sort keys"),
            ));
        }
        if matches!(lname.as_str(), "grouping" | "grouping_id") {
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
        let check_fixed = |n: usize, desc: &str, dname: &str| {
            reject_distinct(*distinct, offset, dname)?;
            if *star || args.len() != n {
                return Err(sem(offset, format!("aggregate '{lname}' requires {desc}")));
            }
            Ok(())
        };
        // Explicit `filter_col` for aggregates that must NOT lower FILTER via CASE WHEN
        // (ARRAY_AGG preserves explicit NULLs; ARG_MIN/ARG_MAX must never let filtered rows win).
        if matches!(lname.as_str(), "array_agg" | "list") {
            if *star || args.len() != 1 {
                return Err(sem(
                    offset,
                    format!("aggregate '{lname}' requires 1 argument"),
                ));
            }
            let (arg_eid, arg_ty) = self.bind_expr(&args[0], in_scope)?;
            let col = push_agg_input(pre_exprs, pre_cols, "_agg_in", ai, arg_eid, arg_ty.clone());
            let filter_col =
                self.bind_agg_filter_col(filter.as_deref(), ai, in_scope, pre_exprs, pre_cols)?;
            let out_ty = LogicalType::List(alloc::boxed::Box::new(arg_ty.unwrap_dict().clone()));
            if !*distinct && order_by.is_empty() {
                return Ok((AggOp::ArrayAgg { col, filter_col }, out_ty));
            }
            let (order_keys, order_len) =
                self.bind_agg_order_keys(ai, order_by, in_scope, pre_exprs, pre_cols)?;
            return Ok((
                AggOp::ArrayAggExt {
                    col,
                    filter_col,
                    distinct: *distinct,
                    order_keys,
                    order_len,
                },
                out_ty,
            ));
        }
        if matches!(lname.as_str(), "arg_min" | "arg_max") {
            check_fixed(2, "2 arguments (val, ord)", name)?;
            let ((val_eid, val_ty), (ord_eid, ord_ty)) = (
                self.bind_expr(&args[0], in_scope)?,
                self.bind_expr(&args[1], in_scope)?,
            );
            let val = push_agg_input(pre_exprs, pre_cols, "_agg_in", ai, val_eid, val_ty.clone());
            let ord = push_agg_input(pre_exprs, pre_cols, "_agg_ord", ai, ord_eid, ord_ty);
            let filter_col =
                self.bind_agg_filter_col(filter.as_deref(), ai, in_scope, pre_exprs, pre_cols)?;
            let op = if lname == "arg_max" {
                AggOp::ArgMax {
                    val,
                    ord,
                    filter_col,
                }
            } else {
                AggOp::ArgMin {
                    val,
                    ord,
                    filter_col,
                }
            };
            return Ok((op, val_ty.unwrap_dict().clone()));
        }
        if matches!(lname.as_str(), "string_agg" | "group_concat") {
            if *star || args.is_empty() || args.len() > 2 {
                return Err(sem(
                    offset,
                    format!("aggregate '{lname}' requires 1 or 2 arguments (val[, sep])"),
                ));
            }
            let (val_eid, val_ty) = self.bind_expr(&args[0], in_scope)?;
            let (sep_eid, sep_ty) = if let Some(s) = args.get(1) {
                self.bind_expr(s, in_scope)?
            } else {
                (
                    self.plan
                        .exprs_mut()
                        .lit_expr(ScalarValue::Utf8(String::from(","))),
                    LogicalType::Utf8,
                )
            };
            let eff = self.wrap_filtered_expr(filter.as_deref(), val_eid, in_scope)?;
            let col = push_agg_input(pre_exprs, pre_cols, "_agg_in", ai, eff, val_ty);
            let sep = push_agg_input(pre_exprs, pre_cols, "_agg_sep", ai, sep_eid, sep_ty);
            if !*distinct && order_by.is_empty() {
                return Ok((AggOp::StringAgg { col, sep }, LogicalType::Utf8));
            }
            let (order_keys, order_len) =
                self.bind_agg_order_keys(ai, order_by, in_scope, pre_exprs, pre_cols)?;
            return Ok((
                AggOp::StringAggExt {
                    col,
                    sep,
                    distinct: *distinct,
                    order_keys,
                    order_len,
                },
                LogicalType::Utf8,
            ));
        }
        if matches!(lname.as_str(), "percentile_cont" | "percentile_disc") {
            reject_distinct(*distinct, offset, name)?;
            if *star || args.len() != 1 {
                return Err(sem(
                    offset,
                    format!("{lname} expects 1 quantile fraction argument"),
                ));
            }
            if order_by.len() != 1 {
                return Err(sem(
                    offset,
                    format!("{lname} requires WITHIN GROUP (ORDER BY <expr>)"),
                ));
            }
            let mut qv = parse_quantile_arg(args.first(), offset, &lname)?;
            if order_by[0].descending {
                qv = 1.0 - qv;
                if lname == "percentile_disc" && qv > 0.0 && qv < 1.0 {
                    qv = qv.next_up();
                }
            }
            let (ord_eid, ord_ty) = self.bind_expr(&order_by[0].expr, in_scope)?;
            let eff = self.wrap_filtered_expr(filter.as_deref(), ord_eid, in_scope)?;
            let pi = push_agg_input(pre_exprs, pre_cols, "_agg_in", ai, eff, ord_ty.clone());
            return Ok(if lname == "percentile_cont" {
                (AggOp::QuantileCont { col: pi, q: qv }, LogicalType::Float64)
            } else {
                (
                    AggOp::QuantileDisc { col: pi, q: qv },
                    ord_ty.unwrap_dict().clone(),
                )
            });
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
        let eff = self.wrap_filtered_expr(filter.as_deref(), arg_eid, in_scope)?;
        let pi = push_agg_input(pre_exprs, pre_cols, "_agg_in", ai, eff, arg_ty.clone());
        if let Some(res) =
            crate::lang::bind_standard_agg_op(&lname, pi, *distinct, &arg_ty, EvalDialect::Sql3vl)
        {
            return Ok(res);
        }
        if matches!(lname.as_str(), "approx_count_distinct" | "approx_distinct") {
            return Ok((AggOp::ApproxCountDistinct(pi), LogicalType::Int64));
        }
        reject_distinct(*distinct, offset, name)?;
        let q = |label| parse_quantile_arg(args.get(1), offset, label);
        Ok(match lname.as_str() {
            "any_value" => (AggOp::AnyValue(pi), arg_ty.unwrap_dict().clone()),
            "bool_and" | "every" => (AggOp::BoolAnd(pi), LogicalType::Bool),
            "bool_or" => (AggOp::BoolOr(pi), LogicalType::Bool),
            "bit_and" => (AggOp::BitAnd(pi), bit_output_type(&arg_ty)),
            "bit_or" => (AggOp::BitOr(pi), bit_output_type(&arg_ty)),
            "bit_xor" => (AggOp::BitXor(pi), bit_output_type(&arg_ty)),
            "stddev" | "stddev_samp" => (AggOp::StddevSamp(pi), LogicalType::Float64),
            "stddev_pop" => (AggOp::StddevPop(pi), LogicalType::Float64),
            "var_samp" | "variance" => (AggOp::VarSamp(pi), LogicalType::Float64),
            "var_pop" => (AggOp::VarPop(pi), LogicalType::Float64),
            "median" => (
                AggOp::QuantileCont { col: pi, q: 0.5 },
                LogicalType::Float64,
            ),
            "quantile_cont" => (
                AggOp::QuantileCont {
                    col: pi,
                    q: q("QUANTILE_CONT")?,
                },
                LogicalType::Float64,
            ),
            "quantile_disc" => (
                AggOp::QuantileDisc {
                    col: pi,
                    q: q("QUANTILE_DISC")?,
                },
                arg_ty.unwrap_dict().clone(),
            ),
            "approx_quantile" | "approx_percentile" => (
                AggOp::ApproxQuantile {
                    col: pi,
                    q: q("APPROX_QUANTILE")?,
                },
                LogicalType::Float64,
            ),
            "approx_quantile_rel" => {
                let qv = args.get(1).map_or(Ok(0.5), |a| {
                    parse_quantile_arg(Some(a), offset, "APPROX_QUANTILE_REL")
                })?;
                let alpha = args.get(2).map_or(Ok(0.01), |a| {
                    eval_const_f64(a)
                        .filter(|v| v.is_finite() && *v > 0.0)
                        .ok_or_else(|| {
                            sem(
                                offset,
                                "APPROX_QUANTILE_REL requires a finite positive alpha > 0",
                            )
                        })
                })?;
                (
                    AggOp::ApproxQuantileRel {
                        col: pi,
                        q: qv,
                        alpha,
                    },
                    LogicalType::Float64,
                )
            }
            _ => return Err(sem(offset, format!("unsupported aggregate '{name}'"))),
        })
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
            in_scope.has_visible_col(name)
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
            .chain(sel.order_limit.order_by.iter().map(|o| &o.expr))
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
        let rewrite_post = |expr: &SqlExpr| -> Result<SqlExpr, SqlError> {
            let mut err: Option<SqlError> = None;
            let mut out = expr.clone();
            visit_sql_expr_mut(&mut out, &mut |sub| {
                if err.is_some() {
                    return false;
                }
                if !expr_contains_agg(sub)
                    && let Some(pos) = find_group(&group_exprs, sub, in_scope)
                {
                    *sub = ident_expr(&group_exprs[pos].name, sub.offset);
                    return false;
                }
                if let ExprKind::Call {
                    name, over: None, ..
                } = &sub.kind
                    && is_agg_name(name)
                {
                    let sig = canonical_expr(sub);
                    if let Some((_, col_name)) = agg_sigs.iter().find(|(k, _)| k == &sig) {
                        *sub = ident_expr(col_name, sub.offset);
                        return false;
                    }
                }
                if let ExprKind::BoundColIdx(idx) = &sub.kind {
                    err = Some(match in_scope.cols.get(*idx) {
                        Some(c) => sem(
                            sub.offset,
                            format!(
                                "column '{}' must appear in the GROUP BY clause or be used in an aggregate function",
                                fmt_qual(c.table.as_deref(), &c.name)
                            ),
                        ),
                        None => sem(
                            sub.offset,
                            "column must appear in the GROUP BY clause or be used in an aggregate function",
                        ),
                    });
                    return false;
                }
                true
            });
            if let Some(e) = err {
                return Err(e);
            }
            Ok(out)
        };
        let post_items: Vec<AliasedExpr> = items
            .iter()
            .map(|(e, a)| {
                Ok((
                    rewrite_post(e)?,
                    a.clone().or_else(|| Some(infer_expr_name(e))),
                ))
            })
            .collect::<Result<_, SqlError>>()?;
        let post_order: Vec<OrderByItem> = sel
            .order_limit
            .order_by
            .iter()
            .map(|oi| {
                Ok(OrderByItem {
                    expr: rewrite_post(&oi.expr)?,
                    descending: oi.descending,
                    nulls_first: oi.nulls_first,
                })
            })
            .collect::<Result<_, SqlError>>()?;
        let post_having = having_resolved.as_ref().map(&rewrite_post).transpose()?;
        let post_qualify = qualify_resolved.as_ref().map(&rewrite_post).transpose()?;
        Ok((
            agg_id,
            post_scope,
            post_items,
            post_having,
            post_order,
            post_qualify,
        ))
    }

    fn resolve_distinct_on_col(
        &mut self,
        e: &SqlExpr,
        rewritten: &SqlExpr,
        scope: &Scope,
        proj_exprs: &[ExprId],
        out_cols: &[BoundCol],
        visible_count: usize,
    ) -> Result<Result<usize, (ExprId, LogicalType)>, SqlError> {
        let vis_out = &out_cols[..visible_count];
        let find_unique_vis = |name: &str, quoted: bool| -> Option<usize> {
            let mut hit = None;
            for (i, c) in vis_out.iter().enumerate() {
                let name_ok = if quoted {
                    c.name == name
                } else {
                    c.name.eq_ignore_ascii_case(name)
                };
                if !c.hidden && name_ok {
                    if hit.is_some() {
                        return None;
                    }
                    hit = Some(i);
                }
            }
            hit
        };
        if let ExprKind::Ident(name, quoted) = &e.kind
            && matches!(
                scope.find_visible_col(None, name, *quoted, e.offset),
                Ok(None)
            )
            && let Some(c) = find_unique_vis(name, *quoted)
        {
            return Ok(Ok(c));
        }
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
        if let ExprKind::Ident(name, quoted) = &e.kind {
            if let Some(c) = find_unique_vis(name, *quoted) {
                return Ok(Ok(c));
            }
        } else {
            let cur_out = Scope {
                cols: vis_out.to_vec(),
            };
            if let Ok((eid, _)) =
                self.with_suppress_null_missing(|this| this.bind_expr(e, &cur_out))
                && let Some(ExprNode::Col(ColId(c))) = self.plan.exprs().node(eid)
            {
                return Ok(Ok(c as usize));
            }
        }
        if self.options.null_missing_columns {
            return Ok(Err(self.bind_expr(rewritten, scope)?));
        }
        Err(in_res.unwrap_err())
    }

    pub(super) fn bind_post_agg_stages(
        &mut self,
        mut cur: PlanId,
        mut scope: Scope,
        sel: &SelectStmt,
        items: &[(SqlExpr, Option<String>)],
        order_by: Vec<OrderByItem>,
        qualify: Option<&SqlExpr>,
    ) -> Result<(PlanId, Scope), SqlError> {
        let qualify_resolved =
            qualify.map(|q| expand_select_aliases(q, items, &|name| scope.has_visible_col(name)));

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
        for oi in &order_by {
            if self.bind_expr_probe(&oi.expr, &visible_scope, false)
                || (!self.bind_expr_probe(&oi.expr, &scope, false)
                    && self.bind_expr_probe(&oi.expr, &visible_scope, true))
            {
                hidden_order_cols.push(None);
                continue;
            }
            if matches!(sel.distinct, DistinctClause::All) {
                let ok_key = canonical_expr(&oi.expr);
                let ok_col = scope.find_expr_col(&oi.expr);
                if let Some(pos) = items.iter().position(|(e, _)| {
                    canonical_expr(e) == ok_key
                        || (ok_col.is_some() && scope.find_expr_col(e) == ok_col)
                }) {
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
                    visible_count,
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

        let ol = OrderLimit {
            order_by: expand_order_by_all(sel.order_limit.order_by_all, visible_count)
                .unwrap_or(order_by),
            order_by_all: None,
            limit: sel.order_limit.limit,
            offset: sel.order_limit.offset,
        };

        match &sel.distinct {
            DistinctClause::None => {}
            DistinctClause::All => cur = self.add_distinct(cur, &proj_scope),
            DistinctClause::On(_) => {
                let on_cols = distinct_on_cols.unwrap_or_default();
                let (win_keys, extra_exprs, extra_cols) = self.resolve_order_keys(
                    &proj_scope,
                    &ol.order_by,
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
        cur = self.apply_order_limit(cur, &proj_scope, &ol, &hidden_order_cols, visible_count)?;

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
            distinct,
            null_treatment: nt,
            filter,
            ..
        } = &call_expr.kind
        else {
            unreachable!()
        };
        let (lname, offset, nt) = (name.to_ascii_lowercase(), call_expr.offset, *nt);
        if *distinct && lname == "count" {
            if *star || args.len() != 1 {
                return Err(sem(
                    offset,
                    "window function 'COUNT(DISTINCT ...)' requires 1 argument",
                ));
            }
            let (a_id, ty) = self.bind_expr(&args[0], scope)?;
            let eff = self.wrap_filtered_expr(filter.as_deref(), a_id, scope)?;
            let col =
                super::expr::materialize_col(&self.plan, eff, ty, scope, extra_exprs, extra_cols);
            return Ok((WindowOp::CountDistinct(col), LogicalType::Int64));
        }
        if let Some(pair) = crate::lang::lookup_zero_arg_window_op(&lname) {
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
                let one = self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1));
                let ce = self.wrap_filtered_expr(Some(flt), one, scope)?;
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
        if lname == "ntile" {
            if *star || args.len() != 1 {
                return Err(sem(offset, "window function 'ntile' requires 1 argument"));
            }
            let n = expect_win_i64(&args[0], "ntile", "bucket count")?;
            if n <= 0 {
                return Err(sem(
                    args[0].offset,
                    "window function 'ntile' bucket count must be positive",
                ));
            }
            return Ok((
                WindowOp::Ntile(usize::try_from(n).unwrap_or(usize::MAX)),
                LogicalType::Int64,
            ));
        }
        if !ARG_WIN_FNS.contains(&lname.as_str()) {
            return Err(sem(offset, format!("unsupported window function '{name}'")));
        }
        let arg = args.first().ok_or_else(|| {
            sem(
                offset,
                format!("window function '{name}' requires an argument"),
            )
        })?;
        let (a_id, ty) = self.bind_expr(arg, scope)?;
        let eff = self.wrap_filtered_expr(filter.as_deref(), a_id, scope)?;
        let col = super::expr::materialize_col(
            &self.plan,
            eff,
            ty.clone(),
            scope,
            extra_exprs,
            extra_cols,
        );
        let op_name = if lname == "mean" {
            "avg"
        } else {
            lname.as_str()
        };
        if let Some(pair) = crate::lang::lookup_simple_col_window_op(
            op_name,
            col,
            ty.clone(),
            crate::lang::sum_output_type(&ty, EvalDialect::Sql3vl),
            nt,
        ) {
            return Ok(pair);
        }
        Ok(match op_name {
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
                let mut is_lag = op_name == "lag";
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
                        eval_const_scalar(arg2).ok_or_else(|| {
                            sem(
                                arg2.offset,
                                format!("window function '{name}' default value must be a constant expression"),
                            )
                        })
                    })
                    .transpose()?;
                (
                    crate::lang::lag_lead_window_op(is_lag, col, off_n, default, nt),
                    ty,
                )
            }
            _ => unreachable!("checked above"),
        })
    }
}
