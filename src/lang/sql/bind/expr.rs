//! Expression binding, column resolution, and pure AST traversal/rewriting/keying helpers.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    BinaryOp, BuiltinId, ColId, ExprId, ExprNode, FrameInterval, PlanArena, PlanId, PlanOp,
    SubqueryExpr, SubqueryKind, UnaryOp, unify_logical_types as unify_types,
};
use crate::model::columnar::{LogicalType, ScalarValue, TimeUnit};

use super::super::SqlError;
use super::super::ast::*;
use super::{AliasedExpr, Binder, BoundCol, Scope, fmt_qual, sem};

fn scalar_type(v: &ScalarValue) -> LogicalType {
    match v {
        ScalarValue::Struct(_) => LogicalType::Variant,
        other => other.logical_type(),
    }
}

fn is_string_vs_number(a: &LogicalType, b: &LogicalType) -> bool {
    let (a, b) = (a.unwrap_dict(), b.unwrap_dict());
    (matches!(a, LogicalType::Utf8) && b.is_numeric())
        || (a.is_numeric() && matches!(b, LogicalType::Utf8))
}

fn maybe_not(plan: &mut PlanArena, id: ExprId, negated: bool) -> ExprId {
    if negated {
        plan.exprs_mut().unary(UnaryOp::Not, id)
    } else {
        id
    }
}

fn subq_expr(
    plan: &mut PlanArena,
    kind: SubqueryKind,
    plan_id: PlanId,
    outer_cols: Vec<ColId>,
) -> ExprId {
    plan.exprs_mut().subquery_expr(SubqueryExpr {
        kind,
        plan_id,
        outer_cols,
    })
}

fn binary_op_label(op: BinaryOp) -> &'static str {
    match op {
        BinaryOp::Add => "+",
        BinaryOp::Sub => "-",
        BinaryOp::Mul => "*",
        BinaryOp::Div => "/",
        BinaryOp::Mod => "%",
        BinaryOp::Eq => "=",
        BinaryOp::Ne => "!=",
        BinaryOp::Lt => "<",
        BinaryOp::Le => "<=",
        BinaryOp::Gt => ">",
        BinaryOp::Ge => ">=",
        BinaryOp::And => "AND",
        BinaryOp::Or => "OR",
        BinaryOp::RegexMatch => "=~",
    }
}

impl<'a> Binder<'a> {
    pub(super) fn check_strict_str_num(
        &self,
        offset: usize,
        lhs: &LogicalType,
        rhs: &LogicalType,
        ctx: &str,
    ) -> Result<(), SqlError> {
        if self.options.strict_string_number_cmp && is_string_vs_number(lhs, rhs) {
            return Err(sem(
                offset,
                format!(
                    "cannot compare or combine string (VARCHAR) and number in {ctx} without explicit CAST"
                ),
            ));
        }
        Ok(())
    }

    pub(super) fn bind_expr_probe(
        &mut self,
        expr: &SqlExpr,
        scope: &Scope,
        allow_outer: bool,
    ) -> bool {
        match &expr.kind {
            ExprKind::Lit(_) | ExprKind::Interval(_) | ExprKind::Param(_) => true,
            ExprKind::BoundColIdx(idx) => *idx < scope.cols.len(),
            ExprKind::Ident(name, quoted) => {
                match scope.find_col(None, name, *quoted, expr.offset) {
                    Ok(Some(_)) => return true,
                    Err(_) => return false,
                    Ok(None) => {}
                }
                if !*quoted
                    && matches!(
                        name.to_ascii_lowercase().as_str(),
                        "current_date" | "current_timestamp" | "current_time"
                    )
                {
                    return true;
                }
                if allow_outer {
                    for (outer, _) in self.outer_scopes.iter().rev() {
                        match outer.find_col(None, name, *quoted, expr.offset) {
                            Ok(Some(_)) => return true,
                            Err(_) => return false,
                            Ok(None) => {}
                        }
                    }
                }
                false
            }
            _ => {
                let saved_plan = core::mem::take(&mut self.plan);
                let saved_depths = core::mem::take(&mut self.plan_depths);
                let saved_cte_id = self.next_cte_id;
                let saved_params = self.param_names.clone();
                let (saved_outer, saved_corr_lens) = if allow_outer {
                    let lens: Vec<usize> = self
                        .outer_scopes
                        .iter()
                        .map(|(_, corr)| corr.len())
                        .collect();
                    (None, lens)
                } else {
                    (Some(core::mem::take(&mut self.outer_scopes)), Vec::new())
                };
                let ok = self
                    .with_suppress_null_missing(|this| this.bind_expr(expr, scope))
                    .is_ok();
                self.plan = saved_plan;
                self.plan_depths = saved_depths;
                self.next_cte_id = saved_cte_id;
                self.param_names = saved_params;
                if let Some(outer) = saved_outer {
                    self.outer_scopes = outer;
                } else {
                    for ((_, corr), len) in self.outer_scopes.iter_mut().zip(saved_corr_lens) {
                        corr.truncate(len);
                    }
                }
                ok
            }
        }
    }

    pub(super) fn bind_expr(
        &mut self,
        expr: &SqlExpr,
        scope: &Scope,
    ) -> Result<(ExprId, LogicalType), SqlError> {
        self.with_depth(expr.offset, |this| this.bind_expr_inner(expr, scope))
    }

