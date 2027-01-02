//! `FROM`, `JOIN`, `LATERAL`, `UNNEST`, and table-reference binding.

use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    AsofCmp, AsofSpec, AsofTolerance, BinaryOp, BuiltinId, ColId, ExprArena, ExprId, ExprNode,
    FrameInterval, GenerateSeriesSpec, JoinKind, JoinSpec, KNOWN_TABLE_FUNCS, OrderKeyCategory,
    PlanId, PlanOp, RangeJoinSpec, ScanSourceId, unify_logical_types as unify_types,
    validate_order_key_types,
};
use crate::lang::CompileErrorKind;
use crate::model::columnar::{LogicalType, ScalarValue, TimeUnit};

use super::super::ast::*;
use super::super::{SqlError, is_primary_placeholder};
use super::expr::{ConstVal, eval_const_expr};
use super::{Binder, BoundCol, Scope, sem};

fn apply_table_aliases(
    scope: &mut Scope,
    alias: &Option<String>,
    col_aliases: &[String],
    offset: usize,
) -> Result<(), SqlError> {
    let visible_count = scope.cols.iter().filter(|c| !c.hidden).count();
    if col_aliases.len() > visible_count {
        return Err(sem(
            offset,
            format!(
                "table alias specifies {} column name(s), but relation has only {} visible column(s)",
                col_aliases.len(),
                visible_count
            ),
        ));
    }
    let mut vis_idx = 0usize;
    for c in &mut scope.cols {
        c.set_table(alias.clone());
        if !c.hidden {
            if let Some(ca) = col_aliases.get(vis_idx) {
                c.name = ca.clone();
            }
            vis_idx += 1;
        }
    }
    Ok(())
}

fn unnest_elem_type(ty: &LogicalType, offset: usize) -> Result<LogicalType, SqlError> {
    match ty {
        LogicalType::List(inner) => Ok((**inner).clone()),
        LogicalType::Variant | LogicalType::Null => Ok(LogicalType::Variant),
        _ => Err(sem(offset, "UNNEST requires a LIST or VARIANT expression")),
    }
}

fn unnest_cols(
    alias: &Option<String>,
    col_aliases: &[String],
    elem_ty: LogicalType,
    with_ordinality: bool,
) -> Vec<BoundCol> {
    let col = |i: usize, def: &str, ty: LogicalType| {
        BoundCol::new(
            alias.clone(),
            col_aliases
                .get(i)
                .cloned()
                .unwrap_or_else(|| String::from(def)),
            ty,
        )
    };
    let mut cols = vec![col(0, "unnest", elem_ty)];
    if with_ordinality {
        cols.push(col(1, "ordinality", LogicalType::Int64));
    }
    cols
}

fn expr_refs_scope(expr: &SqlExpr, scope: &Scope) -> bool {
    let mut found = false;
    visit_sql_expr(expr, &mut |e| {
        if !found {
            found = scope.find_expr_col(e).is_some()
                || matches!(
                    &e.kind,
                    ExprKind::CompoundIdent(parts) if !parts.is_empty()
                        && scope.find_col(None, &parts[0].0, parts[0].1, e.offset).ok().flatten().is_some()
                );
        }
        !found
    });
    found
}

impl<'a> Binder<'a> {
    fn and_fold(&mut self, parts: &[ExprId]) -> ExprId {
        parts[1..].iter().fold(parts[0], |acc, &p| {
            self.plan.exprs_mut().binary(BinaryOp::And, acc, p)
        })
    }

    fn attach_residual(&mut self, spec: JoinSpec, parts: &[ExprId]) -> JoinSpec {
        let res_id = self.and_fold(parts);
        let mut ra = ExprArena::new();
        let rid = ra.import_subtree(self.plan.exprs(), res_id, &mut |c| c);
        spec.with_residual_arena(ra, rid)
    }

    pub(super) fn bind_table_ref(&mut self, tbl: &TableRef) -> Result<(PlanId, Scope), SqlError> {
        self.with_depth(0, |this| this.bind_table_ref_inner(tbl))
    }

