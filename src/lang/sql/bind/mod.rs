//! Semantic binder and compiler lowering SQL AST directly into [`crate::ir::PlanArena`] +
//! [`crate::ir::ExprArena`]. Pure (`no_std + alloc`, zero engine/format/host dependencies).

mod agg_win;
mod expr;
mod from;

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    AggOp, AggregateSpec, BinaryOp, ColId, EvalDialect, ExprId, ExprNode, FrameBound, FrameKind,
    JoinKind, JoinSpec, PlanArena, PlanId, PlanOp, SetOpKind, SortKey, WindowFrame, WindowOp,
    WindowSpec, unify_logical_types as unify_types,
};
use crate::lang::CompileErrorKind;
use crate::model::columnar::{LogicalType, ScalarValue};

use super::ast::*;
use super::{CompiledSql, SqlCatalog, SqlError, SqlOptions};

use agg_win::expr_contains_agg;
use expr::{expand_select_items, format_scalar_label, materialize_col};

#[inline]
pub(super) fn sem(offset: usize, msg: impl Into<String>) -> SqlError {
    SqlError::new(offset, CompileErrorKind::Semantic, msg)
}

#[inline]
pub(super) fn depth_err(offset: usize, msg: &str) -> SqlError {
    SqlError::new(offset, CompileErrorKind::Depth, msg)
}

pub(super) fn fmt_qual(table: Option<&str>, name: &str) -> String {
    match table {
        Some(t) => format!("{t}.{name}"),
        None => String::from(name),
    }
}

pub(super) fn unbounded_rows_frame() -> WindowFrame {
    WindowFrame::new(
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
    )
}

pub(super) fn expand_order_by_all(
    order_by_all: Option<(bool, Option<bool>)>,
    visible_count: usize,
) -> Option<Vec<OrderByItem>> {
    let (descending, nulls_first) = order_by_all?;
    Some(
        (1..=visible_count)
            .map(|pos| OrderByItem {
                expr: SqlExpr {
                    kind: ExprKind::Lit(ScalarValue::Int64(pos as i64)),
                    offset: 0,
                },
                descending,
                nulls_first,
            })
            .collect(),
    )
}

pub(super) type AliasedExpr = (SqlExpr, Option<String>);
pub(super) type ResolvedOrderKeys = (Vec<SortKey>, Vec<ExprId>, Vec<BoundCol>);

pub(super) fn bind_statement(
    stmt: &Stmt,
    catalog: &SqlCatalog,
    options: &SqlOptions,
    params: &BTreeMap<String, ScalarValue>,
) -> Result<CompiledSql, SqlError> {
    let mut b = Binder {
        catalog,
        options,
        params,
        plan: PlanArena::new(),
        plan_depths: Vec::new(),
        next_cte_id: 0,
        ctes: Vec::new(),
        outer_scopes: Vec::new(),
        param_names: Vec::new(),
        depth: 0,
        suppress_null_missing: false,
    };
    let (root, scope) = b.bind_stmt(stmt)?;
    b.plan.set_root(root);
    Ok(CompiledSql {
        plan: b.plan,
        output_names: scope.names(),
        output_schema: scope.schema(),
        param_names: b.param_names,
    })
}

#[derive(Debug, Clone)]
pub(super) struct BoundCol {
    pub(super) table: Option<String>,
    pub(super) extra_tables: Vec<String>,
    pub(super) name: String,
    pub(super) ty: LogicalType,
    pub(super) hidden: bool,
}

impl BoundCol {
    pub(super) fn bare(name: impl Into<String>, ty: LogicalType) -> Self {
        Self::new(None, name, ty)
    }
    pub(super) fn new(table: Option<String>, name: impl Into<String>, ty: LogicalType) -> Self {
        Self::new_with_hidden(table, name, ty, false)
    }
    pub(super) fn new_with_hidden(
        table: Option<String>,
        name: impl Into<String>,
        ty: LogicalType,
        hidden: bool,
    ) -> Self {
        Self {
            table,
            extra_tables: Vec::new(),
            name: name.into(),
            ty,
            hidden,
        }
    }
    pub(super) fn matches_table(&self, t: &str) -> bool {
        self.table
            .as_deref()
            .is_some_and(|c| c.eq_ignore_ascii_case(t))
            || self.extra_tables.iter().any(|c| c.eq_ignore_ascii_case(t))
    }
    pub(super) fn set_table(&mut self, table: Option<String>) {
        self.table = table;
        self.extra_tables.clear();
    }
    pub(super) fn inherit_tables(&mut self, src: &BoundCol) {
        if self.name.eq_ignore_ascii_case(&src.name) {
            self.table = src.table.clone();
            self.extra_tables = src.extra_tables.clone();
        }
    }
    pub(super) fn merge_tables_from(&mut self, src: &BoundCol) {
        for rt in src.table.iter().chain(&src.extra_tables) {
            if !self.matches_table(rt) {
                if self.table.is_none() {
                    self.table = Some(rt.clone());
                } else {
                    self.extra_tables.push(rt.clone());
                }
            }
        }
    }
}

#[derive(Debug, Clone, Default)]
pub(super) struct Scope {
    pub(super) cols: Vec<BoundCol>,
}