    fn bind_expr_inner(
        &mut self,
        expr: &SqlExpr,
        scope: &Scope,
    ) -> Result<(ExprId, LogicalType), SqlError> {
        match &expr.kind {
            ExprKind::Lit(v) => Ok((self.plan.exprs_mut().lit_expr(v.clone()), scalar_type(v))),
            ExprKind::Interval(iv) => {
                Ok((self.plan.exprs_mut().interval_expr(*iv), LogicalType::Null))
            }
            ExprKind::Param(name) => {
                self.register_param(name);
                Ok((self.plan.exprs_mut().param_expr(name), LogicalType::Variant))
            }
            ExprKind::BoundColIdx(idx) => {
                let Some(col) = scope.cols.get(*idx) else {
                    return Err(sem(
                        expr.offset,
                        format!("internal column index {idx} out of bounds"),
                    ));
                };
                Ok((
                    self.plan.exprs_mut().col(ColId(*idx as u32)),
                    col.ty.clone(),
                ))
            }
            ExprKind::Ident(name, quoted) => {
                if !*quoted {
                    let niladic = match name.to_ascii_lowercase().as_str() {
                        "current_date" => Some((BuiltinId::CurrentDate, LogicalType::Date32)),
                        "current_timestamp" => Some((
                            BuiltinId::CurrentTimestamp,
                            LogicalType::Timestamp64 {
                                unit: crate::model::columnar::TimeUnit::Microsecond,
                                tz_id: 0,
                            },
                        )),
                        "current_time" => Some((BuiltinId::CurrentTime, LogicalType::Utf8)),
                        _ => None,
                    };
                    if let Some((bi, ty)) = niladic
                        && scope.find_col(None, name, false, expr.offset)?.is_none()
                    {
                        return Ok((self.plan.exprs_mut().call(bi, &[]), ty));
                    }
                }
                self.resolve_col_ref(None, name, *quoted, expr.offset, scope)
            }
            ExprKind::CompoundIdent(parts) => {
                if parts.len() >= 2 {
                    match self.with_suppress_null_missing(|this| {
                        this.resolve_col_ref(
                            Some(&parts[0].0),
                            &parts[1].0,
                            parts[1].1,
                            expr.offset,
                            scope,
                        )
                    }) {
                        Ok(found) => {
                            if parts.len() == 2 {
                                return Ok(found);
                            }
                            let syms: Vec<_> = parts[2..]
                                .iter()
                                .map(|(s, _)| self.plan.exprs_mut().intern_sym(s))
                                .collect();
                            return Ok((
                                self.plan.exprs_mut().path_get(found.0, &syms),
                                LogicalType::Variant,
                            ));
                        }
                        Err(e) if e.message.starts_with("ambiguous") => return Err(e),
                        Err(e) => {
                            let is_known_table =
                                scope.cols.iter().any(|c| c.matches_table(&parts[0].0))
                                    || self.outer_scopes.iter().any(|(os, _)| {
                                        os.cols.iter().any(|c| c.matches_table(&parts[0].0))
                                    });
                            if is_known_table && !scope.has_visible_col(&parts[0].0) {
                                return Err(e);
                            }
                        }
                    }
                }
                let (base_id, _) =
                    self.resolve_col_ref(None, &parts[0].0, parts[0].1, expr.offset, scope)?;
                let syms: Vec<_> = parts[1..]
                    .iter()
                    .map(|(s, _)| self.plan.exprs_mut().intern_sym(s))
                    .collect();
                Ok((
                    self.plan.exprs_mut().path_get(base_id, &syms),
                    LogicalType::Variant,
                ))
            }
            ExprKind::Unary(op, arg) => {
                let (a, aty) = self.bind_expr(arg, scope)?;
                let out_ty = if *op == UnaryOp::Neg {
                    aty
                } else {
                    LogicalType::Bool
                };
                Ok((self.plan.exprs_mut().unary(*op, a), out_ty))
            }
            ExprKind::Concat(lhs, rhs) => {
                let mut flat = Vec::new();
                collect_concat_parts(lhs, &mut flat);
                collect_concat_parts(rhs, &mut flat);
                let bound = flat
                    .into_iter()
                    .map(|p| Ok(self.bind_expr(p, scope)?.0))
                    .collect::<Result<Vec<_>, SqlError>>()?;
                Ok((
                    self.plan.exprs_mut().call(BuiltinId::ConcatStrict, &bound),
                    LogicalType::Utf8,
                ))
            }
            ExprKind::Binary(op, lhs, rhs) => {
                if matches!(op, BinaryOp::Add | BinaryOp::Sub)
                    && let ExprKind::Interval(iv) = rhs.kind
                {
                    let (l, lty) = self.bind_expr(lhs, scope)?;
                    let (r, _) = self.bind_expr(rhs, scope)?;
                    let bi = if *op == BinaryOp::Add {
                        BuiltinId::IntervalAdd
                    } else {
                        BuiltinId::IntervalSub
                    };
                    let ty = if lty.unwrap_dict() == &LogicalType::Date32 && iv.nanos == 0 {
                        LogicalType::Date32
                    } else {
                        LogicalType::Timestamp64 {
                            unit: TimeUnit::Microsecond,
                            tz_id: 0,
                        }
                    };
                    return Ok((self.plan.exprs_mut().call(bi, &[l, r]), ty));
                }
                let (l, lty) = self.bind_expr(lhs, scope)?;
                let (r, rty) = self.bind_expr(rhs, scope)?;
                if *op == BinaryOp::Sub
                    && lty.unwrap_dict() == &LogicalType::Date32
                    && rty.unwrap_dict() == &LogicalType::Date32
                {
                    let unit = self
                        .plan
                        .exprs_mut()
                        .lit_expr(ScalarValue::Utf8(String::from("day")));
                    return Ok((
                        self.plan
                            .exprs_mut()
                            .call(BuiltinId::DateDiff, &[unit, r, l]),
                        LogicalType::Int64,
                    ));
                }
                if op.to_cmp_op().is_some()
                    || matches!(
                        op,
                        BinaryOp::Add
                            | BinaryOp::Sub
                            | BinaryOp::Mul
                            | BinaryOp::Div
                            | BinaryOp::Mod
                    )
                {
                    self.check_strict_str_num(
                        expr.offset,
                        &lty,
                        &rty,
                        &format!("operator '{}'", binary_op_label(*op)),
                    )?;
                }
                let ty = if op.to_cmp_op().is_some() || matches!(op, BinaryOp::And | BinaryOp::Or) {
                    LogicalType::Bool
                } else {
                    unify_types(&lty, &rty)
                };
                Ok((self.plan.exprs_mut().binary(*op, l, r), ty))
            }
            ExprKind::IsDistinctFrom(lhs, rhs, negated) => {
                let (l, lty) = self.bind_expr(lhs, scope)?;
                let (r, rty) = self.bind_expr(rhs, scope)?;
                self.check_strict_str_num(expr.offset, &lty, &rty, "IS DISTINCT FROM")?;
                Ok((
                    self.plan.exprs_mut().is_distinct_from(l, r, *negated),
                    LogicalType::Bool,
                ))
            }
            ExprKind::Between(arg, lo, hi, negated) => {
                let (a, aty) = self.bind_expr(arg, scope)?;
                let (l, lty) = self.bind_expr(lo, scope)?;
                let (h, hty) = self.bind_expr(hi, scope)?;
                self.check_strict_str_num(expr.offset, &aty, &lty, "BETWEEN")?;
                self.check_strict_str_num(expr.offset, &aty, &hty, "BETWEEN")?;
                let id = self.plan.exprs_mut().between(a, l, h, true, true);
                Ok((maybe_not(&mut self.plan, id, *negated), LogicalType::Bool))
            }
            ExprKind::InList(arg, list, negated) => {
                let (a, aty) = self.bind_expr(arg, scope)?;
                let mut items = Vec::with_capacity(list.len());
                for item in list {
                    let (iid, ity) = self.bind_expr(item, scope)?;
                    self.check_strict_str_num(expr.offset, &aty, &ity, "IN list")?;
                    items.push(iid);
                }
                let id = self.plan.exprs_mut().in_list(a, &items);
                Ok((maybe_not(&mut self.plan, id, *negated), LogicalType::Bool))
            }
            ExprKind::PatternPred(kind, arg, pattern, escape, negated) => {
                let bi = match kind {
                    PatternKind::Like => BuiltinId::Like,
                    PatternKind::ILike => BuiltinId::ILike,
                    PatternKind::SimilarTo => BuiltinId::SimilarTo,
                };
                let mut args = vec![
                    self.bind_expr(arg, scope)?.0,
                    self.bind_expr(pattern, scope)?.0,
                ];
                if let Some(esc) = escape {
                    args.push(self.bind_expr(esc, scope)?.0);
                }
                let id = self.plan.exprs_mut().call(bi, &args);
                Ok((maybe_not(&mut self.plan, id, *negated), LogicalType::Bool))
            }
            ExprKind::Cast(arg, to, try_cast) => {
                let (a, _) = self.bind_expr(arg, scope)?;
                let id = if *try_cast {
                    self.plan.exprs_mut().try_cast(a, to.clone())
                } else {
                    self.plan.exprs_mut().cast(a, to.clone())
                };
                Ok((id, to.clone()))
            }
            ExprKind::Case(operand, when_then, else_expr) => {
                let op_b = operand
                    .as_deref()
                    .map(|e| self.bind_expr(e, scope))
                    .transpose()?;
                let (mut pairs, mut res_ty) =
                    (Vec::with_capacity(when_then.len()), LogicalType::Null);
                for (w, t) in when_then {
                    let (wid, wty) = self.bind_expr(w, scope)?;
                    let cond = match &op_b {
                        Some((o, oty)) => {
                            self.check_strict_str_num(w.offset, oty, &wty, "CASE")?;
                            self.plan.exprs_mut().binary(BinaryOp::Eq, *o, wid)
                        }
                        None => wid,
                    };
                    let (tid, tty) = self.bind_expr(t, scope)?;
                    res_ty = unify_types(&res_ty, &tty);
                    pairs.push((cond, tid));
                }
                let else_id = else_expr
                    .as_deref()
                    .map(|e| -> Result<ExprId, SqlError> {
                        let (eid, ety) = self.bind_expr(e, scope)?;
                        res_ty = unify_types(&res_ty, &ety);
                        Ok(eid)
                    })
                    .transpose()?;
                Ok((self.plan.exprs_mut().case_expr(&pairs, else_id), res_ty))
            }
            ExprKind::Extract(field, arg) => {
                let flit = self
                    .plan
                    .exprs_mut()
                    .lit_expr(ScalarValue::Utf8(field.to_ascii_lowercase()));
                let (a, _) = self.bind_expr(arg, scope)?;
                let ty = if field.eq_ignore_ascii_case("epoch") {
                    LogicalType::Float64
                } else {
                    LogicalType::Int64
                };
                Ok((
                    self.plan.exprs_mut().call(BuiltinId::Extract, &[flit, a]),
                    ty,
                ))
            }
            ExprKind::Call {
                name,
                args,
                order_by,
                ..
            } => {
                if order_by.as_deref().is_some_and(|ob| !ob.0.is_empty()) {
                    return Err(sem(
                        expr.offset,
                        format!("ORDER BY is not supported inside scalar function '{name}'"),
                    ));
                }
                if name == "__int_div" && args.len() == 2 {
                    let (l, lty) = self.bind_expr(&args[0], scope)?;
                    let (r, rty) = self.bind_expr(&args[1], scope)?;
                    let is_int = |t: &LogicalType| {
                        matches!(
                            t.unwrap_dict(),
                            LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64
                        )
                    };
                    if is_int(&lty) && is_int(&rty) {
                        return Ok((
                            self.plan.exprs_mut().binary(BinaryOp::Div, l, r),
                            unify_types(&lty, &rty),
                        ));
                    }
                    let div = self.plan.exprs_mut().binary(BinaryOp::Div, l, r);
                    let tr = self.plan.exprs_mut().call(BuiltinId::Trunc, &[div]);
                    return Ok((
                        self.plan.exprs_mut().cast(tr, LogicalType::Int64),
                        LogicalType::Int64,
                    ));
                }
                if name.eq_ignore_ascii_case("if") {
                    if args.len() != 3 {
                        return Err(sem(
                            expr.offset,
                            "SQL function 'if' requires 3 arguments (cond, then_val, else_val)",
                        ));
                    }
                    let (cond, _) = self.bind_expr(&args[0], scope)?;
                    let (t_id, t_ty) = self.bind_expr(&args[1], scope)?;
                    let (e_id, e_ty) = self.bind_expr(&args[2], scope)?;
                    let res_ty = unify_types(&t_ty, &e_ty);
                    return Ok((
                        self.plan.exprs_mut().case_expr(&[(cond, t_id)], Some(e_id)),
                        res_ty,
                    ));
                }
                if args.len() == 1 {
                    let part = if name.eq_ignore_ascii_case("year") {
                        Some("year")
                    } else if name.eq_ignore_ascii_case("month") {
                        Some("month")
                    } else if name.eq_ignore_ascii_case("day") {
                        Some("day")
                    } else {
                        None
                    };
                    if let Some(p) = part {
                        let flit = self
                            .plan
                            .exprs_mut()
                            .lit_expr(ScalarValue::Utf8(String::from(p)));
                        let (a, _) = self.bind_expr(&args[0], scope)?;
                        return Ok((
                            self.plan.exprs_mut().call(BuiltinId::Extract, &[flit, a]),
                            LogicalType::Int64,
                        ));
                    }
                    let fmt = if name.eq_ignore_ascii_case("dayname") {
                        Some("%A")
                    } else if name.eq_ignore_ascii_case("monthname") {
                        Some("%B")
                    } else {
                        None
                    };
                    if let Some(f) = fmt {
                        let flit = self
                            .plan
                            .exprs_mut()
                            .lit_expr(ScalarValue::Utf8(String::from(f)));
                        let (a, _) = self.bind_expr(&args[0], scope)?;
                        return Ok((
                            self.plan.exprs_mut().call(BuiltinId::Strftime, &[a, flit]),
                            LogicalType::Utf8,
                        ));
                    }
                }
                let bi = if name.eq_ignore_ascii_case("ifnull") || name.eq_ignore_ascii_case("nvl")
                {
                    if args.len() != 2 {
                        return Err(sem(
                            expr.offset,
                            format!("{name} requires exactly 2 arguments"),
                        ));
                    }
                    BuiltinId::Coalesce
                } else {
                    BuiltinId::from_name(name).ok_or_else(|| {
                        let msg = if name.eq_ignore_ascii_case("unnest") {
                            format!(
                                "unknown SQL function '{name}' in SELECT expression (hint: UNNEST is a FROM/JOIN table function in stury SQL — write 'SELECT u.x FROM _ CROSS JOIN UNNEST(_.items) AS u(x)', or use '--sq' / '--jq -c \".items[]\"')"
                            )
                        } else {
                            let candidates = BuiltinId::ALL_NAMES
                                .iter()
                                .copied()
                                .chain(super::agg_win::AGG_NAMES.iter().copied())
                                .chain(super::agg_win::ARG_WIN_FNS.iter().copied())
                                .chain(super::agg_win::RANK_WIN_FNS.iter().copied());
                            match crate::lang::did_you_mean(name, candidates) {
                                Some(s) => format!("unknown SQL function '{name}'; did you mean '{s}'?"),
                                None => format!("unknown SQL function '{name}'"),
                            }
                        };
                        sem(expr.offset, msg)
                    })?
                };
                let (mut bound, mut tys) = (
                    Vec::with_capacity(args.len()),
                    Vec::with_capacity(args.len()),
                );
                for a in args {
                    let (id, ty) = self.bind_expr(a, scope)?;
                    bound.push(id);
                    tys.push(ty);
                }
                let out_ty = bi.infer_return_type(&tys, self.plan.exprs(), &bound);
                if bi == BuiltinId::Coalesce
                    && !matches!(out_ty, LogicalType::Variant | LogicalType::Null)
                {
                    for (id, ty) in bound.iter_mut().zip(&tys) {
                        let u = ty.unwrap_dict();
                        if u != &out_ty && !matches!(u, LogicalType::Null | LogicalType::Variant) {
                            *id = self.plan.exprs_mut().cast(*id, out_ty.clone());
                        }
                    }
                }
                Ok((self.plan.exprs_mut().call(bi, &bound), out_ty))
            }
            ExprKind::ListLit(items) => {
                let (vals, elem_ty) = eval_const_list_items(items)?;
                Ok((
                    self.plan.exprs_mut().lit_expr(ScalarValue::List(vals)),
                    LogicalType::List(Box::new(elem_ty)),
                ))
            }
            ExprKind::Subquery(q) => {
                let (pid, ty, oc) = self.bind_single_col_subquery(q, expr.offset, scope)?;
                Ok((subq_expr(&mut self.plan, SubqueryKind::Scalar, pid, oc), ty))
            }
            ExprKind::Exists(negated, query) => {
                let ((pid, _), oc) = self.with_outer_scope(scope, |this| this.bind_stmt(query))?;
                Ok((
                    subq_expr(
                        &mut self.plan,
                        SubqueryKind::Exists { negated: *negated },
                        pid,
                        oc,
                    ),
                    LogicalType::Bool,
                ))
            }
            ExprKind::InSubquery(arg, query, negated) => {
                let (eid, aty) = self.bind_expr(arg, scope)?;
                let (pid, sty, oc) = self.bind_single_col_subquery(query, expr.offset, scope)?;
                self.check_strict_str_num(expr.offset, &aty, &sty, "IN subquery")?;
                let k = SubqueryKind::In {
                    expr: eid,
                    negated: *negated,
                };
                Ok((subq_expr(&mut self.plan, k, pid, oc), LogicalType::Bool))
            }
            ExprKind::Quantified(lhs, op, all, query) => {
                let (eid, lty) = self.bind_expr(lhs, scope)?;
                let (pid, sty, oc) = self.bind_single_col_subquery(query, expr.offset, scope)?;
                self.check_strict_str_num(expr.offset, &lty, &sty, "quantified subquery")?;
                let k = SubqueryKind::Quantified {
                    op: *op,
                    expr: eid,
                    all: *all,
                };
                Ok((subq_expr(&mut self.plan, k, pid, oc), LogicalType::Bool))
            }
            ExprKind::Embed(lang, body, target) => {
                let kind = match target {
                    Some(t) => SubqueryKind::RowEmbed {
                        target: self.bind_expr(t, scope)?.0,
                    },
                    None => SubqueryKind::Scalar,
                };
                let pid = self.add(
                    PlanOp::Embed {
                        input: None,
                        lang: lang.clone(),
                        body: body.clone(),
                    },
                    &Scope::from_bare(&[("embed", LogicalType::Variant)]),
                );
                Ok((
                    subq_expr(&mut self.plan, kind, pid, Vec::new()),
                    LogicalType::Variant,
                ))
            }
        }
    }