    fn bind_table_ref_inner(&mut self, tbl: &TableRef) -> Result<(PlanId, Scope), SqlError> {
        match tbl {
            TableRef::Factor {
                kind: TableFactor::Table(name, path, is_str_lit),
                alias,
                col_aliases,
                offset,
            } => {
                if !*is_str_lit
                    && path.is_empty()
                    && let Some(cte_idx) = self
                        .ctes
                        .iter()
                        .rposition(|c| c.name.eq_ignore_ascii_case(name))
                {
                    let (cte_name, cte_id, cte_plan_id, mut scope, is_rec) = {
                        let cte = &self.ctes[cte_idx];
                        (
                            cte.name.clone(),
                            cte.cte_id,
                            cte.plan_id,
                            cte.scope.clone(),
                            cte.is_recursive_ref,
                        )
                    };
                    let eff = Some(String::from(alias.as_deref().unwrap_or(&cte_name)));
                    apply_table_aliases(&mut scope, &eff, col_aliases, *offset)?;
                    let id = if is_rec {
                        self.add(PlanOp::CteRef { name: cte_name }, &scope)
                    } else {
                        let scan_id = self.add(PlanOp::SharedCteScan { cte_id }, &scope);
                        // Propagate the referenced CTE's logical depth so deep CTE chains are
                        // caught by `check_plan_budget` before single-ref inlining.
                        let d = self.plan_depth(cte_plan_id);
                        self.set_plan_depth(scan_id, d);
                        scan_id
                    };
                    return Ok((id, scope));
                }
                let eff_name = if path.is_empty() {
                    name.clone()
                } else {
                    format!("{name}.{}", path.join("."))
                };
                let tschema = if *is_str_lit {
                    self.catalog.resolve_named_table(&eff_name)
                } else {
                    self.catalog.resolve_table(&eff_name)
                }
                .ok_or_else(|| {
                    if !*is_str_lit
                        && !path.is_empty()
                        && is_primary_placeholder(name)
                        && self.catalog.has_primary()
                    {
                        return sem(
                            *offset,
                            format!(
                                "table or source '{eff_name}' not found; SQL FROM clauses reference whole tables (use 'FROM {name}, UNNEST({eff_name}) AS u' to unnest a nested array, or query with --jq/--sq)"
                            ),
                        );
                    }
                    let mut cands: Vec<&str> = self
                        .ctes
                        .iter()
                        .map(|c| c.name.as_str())
                        .chain(self.catalog.table_names())
                        .collect();
                    if self.catalog.has_primary() {
                        cands.push("_");
                    }
                    let msg = match crate::lang::did_you_mean(&eff_name, cands) {
                        Some(s) => format!(
                            "table or source '{eff_name}' not found; did you mean '{s}'?"
                        ),
                        None if self.catalog.has_primary() => format!(
                            "table or source '{eff_name}' not found (use '_' for the primary input)"
                        ),
                        None => format!("table or source '{eff_name}' not found"),
                    };
                    sem(*offset, msg)
                })?;
                let eff_alias = alias
                    .clone()
                    .unwrap_or_else(|| path.last().cloned().unwrap_or_else(|| name.clone()));
                let mut scope = Scope {
                    cols: tschema
                        .columns
                        .iter()
                        .map(|c| {
                            BoundCol::new_with_hidden(
                                Some(eff_alias.clone()),
                                c.name.clone(),
                                c.logical_type.clone(),
                                c.hidden,
                            )
                        })
                        .collect(),
                };
                apply_table_aliases(&mut scope, &Some(eff_alias), col_aliases, *offset)?;
                let source = if !*is_str_lit && is_primary_placeholder(name) && path.is_empty() {
                    ScanSourceId::Input(0)
                } else {
                    ScanSourceId::Named(eff_name)
                };
                let id = self.add(
                    PlanOp::Scan {
                        source,
                        projection: None,
                        pushed_predicates: Vec::new(),
                        limit: None,
                    },
                    &scope,
                );
                Ok((id, scope))
            }
            TableRef::Factor {
                kind,
                alias,
                col_aliases,
                offset,
            } => {
                let (id, mut scope) = match kind {
                    TableFactor::Table(..) => unreachable!(),
                    TableFactor::TableFunc {
                        name,
                        args,
                        offset: tf_off,
                    } => {
                        let mut param_names = Vec::new();
                        let (positional, named) = super::super::glob_extract::eval_table_func_args(
                            name,
                            args,
                            self.params,
                            Some(&mut param_names),
                        )
                        .map_err(|err| match err {
                            super::super::glob_extract::TableExtractError::Syntax(e)
                            | super::super::glob_extract::TableExtractError::Semantic(e) => e,
                            super::super::glob_extract::TableExtractError::MissingParam {
                                name: pname,
                                offset: poff,
                            } => SqlError::missing_param(poff, pname),
                        })?;
                        for p in &param_names {
                            self.register_param(p);
                        }
                        let key = crate::ir::canonical_tvf_key(name, &positional, &named);
                        let tschema = self.catalog.resolve_table(&key).ok_or_else(|| {
                            let lname = name.to_ascii_lowercase();
                            let hint = if KNOWN_TABLE_FUNCS.contains(&lname.as_str()) {
                                String::new()
                            } else {
                                crate::lang::did_you_mean(&lname, KNOWN_TABLE_FUNCS.iter().copied())
                                    .map_or_else(String::new, |s| format!("; did you mean '{s}'?"))
                            };
                            sem(
                                *tf_off,
                                format!(
                                    "table function '{name}(...)' is not registered in this catalog{hint}"
                                ),
                            )
                        })?;
                        let s = Scope {
                            cols: tschema
                                .columns
                                .iter()
                                .map(|c| {
                                    BoundCol::new_with_hidden(
                                        None,
                                        c.name.clone(),
                                        c.logical_type.clone(),
                                        c.hidden,
                                    )
                                })
                                .collect(),
                        };
                        let scan_id = self.add(
                            PlanOp::Scan {
                                source: ScanSourceId::Named(key),
                                projection: None,
                                pushed_predicates: Vec::new(),
                                limit: None,
                            },
                            &s,
                        );
                        (scan_id, s)
                    }
                    TableFactor::Subquery(query, _) => self.bind_stmt(query)?,
                    TableFactor::Values(rows) => self.bind_values(rows)?,
                    TableFactor::GenerateSeries(args) => {
                        self.bind_generate_series(args, *offset)?
                    }
                    TableFactor::Unnest(expr, with_ordinality) => {
                        let (eid, ty) = self.bind_expr(expr, &Scope::default())?;
                        let val_scope = Scope::from_bare(&[("unnest", ty.clone())]);
                        let val_id = self.add(
                            PlanOp::Values {
                                rows: vec![vec![eid]],
                            },
                            &val_scope,
                        );
                        let elem_ty = unnest_elem_type(&ty, *offset)?;
                        let s = Scope {
                            cols: unnest_cols(&None, &[], elem_ty, *with_ordinality),
                        };
                        let uid = self.add(
                            PlanOp::Unnest {
                                input: val_id,
                                col: 0,
                                with_ordinality: *with_ordinality,
                                outer: false,
                            },
                            &s,
                        );
                        (uid, s)
                    }
                    TableFactor::Embed(lang, body, target) => {
                        let input = target
                            .as_deref()
                            .map(|stmt| Ok(self.bind_stmt(stmt)?.0))
                            .transpose()?;
                        let s = Scope::from_bare(&[("value", LogicalType::Variant)]);
                        let eid = self.add(
                            PlanOp::Embed {
                                input,
                                lang: lang.clone(),
                                body: body.clone(),
                            },
                            &s,
                        );
                        (eid, s)
                    }
                    TableFactor::Pivot(stmt) => self.bind_pivot(stmt)?,
                    TableFactor::Unpivot(stmt) => self.bind_unpivot(stmt)?,
                };
                apply_table_aliases(&mut scope, alias, col_aliases, *offset)?;
                if let Some(node) = self.plan.node_mut(id) {
                    node.output_names = scope.names();
                }
                Ok((id, scope))
            }
            TableRef::Join {
                left,
                right,
                kind,
                natural,
                cross,
                on,
                using,
                asof_tolerance,
                offset,
            } => {
                let (l_id, l_scope) = self.bind_table_ref(left)?;
                let is_lateral_subquery = matches!(
                    right.as_ref(),
                    TableRef::Factor {
                        kind: TableFactor::Subquery(_, true),
                        ..
                    }
                );
                let is_corr_unnest = matches!(
                    right.as_ref(),
                    TableRef::Factor {
                        kind: TableFactor::Unnest(expr, _),
                        ..
                    } if expr_refs_scope(expr, &l_scope)
                );
                if matches!(kind, JoinKind::AsofInner | JoinKind::AsofLeft)
                    && (is_lateral_subquery || is_corr_unnest)
                {
                    return Err(sem(
                        *offset,
                        "ASOF JOIN does not support LATERAL subqueries or correlated UNNEST",
                    ));
                }
                let is_dep = is_lateral_subquery
                    || (is_corr_unnest
                        && on.is_some()
                        && matches!(kind, JoinKind::Left | JoinKind::Right | JoinKind::Full));
                if is_dep {
                    let ((r_id, r_scope), corr) =
                        self.with_outer_scope(&l_scope, |this| this.bind_table_ref(right))?;
                    return self.bind_dependent_join(
                        l_id,
                        l_scope,
                        r_id,
                        r_scope,
                        *kind,
                        &corr,
                        on.as_ref(),
                    );
                }
                if let TableRef::Factor {
                    kind: TableFactor::Unnest(expr, with_ordinality),
                    alias,
                    col_aliases,
                    offset: uoff,
                } = right.as_ref()
                    && is_corr_unnest
                {
                    let (mut ex_e, mut ex_c) = (Vec::new(), Vec::new());
                    let (col, ty) =
                        self.bind_and_materialize(expr, &l_scope, &mut ex_e, &mut ex_c)?;
                    let elem_ty = unnest_elem_type(&ty, *uoff)?;
                    let temp_col = (!ex_e.is_empty()).then_some(col);
                    let (u_in, mut u_scope) = self.append_extra_proj(l_id, &l_scope, ex_e, ex_c);
                    let u_cols = unnest_cols(alias, col_aliases, elem_ty, *with_ordinality);
                    u_scope.cols.extend(u_cols.iter().cloned());
                    let mut cur = self.add(
                        PlanOp::Unnest {
                            input: u_in,
                            col,
                            with_ordinality: *with_ordinality,
                            outer: matches!(kind, JoinKind::Left | JoinKind::Full),
                        },
                        &u_scope,
                    );
                    let mut out = l_scope;
                    out.cols.extend(u_cols);
                    if let Some(drop_c) = temp_col {
                        cur = self.add_col_project(
                            cur,
                            (0..u_scope.cols.len()).filter(|&i| i != drop_c),
                            &out,
                        );
                    }
                    if let Some(on_e) = on {
                        let (pred, _) = self.bind_expr(on_e, &out)?;
                        cur = self.add_filter(cur, pred, &out);
                    }
                    return Ok((cur, out));
                }

                let (r_id, r_scope) = self.bind_table_ref(right)?;
                let l_len = l_scope.cols.len();
                let mut combined = l_scope.clone();
                combined.cols.extend(r_scope.cols.iter().cloned());

                if matches!(kind, JoinKind::AsofInner | JoinKind::AsofLeft) {
                    return self.bind_asof_join(
                        l_id,
                        l_scope,
                        r_id,
                        r_scope,
                        *kind,
                        *natural,
                        on.as_ref(),
                        using,
                        asof_tolerance.as_ref(),
                        *offset,
                    );
                }

                let (mut lkeys, mut rkeys, mut residual_parts) =
                    (Vec::new(), Vec::new(), Vec::new());

                if *natural {
                    for (li, lc) in l_scope.cols.iter().enumerate() {
                        if lc.hidden {
                            continue;
                        }
                        if let Some(ri) =
                            r_scope.find_visible_col(None, &lc.name, false, *offset)?
                        {
                            lkeys.push(li);
                            rkeys.push(ri);
                        }
                    }
                } else if !using.is_empty() {
                    let find_using = |scope: &Scope, u: &str, side: &str| {
                        scope.find_col(None, u, false, *offset)?.ok_or_else(|| {
                            sem(
                                *offset,
                                format!("USING column '{u}' not found on {side} side"),
                            )
                        })
                    };
                    for u in using {
                        lkeys.push(find_using(&l_scope, u, "left")?);
                        rkeys.push(find_using(&r_scope, u, "right")?);
                    }
                } else if let Some(on_e) = on {
                    let (on_id, _) = self.bind_expr(on_e, &combined)?;
                    let mut conjs = Vec::new();
                    self.plan.exprs().split_and(on_id, &mut conjs);
                    for c in conjs {
                        if let Some((l, r)) = try_extract_cross_eq(self.plan.exprs(), c, l_len) {
                            lkeys.push(l);
                            rkeys.push(r);
                            continue;
                        }
                        residual_parts.push(c);
                    }
                } else if !cross
                    && matches!(kind, JoinKind::Left | JoinKind::Right | JoinKind::Full)
                {
                    return Err(SqlError::new(
                        *offset,
                        CompileErrorKind::Syntax,
                        "OUTER JOIN requires ON or USING clause",
                    ));
                }

                let coalesce_keys = (*natural || !using.is_empty())
                    && !matches!(kind, JoinKind::Semi | JoinKind::Anti)
                    && !lkeys.is_empty();
                let mut spec =
                    JoinSpec::new(*kind, lkeys.clone(), rkeys.clone()).with_dialect(self.dialect());
                if !residual_parts.is_empty() {
                    if self.dialect() == crate::ir::EvalDialect::Sql3vl
                        && matches!(
                            kind,
                            JoinKind::Inner
                                | JoinKind::Left
                                | JoinKind::Right
                                | JoinKind::Full
                                | JoinKind::Semi
                                | JoinKind::Anti
                        )
                        && let Some((range, consumed)) = detect_range_spec(
                            self.plan.exprs(),
                            &residual_parts,
                            &l_scope,
                            &r_scope,
                            lkeys.is_empty(),
                        )
                    {
                        spec = spec.with_range(range);
                        residual_parts = residual_parts
                            .into_iter()
                            .enumerate()
                            .filter_map(|(i, e)| (!consumed.contains(&i)).then_some(e))
                            .collect();
                    }
                    if !residual_parts.is_empty() {
                        spec = self.attach_residual(spec, &residual_parts);
                    }
                }
                let join_scope = if matches!(kind, JoinKind::Semi | JoinKind::Anti) {
                    l_scope.clone()
                } else {
                    combined
                };
                let join_id = self.add(
                    PlanOp::HashJoin {
                        left: l_id,
                        right: r_id,
                        spec,
                    },
                    &join_scope,
                );
                if coalesce_keys {
                    return Ok(self
                        .project_coalesced_join_keys(join_id, &l_scope, &r_scope, &lkeys, &rkeys));
                }
                Ok((join_id, join_scope))
            }
        }
    }