impl Scope {
    pub(super) fn from_bare(cols: &[(&str, LogicalType)]) -> Self {
        Self {
            cols: cols
                .iter()
                .map(|(n, ty)| BoundCol::bare(*n, ty.clone()))
                .collect(),
        }
    }
    pub(super) fn names(&self) -> Vec<String> {
        self.cols.iter().map(|c| c.name.clone()).collect()
    }
    pub(super) fn schema(&self) -> Vec<LogicalType> {
        self.cols.iter().map(|c| c.ty.clone()).collect()
    }
    pub(super) fn has_visible_col(&self, name: &str) -> bool {
        self.cols
            .iter()
            .any(|c| !c.hidden && c.name.eq_ignore_ascii_case(name))
    }
    pub(super) fn find_expr_col(&self, e: &SqlExpr) -> Option<usize> {
        match &e.kind {
            ExprKind::BoundColIdx(idx) => (*idx < self.cols.len()).then_some(*idx),
            ExprKind::Ident(name, quoted) => {
                self.find_col(None, name, *quoted, e.offset).ok().flatten()
            }
            ExprKind::CompoundIdent(parts) if parts.len() == 2 => self
                .find_col(Some(&parts[0].0), &parts[1].0, parts[1].1, e.offset)
                .ok()
                .flatten(),
            _ => None,
        }
    }
    fn find_col_in_tier(
        &self,
        table: Option<&str>,
        name: &str,
        quoted: bool,
        offset: usize,
        only_hidden: bool,
    ) -> Result<Option<usize>, SqlError> {
        let mut found = None;
        for (i, c) in self.cols.iter().enumerate() {
            if c.hidden != only_hidden {
                continue;
            }
            let name_ok = if quoted {
                c.name == name
            } else {
                c.name.eq_ignore_ascii_case(name)
            };
            if name_ok && table.is_none_or(|t| c.matches_table(t)) {
                if found.is_some() {
                    return Err(sem(
                        offset,
                        format!("ambiguous column reference '{}'", fmt_qual(table, name)),
                    ));
                }
                found = Some(i);
            }
        }
        Ok(found)
    }
    pub(super) fn find_visible_col(
        &self,
        table: Option<&str>,
        name: &str,
        quoted: bool,
        offset: usize,
    ) -> Result<Option<usize>, SqlError> {
        self.find_col_in_tier(table, name, quoted, offset, false)
    }
    pub(super) fn find_col(
        &self,
        table: Option<&str>,
        name: &str,
        quoted: bool,
        offset: usize,
    ) -> Result<Option<usize>, SqlError> {
        if let Some(idx) = self.find_col_in_tier(table, name, quoted, offset, false)? {
            return Ok(Some(idx));
        }
        self.find_col_in_tier(table, name, quoted, offset, true)
    }
}

#[derive(Clone)]
pub(super) struct BoundCte {
    pub(super) name: String,
    pub(super) cte_id: u32,
    pub(super) plan_id: PlanId,
    pub(super) scope: Scope,
    pub(super) is_recursive_ref: bool,
}

const MAX_PLAN_NODES: usize = 4096;

pub(super) struct Binder<'a> {
    pub(super) catalog: &'a SqlCatalog,
    pub(super) options: &'a SqlOptions,
    pub(super) params: &'a BTreeMap<String, ScalarValue>,
    pub(super) plan: PlanArena,
    plan_depths: Vec<usize>,
    next_cte_id: u32,
    pub(super) ctes: Vec<BoundCte>,
    pub(super) outer_scopes: Vec<(Scope, Vec<ColId>)>,
    pub(super) param_names: Vec<String>,
    depth: usize,
    pub(super) suppress_null_missing: bool,
}