    fn bind_single_col_subquery(
        &mut self,
        query: &Stmt,
        offset: usize,
        outer_scope: &Scope,
    ) -> Result<(PlanId, LogicalType, Vec<ColId>), SqlError> {
        let ((plan_id, sub_scope), outer_cols) =
            self.with_outer_scope(outer_scope, |this| this.bind_stmt(query))?;
        if sub_scope.cols.len() != 1 {
            return Err(sem(offset, "subquery must return exactly one column"));
        }
        Ok((plan_id, sub_scope.cols[0].ty.clone(), outer_cols))
    }

    fn resolve_col_ref(
        &mut self,
        table: Option<&str>,
        name: &str,
        quoted: bool,
        offset: usize,
        scope: &Scope,
    ) -> Result<(ExprId, LogicalType), SqlError> {
        if let Some(idx) = scope.find_col(table, name, quoted, offset)? {
            return Ok((
                self.plan.exprs_mut().col(ColId(idx as u32)),
                scope.cols[idx].ty.clone(),
            ));
        }
        for (rev_i, (outer, corr_list)) in self.outer_scopes.iter_mut().rev().enumerate() {
            if let Some(idx) = outer.find_col(table, name, quoted, offset)? {
                let cid = ColId(idx as u32);
                if !corr_list.contains(&cid) {
                    corr_list.push(cid);
                }
                return Ok((
                    self.plan.exprs_mut().outer_col(rev_i as u32, cid),
                    outer.cols[idx].ty.clone(),
                ));
            }
        }
        if self.options.null_missing_columns && !self.suppress_null_missing {
            return Ok((
                self.plan.exprs_mut().lit_expr(ScalarValue::Null),
                LogicalType::Null,
            ));
        }
        let avail: Vec<&str> = scope
            .cols
            .iter()
            .filter(|c| !c.hidden)
            .map(|c| c.name.as_str())
            .collect();
        let all_names: Vec<&str> = scope.cols.iter().map(|c| c.name.as_str()).collect();
        let qual = fmt_qual(table, name);
        let avail_str = if avail.len() > 12 {
            format!("{}, (+{} more)", avail[..12].join(", "), avail.len() - 12)
        } else {
            avail.join(", ")
        };
        let hint = crate::lang::did_you_mean(name, all_names.iter().copied())
            .map_or_else(String::new, |s| format!("; did you mean '{s}'?"));
        Err(sem(
            offset,
            format!(
                "column '{qual}' not found (available: [{avail_str}]{hint}); pass --null-missing-columns to evaluate missing columns as NULL"
            ),
        ))
    }
}

