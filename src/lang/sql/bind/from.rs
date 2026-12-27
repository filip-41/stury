//! `FROM`, `JOIN`, `LATERAL`, `UNNEST`, and table-reference binding.

use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    BinaryOp, BuiltinId, ColId, ExprArena, ExprNode, JoinKind, JoinSpec, PlanId, PlanOp,
    ScanSourceId, unify_logical_types as unify_types,
};
use crate::lang::CompileErrorKind;
use crate::model::columnar::LogicalType;

use super::super::ast::*;
use super::super::{SqlError, is_primary_placeholder};
use super::expr::visit_sql_expr;
use super::{Binder, BoundCol, Scope, sem};

fn apply_table_aliases(scope: &mut Scope, alias: &Option<String>, col_aliases: &[String]) {
    for (i, c) in scope.cols.iter_mut().enumerate() {
        c.set_table(alias.clone());
        if let Some(ca) = col_aliases.get(i) {
            c.name = ca.clone();
        }
    }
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
    pub(super) fn bind_table_ref(&mut self, tbl: &TableRef) -> Result<(PlanId, Scope), SqlError> {
        self.with_depth(0, |this| this.bind_table_ref_inner(tbl))
    }

    fn bind_table_ref_inner(&mut self, tbl: &TableRef) -> Result<(PlanId, Scope), SqlError> {
        match tbl {
            TableRef::Factor {
                kind: TableFactor::Table(name, path),
                alias,
                offset,
                ..
            } => {
                if path.is_empty()
                    && let Some(cte_idx) = self
                        .ctes
                        .iter()
                        .rposition(|c| c.name.eq_ignore_ascii_case(name))
                {
                    let (cte_name, cte_plan_id, mut scope, is_rec, was_used) = {
                        let cte = &mut self.ctes[cte_idx];
                        let prev = cte.used;
                        if !cte.is_recursive_ref {
                            cte.used = true;
                        }
                        (
                            cte.name.clone(),
                            cte.plan_id,
                            cte.scope.clone(),
                            cte.is_recursive_ref,
                            prev,
                        )
                    };
                    let eff = alias.as_deref().unwrap_or(&cte_name);
                    for c in &mut scope.cols {
                        c.set_table(Some(String::from(eff)));
                    }
                    let id = if is_rec {
                        self.add(PlanOp::CteRef { name: cte_name }, &scope)
                    } else if was_used {
                        let cloned = self.clone_plan_subtree(cte_plan_id, *offset)?;
                        self.record_shared_cte(&cte_name, cte_plan_id, cloned);
                        cloned
                    } else {
                        cte_plan_id
                    };
                    return Ok((id, scope));
                }
                let eff_name = if path.is_empty() {
                    name.clone()
                } else {
                    format!("{name}.{}", path.join("."))
                };
                let tschema = self.catalog.resolve_table(&eff_name).ok_or_else(|| {
                    if !path.is_empty() && is_primary_placeholder(name) && self.catalog.has_primary()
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
                        cands.extend(["input", "_"]);
                    }
                    let msg = match crate::lang::did_you_mean(&eff_name, cands) {
                        Some(s) => format!(
                            "table or source '{eff_name}' not found; did you mean '{s}'?"
                        ),
                        None if self.catalog.has_primary() => format!(
                            "table or source '{eff_name}' not found (use '_' or 'input' for the primary input)"
                        ),
                        None => format!("table or source '{eff_name}' not found"),
                    };
                    sem(*offset, msg)
                })?;
                let eff_alias = alias
                    .clone()
                    .unwrap_or_else(|| path.last().cloned().unwrap_or_else(|| name.clone()));
                let scope = Scope {
                    cols: tschema
                        .columns
                        .iter()
                        .map(|c| {
                            BoundCol::new(
                                Some(eff_alias.clone()),
                                c.name.clone(),
                                c.logical_type.clone(),
                            )
                        })
                        .collect(),
                };
                let source = if is_primary_placeholder(name) && path.is_empty() {
                    ScanSourceId::Input(0)
                } else {
                    ScanSourceId::Named(eff_name)
                };
                Ok((
                    self.add(
                        PlanOp::Scan {
                            source,
                            projection: None,
                            pushed_predicates: Vec::new(),
                            limit: None,
                        },
                        &scope,
                    ),
                    scope,
                ))
            }
            TableRef::Factor {
                kind,
                alias,
                col_aliases,
                offset,
            } => {
                let (id, mut scope) = match kind {
                    TableFactor::Table(..) => unreachable!(),
                    TableFactor::Subquery(query, _) => self.bind_stmt(query)?,
                    TableFactor::Values(rows) => self.bind_values(rows)?,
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
                apply_table_aliases(&mut scope, alias, col_aliases);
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
                offset,
            } => {
                let (l_id, l_scope) = self.bind_table_ref(left)?;
                let is_dep = match right.as_ref() {
                    TableRef::Factor {
                        kind: TableFactor::Subquery(_, true),
                        ..
                    } => true,
                    TableRef::Factor {
                        kind: TableFactor::Unnest(expr, _),
                        ..
                    } => {
                        on.is_some()
                            && matches!(kind, JoinKind::Left | JoinKind::Right | JoinKind::Full)
                            && expr_refs_scope(expr, &l_scope)
                    }
                    _ => false,
                };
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
                    && expr_refs_scope(expr, &l_scope)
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
                let (mut lkeys, mut rkeys, mut residual_parts) =
                    (Vec::new(), Vec::new(), Vec::new());

                if *natural {
                    for (li, lc) in l_scope.cols.iter().enumerate() {
                        if let Some(ri) = r_scope.find_col(None, &lc.name, false, *offset)? {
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
                        if let Some(ExprNode::Binary(BinaryOp::Eq, el, er)) =
                            self.plan.exprs().node(c)
                            && let (Some(ExprNode::Col(ColId(cl))), Some(ExprNode::Col(ColId(cr)))) =
                                (self.plan.exprs().node(el), self.plan.exprs().node(er))
                        {
                            let (lo, hi) = (cl.min(cr) as usize, cl.max(cr) as usize);
                            if lo < l_len && hi >= l_len {
                                lkeys.push(lo);
                                rkeys.push(hi - l_len);
                                continue;
                            }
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
                    let res_id = residual_parts[1..]
                        .iter()
                        .fold(residual_parts[0], |acc, &p| {
                            self.plan.exprs_mut().binary(BinaryOp::And, acc, p)
                        });
                    let mut ra = ExprArena::new();
                    let rid = ra.import_subtree(self.plan.exprs(), res_id, &mut |c| c);
                    spec = spec.with_residual_arena(ra, rid);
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
}