impl<'a> Binder<'a> {
    #[inline]
    pub(super) fn alloc_cte_id(&mut self) -> u32 {
        let id = self.next_cte_id;
        self.next_cte_id = self.next_cte_id.saturating_add(1);
        id
    }
    #[inline]
    pub(super) fn dialect(&self) -> EvalDialect {
        self.options.dialect
    }
    #[inline]
    fn effective_max_depth(&self) -> usize {
        self.options.max_depth.clamp(4, super::MAX_SQL_DEPTH)
    }
    #[inline]
    pub(super) fn plan_depth(&self, id: PlanId) -> usize {
        self.plan_depths.get(id.0 as usize).copied().unwrap_or(1)
    }
    #[inline]
    pub(super) fn set_plan_depth(&mut self, id: PlanId, depth: usize) {
        let idx = id.0 as usize;
        if idx >= self.plan_depths.len() {
            self.plan_depths.resize(idx + 1, 1);
        }
        self.plan_depths[idx] = depth;
    }
    fn check_plan_budget(&self, id: PlanId, offset: usize) -> Result<(), SqlError> {
        if self.plan.len() > MAX_PLAN_NODES {
            Err(depth_err(offset, "maximum SQL plan node limit exceeded"))
        } else if self.plan_depth(id) > self.effective_max_depth() {
            Err(depth_err(offset, "maximum SQL plan depth exceeded"))
        } else {
            Ok(())
        }
    }
    fn add_raw(
        &mut self,
        dialect: EvalDialect,
        op: PlanOp,
        schema: Vec<LogicalType>,
        names: Vec<String>,
    ) -> PlanId {
        let mut max_child = 0usize;
        op.for_each_child(|c| max_child = max_child.max(self.plan_depth(c)));
        let id = self.plan.add_named_node(dialect, op, schema, names);
        let idx = id.0 as usize;
        if idx >= self.plan_depths.len() {
            self.plan_depths.resize(idx + 1, 1);
        }
        self.plan_depths[idx] = max_child + 1;
        id
    }
    pub(super) fn add(&mut self, op: PlanOp, scope: &Scope) -> PlanId {
        self.add_raw(self.dialect(), op, scope.schema(), scope.names())
    }
    pub(super) fn add_filter(&mut self, input: PlanId, predicate: ExprId, scope: &Scope) -> PlanId {
        self.add(PlanOp::Filter { input, predicate }, scope)
    }
    pub(super) fn add_project(
        &mut self,
        input: PlanId,
        exprs: Vec<ExprId>,
        scope: &Scope,
    ) -> PlanId {
        self.add(PlanOp::Project { input, exprs }, scope)
    }
    pub(super) fn add_col_project(
        &mut self,
        input: PlanId,
        cols: impl IntoIterator<Item = usize>,
        scope: &Scope,
    ) -> PlanId {
        let exprs = self.col_exprs(cols);
        self.add_project(input, exprs, scope)
    }
    pub(super) fn add_distinct(&mut self, input: PlanId, scope: &Scope) -> PlanId {
        self.add(
            PlanOp::Distinct {
                input,
                on_cols: Vec::new(),
            },
            scope,
        )
    }
    pub(super) fn with_depth<T>(
        &mut self,
        offset: usize,
        f: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<T, SqlError> {
        self.depth += 1;
        if self.depth > self.effective_max_depth() {
            self.depth -= 1;
            return Err(depth_err(offset, "maximum SQL bind nesting depth exceeded"));
        }
        let res = f(self);
        self.depth = self.depth.saturating_sub(1);
        res
    }
    pub(super) fn with_suppress_null_missing<T>(&mut self, f: impl FnOnce(&mut Self) -> T) -> T {
        let prev = self.suppress_null_missing;
        self.suppress_null_missing = true;
        let res = f(self);
        self.suppress_null_missing = prev;
        res
    }
    pub(super) fn with_outer_scope<T>(
        &mut self,
        scope: &Scope,
        f: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<(T, Vec<ColId>), SqlError> {
        self.outer_scopes.push((scope.clone(), Vec::new()));
        let res = f(self);
        let (_, corr) = self.outer_scopes.pop().unwrap();
        Ok((res?, corr))
    }
    pub(super) fn register_param(&mut self, name: &str) {
        if !self.param_names.iter().any(|p| p == name) {
            self.param_names.push(String::from(name));
        }
    }
    pub(super) fn col_exprs(&mut self, cols: impl IntoIterator<Item = usize>) -> Vec<ExprId> {
        cols.into_iter()
            .map(|c| self.plan.exprs_mut().col(ColId(c as u32)))
            .collect()
    }
    pub(super) fn bind_and_materialize(
        &mut self,
        e: &SqlExpr,
        scope: &Scope,
        extra_exprs: &mut Vec<ExprId>,
        extra_cols: &mut Vec<BoundCol>,
    ) -> Result<(usize, LogicalType), SqlError> {
        let (eid, ty) = self.bind_expr(e, scope)?;
        let col = materialize_col(&self.plan, eid, ty.clone(), scope, extra_exprs, extra_cols);
        Ok((col, ty))
    }
    pub(super) fn append_extra_proj(
        &mut self,
        input: PlanId,
        scope: &Scope,
        extra_exprs: Vec<ExprId>,
        extra_cols: Vec<BoundCol>,
    ) -> (PlanId, Scope) {
        if extra_exprs.is_empty() {
            return (input, scope.clone());
        }
        let mut proj = self.col_exprs(0..scope.cols.len());
        proj.extend(extra_exprs);
        let mut work = scope.clone();
        work.cols.extend(extra_cols);
        (self.add_project(input, proj, &work), work)
    }

    pub(super) fn resolve_order_keys(
        &mut self,
        scope: &Scope,
        order_by: &[OrderByItem],
        hidden_order_cols: &[Option<usize>],
        visible_count: usize,
    ) -> Result<ResolvedOrderKeys, SqlError> {
        let (mut keys, mut extra_exprs, mut extra_cols) =
            (Vec::with_capacity(order_by.len()), Vec::new(), Vec::new());
        for (oi_idx, oi) in order_by.iter().enumerate() {
            let col = if let ExprKind::Lit(ScalarValue::Int64(ord)) = oi.expr.kind {
                let Some(ord_u) = usize::try_from(ord)
                    .ok()
                    .filter(|&u| (1..=visible_count).contains(&u))
                else {
                    return Err(sem(
                        oi.expr.offset,
                        format!(
                            "ORDER BY position {ord} is not in select list (1..={visible_count})"
                        ),
                    ));
                };
                ord_u - 1
            } else if let Some(hcol) = hidden_order_cols.get(oi_idx).copied().flatten() {
                hcol
            } else {
                self.bind_and_materialize(&oi.expr, scope, &mut extra_exprs, &mut extra_cols)?
                    .0
            };
            keys.push(SortKey {
                col,
                descending: oi.descending,
                nulls_first: oi.nulls_first.unwrap_or(oi.descending),
            });
        }
        Ok((keys, extra_exprs, extra_cols))
    }

    fn unify_scope_cols(
        &self,
        target: &mut Scope,
        other: &Scope,
        ctx: impl Fn(&str) -> String,
    ) -> Result<(), SqlError> {
        for (tc, oc) in target.cols.iter_mut().zip(&other.cols) {
            self.check_strict_str_num(0, &tc.ty, &oc.ty, &ctx(&tc.name))?;
            tc.ty = unify_types(&tc.ty, &oc.ty);
        }
        Ok(())
    }

    fn cast_to_scope(&mut self, input: PlanId, in_scope: &Scope, target: &Scope) -> PlanId {
        if in_scope
            .cols
            .iter()
            .zip(&target.cols)
            .all(|(a, b)| a.ty == b.ty)
        {
            return input;
        }
        let mapping: Vec<Option<usize>> = (0..in_scope.cols.len()).map(Some).collect();
        self.project_by_name(input, in_scope, &mapping, target)
    }

    pub(super) fn bind_stmt(&mut self, stmt: &Stmt) -> Result<(PlanId, Scope), SqlError> {
        self.with_depth(0, |this| {
            let (id, scope) = this.bind_stmt_inner(stmt)?;
            this.check_plan_budget(id, 0)?;
            Ok((id, scope))
        })
    }

    fn apply_cte_aliases(
        scope: &mut Scope,
        cte_name: &str,
        columns: &[String],
    ) -> Result<(), SqlError> {
        if !columns.is_empty() && columns.len() != scope.cols.len() {
            return Err(sem(0, "CTE column alias list length mismatch"));
        }
        for (i, c) in scope.cols.iter_mut().enumerate() {
            if let Some(a) = columns.get(i) {
                c.name = a.clone();
            }
            c.set_table(Some(String::from(cte_name)));
        }
        Ok(())
    }

    fn bind_recursive_cte(&mut self, cte: &Cte) -> Result<(PlanId, Scope), SqlError> {
        let Stmt::SetOp(so) = &cte.body else {
            unreachable!()
        };
        if so.by_name {
            return Err(sem(
                0,
                format!(
                    "UNION BY NAME is not supported in recursive CTE '{}'",
                    cte.name
                ),
            ));
        }
        let (anchor, mut scope) = self.bind_stmt(&so.left)?;
        Self::apply_cte_aliases(&mut scope, &cte.name, &cte.columns)?;
        let cref = self.add(
            PlanOp::CteRef {
                name: cte.name.clone(),
            },
            &scope,
        );
        self.ctes.push(BoundCte {
            name: cte.name.clone(),
            cte_id: 0,
            plan_id: cref,
            scope: scope.clone(),
            is_recursive_ref: true,
        });
        let (step, step_scope) = self.bind_stmt(&so.right)?;
        self.ctes.pop();
        if step_scope.cols.len() != scope.cols.len() {
            return Err(sem(
                0,
                format!(
                    "recursive CTE '{}' column count mismatch: anchor has {}, recursive term has {}",
                    cte.name,
                    scope.cols.len(),
                    step_scope.cols.len()
                ),
            ));
        }
        self.unify_scope_cols(&mut scope, &step_scope, |col| {
            format!("recursive CTE '{}' column '{col}'", cte.name)
        })?;
        if let Some(cn) = self.plan.node_mut(cref) {
            cn.output_schema = scope.schema();
        }
        let using_key = cte
            .using_key
            .iter()
            .map(|k| {
                scope.find_col(None, k, false, 0)?.ok_or_else(|| {
                    sem(
                        0,
                        format!("USING KEY column '{k}' not found in CTE '{}'", cte.name),
                    )
                })
            })
            .collect::<Result<Vec<_>, _>>()?;
        let rec = self.add(
            PlanOp::RecursiveCte {
                name: cte.name.clone(),
                anchor,
                step,
                union_all: so.all,
                using_key,
            },
            &scope,
        );
        let vis = scope.cols.len();
        let rec = self.apply_order_limit(rec, &scope, &so.order_limit, &[], vis)?;
        Ok((rec, scope))
    }

    fn check_dup_branch_names(scope: &Scope, side: &str) -> Result<(), SqlError> {
        for i in 0..scope.cols.len() {
            for j in (i + 1)..scope.cols.len() {
                if scope.cols[i].name.eq_ignore_ascii_case(&scope.cols[j].name) {
                    return Err(sem(
                        0,
                        format!(
                            "UNION BY NAME found duplicate column '{}' in {side} branch",
                            scope.cols[j].name
                        ),
                    ));
                }
            }
        }
        Ok(())
    }

    fn project_by_name(
        &mut self,
        input: PlanId,
        in_scope: &Scope,
        mapping: &[Option<usize>],
        target: &Scope,
    ) -> PlanId {
        let exprs = mapping
            .iter()
            .zip(&target.cols)
            .map(|(opt_idx, tcol)| match opt_idx {
                Some(idx) => {
                    let c = self.plan.exprs_mut().col(ColId(*idx as u32));
                    if in_scope.cols[*idx].ty == tcol.ty {
                        c
                    } else {
                        self.plan.exprs_mut().cast(c, tcol.ty.clone())
                    }
                }
                None => {
                    let null_e = self.plan.exprs_mut().lit_expr(ScalarValue::Null);
                    if matches!(tcol.ty, LogicalType::Null) {
                        null_e
                    } else {
                        self.plan.exprs_mut().cast(null_e, tcol.ty.clone())
                    }
                }
            })
            .collect();
        self.add_project(input, exprs, target)
    }

    fn bind_set_op(&mut self, so: &SetOpStmt) -> Result<(PlanId, Scope), SqlError> {
        let (l_id, l_scope) = self.bind_stmt(&so.left)?;
        let (r_id, r_scope) = self.bind_stmt(&so.right)?;
        let (l_cast, r_cast, out_scope) = if so.by_name {
            Self::check_dup_branch_names(&l_scope, "left")?;
            Self::check_dup_branch_names(&r_scope, "right")?;
            let mut out_cols: Vec<BoundCol> =
                Vec::with_capacity(l_scope.cols.len() + r_scope.cols.len());
            let mut l_map: Vec<Option<usize>> =
                Vec::with_capacity(l_scope.cols.len() + r_scope.cols.len());
            let mut r_map: Vec<Option<usize>> =
                Vec::with_capacity(l_scope.cols.len() + r_scope.cols.len());
            for (li, lc) in l_scope.cols.iter().enumerate() {
                if let Some((ri, rc)) = r_scope
                    .cols
                    .iter()
                    .enumerate()
                    .find(|(_, rc)| rc.name.eq_ignore_ascii_case(&lc.name))
                {
                    self.check_strict_str_num(
                        0,
                        &lc.ty,
                        &rc.ty,
                        &format!("UNION BY NAME column '{}'", lc.name),
                    )?;
                    let mut bc = lc.clone();
                    bc.ty = unify_types(&lc.ty, &rc.ty);
                    out_cols.push(bc);
                    l_map.push(Some(li));
                    r_map.push(Some(ri));
                } else {
                    let mut bc = lc.clone();
                    bc.ty = bc.ty.unwrap_dict().clone();
                    out_cols.push(bc);
                    l_map.push(Some(li));
                    r_map.push(None);
                }
            }
            for (ri, rc) in r_scope.cols.iter().enumerate() {
                if !l_scope
                    .cols
                    .iter()
                    .any(|lc| lc.name.eq_ignore_ascii_case(&rc.name))
                {
                    let mut bc = rc.clone();
                    bc.ty = bc.ty.unwrap_dict().clone();
                    out_cols.push(bc);
                    l_map.push(None);
                    r_map.push(Some(ri));
                }
            }
            let out_scope = Scope { cols: out_cols };
            let lc = self.project_by_name(l_id, &l_scope, &l_map, &out_scope);
            let rc = self.project_by_name(r_id, &r_scope, &r_map, &out_scope);
            (lc, rc, out_scope)
        } else {
            if l_scope.cols.len() != r_scope.cols.len() {
                return Err(sem(
                    0,
                    format!(
                        "set operation column count mismatch: {} vs {}",
                        l_scope.cols.len(),
                        r_scope.cols.len()
                    ),
                ));
            }
            let mut out_scope = l_scope.clone();
            self.unify_scope_cols(&mut out_scope, &r_scope, |col| {
                format!("set operation column '{col}'")
            })?;
            (
                self.cast_to_scope(l_id, &l_scope, &out_scope),
                self.cast_to_scope(r_id, &r_scope, &out_scope),
                out_scope,
            )
        };
        let ncols = out_scope.cols.len();
        let cur = if so.kind == SetOpKind::Union {
            let u = self.add(
                PlanOp::SetOp {
                    kind: SetOpKind::Union,
                    left: l_cast,
                    right: r_cast,
                    all: true,
                },
                &out_scope,
            );
            if so.all {
                u
            } else {
                self.add_distinct(u, &out_scope)
            }
        } else {
            let jk = if so.kind == SetOpKind::Intersect {
                JoinKind::Semi
            } else {
                JoinKind::Anti
            };
            let (jl, jr, jscope, klen) = if so.all {
                let wspec = WindowSpec::new(
                    (0..ncols).collect(),
                    Vec::new(),
                    unbounded_rows_frame(),
                    vec![WindowOp::RowNumber],
                );
                let mut ws = out_scope.clone();
                ws.cols.push(BoundCol::bare("_set_rn", LogicalType::Int64));
                let lw = self.add(
                    PlanOp::Window {
                        input: l_cast,
                        spec: wspec.clone(),
                    },
                    &ws,
                );
                let rw = self.add(
                    PlanOp::Window {
                        input: r_cast,
                        spec: wspec,
                    },
                    &ws,
                );
                (lw, rw, ws, ncols + 1)
            } else {
                (l_cast, r_cast, out_scope.clone(), ncols)
            };
            let keys: Vec<usize> = (0..klen).collect();
            let spec = JoinSpec::new(jk, keys.clone(), keys)
                .with_null_eq(vec![true; klen])
                .with_dialect(self.dialect());
            let j = self.add(
                PlanOp::HashJoin {
                    left: jl,
                    right: jr,
                    spec,
                },
                &jscope,
            );
            if so.all {
                self.add_col_project(j, 0..ncols, &out_scope)
            } else {
                self.add_distinct(j, &out_scope)
            }
        };
        let cur = self.apply_order_limit(cur, &out_scope, &so.order_limit, &[], ncols)?;
        Ok((cur, out_scope))
    }

    fn bind_stmt_inner(&mut self, stmt: &Stmt) -> Result<(PlanId, Scope), SqlError> {
        match stmt {
            Stmt::With {
                recursive,
                ctes,
                body,
            } => {
                let saved = self.ctes.len();
                for cte in ctes {
                    let (id, scope) = if *recursive
                        && matches!(&cte.body, Stmt::SetOp(so) if so.kind == SetOpKind::Union)
                    {
                        self.bind_recursive_cte(cte)?
                    } else {
                        let (id, mut scope) = self.bind_stmt(&cte.body)?;
                        Self::apply_cte_aliases(&mut scope, &cte.name, &cte.columns)?;
                        (id, scope)
                    };
                    self.check_plan_budget(id, 0)?;
                    let cte_id = self.alloc_cte_id();
                    self.ctes.push(BoundCte {
                        name: cte.name.clone(),
                        cte_id,
                        plan_id: id,
                        scope,
                        is_recursive_ref: false,
                    });
                }
                let res = self.bind_stmt(body);
                let bound_ctes: Vec<BoundCte> = self.ctes.drain(saved..).collect();
                let (mut root, out_scope) = res?;

                // Compute exact live CTE reference counts starting from `root` and walking
                // `bound_ctes` in reverse topological order so unused/dead CTEs never emit dead
                // `WithCte` wrappers or prevent single-live-ref inlining of earlier CTEs.
                let cte_index_by_id: BTreeMap<u32, usize> = bound_ctes
                    .iter()
                    .enumerate()
                    .map(|(i, c)| (c.cte_id, i))
                    .collect();
                let mut live_counts = vec![0usize; bound_ctes.len()];
                let mut live_first_scan: Vec<Option<PlanId>> = vec![None; bound_ctes.len()];
                let mut visited = BTreeSet::new();
                let walk_refs =
                    |plan: &PlanArena,
                     start: PlanId,
                     visited: &mut BTreeSet<PlanId>,
                     live_counts: &mut [usize],
                     live_first_scan: &mut [Option<PlanId>]| {
                        let mut stack = vec![start];
                        while let Some(pid) = stack.pop() {
                            if !visited.insert(pid) {
                                continue;
                            }
                            let Some(node) = plan.node(pid) else {
                                continue;
                            };
                            if let PlanOp::SharedCteScan { cte_id } = node.op
                                && let Some(&idx) = cte_index_by_id.get(&cte_id)
                            {
                                live_counts[idx] = live_counts[idx].saturating_add(1);
                                if live_first_scan[idx].is_none() {
                                    live_first_scan[idx] = Some(pid);
                                }
                            }
                            node.op.for_each_child(|c| stack.push(c));
                            let _ = node.op.try_visit_exprs(plan.exprs(), &mut |a, e, _| {
                                a.visit_expr(e, &mut |_, en| {
                                    if let ExprNode::Subquery(sub_idx) = en
                                        && let Some(sub) = a.subquery(sub_idx)
                                    {
                                        stack.push(sub.plan_id);
                                    }
                                });
                                Ok::<_, ()>(())
                            });
                        }
                    };
                walk_refs(
                    &self.plan,
                    root,
                    &mut visited,
                    &mut live_counts,
                    &mut live_first_scan,
                );
                for i in (0..bound_ctes.len()).rev() {
                    if live_counts[i] > 0 {
                        walk_refs(
                            &self.plan,
                            bound_ctes[i].plan_id,
                            &mut visited,
                            &mut live_counts,
                            &mut live_first_scan,
                        );
                    }
                }

                // Pass 1 (forward order): inline single-live-reference CTEs so chains like
                // `c1 -> c2 -> c3` resolve before `c2`/`c3` are copied or wrapped.
                for (i, cte) in bound_ctes.iter().enumerate() {
                    if live_counts[i] == 1
                        && let Some(scan_id) = live_first_scan[i]
                        && let Some(def_node) = self.plan.node_mut(cte.plan_id).map(|dn| {
                            core::mem::replace(
                                dn,
                                crate::ir::PlanNode {
                                    dialect: dn.dialect,
                                    op: PlanOp::Values { rows: Vec::new() },
                                    output_schema: Vec::new(),
                                    output_names: Vec::new(),
                                },
                            )
                        })
                    {
                        if let Some(sn) = self.plan.node_mut(scan_id) {
                            sn.dialect = def_node.dialect;
                            sn.op = def_node.op;
                            sn.output_schema = def_node.output_schema;
                        }
                        let idx = scan_id.0 as usize;
                        if idx < self.plan_depths.len() {
                            self.plan_depths[idx] = self.plan_depth(cte.plan_id);
                        }
                    }
                }
                // Pass 2 (reverse order): wrap multi-live-reference CTEs with `WithCte` so outer
                // CTEs enclose inner CTEs (and any `RecursiveCte` referencing them).
                for (i, cte) in bound_ctes.into_iter().enumerate().rev() {
                    if live_counts[i] >= 2 {
                        root = self.add(
                            PlanOp::WithCte {
                                cte_id: cte.cte_id,
                                def: cte.plan_id,
                                body: root,
                            },
                            &out_scope,
                        );
                        self.check_plan_budget(root, 0)?;
                    }
                }
                self.check_plan_budget(root, 0)?;
                Ok((root, out_scope))
            }
            Stmt::Select(sel) => self.bind_select(sel),
            Stmt::Values(rows) => self.bind_values(rows),
            Stmt::SetOp(so) => self.bind_set_op(so),
            Stmt::Pivot(piv) => self.bind_pivot(piv),
            Stmt::Unpivot(unp) => self.bind_unpivot(unp),
            Stmt::Describe(inner) | Stmt::Summarize(inner) | Stmt::Explain(_, inner) => {
                let (input, _) = self.bind_stmt(inner)?;
                let (op, cols): (PlanOp, &[(&str, LogicalType)]) = match stmt {
                    Stmt::Describe(_) => (
                        PlanOp::Describe { input },
                        &[
                            ("column_name", LogicalType::Utf8),
                            ("column_type", LogicalType::Utf8),
                            ("null", LogicalType::Utf8),
                        ],
                    ),
                    Stmt::Summarize(_) => (
                        PlanOp::Summarize { input },
                        &[
                            ("column_name", LogicalType::Utf8),
                            ("column_type", LogicalType::Utf8),
                            ("min", LogicalType::Utf8),
                            ("max", LogicalType::Utf8),
                            ("approx_unique", LogicalType::Int64),
                            ("avg", LogicalType::Utf8),
                            ("count", LogicalType::Int64),
                            ("null_percentage", LogicalType::Float64),
                        ],
                    ),
                    Stmt::Explain(analyze, _) => (
                        PlanOp::Explain {
                            input,
                            analyze: *analyze,
                        },
                        if *analyze {
                            &[("explain_analyze", LogicalType::Utf8)]
                        } else {
                            &[("explain_plan", LogicalType::Utf8)]
                        },
                    ),
                    _ => unreachable!(),
                };
                let scope = Scope::from_bare(cols);
                Ok((self.add(op, &scope), scope))
            }
        }
    }

    pub(super) fn bind_values(
        &mut self,
        rows: &[Vec<SqlExpr>],
    ) -> Result<(PlanId, Scope), SqlError> {
        if rows.is_empty() {
            return Err(SqlError::new(
                0,
                CompileErrorKind::Syntax,
                "VALUES requires at least one row",
            ));
        }
        let ncols = rows[0].len();
        let empty = Scope::default();
        let (mut bound_rows, mut col_types) = (
            Vec::with_capacity(rows.len()),
            vec![LogicalType::Null; ncols],
        );
        for row in rows {
            if row.len() != ncols {
                return Err(sem(0, "VALUES rows must have equal column counts"));
            }
            let mut brow = Vec::with_capacity(ncols);
            for (ci, e) in row.iter().enumerate() {
                let (eid, ty) = self.bind_expr(e, &empty)?;
                col_types[ci] = unify_types(&col_types[ci], &ty);
                brow.push(eid);
            }
            bound_rows.push(brow);
        }
        let scope = Scope {
            cols: (0..ncols)
                .map(|i| BoundCol::bare(format!("col{}", i + 1), col_types[i].clone()))
                .collect(),
        };
        Ok((self.add(PlanOp::Values { rows: bound_rows }, &scope), scope))
    }

    fn bind_select(&mut self, sel: &SelectStmt) -> Result<(PlanId, Scope), SqlError> {
        let (mut cur, mut scope) = match &sel.from {
            Some(tbl) => self.bind_table_ref(tbl)?,
            None => {
                let one = self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1));
                let s = Scope::from_bare(&[("_one", LogicalType::Int64)]);
                (
                    self.add(
                        PlanOp::Values {
                            rows: vec![vec![one]],
                        },
                        &s,
                    ),
                    Scope::default(),
                )
            }
        };
        if let Some(w) = &sel.where_expr {
            let (pred, _) = self.bind_expr(w, &scope)?;
            cur = self.add_filter(cur, pred, &scope);
        }
        let expanded = expand_select_items(&sel.items, &scope)?;
        let has_agg = !matches!(sel.group_by, GroupByClause::None)
            || sel.having.is_some()
            || expanded.iter().any(|(e, _)| expr_contains_agg(e))
            || sel
                .order_limit
                .order_by
                .iter()
                .any(|o| expr_contains_agg(&o.expr))
            || sel.qualify.as_ref().is_some_and(expr_contains_agg);
        let (items, eff_order_by, eff_qualify) = if has_agg {
            let (agg_id, agg_scope, post_items, post_having, post_order, post_qualify) =
                self.bind_aggregation(cur, &scope, sel, &expanded)?;
            (cur, scope) = (agg_id, agg_scope);
            if let Some(hav) = post_having {
                let (pred, _) = self.bind_expr(&hav, &scope)?;
                cur = self.add_filter(cur, pred, &scope);
            }
            (post_items, post_order, post_qualify)
        } else {
            (
                expanded,
                sel.order_limit.order_by.clone(),
                sel.qualify.clone(),
            )
        };
        self.bind_post_agg_stages(cur, scope, sel, &items, eff_order_by, eff_qualify.as_ref())
    }