pub(super) fn materialize_col(
    plan: &PlanArena,
    eid: ExprId,
    ty: LogicalType,
    scope: &Scope,
    extra_exprs: &mut Vec<ExprId>,
    extra_cols: &mut Vec<BoundCol>,
) -> usize {
    if let Some(ExprNode::Col(ColId(c))) = plan.exprs().node(eid) {
        return c as usize;
    }
    let idx = scope.cols.len() + extra_exprs.len();
    extra_exprs.push(eid);
    extra_cols.push(BoundCol::bare(format!("_tmp_{idx}"), ty));
    idx
}

pub(super) fn expand_select_items(
    items: &[SelectItem],
    scope: &Scope,
) -> Result<Vec<(SqlExpr, Option<String>)>, SqlError> {
    let mut out = Vec::new();
    for item in items {
        match item {
            SelectItem::Expr(expr, alias) => out.push((expr.clone(), alias.clone())),
            SelectItem::Wildcard {
                table,
                exclude,
                replace,
                rename,
            } => {
                // 1. EXCLUDE -> 2. REPLACE (skipping hidden virtual metadata columns)
                let mut kept: Vec<(SqlExpr, String)> = Vec::new();
                let mut matched_visible = 0usize;
                for (i, c) in scope.cols.iter().enumerate() {
                    if c.hidden || table.as_deref().is_some_and(|t| !c.matches_table(t)) {
                        continue;
                    }
                    matched_visible += 1;
                    if exclude.iter().any(|ex| ex.eq_ignore_ascii_case(&c.name)) {
                        continue;
                    }
                    if let Some((re, rn)) = replace
                        .iter()
                        .find(|(_, rn)| rn.eq_ignore_ascii_case(&c.name))
                    {
                        kept.push((re.clone(), rn.clone()));
                    } else {
                        kept.push((
                            SqlExpr {
                                kind: ExprKind::BoundColIdx(i),
                                offset: 0,
                            },
                            c.name.clone(),
                        ));
                    }
                }
                if matched_visible == 0 {
                    return match table {
                        Some(t) if scope.cols.iter().any(|c| c.matches_table(t)) => Err(sem(
                            0,
                            format!("table '{t}' has no visible columns for '{t}.*'"),
                        )),
                        Some(t) => Err(sem(0, format!("table '{t}' not found for '{t}.*'"))),
                        None if !scope.cols.is_empty() => Err(sem(
                            0,
                            "SELECT * requires at least one visible column (all columns in scope are hidden)",
                        )),
                        None => Err(sem(
                            0,
                            "SELECT * requires a FROM clause with at least one visible column",
                        )),
                    };
                }
                // 3. RENAME (resolve against original kept names first so swaps & chains work;
                // only check post-rename collisions involving at least one renamed column).
                if !rename.is_empty() {
                    let mut seen_old: Vec<&str> = Vec::with_capacity(rename.len());
                    let mut resolved: Vec<(usize, &str, usize)> = Vec::with_capacity(rename.len());
                    for (old, new_name, off) in rename {
                        if seen_old.iter().any(|s| s.eq_ignore_ascii_case(old)) {
                            return Err(sem(
                                *off,
                                format!("duplicate column '{old}' in SELECT * RENAME"),
                            ));
                        }
                        seen_old.push(old.as_str());
                        if exclude.iter().any(|ex| ex.eq_ignore_ascii_case(old)) {
                            return Err(sem(
                                *off,
                                format!("cannot RENAME excluded column '{old}'"),
                            ));
                        }
                        let mut matches = kept
                            .iter()
                            .enumerate()
                            .filter(|(_, (_, n))| n.eq_ignore_ascii_case(old))
                            .map(|(idx, _)| idx);
                        let Some(idx) = matches.next() else {
                            return Err(sem(
                                *off,
                                format!("column '{old}' in SELECT * RENAME not found"),
                            ));
                        };
                        if matches.next().is_some() {
                            return Err(sem(
                                *off,
                                format!("ambiguous column '{old}' in SELECT * RENAME"),
                            ));
                        }
                        resolved.push((idx, new_name.as_str(), *off));
                    }
                    let mut is_renamed = vec![false; kept.len()];
                    for &(idx, new_name, _) in &resolved {
                        kept[idx].1 = String::from(new_name);
                        is_renamed[idx] = true;
                    }
                    for i in 0..kept.len() {
                        for j in (i + 1)..kept.len() {
                            if (is_renamed[i] || is_renamed[j])
                                && kept[i].1.eq_ignore_ascii_case(&kept[j].1)
                            {
                                let err_off = resolved
                                    .iter()
                                    .find(|&&(idx, _, _)| idx == i || idx == j)
                                    .map_or(rename[0].2, |&(_, _, off)| off);
                                return Err(sem(
                                    err_off,
                                    format!(
                                        "duplicate output column name '{}' after SELECT * RENAME",
                                        kept[j].1
                                    ),
                                ));
                            }
                        }
                    }
                }
                for (expr, name) in kept {
                    out.push((expr, Some(name)));
                }
            }
        }
    }
    Ok(out)
}