    fn bind_generate_series(
        &mut self,
        args: &[SqlExpr],
        offset: usize,
    ) -> Result<(PlanId, Scope), SqlError> {
        let check = |bad: bool, off: usize, msg: &'static str| {
            if bad { Err(sem(off, msg)) } else { Ok(()) }
        };
        check(
            !(2..=3).contains(&args.len()),
            offset,
            "generate_series expects 2 or 3 arguments (start, stop[, step])",
        )?;
        let ev = |e| eval_const_expr(e, "generate_series arguments");
        let (a0, a1, a2) = (
            ev(&args[0])?,
            ev(&args[1])?,
            args.get(2).map(ev).transpose()?,
        );
        let (ConstVal::Scalar(start), ConstVal::Scalar(stop)) = (a0, a1) else {
            return Err(sem(
                offset,
                "generate_series start and stop must be scalar values",
            ));
        };
        let is_concrete_num = |v: &ScalarValue| {
            matches!(
                v,
                ScalarValue::Int32(_) | ScalarValue::Int64(_) | ScalarValue::Float64(_)
            )
        };
        let is_temporal = matches!(
            (&start, &stop),
            (ScalarValue::Date32(_) | ScalarValue::Timestamp64 { .. }, _)
                | (_, ScalarValue::Date32(_) | ScalarValue::Timestamp64 { .. })
        ) || (matches!(a2, Some(ConstVal::Interval(_)))
            && !is_concrete_num(&start)
            && !is_concrete_num(&stop));
        let (start, stop, step, step_interval, output_type) = if is_temporal {
            let both_dates = matches!(
                (&start, &stop),
                (ScalarValue::Date32(_), ScalarValue::Date32(_))
            );
            let ts_ty = LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: 0,
            };
            if matches!(a2, Some(ConstVal::Scalar(ScalarValue::Null))) {
                let ty = if both_dates {
                    LogicalType::Date32
                } else {
                    ts_ty
                };
                (
                    ScalarValue::Null,
                    ScalarValue::Null,
                    Some(ScalarValue::Null),
                    None,
                    ty,
                )
            } else {
                let iv = match a2 {
                    None => FrameInterval::from_days(1),
                    Some(ConstVal::Interval(iv)) => iv,
                    Some(ConstVal::Scalar(ScalarValue::Utf8(s))) => {
                        FrameInterval::parse_str(&s).map_err(|m| sem(args[2].offset, m))?
                    }
                    _ => {
                        return Err(sem(
                            args[2].offset,
                            "temporal generate_series step must be an INTERVAL or interval string",
                        ));
                    }
                };
                let off = args.get(2).map_or(offset, |a| a.offset);
                check(
                    iv.nanos % 1_000 != 0,
                    off,
                    "generate_series step interval cannot have sub-microsecond precision",
                )?;
                let has_pos = iv.months > 0 || iv.days > 0 || iv.nanos > 0;
                let has_neg = iv.is_negative();
                check(
                    has_pos && has_neg,
                    off,
                    "generate_series step interval cannot mix positive and negative components",
                )?;
                check(
                    !has_pos && !has_neg,
                    off,
                    "generate_series step interval cannot be zero",
                )?;
                let out_ty = if both_dates && iv.nanos == 0 {
                    LogicalType::Date32
                } else {
                    ts_ty
                };
                (start, stop, None, Some(iv), out_ty)
            }
        } else {
            let is_num = |v: &ScalarValue| {
                matches!(
                    v,
                    ScalarValue::Null
                        | ScalarValue::Int32(_)
                        | ScalarValue::Int64(_)
                        | ScalarValue::UInt64(_)
                        | ScalarValue::Float64(_)
                )
            };
            check(
                !is_num(&start),
                args[0].offset,
                "generate_series start must be numeric or temporal",
            )?;
            check(
                !is_num(&stop),
                args[1].offset,
                "generate_series stop must be numeric or temporal",
            )?;
            let st_val = match a2 {
                Some(ConstVal::Scalar(v)) if is_num(&v) => Some(v),
                Some(ConstVal::Scalar(_)) => {
                    return Err(sem(
                        args[2].offset,
                        "numeric generate_series step must be numeric",
                    ));
                }
                Some(ConstVal::Interval(_)) => {
                    return Err(sem(
                        args[2].offset,
                        "numeric generate_series step cannot be an interval",
                    ));
                }
                None => None,
            };
            match &st_val {
                Some(ScalarValue::Int64(0) | ScalarValue::Int32(0)) => {
                    return Err(sem(args[2].offset, "generate_series step cannot be zero"));
                }
                Some(ScalarValue::Float64(f)) if !f.is_finite() || *f == 0.0 => {
                    return Err(sem(
                        args[2].offset,
                        "generate_series step must be finite and non-zero",
                    ));
                }
                _ => {}
            }
            let out_ty = if matches!(
                (&start, &stop, &st_val),
                (ScalarValue::Float64(_), _, _)
                    | (_, ScalarValue::Float64(_), _)
                    | (_, _, Some(ScalarValue::Float64(_)))
            ) {
                LogicalType::Float64
            } else {
                LogicalType::Int64
            };
            (start, stop, st_val, None, out_ty)
        };
        let scope = Scope::from_bare(&[("generate_series", output_type.clone())]);
        let id = self.add(
            PlanOp::GenerateSeries {
                spec: GenerateSeriesSpec {
                    start,
                    stop,
                    step,
                    step_interval,
                    output_type,
                },
            },
            &scope,
        );
        Ok((id, scope))
    }

    fn project_coalesced_join_keys(
        &mut self,
        join_id: PlanId,
        l_scope: &Scope,
        r_scope: &Scope,
        lkeys: &[usize],
        rkeys: &[usize],
    ) -> (PlanId, Scope) {
        let l_len = l_scope.cols.len();
        let cap = l_len + r_scope.cols.len() - rkeys.len();
        let (mut proj_exprs, mut out_cols) = (Vec::with_capacity(cap), Vec::with_capacity(cap));
        for (&li, &ri) in lkeys.iter().zip(rkeys) {
            let ty = unify_types(&l_scope.cols[li].ty, &r_scope.cols[ri].ty);
            let mut col_cast = |col_idx: usize, col_ty: &LogicalType| {
                let c = self.plan.exprs_mut().col(ColId(col_idx as u32));
                if col_ty != &ty
                    && !matches!(col_ty, LogicalType::Null | LogicalType::Variant)
                    && !matches!(ty, LogicalType::Null | LogicalType::Variant)
                {
                    self.plan.exprs_mut().cast(c, ty.clone())
                } else {
                    c
                }
            };
            let (lc, rc) = (
                col_cast(li, &l_scope.cols[li].ty),
                col_cast(l_len + ri, &r_scope.cols[ri].ty),
            );
            proj_exprs.push(self.plan.exprs_mut().call(BuiltinId::Coalesce, &[lc, rc]));
            let mut bc = l_scope.cols[li].clone();
            bc.ty = ty;
            bc.hidden = false;
            bc.merge_tables_from(&r_scope.cols[ri]);
            out_cols.push(bc);
        }
        for (cols, keys, offset) in [(&l_scope.cols, lkeys, 0), (&r_scope.cols, rkeys, l_len)] {
            for (i, c) in cols.iter().enumerate() {
                if !keys.contains(&i) {
                    proj_exprs.push(self.plan.exprs_mut().col(ColId((offset + i) as u32)));
                    out_cols.push(c.clone());
                }
            }
        }
        let out_scope = Scope { cols: out_cols };
        (self.add_project(join_id, proj_exprs, &out_scope), out_scope)
    }

    #[allow(clippy::too_many_arguments)]
    fn bind_dependent_join(
        &mut self,
        left: PlanId,
        mut out_scope: Scope,
        right: PlanId,
        r_scope: Scope,
        kind: JoinKind,
        corr: &[ColId],
        on: Option<&SqlExpr>,
    ) -> Result<(PlanId, Scope), SqlError> {
        out_scope.cols.extend(r_scope.cols);
        let residual = on
            .map(|on_e| self.bind_expr(on_e, &out_scope).map(|(e, _)| e))
            .transpose()?;
        let dj = self.add(
            PlanOp::DependentJoin {
                left,
                right,
                kind,
                correlated_cols: corr.iter().map(|c| c.0 as usize).collect(),
                residual,
                agg_null_defaults: Vec::new(),
            },
            &out_scope,
        );
        Ok((dj, out_scope))
    }

    #[allow(clippy::too_many_arguments)]
    fn bind_asof_join(
        &mut self,
        l_id: PlanId,
        l_scope: Scope,
        mut r_id: PlanId,
        r_scope: Scope,
        kind: JoinKind,
        natural: bool,
        on: Option<&SqlExpr>,
        using: &[String],
        asof_tolerance: Option<&SqlExpr>,
        offset: usize,
    ) -> Result<(PlanId, Scope), SqlError> {
        if natural {
            return Err(sem(offset, "ASOF JOIN does not support NATURAL"));
        }
        if !using.is_empty() {
            return Err(sem(offset, "ASOF JOIN does not support USING (...)"));
        }
        let Some(on_e) = on else {
            return Err(SqlError::new(
                offset,
                CompileErrorKind::Syntax,
                "ASOF JOIN requires an ON clause with an inequality condition",
            ));
        };
        let mut combined = l_scope.clone();
        combined.cols.extend(r_scope.cols.iter().cloned());
        let l_len = l_scope.cols.len();
        let (on_id, _) = self.bind_expr(on_e, &combined)?;
        let mut conjs = Vec::new();
        self.plan.exprs().split_and(on_id, &mut conjs);

        let mut tolerance = asof_tolerance.map(parse_asof_tolerance_expr).transpose()?;
        let (mut lkeys, mut rkeys) = (Vec::new(), Vec::new());
        let mut asof_cond: Option<(usize, usize, AsofCmp)> = None;
        let (mut left_on, mut right_on) = (Vec::new(), Vec::new());
        let mut diff_tol_conjs: Vec<(usize, usize, AsofTolerance)> = Vec::new();

        for c in conjs {
            let (has_l, has_r, has_bad) = expr_sides(self.plan.exprs(), c, l_len);
            if has_bad {
                return Err(sem(
                    offset,
                    "ASOF JOIN ON clause does not support correlated or subquery predicates",
                ));
            }
            if has_l && !has_r {
                left_on.push(c);
                continue;
            }
            if has_r && !has_l {
                right_on.push(c);
                continue;
            }
            if !has_l && !has_r {
                left_on.push(c);
                continue;
            }
            if let Some((l, r)) = try_extract_cross_eq(self.plan.exprs(), c, l_len) {
                lkeys.push(l);
                rkeys.push(r);
                continue;
            }
            if let Some(ExprNode::Binary(
                op @ (BinaryOp::Ge | BinaryOp::Gt | BinaryOp::Le | BinaryOp::Lt),
                el,
                er,
            )) = self.plan.exprs().node(c)
            {
                if let (Some(ExprNode::Col(ColId(cl))), Some(ExprNode::Col(ColId(cr)))) =
                    (self.plan.exprs().node(el), self.plan.exprs().node(er))
                {
                    let Some((lc, rc, cmp)) =
                        orient_cross_side_cmp(op, cl as usize, cr as usize, l_len)
                    else {
                        return Err(sem(
                            offset,
                            "ASOF JOIN inequality must compare a left column and a right column",
                        ));
                    };
                    if asof_cond.is_some() {
                        return Err(sem(
                            offset,
                            "ASOF JOIN ON clause supports only one inequality condition",
                        ));
                    }
                    asof_cond = Some((lc, rc, cmp));
                    continue;
                }
                if op == BinaryOp::Le
                    && let Some(ExprNode::Binary(BinaryOp::Sub, ea, eb)) =
                        self.plan.exprs().node(el)
                    && let (Some(ExprNode::Col(ColId(ca))), Some(ExprNode::Col(ColId(cb)))) =
                        (self.plan.exprs().node(ea), self.plan.exprs().node(eb))
                    && let Some(tol) = arena_lit_to_asof_tolerance(self.plan.exprs(), er, offset)?
                {
                    let (ca, cb) = (ca as usize, cb as usize);
                    if (ca < l_len) != (cb < l_len) {
                        diff_tol_conjs.push((ca, cb, tol));
                        continue;
                    }
                }
            }
            return Err(sem(
                offset,
                "ASOF JOIN ON clause does not support arbitrary cross-side residual predicates",
            ));
        }

        let Some((asof_l, asof_r, asof_cmp)) = asof_cond else {
            return Err(sem(
                offset,
                "ASOF JOIN requires an inequality condition (>=, >, <=, <) in ON",
            ));
        };
        for (ca, cb, tol) in diff_tol_conjs {
            if tolerance.is_some() {
                return Err(sem(offset, "ASOF JOIN specifies multiple tolerance bounds"));
            }
            let dir_ok = match asof_cmp {
                AsofCmp::Ge | AsofCmp::Gt => ca == asof_l && cb == l_len + asof_r,
                AsofCmp::Le | AsofCmp::Lt => ca == l_len + asof_r && cb == asof_l,
            };
            if !dir_ok {
                return Err(sem(
                    offset,
                    "ASOF JOIN tolerance difference does not match inequality direction",
                ));
            }
            tolerance = Some(tol);
        }

        // Validate order-key category, timezone, and tolerance compatibility at bind time.
        let (l_ty, r_ty) = (&l_scope.cols[asof_l].ty, &r_scope.cols[asof_r].ty);
        let (static_cat, _) =
            validate_order_key_types(&[l_ty, r_ty]).map_err(|m| sem(offset, m))?;
        if let Some(tol) = tolerance {
            tol.validate_for_category(static_cat)
                .map_err(|m| sem(offset, m))?;
        }

        // Single-side right ON predicates filter right candidates BEFORE choosing closest match.
        if !right_on.is_empty() {
            let r_pred = self.and_fold(&right_on);
            let r_pred = self.plan.exprs_mut().remap_cols(r_pred, |c| c - l_len);
            r_id = self.add_filter(r_id, r_pred, &r_scope);
        }

        let mut spec = JoinSpec::new(kind, lkeys, rkeys)
            .with_dialect(self.dialect())
            .with_asof(AsofSpec {
                left_col: asof_l,
                right_col: asof_r,
                cmp: asof_cmp,
                tolerance,
            });
        // Single-side left ON predicates gate matching (AsofLeft still emits unmatched left rows).
        if !left_on.is_empty() {
            spec = self.attach_residual(spec, &left_on);
        }

        let join_id = self.add(
            PlanOp::HashJoin {
                left: l_id,
                right: r_id,
                spec,
            },
            &combined,
        );
        Ok((join_id, combined))
    }
}