    pub(super) fn apply_order_limit(
        &mut self,
        mut cur: PlanId,
        scope: &Scope,
        ol: &OrderLimit,
        hidden_order_cols: &[Option<usize>],
        visible_count: usize,
    ) -> Result<PlanId, SqlError> {
        let expanded_all = expand_order_by_all(ol.order_by_all, visible_count);
        let eff_order_by = expanded_all.as_deref().unwrap_or(&ol.order_by);
        let mut work = scope.clone();
        let keys = if !eff_order_by.is_empty() {
            let (keys, extra_exprs, extra_cols) =
                self.resolve_order_keys(scope, eff_order_by, hidden_order_cols, visible_count)?;
            (cur, work) = self.append_extra_proj(cur, scope, extra_exprs, extra_cols);
            keys
        } else {
            Vec::new()
        };
        cur =
            crate::lang::emit_order_limit(cur, keys, ol.limit, ol.offset, |op| self.add(op, &work));
        if work.cols.len() > scope.cols.len() {
            cur = self.add_col_project(cur, 0..scope.cols.len(), scope);
        }
        Ok(cur)
    }

    fn expect_col_ref(&self, eid: ExprId, offset: usize, msg: &str) -> Result<usize, SqlError> {
        match self.plan.exprs().node(eid) {
            Some(ExprNode::Col(ColId(c))) => Ok(c as usize),
            _ => Err(sem(offset, msg)),
        }
    }