pub(super) fn ident_expr(name: &str, offset: usize) -> SqlExpr {
    SqlExpr {
        kind: ExprKind::Ident(String::from(name), true),
        offset,
    }
}

fn collect_concat_parts<'a>(expr: &'a SqlExpr, out: &mut Vec<&'a SqlExpr>) {
    if let ExprKind::Concat(l, r) = &expr.kind {
        collect_concat_parts(l, out);
        collect_concat_parts(r, out);
    } else {
        out.push(expr);
    }
}

pub(super) enum ConstVal {
    Scalar(ScalarValue),
    Interval(FrameInterval),
}

fn parse_const_temporal(
    s: &str,
    ty: &LogicalType,
    off: usize,
    suffix: &str,
    ctx: &str,
) -> Result<ScalarValue, SqlError> {
    use crate::model::columnar::parse_num::{parse_date32_ymd, parse_timestamp64_iso8601};
    let b = s.trim().as_bytes();
    match *ty {
        LogicalType::Date32 => parse_date32_ymd(b)
            .map(ScalarValue::Date32)
            .ok_or_else(|| sem(off, format!("invalid DATE{suffix} in {ctx}"))),
        LogicalType::Timestamp64 { unit, tz_id } => parse_timestamp64_iso8601(b, unit, false)
            .map(|ticks| ScalarValue::Timestamp64 { ticks, tz_id, unit })
            .ok_or_else(|| sem(off, format!("invalid TIMESTAMP{suffix} in {ctx}"))),
        _ => unreachable!(),
    }
}