#[inline]
fn try_extract_cross_eq(arena: &ExprArena, id: ExprId, l_len: usize) -> Option<(usize, usize)> {
    let Some(ExprNode::Binary(BinaryOp::Eq, el, er)) = arena.node(id) else {
        return None;
    };
    let (Some(ExprNode::Col(ColId(cl))), Some(ExprNode::Col(ColId(cr)))) =
        (arena.node(el), arena.node(er))
    else {
        return None;
    };
    let (lo, hi) = (cl.min(cr) as usize, cl.max(cr) as usize);
    (lo < l_len && hi >= l_len).then_some((lo, hi - l_len))
}

#[inline]
fn orient_cross_side_cmp(
    op: BinaryOp,
    ca: usize,
    cb: usize,
    l_len: usize,
) -> Option<(usize, usize, AsofCmp)> {
    let cmp = match op {
        BinaryOp::Ge => AsofCmp::Ge,
        BinaryOp::Gt => AsofCmp::Gt,
        BinaryOp::Le => AsofCmp::Le,
        BinaryOp::Lt => AsofCmp::Lt,
        _ => return None,
    };
    if ca < l_len && cb >= l_len {
        Some((ca, cb - l_len, cmp))
    } else if cb < l_len && ca >= l_len {
        let flipped = match cmp {
            AsofCmp::Ge => AsofCmp::Le,
            AsofCmp::Gt => AsofCmp::Lt,
            AsofCmp::Le => AsofCmp::Ge,
            AsofCmp::Lt => AsofCmp::Gt,
        };
        Some((cb, ca - l_len, flipped))
    } else {
        None
    }
}