    pub(super) fn bind_pivot(&mut self, piv: &PivotStmt) -> Result<(PlanId, Scope), SqlError> {
        let (in_id, in_scope) = self.bind_table_ref(&piv.input)?;
        let (on_id, _) = self.bind_expr(&piv.on_expr, &in_scope)?;
        let on_col = self.expect_col_ref(on_id, piv.offset, "PIVOT ON must reference a column")?;
        let (mut used, mut aggs, mut agg_tys) = (vec![on_col], Vec::new(), Vec::new());
        for (ae, aalias) in &piv.aggs {
            let ExprKind::Call {
                name,
                args,
                star,
                distinct,
                ..
            } = &ae.kind
            else {
                return Err(sem(ae.offset, "PIVOT USING expects aggregate calls"));
            };
            let lname = name.to_ascii_lowercase();
            let (op, out_ty) = if lname == "count" && *star && !*distinct {
                (AggOp::CountStar, LogicalType::Int64)
            } else {
                let first = args
                    .first()
                    .ok_or_else(|| sem(ae.offset, "aggregate needs argument"))?;
                let (eid, arg_ty) = self.bind_expr(first, &in_scope)?;
                let c = self.expect_col_ref(
                    eid,
                    ae.offset,
                    "PIVOT aggregate argument must reference a column",
                )?;
                used.push(c);
                crate::lang::bind_standard_agg_op(
                    &lname,
                    c,
                    *distinct,
                    &arg_ty,
                    EvalDialect::Sql3vl,
                )
                .ok_or_else(|| sem(ae.offset, format!("unsupported PIVOT aggregate '{name}'")))?
            };
            aggs.push((op, aalias.clone().unwrap_or(lname)));
            agg_tys.push(out_ty);
        }
        let mut group_by = Vec::new();
        if piv.group_by.is_empty() {
            group_by.extend(
                (0..in_scope.cols.len())
                    .filter(|&i| !in_scope.cols[i].hidden && !used.contains(&i)),
            );
        } else {
            for ge in &piv.group_by {
                let (eid, _) = self.bind_expr(ge, &in_scope)?;
                let c =
                    self.expect_col_ref(eid, ge.offset, "PIVOT GROUP BY must reference a column")?;
                group_by.push(c);
            }
        }
        let mut out_cols: Vec<BoundCol> = group_by
            .iter()
            .map(|&g| BoundCol::bare(in_scope.cols[g].name.clone(), in_scope.cols[g].ty.clone()))
            .collect();
        for val in &piv.in_values {
            let vlabel = format_scalar_label(val);
            for ((_, aname), aty) in aggs.iter().zip(&agg_tys) {
                let label = if aggs.len() == 1 {
                    vlabel.clone()
                } else {
                    format!("{vlabel}_{aname}")
                };
                out_cols.push(BoundCol::bare(label, aty.clone()));
            }
        }
        let scope = Scope { cols: out_cols };
        let dynamic = piv.in_values.is_empty() || piv.in_values.len() > 20;
        // Static `PIVOT ... ON col IN (v1, ...)` with standard non-distinct aggregates lowers
        // directly to a pipelined `Project` + `HashAggregate` (parallel & spillable on the DAG).
        let can_pipeline_static = !dynamic
            && aggs.iter().all(|(op, _)| {
                matches!(
                    op,
                    AggOp::CountStar
                        | AggOp::Count(_)
                        | AggOp::Sum(_)
                        | AggOp::Avg(_)
                        | AggOp::Min(_)
                        | AggOp::Max(_)
                )
            });
        if can_pipeline_static {
            let mut proj_exprs: Vec<ExprId> = group_by
                .iter()
                .map(|&g| self.plan.exprs_mut().col(ColId(g as u32)))
                .collect();
            let mut proj_cols: Vec<BoundCol> =
                group_by.iter().map(|&g| in_scope.cols[g].clone()).collect();
            let mut pipe_aggs: Vec<AggOp> = Vec::with_capacity(piv.in_values.len() * aggs.len());
            for val in &piv.in_values {
                for ((op, _), aty) in aggs.iter().zip(&agg_tys) {
                    let on_ref = self.plan.exprs_mut().col(ColId(on_col as u32));
                    let cond = if matches!(val, ScalarValue::Null) {
                        self.plan
                            .exprs_mut()
                            .unary(crate::ir::UnaryOp::IsNull, on_ref)
                    } else {
                        let val_lit = self.plan.exprs_mut().lit_expr(val.clone());
                        self.plan.exprs_mut().binary(BinaryOp::Eq, on_ref, val_lit)
                    };
                    let (then_expr, col_ty, make_op): (_, _, fn(usize) -> AggOp) = match *op {
                        AggOp::CountStar => (
                            self.plan.exprs_mut().lit_expr(ScalarValue::Int64(1)),
                            LogicalType::Int64,
                            AggOp::Count,
                        ),
                        AggOp::Count(c) => (
                            self.plan.exprs_mut().col(ColId(c as u32)),
                            in_scope.cols[c].ty.clone(),
                            AggOp::Count,
                        ),
                        AggOp::Sum(c) => (
                            self.plan.exprs_mut().col(ColId(c as u32)),
                            in_scope.cols[c].ty.clone(),
                            AggOp::Sum,
                        ),
                        AggOp::Avg(c) => (
                            self.plan.exprs_mut().col(ColId(c as u32)),
                            in_scope.cols[c].ty.clone(),
                            AggOp::Avg,
                        ),
                        AggOp::Min(c) => (
                            self.plan.exprs_mut().col(ColId(c as u32)),
                            in_scope.cols[c].ty.clone(),
                            AggOp::Min,
                        ),
                        AggOp::Max(c) => (
                            self.plan.exprs_mut().col(ColId(c as u32)),
                            in_scope.cols[c].ty.clone(),
                            AggOp::Max,
                        ),
                        _ => unreachable!(),
                    };
                    let null_lit = self.plan.exprs_mut().lit_expr(ScalarValue::Null);
                    let cond_col = self
                        .plan
                        .exprs_mut()
                        .case_expr(&[(cond, then_expr)], Some(null_lit));
                    let p_idx = proj_exprs.len();
                    proj_exprs.push(cond_col);
                    proj_cols.push(BoundCol::bare(
                        format!("_piv_{p_idx}"),
                        if col_ty == LogicalType::Null {
                            aty.clone()
                        } else {
                            col_ty
                        },
                    ));
                    pipe_aggs.push(make_op(p_idx));
                }
            }
            let proj_scope = Scope { cols: proj_cols };
            let proj_id = self.add(
                PlanOp::Project {
                    input: in_id,
                    exprs: proj_exprs,
                },
                &proj_scope,
            );
            let agg_spec = AggregateSpec::new((0..group_by.len()).collect(), pipe_aggs);
            return Ok((
                self.add(
                    PlanOp::HashAggregate {
                        input: proj_id,
                        spec: agg_spec,
                    },
                    &scope,
                ),
                scope,
            ));
        }
        Ok((
            self.add(
                PlanOp::Pivot {
                    input: in_id,
                    on_col,
                    in_values: piv.in_values.clone(),
                    group_by,
                    aggs,
                    dynamic,
                },
                &scope,
            ),
            scope,
        ))
    }