pub(super) fn eval_const_expr(e: &SqlExpr, ctx: &str) -> Result<ConstVal, SqlError> {
    match &e.kind {
        ExprKind::Lit(v) => Ok(ConstVal::Scalar(v.clone())),
        ExprKind::Interval(iv) => Ok(ConstVal::Interval(*iv)),
        ExprKind::Unary(UnaryOp::Neg, inner) => match eval_const_expr(inner, ctx)? {
            ConstVal::Scalar(v) => super::super::glob_extract::negate_scalar(v, false, false)
                .map(ConstVal::Scalar)
                .map_err(|err| {
                    let msg = match err {
                        super::super::glob_extract::NegateError::IntOverflow => {
                            format!("{ctx}: integer overflow")
                        }
                        super::super::glob_extract::NegateError::DecimalOverflow => {
                            format!("{ctx}: decimal overflow")
                        }
                        super::super::glob_extract::NegateError::InvalidType => {
                            format!("invalid negated expression in {ctx}")
                        }
                    };
                    sem(e.offset, msg)
                }),
            ConstVal::Interval(iv) => {
                let ovf = || sem(e.offset, format!("{ctx}: interval overflow"));
                Ok(ConstVal::Interval(FrameInterval::new(
                    iv.months.checked_neg().ok_or_else(ovf)?,
                    iv.days.checked_neg().ok_or_else(ovf)?,
                    iv.nanos.checked_neg().ok_or_else(ovf)?,
                )))
            }
        },
        ExprKind::Cast(inner, ty, _) => {
            let ConstVal::Scalar(v) = eval_const_expr(inner, ctx)? else {
                return Err(sem(e.offset, format!("invalid CAST in {ctx}")));
            };
            let out = match (v, ty) {
                (ScalarValue::Null, _) => ScalarValue::Null,
                (ScalarValue::Utf8(s), LogicalType::Date32 | LogicalType::Timestamp64 { .. }) => {
                    parse_const_temporal(&s, ty, e.offset, " literal", ctx)?
                }
                (ScalarValue::Int64(i), LogicalType::Float64) => ScalarValue::Float64(i as f64),
                (ScalarValue::Int32(i), LogicalType::Float64) => ScalarValue::Float64(f64::from(i)),
                (ScalarValue::Float64(f), LogicalType::Float64) => ScalarValue::Float64(f),
                (ScalarValue::Int64(i), LogicalType::Int64) => ScalarValue::Int64(i),
                (ScalarValue::Int32(i), LogicalType::Int64) => ScalarValue::Int64(i64::from(i)),
                _ => return Err(sem(e.offset, format!("unsupported CAST in {ctx}"))),
            };
            Ok(ConstVal::Scalar(out))
        }
        ExprKind::Call { name, args, .. } if args.len() == 1 => {
            if let ExprKind::Lit(ScalarValue::Utf8(s)) = &args[0].kind {
                let ty = if name.eq_ignore_ascii_case("date") {
                    Some(LogicalType::Date32)
                } else if name.eq_ignore_ascii_case("timestamp") {
                    Some(LogicalType::Timestamp64 {
                        unit: TimeUnit::Microsecond,
                        tz_id: 0,
                    })
                } else {
                    None
                };
                if let Some(ty) = ty {
                    return parse_const_temporal(s, &ty, e.offset, "", ctx).map(ConstVal::Scalar);
                }
            }
            Err(sem(e.offset, format!("{ctx} must be constant literals")))
        }
        ExprKind::ListLit(sub) => Ok(ConstVal::Scalar(ScalarValue::List(
            eval_const_list_items(sub)?.0,
        ))),
        _ => Err(sem(e.offset, format!("{ctx} must be constant literals"))),
    }
}