fn expr_sides(arena: &ExprArena, root: ExprId, l_len: usize) -> (bool, bool, bool) {
    let (mut l, mut r, mut bad) = (false, false, false);
    arena.visit_expr(root, &mut |_, n| match n {
        ExprNode::Col(ColId(c)) if (c as usize) < l_len => l = true,
        ExprNode::Col(ColId(_)) => r = true,
        ExprNode::OuterCol(_, _) | ExprNode::Subquery(_) => bad = true,
        _ => {}
    });
    (l, r, bad)
}

fn parse_asof_tolerance_expr(expr: &SqlExpr) -> Result<AsofTolerance, SqlError> {
    const BAD_TOL: &str = "ASOF tolerance must be a non-negative numeric or INTERVAL literal";
    match eval_const_expr(expr, "ASOF tolerance").map_err(|_| sem(expr.offset, BAD_TOL))? {
        ConstVal::Scalar(sv) => AsofTolerance::from_scalar(&sv)
            .map_err(|m| sem(expr.offset, m))?
            .ok_or_else(|| sem(expr.offset, BAD_TOL)),
        ConstVal::Interval(iv) => {
            let tol = AsofTolerance::Interval(iv);
            tol.validate().map_err(|m| sem(expr.offset, m))?;
            Ok(tol)
        }
    }
}