    pub(super) fn bind_unpivot(&mut self, unp: &UnpivotStmt) -> Result<(PlanId, Scope), SqlError> {
        let (mut in_id, mut in_scope) = self.bind_table_ref(&unp.input)?;
        let (mut value_cols, mut value_col_names, mut val_ty) =
            (Vec::new(), Vec::new(), LogicalType::Null);
        for name in &unp.on_cols {
            let idx = in_scope
                .find_col(None, name, false, unp.offset)?
                .ok_or_else(|| sem(unp.offset, format!("UNPIVOT column '{name}' not found")))?;
            value_cols.push(idx);
            value_col_names.push(in_scope.cols[idx].name.clone());
            val_ty = unify_types(&val_ty, &in_scope.cols[idx].ty);
        }
        // `PlanOp::Unpivot` is `ChildDemand::Opaque` and keeps all non-`value_cols` input
        // columns at runtime. If `in_scope` contains any hidden column not in `value_cols`,
        // project out those hidden columns first and remap `value_cols` so runtime output
        // matches `Scope` and `prune_unused_scan_columns` prunes unused hidden columns.
        let has_unused_hidden = in_scope
            .cols
            .iter()
            .enumerate()
            .any(|(i, c)| c.hidden && !value_cols.contains(&i));
        if has_unused_hidden {
            let mut keep_indices = Vec::with_capacity(in_scope.cols.len());
            let mut keep_cols = Vec::with_capacity(in_scope.cols.len());
            let mut old_to_new: Vec<Option<usize>> = vec![None; in_scope.cols.len()];
            for (i, c) in in_scope.cols.iter().enumerate() {
                if !c.hidden || value_cols.contains(&i) {
                    old_to_new[i] = Some(keep_indices.len());
                    keep_indices.push(i);
                    keep_cols.push(c.clone());
                }
            }
            let proj_scope = Scope { cols: keep_cols };
            in_id = self.add_col_project(in_id, keep_indices, &proj_scope);
            in_scope = proj_scope;
            for vc in &mut value_cols {
                *vc = old_to_new[*vc].expect("UNPIVOT value column was preserved in projection");
            }
        }
        let mut out_cols: Vec<BoundCol> = in_scope
            .cols
            .iter()
            .enumerate()
            .filter(|(i, _)| !value_cols.contains(i))
            .map(|(_, c)| BoundCol::bare(c.name.clone(), c.ty.clone()))
            .collect();
        out_cols.push(BoundCol::bare(unp.name_col.clone(), LogicalType::Utf8));
        out_cols.push(BoundCol::bare(unp.value_col.clone(), val_ty));
        let scope = Scope { cols: out_cols };
        Ok((
            self.add(
                PlanOp::Unpivot {
                    input: in_id,
                    value_cols,
                    value_col_names,
                    name_col: unp.name_col.clone(),
                    value_col: unp.value_col.clone(),
                    include_nulls: unp.include_nulls,
                },
                &scope,
            ),
            scope,
        ))
    }
}