pub(super) fn eval_const_scalar(e: &SqlExpr) -> Option<ScalarValue> {
    match eval_const_expr(e, "constant expression").ok()? {
        ConstVal::Scalar(v) => Some(v),
        ConstVal::Interval(_) => None,
    }
}

pub(super) fn eval_const_f64(e: &SqlExpr) -> Option<f64> {
    match eval_const_scalar(e)? {
        ScalarValue::Float64(f) => Some(f),
        ScalarValue::Int64(i) => Some(i as f64),
        ScalarValue::Int32(i) => Some(f64::from(i)),
        _ => None,
    }
}

fn eval_const_list_items(items: &[SqlExpr]) -> Result<(Vec<ScalarValue>, LogicalType), SqlError> {
    let (mut vals, mut elem_ty) = (Vec::with_capacity(items.len()), LogicalType::Null);
    for it in items {
        let ConstVal::Scalar(v) = eval_const_expr(it, "list literal elements")? else {
            return Err(sem(
                it.offset,
                "list literal elements must be constant literals",
            ));
        };
        elem_ty = unify_types(&elem_ty, &scalar_type(&v));
        vals.push(v);
    }
    Ok((vals, elem_ty))
}

pub(super) fn map_sql_expr(
    expr: &SqlExpr,
    f: &mut impl FnMut(&SqlExpr) -> Option<SqlExpr>,
) -> SqlExpr {
    let mut out = expr.clone();
    visit_sql_expr_mut(&mut out, &mut |sub| {
        if let Some(rep) = f(sub) {
            *sub = rep;
            false
        } else {
            true
        }
    });
    out
}

pub(super) fn expand_select_aliases(
    expr: &SqlExpr,
    items: &[AliasedExpr],
    is_in_scope: &impl Fn(&str) -> bool,
) -> SqlExpr {
    map_sql_expr(expr, &mut |sub| {
        if let ExprKind::Ident(name, quoted) = &sub.kind
            && !is_in_scope(name)
            && let Some((aliased_expr, _)) = items.iter().find(|(_, a)| {
                a.as_deref().is_some_and(|an| {
                    if *quoted {
                        an == name
                    } else {
                        an.eq_ignore_ascii_case(name)
                    }
                })
            })
        {
            return Some(aliased_expr.clone());
        }
        None
    })
}

fn normalize_expr_for_key(expr: &mut SqlExpr) {
    visit_sql_expr_mut(expr, &mut |e| {
        if !matches!(
            e.kind,
            ExprKind::Subquery(_)
                | ExprKind::Exists(..)
                | ExprKind::InSubquery(..)
                | ExprKind::Quantified(..)
                | ExprKind::Embed(..)
        ) {
            e.offset = 0;
        }
        match &mut e.kind {
            ExprKind::Ident(name, false) => name.make_ascii_lowercase(),
            ExprKind::CompoundIdent(parts) => {
                for (p, q) in parts {
                    if !*q {
                        p.make_ascii_lowercase();
                    }
                }
            }
            ExprKind::Extract(field, _) => field.make_ascii_lowercase(),
            ExprKind::Call { name, over, .. } => {
                name.make_ascii_lowercase();
                if let Some(ov) = over
                    && let Some(b) = &mut ov.base_name
                {
                    b.make_ascii_lowercase();
                }
            }
            _ => {}
        }
        true
    });
}

pub(super) fn canonical_expr(expr: &SqlExpr) -> SqlExpr {
    let mut norm = expr.clone();
    normalize_expr_for_key(&mut norm);
    norm
}