fn arena_lit_to_asof_tolerance(
    arena: &ExprArena,
    id: ExprId,
    offset: usize,
) -> Result<Option<AsofTolerance>, SqlError> {
    match arena.node(id) {
        Some(ExprNode::Lit(li)) => match arena.lit(li) {
            Some(sv) => AsofTolerance::from_scalar(sv).map_err(|m| sem(offset, m)),
            None => Ok(None),
        },
        Some(ExprNode::Interval(idx)) => match arena.interval(idx) {
            Some(iv) => {
                let tol = AsofTolerance::Interval(iv);
                tol.validate().map_err(|m| sem(offset, m))?;
                Ok(Some(tol))
            }
            None => Ok(None),
        },
        _ => Ok(None),
    }
}

fn range_types_compatible(tys: &[&LogicalType]) -> bool {
    matches!(validate_order_key_types(tys), Ok((Some(_), _)))
        && tys
            .iter()
            .all(|ty| matches!(OrderKeyCategory::from_logical_type(ty), Ok(Some(_))))
}

fn detect_range_spec(
    arena: &ExprArena,
    parts: &[ExprId],
    l_scope: &Scope,
    r_scope: &Scope,
    allow_inequality: bool,
) -> Option<(RangeJoinSpec, Vec<usize>)> {
    let l_len = l_scope.cols.len();
    // 1. Direct `l.x BETWEEN r.lo AND r.hi`.
    for (idx, &p) in parts.iter().enumerate() {
        if let Some(ExprNode::Between(x, lo, hi, lo_inc, hi_inc)) = arena.node(p)
            && let (
                Some(ExprNode::Col(ColId(cx))),
                Some(ExprNode::Col(ColId(clo))),
                Some(ExprNode::Col(ColId(chi))),
            ) = (arena.node(x), arena.node(lo), arena.node(hi))
        {
            let (cx, clo, chi) = (cx as usize, clo as usize, chi as usize);
            if cx < l_len && clo >= l_len && chi >= l_len {
                let (rlo, rhi) = (clo - l_len, chi - l_len);
                if range_types_compatible(&[
                    &l_scope.cols[cx].ty,
                    &r_scope.cols[rlo].ty,
                    &r_scope.cols[rhi].ty,
                ]) {
                    return Some((
                        RangeJoinSpec::Between {
                            left_col: cx,
                            right_lo: rlo,
                            right_hi: rhi,
                            lo_inclusive: lo_inc,
                            hi_inclusive: hi_inc,
                        },
                        vec![idx],
                    ));
                }
            }
        }
    }
    // 2. Paired `l.x >= / > r.lo AND l.x <= / < r.hi` (either operand order).
    let mut lo_bounds: Vec<(usize, usize, usize, bool)> = Vec::new();
    let mut hi_bounds: Vec<(usize, usize, usize, bool)> = Vec::new();
    let mut first_ineq: Option<(usize, usize, usize, AsofCmp)> = None;
    for (idx, &p) in parts.iter().enumerate() {
        if let Some(ExprNode::Binary(
            op @ (BinaryOp::Ge | BinaryOp::Gt | BinaryOp::Le | BinaryOp::Lt),
            a,
            b,
        )) = arena.node(p)
            && let (Some(ExprNode::Col(ColId(ca))), Some(ExprNode::Col(ColId(cb)))) =
                (arena.node(a), arena.node(b))
            && let Some((lx, rc, cmp)) = orient_cross_side_cmp(op, ca as usize, cb as usize, l_len)
        {
            if !range_types_compatible(&[&l_scope.cols[lx].ty, &r_scope.cols[rc].ty]) {
                continue;
            }
            if first_ineq.is_none() {
                first_ineq = Some((idx, lx, rc, cmp));
            }
            match cmp {
                AsofCmp::Ge => lo_bounds.push((idx, lx, rc, true)),
                AsofCmp::Gt => lo_bounds.push((idx, lx, rc, false)),
                AsofCmp::Le => hi_bounds.push((idx, lx, rc, true)),
                AsofCmp::Lt => hi_bounds.push((idx, lx, rc, false)),
            }
        }
    }
    for &(li, lx, rlo, lo_inc) in &lo_bounds {
        if let Some(&(hi, _, rhi, hi_inc)) = hi_bounds.iter().find(|&&(_, hx, rhi, _)| {
            hx == lx
                && range_types_compatible(&[
                    &l_scope.cols[lx].ty,
                    &r_scope.cols[rlo].ty,
                    &r_scope.cols[rhi].ty,
                ])
        }) {
            return Some((
                RangeJoinSpec::Between {
                    left_col: lx,
                    right_lo: rlo,
                    right_hi: rhi,
                    lo_inclusive: lo_inc,
                    hi_inclusive: hi_inc,
                },
                vec![li, hi],
            ));
        }
    }
    // 3. Keyless single-sided inequality `l.x <op> r.y` -> `RangeJoinSpec::Inequality`.
    if allow_inequality && let Some((idx, left_col, right_col, cmp)) = first_ineq {
        return Some((
            RangeJoinSpec::Inequality {
                left_col,
                right_col,
                cmp,
            },
            vec![idx],
        ));
    }
    None
}