pub(super) fn infer_expr_name(expr: &SqlExpr) -> String {
    match &expr.kind {
        ExprKind::BoundColIdx(idx) => format!("_col_{idx}"),
        ExprKind::Ident(name, _) => name.clone(),
        ExprKind::CompoundIdent(parts) => parts
            .last()
            .map_or_else(|| String::from("col"), |(s, _)| s.clone()),
        ExprKind::Call { name, .. } => name.to_ascii_lowercase(),
        ExprKind::Extract(field, _) => field.to_ascii_lowercase(),
        ExprKind::Cast(arg, ..) => infer_expr_name(arg),
        ExprKind::Lit(v) => format_scalar_label(v),
        _ => String::from("expr"),
    }
}

pub(super) fn format_scalar_label(v: &ScalarValue) -> String {
    match v {
        ScalarValue::Utf8(s) => s.clone(),
        ScalarValue::Int64(x) => format!("{x}"),
        ScalarValue::Int32(x) => format!("{x}"),
        ScalarValue::Float64(x) => format!("{x}"),
        ScalarValue::Bool(b) => String::from(if *b { "true" } else { "false" }),
        _ => String::from("val"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lang::sql::{SqlCatalog, TableSchema, compile_sql};

    fn ex(kind: ExprKind) -> SqlExpr {
        SqlExpr { kind, offset: 0 }
    }

    fn make_table_select(table: &str) -> Box<Stmt> {
        Box::new(Stmt::Select(Box::new(SelectStmt {
            items: vec![SelectItem::Expr(
                ex(ExprKind::Lit(ScalarValue::Int64(1))),
                None,
            )],
            from: Some(TableRef::Factor {
                kind: TableFactor::Table(String::from(table), Vec::new(), false),
                alias: None,
                col_aliases: Vec::new(),
                offset: 0,
            }),
            ..SelectStmt::default()
        })))
    }

    #[test]
    fn distinct_exists_and_in_subqueries_do_not_collide() {
        // Even with identical offsets (e.g. offset == 0), distinct EXISTS / IN subqueries
        // must remain unequal after canonical_expr normalization.
        let ex1 = ex(ExprKind::Exists(false, make_table_select("t1")));
        let ex2 = ex(ExprKind::Exists(false, make_table_select("t2")));
        assert_ne!(canonical_expr(&ex1), canonical_expr(&ex2));
        assert_eq!(canonical_expr(&ex1), canonical_expr(&ex1));

        let x = ex(ExprKind::Ident(String::from("x"), false));
        let in1 = ex(ExprKind::InSubquery(
            Box::new(x.clone()),
            make_table_select("t1"),
            false,
        ));
        let in2 = ex(ExprKind::InSubquery(
            Box::new(x),
            make_table_select("t2"),
            false,
        ));
        assert_ne!(canonical_expr(&in1), canonical_expr(&in2));
        assert_eq!(canonical_expr(&in1), canonical_expr(&in1));

        // End-to-end SQL compilation: two distinct EXISTS / IN subqueries inside filtered
        // aggregates in the same SELECT must lower to two distinct aggregates, never colliding.
        let cat = SqlCatalog::new()
            .with_primary(TableSchema::from_pairs([("x", LogicalType::Int64)]))
            .with_table("t1", TableSchema::from_pairs([("a", LogicalType::Int64)]))
            .with_table("t2", TableSchema::from_pairs([("b", LogicalType::Int64)]));

        for sql in [
            "SELECT COUNT(*) FILTER (WHERE EXISTS (SELECT 1 FROM t1 WHERE t1.a = _.x)) AS c1, \
                    COUNT(*) FILTER (WHERE EXISTS (SELECT 1 FROM t2 WHERE t2.b = _.x)) AS c2 \
             FROM _",
            "SELECT COUNT(*) FILTER (WHERE x IN (SELECT a FROM t1)) AS c1, \
                    COUNT(*) FILTER (WHERE x IN (SELECT b FROM t2)) AS c2 \
             FROM _",
        ] {
            let compiled = compile_sql(sql, &cat, &crate::lang::sql::SqlOptions::default())
                .expect("SQL should compile");
            let agg_count = (0..compiled.plan.len())
                .filter_map(|i| compiled.plan.node(PlanId(i as u32)))
                .find_map(|n| match &n.op {
                    PlanOp::HashAggregate { spec, .. } => Some(spec.aggs.len()),
                    _ => None,
                })
                .expect("plan must contain HashAggregate");
            assert_eq!(agg_count, 2, "distinct subqueries collided in: {sql}");
        }
    }

    #[test]
    fn distinct_on_ambiguous_join_col_resolves_unique_output_alias() {
        let cat = SqlCatalog::new()
            .with_table("a", TableSchema::from_pairs([("id", LogicalType::Int64)]))
            .with_table(
                "b",
                TableSchema::from_pairs([
                    ("id", LogicalType::Int64),
                    ("score", LogicalType::Int64),
                ]),
            );
        let compiled = compile_sql(
            "SELECT DISTINCT ON (id) a.id AS id, b.score FROM a JOIN b ON a.id = b.id",
            &cat,
            &crate::lang::sql::SqlOptions::default(),
        )
        .expect("DISTINCT ON (id) should fall through to unique output alias 'id'");
        assert_eq!(compiled.output_names, vec!["id", "score"]);
    }

    #[test]
    fn correlated_select_distinct_order_by_outer_col() {
        let cat = SqlCatalog::new()
            .with_table(
                "outer_t",
                TableSchema::from_pairs([("outer_col", LogicalType::Int64)]),
            )
            .with_table(
                "inner_t",
                TableSchema::from_pairs([("val", LogicalType::Int64)]),
            );
        let compiled = compile_sql(
            "SELECT outer_col, (SELECT DISTINCT val FROM inner_t ORDER BY outer_col LIMIT 1) AS x FROM outer_t",
            &cat,
            &crate::lang::sql::SqlOptions::default(),
        )
        .expect("correlated SELECT DISTINCT ... ORDER BY outer_col should compile");
        assert_eq!(compiled.output_names, vec!["outer_col", "x"]);
    }
}
