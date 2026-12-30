//! Stage 3: Relational nanopasses (PIVOT lowering, top-N window elimination, Union-Find
//! predicate transfer, predicate pushdown + scan-predicate extraction, column pruning,
//! DPhyp / AdaptiveLinDP join ordering, and cost-based `DynamicFilterPushdown` enabling).

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::{
    AggOp, AggregateSpec, BinaryOp, BuiltinId, ColId, DynamicFilterPushdown, EvalDialect,
    ExprArena, ExprId, ExprNode, JoinKind, JoinSpec, PlanArena, PlanId, PlanOp, ScanSourceId,
    SetOpKind, UnaryOp, WindowOp, try_lower_arena_conjunct_with,
};
use crate::model::columnar::{CmpOp, LogicalType, PredicateOp, ScalarValue, eval_stats_may_match};

use super::{OptStats, OptimizerConfig};
use crate::engine::EngineError;

/// Runs all Stage 3 relational nanopasses over `plan`.
pub(crate) fn run_relational_passes(
    plan: &mut PlanArena,
    config: &OptimizerConfig,
    stats: &mut OptStats,
) -> Result<(), EngineError> {
    let Some(mut root) = plan.root() else {
        return Ok(());
    };
    let has = |p: &PlanArena, f: fn(&PlanOp) -> bool| p.nodes().iter().any(|n| f(&n.op));
    if has(plan, |o| matches!(o, PlanOp::Pivot { .. })) {
        root = lower_static_pivots(plan, root, config.pivot_static_limit)?;
    }
    if has(plan, |o| {
        matches!(o, PlanOp::Filter { .. } | PlanOp::HashJoin { .. })
    }) {
        let refs = count_plan_refs(plan, root);
        root = pushdown_predicates_and_transfer(plan, root, &refs, stats)?;
    }
    let prev_elim = stats.top_n_windows_eliminated;
    if has(plan, |o| matches!(o, PlanOp::Window { .. })) {
        root = eliminate_top_n_windows(plan, root, None, stats)?;
    }
    if stats.top_n_windows_eliminated > prev_elim {
        let refs = count_plan_refs(plan, root);
        root = pushdown_predicates_and_transfer(plan, root, &refs, stats)?;
    }
    let has_limit = has(plan, |o| matches!(o, PlanOp::Limit { .. }));
    if has_limit {
        root = pushdown_scan_limits(plan, root);
    }
    let has_join = has(plan, |o| matches!(o, PlanOp::HashJoin { .. }));
    if config.enable_join_reorder && has_join {
        root = reorder_joins_dphyp(plan, root, config, stats)?;
    }
    if has(plan, |o| matches!(o, PlanOp::Scan { .. })) || has_join {
        root = prune_unused_scan_columns(plan, root, stats);
    }
    root = simplify_projects(plan, root)?;
    let mut sorts_eliminated = false;
    if has(plan, |o| {
        matches!(o, PlanOp::Sort { .. } | PlanOp::TopK { .. })
    }) {
        root = eliminate_redundant_sorts(plan, root, config, &mut sorts_eliminated);
    }
    if has_limit || sorts_eliminated {
        root = pushdown_scan_limits(plan, root);
    }
    if has_join {
        enable_cost_based_dynamic_filters(plan, root, config, stats);
    }
    plan.set_root(root);
    Ok(())
}

// ---------------------------------------------------------------------------
// Shared plan / expression helpers
// ---------------------------------------------------------------------------

fn map_node_children(
    plan: &mut PlanArena,
    id: PlanId,
    op: PlanOp,
    mut f: impl FnMut(&mut PlanArena, PlanId) -> Result<PlanId, EngineError>,
) -> Result<PlanId, EngineError> {
    let mapped = op.try_map_children(&mut |c| f(plan, c))?;
    if let Some(n) = plan.node_mut(id) {
        n.op = mapped;
    }
    Ok(id)
}

fn set_unary_input(plan: &mut PlanArena, id: PlanId, old_in: PlanId, new_in: PlanId) {
    if new_in != old_in
        && let Some(n) = plan.node_mut(id)
    {
        let op = core::mem::replace(&mut n.op, PlanOp::Values { rows: Vec::new() });
        n.op = op.try_map_children(&mut |_| Ok::<_, ()>(new_in)).unwrap();
    }
}

fn col_name(names: &[String], c: usize) -> String {
    names
        .get(c)
        .cloned()
        .unwrap_or_else(|| alloc::format!("col_{c}"))
}

fn node_schema_vec(plan: &PlanArena, id: PlanId) -> Vec<LogicalType> {
    plan.node(id)
        .map_or_else(Vec::new, |n| n.output_schema.clone())
}

fn col_ref(arena: &ExprArena, id: ExprId) -> Option<usize> {
    match arena.node(id) {
        Some(ExprNode::Col(ColId(c))) => Some(c as usize),
        _ => None,
    }
}

fn collect_expr_cols_into(arena: &ExprArena, id: ExprId, out: &mut BTreeSet<usize>) {
    arena.visit_expr(id, &mut |_, n| {
        if let ExprNode::Col(ColId(c)) = n {
            out.insert(c as usize);
        }
    });
}

fn collect_expr_cols(arena: &ExprArena, id: ExprId) -> BTreeSet<usize> {
    let mut out = BTreeSet::new();
    collect_expr_cols_into(arena, id, &mut out);
    out
}

/// Backward column-demand propagation shared by `eliminate_top_n_windows` and `mark_live`.
enum ChildDemand {
    Unary(Option<BTreeSet<usize>>),
    Binary(Option<BTreeSet<usize>>, Option<BTreeSet<usize>>),
    Opaque,
}

fn child_demand(
    plan: &PlanArena,
    op: &PlanOp,
    needed: Option<&BTreeSet<usize>>,
    narrow_distinct: bool,
) -> ChildDemand {
    fn extend_needed(
        needed: Option<&BTreeSet<usize>>,
        extra: impl IntoIterator<Item = usize>,
    ) -> Option<BTreeSet<usize>> {
        needed.map(|s| {
            let mut cn = s.clone();
            cn.extend(extra);
            cn
        })
    }
    match op {
        PlanOp::Project { exprs, .. } => {
            let mut cn = BTreeSet::new();
            match needed {
                Some(cols) => {
                    for &c in cols {
                        if let Some(&e) = exprs.get(c) {
                            collect_expr_cols_into(plan.exprs(), e, &mut cn);
                        }
                    }
                }
                None => {
                    for &e in exprs {
                        collect_expr_cols_into(plan.exprs(), e, &mut cn);
                    }
                }
            }
            ChildDemand::Unary(Some(cn))
        }
        PlanOp::Filter { predicate, .. } => ChildDemand::Unary(extend_needed(
            needed,
            collect_expr_cols(plan.exprs(), *predicate),
        )),
        PlanOp::Sort { keys, .. } | PlanOp::TopK { keys, .. } => {
            ChildDemand::Unary(extend_needed(needed, keys.iter().map(|k| k.col)))
        }
        PlanOp::Limit { .. } => ChildDemand::Unary(needed.cloned()),
        PlanOp::HashAggregate { spec, .. } => {
            let mut cn: BTreeSet<usize> = spec.group_by.iter().copied().collect();
            for gs in &spec.grouping_sets {
                cn.extend(gs.iter().copied());
            }
            for &a in &spec.aggs {
                visit_agg_op_cols(a, |c| {
                    cn.insert(c);
                });
            }
            ChildDemand::Unary(Some(cn))
        }
        PlanOp::Pivot {
            on_col,
            group_by,
            aggs,
            ..
        } => {
            let mut cn: BTreeSet<usize> = group_by.iter().copied().collect();
            cn.insert(*on_col);
            for (op, _) in aggs {
                visit_agg_op_cols(*op, |c| {
                    cn.insert(c);
                });
            }
            ChildDemand::Unary(Some(cn))
        }
        PlanOp::Distinct { on_cols, .. } if narrow_distinct && !on_cols.is_empty() => {
            ChildDemand::Unary(extend_needed(needed, on_cols.iter().copied()))
        }
        PlanOp::HashJoin { left, spec, .. } => {
            let Some(cols) = needed else {
                return ChildDemand::Binary(None, None);
            };
            let ll = plan.node(*left).map_or(0, |n| n.output_schema.len());
            let mut ln: BTreeSet<usize> = spec.left_keys.iter().copied().collect();
            let mut rn: BTreeSet<usize> = spec.right_keys.iter().copied().collect();
            if let Some(asof) = spec.asof {
                ln.insert(asof.left_col);
                rn.insert(asof.right_col);
            }
            if let Some(range) = spec.range {
                match range {
                    crate::ir::RangeJoinSpec::Between {
                        left_col,
                        right_lo,
                        right_hi,
                        ..
                    } => {
                        ln.insert(left_col);
                        rn.insert(right_lo);
                        rn.insert(right_hi);
                    }
                    crate::ir::RangeJoinSpec::Inequality {
                        left_col,
                        right_col,
                        ..
                    } => {
                        ln.insert(left_col);
                        rn.insert(right_col);
                    }
                }
            }
            let mut add = |c: usize, allow_right: bool| {
                if c < ll {
                    ln.insert(c);
                } else if allow_right {
                    rn.insert(c - ll);
                }
            };
            if let Some((ra, rid)) = &spec.residual {
                for c in collect_expr_cols(ra, *rid) {
                    add(c, true);
                }
            }
            let keep_right = !matches!(spec.kind, JoinKind::Semi | JoinKind::Anti | JoinKind::Mark);
            for &c in cols {
                add(c, keep_right);
            }
            ChildDemand::Binary(Some(ln), Some(rn))
        }
        _ => ChildDemand::Opaque,
    }
}

// ---------------------------------------------------------------------------
// PIVOT lowering & streaming pre-aggregation
// ---------------------------------------------------------------------------

fn lower_static_pivots(
    plan: &mut PlanArena,
    id: PlanId,
    limit: usize,
) -> Result<PlanId, EngineError> {
    let Some(node) = plan.node(id).cloned() else {
        return Ok(id);
    };
    let dialect = node.dialect;
    let PlanOp::Pivot {
        input,
        on_col,
        in_values,
        group_by,
        aggs,
        dynamic,
    } = node.op
    else {
        return map_node_children(plan, id, node.op, |p, c| lower_static_pivots(p, c, limit));
    };

    let ni = lower_static_pivots(plan, input, limit)?;
    let has_unsupported_static_agg = aggs
        .iter()
        .any(|(op, _)| !matches!(op, AggOp::CountStar) && agg_op_col(*op).is_none());
    if dynamic || in_values.is_empty() || in_values.len() > limit || has_unsupported_static_agg {
        let piv_node = crate::ir::PlanNode {
            dialect,
            op: PlanOp::Pivot {
                input: ni,
                on_col,
                in_values,
                group_by,
                aggs,
                dynamic: true,
            },
            output_schema: node.output_schema,
            output_names: node.output_names,
        };
        if let Some(rewritten) = try_push_pivot_preagg(plan, id, &piv_node) {
            return Ok(rewritten);
        }
        if let Some(n) = plan.node_mut(id) {
            n.op = piv_node.op;
        }
        return Ok(id);
    }

    let in_n = plan
        .node(ni)
        .cloned()
        .ok_or(EngineError::InvalidPlan("missing pivot input"))?;
    let mut proj_exprs = Vec::with_capacity(group_by.len() + in_values.len() * aggs.len());
    let mut proj_schema = Vec::with_capacity(proj_exprs.capacity());
    let mut proj_names = Vec::with_capacity(proj_exprs.capacity());
    let mut new_gb = Vec::with_capacity(group_by.len());
    for &g in &group_by {
        new_gb.push(proj_exprs.len());
        proj_exprs.push(plan.exprs_mut().col(ColId(g as u32)));
        proj_schema.push(
            in_n.output_schema
                .get(g)
                .cloned()
                .unwrap_or(LogicalType::Variant),
        );
        proj_names.push(col_name(&in_n.output_names, g));
    }
    let mut agg_ops = Vec::with_capacity(in_values.len() * aggs.len());
    let mut out_names = proj_names.clone();
    for val in &in_values {
        let val_str = crate::engine::stdlib::scalar_to_string(val);
        for (op, alias) in &aggs {
            let ex = plan.exprs_mut();
            let on_id = ex.col(ColId(on_col as u32));
            let cond = if val.is_null_or_absent() {
                ex.unary(UnaryOp::IsNull, on_id)
            } else {
                let lit = ex.lit_expr(val.clone());
                ex.binary(BinaryOp::Eq, on_id, lit)
            };
            let idx = proj_exprs.len();
            let (src_e, src_ty, mapped_op) = match *op {
                AggOp::CountStar => (
                    ex.lit_expr(ScalarValue::Int64(1)),
                    LogicalType::Int64,
                    AggOp::Count(idx),
                ),
                other => {
                    let c = agg_op_col(other).expect("multi-column aggs bypassed above");
                    (
                        ex.col(ColId(c as u32)),
                        in_n.output_schema
                            .get(c)
                            .cloned()
                            .unwrap_or(LogicalType::Float64),
                        replace_agg_col(other, idx),
                    )
                }
            };
            proj_exprs.push(ex.case_expr(&[(cond, src_e)], None));
            proj_schema.push(src_ty);
            let lbl = if aggs.len() == 1 {
                val_str.clone()
            } else {
                alloc::format!("{val_str}_{alias}")
            };
            proj_names.push(lbl.clone());
            out_names.push(lbl);
            agg_ops.push(mapped_op);
        }
    }
    let pid = plan.add_named_node(
        dialect,
        PlanOp::Project {
            input: ni,
            exprs: proj_exprs,
        },
        proj_schema.clone(),
        proj_names,
    );
    let spec = AggregateSpec::new(new_gb, agg_ops);
    let os =
        crate::engine::aggregate_output_schema(&proj_schema, &spec).unwrap_or(node.output_schema);
    Ok(plan.add_named_node(
        dialect,
        PlanOp::HashAggregate { input: pid, spec },
        os,
        out_names,
    ))
}

/// Pushes a streaming `HashAggregate(GROUP BY [group_by..., on_col], aggs)` below a dynamic or
/// wide `PlanOp::Pivot` so parallel `PipelineGraph` execution collapses raw input rows into at
/// most one row per distinct `(group_by..., on_col)` cell before pivoting.
fn try_push_pivot_preagg(
    plan: &mut PlanArena,
    id: PlanId,
    piv: &crate::ir::PlanNode,
) -> Option<PlanId> {
    let PlanOp::Pivot {
        input: ni,
        on_col,
        ref in_values,
        ref group_by,
        ref aggs,
        ..
    } = piv.op
    else {
        return None;
    };
    let (dialect, out_schema, out_names) = (piv.dialect, &piv.output_schema, &piv.output_names);
    let in_n = plan.node(ni).cloned()?;
    if aggs.is_empty() || matches!(in_n.op, PlanOp::HashAggregate { .. }) {
        return None;
    }

    let mut stage1_gb = Vec::with_capacity(group_by.len() + 1);
    let mut intern_gb = |c: usize| {
        stage1_gb.iter().position(|&x| x == c).unwrap_or_else(|| {
            stage1_gb.push(c);
            stage1_gb.len() - 1
        })
    };
    let new_gb: Vec<usize> = group_by.iter().map(|&g| intern_gb(g)).collect();
    let new_on_col = intern_gb(on_col);

    let stage1_spec =
        AggregateSpec::new(stage1_gb.clone(), aggs.iter().map(|(op, _)| *op).collect());
    let stage1_schema =
        crate::engine::aggregate_output_schema(&in_n.output_schema, &stage1_spec).ok()?;

    let static_vals = !in_values.is_empty();
    let mut outer_aggs = Vec::with_capacity(aggs.len());
    let mut zero_coalesce = Vec::with_capacity(aggs.len());
    let mut any_zc = false;
    for (i, (op, alias)) in aggs.iter().enumerate() {
        let c_out = stage1_gb.len() + i;
        let (outer_op, zc) = match *op {
            AggOp::Sum(_) => (AggOp::Sum(c_out), false),
            AggOp::Avg(_) => (AggOp::Avg(c_out), false),
            AggOp::Min(_) => (AggOp::Min(c_out), false),
            AggOp::Max(_) => (AggOp::Max(c_out), false),
            AggOp::ApproxQuantile { .. } | AggOp::ApproxQuantileRel { .. }
                if c_out < stage1_schema.len()
                    && crate::engine::hash_agg::agg_state_kind(
                        AggOp::Min(c_out),
                        &stage1_schema,
                    )
                    .is_ok() =>
            {
                (AggOp::Min(c_out), false)
            }
            AggOp::CountStar | AggOp::Count(_) | AggOp::ApproxCountDistinct(_) if static_vals => {
                (AggOp::Min(c_out), true)
            }
            _ => return None,
        };
        any_zc |= zc;
        zero_coalesce.push(zc);
        outer_aggs.push((outer_op, alias.clone()));
    }

    let expected_out_cols = group_by.len() + in_values.len() * aggs.len();
    if any_zc && (out_schema.len() != expected_out_cols || out_names.len() != expected_out_cols) {
        return None;
    }

    let mut stage1_names: Vec<String> = stage1_gb
        .iter()
        .map(|&c| col_name(&in_n.output_names, c))
        .collect();
    for (i, (_, alias)) in aggs.iter().enumerate() {
        stage1_names.push(alloc::format!("_piv_agg_{i}_{alias}"));
    }
    let stage1_id = plan.add_named_node(
        dialect,
        PlanOp::HashAggregate {
            input: ni,
            spec: stage1_spec,
        },
        stage1_schema,
        stage1_names,
    );
    if let Some(n) = plan.node_mut(id) {
        n.op = PlanOp::Pivot {
            input: stage1_id,
            on_col: new_on_col,
            in_values: in_values.to_vec(),
            group_by: new_gb,
            aggs: outer_aggs,
            dynamic: true,
        };
    }
    if !any_zc {
        return Some(id);
    }
    let mut proj_exprs = Vec::with_capacity(expected_out_cols);
    for g in 0..group_by.len() {
        proj_exprs.push(plan.exprs_mut().col(ColId(g as u32)));
    }
    for vi in 0..in_values.len() {
        for (ai, &zc) in zero_coalesce.iter().enumerate() {
            let ex = plan.exprs_mut();
            let col_e = ex.col(ColId((group_by.len() + vi * aggs.len() + ai) as u32));
            proj_exprs.push(if zc {
                let zero = ex.lit_expr(ScalarValue::Int64(0));
                ex.call(BuiltinId::Coalesce, &[col_e, zero])
            } else {
                col_e
            });
        }
    }
    Some(plan.add_named_node(
        dialect,
        PlanOp::Project {
            input: id,
            exprs: proj_exprs,
        },
        out_schema.to_vec(),
        out_names.to_vec(),
    ))
}

// ---------------------------------------------------------------------------
// Top-N / DISTINCT ON window elimination
// ---------------------------------------------------------------------------

fn eliminate_top_n_windows(
    plan: &mut PlanArena,
    id: PlanId,
    needed: Option<&BTreeSet<usize>>,
    stats: &mut OptStats,
) -> Result<PlanId, EngineError> {
    let Some(node) = plan.node(id).cloned() else {
        return Ok(id);
    };
    if let PlanOp::Filter { input, predicate } = node.op
        && let Some(rewritten) =
            try_eliminate_row_number_filter(plan, input, predicate, node.dialect, needed, stats)?
    {
        return Ok(rewritten);
    }
    let demand = child_demand(plan, &node.op, needed, true);
    let mut idx = 0usize;
    map_node_children(plan, id, node.op, |p, c| {
        let child_need = match (&demand, idx) {
            (ChildDemand::Unary(n), 0) => n.as_ref(),
            (ChildDemand::Binary(l, _), 0) => l.as_ref(),
            (ChildDemand::Binary(_, r), 1) => r.as_ref(),
            _ => None,
        };
        idx += 1;
        eliminate_top_n_windows(p, c, child_need, stats)
    })
}

/// Strictly guarded on tie-free `WindowOp::RowNumber` (never `RANK` or `DENSE_RANK`).
fn try_eliminate_row_number_filter(
    plan: &mut PlanArena,
    input: PlanId,
    predicate: ExprId,
    dialect: EvalDialect,
    needed: Option<&BTreeSet<usize>>,
    stats: &mut OptStats,
) -> Result<Option<PlanId>, EngineError> {
    let Some(wn) = plan.node(input).cloned() else {
        return Ok(None);
    };
    let PlanOp::Window {
        input: win_in,
        spec,
    } = wn.op
    else {
        return Ok(None);
    };
    if spec.funcs.len() != 1
        || !matches!(spec.funcs[0], WindowOp::RowNumber)
        || wn.output_schema.is_empty()
    {
        return Ok(None);
    }
    let rn_col = wn.output_schema.len() - 1;
    let mut conjs = Vec::new();
    plan.exprs().split_and(predicate, &mut conjs);
    let Some((rn_idx, k, subsumed)) = conjs
        .iter()
        .enumerate()
        .find_map(|(i, &c)| extract_rn_limit(plan.exprs(), c, rn_col).map(|(k, sub)| (i, k, sub)))
    else {
        return Ok(None);
    };
    let residual: Vec<ExprId> = conjs
        .iter()
        .enumerate()
        .filter_map(|(i, &c)| (!subsumed || i != rn_idx).then_some(c))
        .collect();
    let mut live_win: BTreeSet<usize> = match needed {
        Some(s) => s.clone(),
        None => (0..wn.output_schema.len()).collect(),
    };
    for &rc in &residual {
        collect_expr_cols_into(plan.exprs(), rc, &mut live_win);
    }

    // Case 1: Unpartitioned Top-N (`ROW_NUMBER() OVER ([ORDER BY ...]) <= k`).
    if spec.partition_by.is_empty() {
        let mut in_need: BTreeSet<usize> =
            live_win.iter().copied().filter(|&c| c < rn_col).collect();
        in_need.extend(spec.order_by.iter().map(|sk| sk.col));
        let new_win_in = eliminate_top_n_windows(plan, win_in, Some(&in_need), stats)?;
        let in_n = plan.node(new_win_in).cloned().unwrap();
        let bounded_op = if !spec.order_by.is_empty() {
            PlanOp::TopK {
                input: new_win_in,
                keys: spec.order_by.clone(),
                limit: k,
            }
        } else {
            PlanOp::Limit {
                input: new_win_in,
                limit: Some(k),
                offset: 0,
            }
        };
        let bounded = plan.add_named_node(
            wn.dialect,
            bounded_op,
            in_n.output_schema,
            in_n.output_names,
        );
        stats.top_n_windows_eliminated += 1;
        let out_op = if subsumed && !live_win.contains(&rn_col) {
            let mut proj_exprs: Vec<ExprId> = (0..rn_col)
                .map(|c| plan.exprs_mut().col(ColId(c as u32)))
                .collect();
            proj_exprs.push(plan.exprs_mut().lit_expr(ScalarValue::Int64(0)));
            PlanOp::Project {
                input: bounded,
                exprs: proj_exprs,
            }
        } else {
            PlanOp::Window {
                input: bounded,
                spec,
            }
        };
        let out_node = plan.add_named_node(wn.dialect, out_op, wn.output_schema, wn.output_names);
        return Ok(Some(wrap_filter(plan, out_node, &residual, dialect)?));
    }

    // Case 2: Partitioned Top-1 / `DISTINCT ON`.
    if k != 1 || !subsumed || dialect != EvalDialect::Sql3vl || wn.dialect != EvalDialect::Sql3vl {
        return Ok(None);
    }
    try_eliminate_partitioned_top1(
        plan,
        win_in,
        &spec,
        &live_win,
        &residual,
        wn.output_schema,
        wn.output_names,
        stats,
    )
}

#[allow(clippy::too_many_arguments)]
fn try_eliminate_partitioned_top1(
    plan: &mut PlanArena,
    win_in: PlanId,
    spec: &crate::ir::WindowSpec,
    live_win: &BTreeSet<usize>,
    residual: &[ExprId],
    win_schema: Vec<LogicalType>,
    win_names: Vec<String>,
    stats: &mut OptStats,
) -> Result<Option<PlanId>, EngineError> {
    let (dialect, rn_col) = (EvalDialect::Sql3vl, win_schema.len() - 1);
    let mut group_by = Vec::with_capacity(spec.partition_by.len());
    for &p in &spec.partition_by {
        if !group_by.contains(&p) {
            group_by.push(p);
        }
    }
    let eff_first = spec.order_by.iter().find(|sk| !group_by.contains(&sk.col));
    // `(col_idx, descending, nulls_first)` for the single extra aggregated column.
    let mut extra_agg: Option<(usize, bool, bool)> = None;
    for &c in live_win {
        if c == rn_col || group_by.contains(&c) {
            continue;
        }
        if let Some(sk) = eff_first {
            if c != sk.col {
                return Ok(None);
            }
            extra_agg = Some((sk.col, sk.descending, sk.nulls_first));
        } else if extra_agg.is_none() {
            extra_agg = Some((c, false, false));
        } else {
            return Ok(None);
        }
    }
    let Some(in_schema_check) = plan.node(win_in).map(|n| &n.output_schema) else {
        return Ok(None);
    };
    if let Some((col, _, _)) = extra_agg
        && (col >= in_schema_check.len()
            || crate::engine::hash_agg::agg_state_kind(AggOp::Min(col), in_schema_check).is_err())
    {
        return Ok(None);
    }

    let aggs = match extra_agg {
        Some((col, desc, nulls_first)) => {
            let mm = if desc {
                AggOp::Max(col)
            } else {
                AggOp::Min(col)
            };
            if nulls_first {
                alloc::vec![mm, AggOp::CountStar, AggOp::Count(col)]
            } else {
                alloc::vec![mm]
            }
        }
        None => Vec::new(),
    };
    let agg_spec = AggregateSpec::new(group_by.clone(), aggs);
    let Ok(agg_schema) = crate::engine::aggregate_output_schema(in_schema_check, &agg_spec) else {
        return Ok(None);
    };

    let new_win_in = eliminate_top_n_windows(plan, win_in, None, stats)?;
    let in_names = plan
        .node(new_win_in)
        .map_or_else(Vec::new, |n| n.output_names.clone());
    let mut agg_names: Vec<_> = group_by.iter().map(|&c| col_name(&in_names, c)).collect();
    if let Some((col, _, nulls_first)) = extra_agg {
        agg_names.push(col_name(&in_names, col));
        if nulls_first {
            agg_names.push(String::from("_top1_cnt_all"));
            agg_names.push(String::from("_top1_cnt_nn"));
        }
    }
    let agg_id = plan.add_named_node(
        dialect,
        PlanOp::HashAggregate {
            input: new_win_in,
            spec: agg_spec,
        },
        agg_schema,
        agg_names,
    );
    let g_len = group_by.len();
    let mut proj_exprs = Vec::with_capacity(win_schema.len());
    let mut proj_schema = win_schema;
    for (c, ty) in proj_schema.iter_mut().enumerate() {
        let ex = plan.exprs_mut();
        if c == rn_col {
            proj_exprs.push(ex.lit_expr(ScalarValue::Int64(1)));
        } else if let Some(gi) = group_by.iter().position(|&p| p == c) {
            proj_exprs.push(ex.col(ColId(gi as u32)));
        } else if let Some((col, _, nulls_first)) = extra_agg
            && c == col
        {
            let mm_col = ex.col(ColId(g_len as u32));
            proj_exprs.push(if nulls_first {
                let cnt_all = ex.col(ColId((g_len + 1) as u32));
                let cnt_nn = ex.col(ColId((g_len + 2) as u32));
                let has_null = ex.binary(BinaryOp::Gt, cnt_all, cnt_nn);
                let null_lit = ex.lit_expr(ScalarValue::Null);
                ex.case_expr(&[(has_null, null_lit)], Some(mm_col))
            } else {
                mm_col
            });
        } else {
            *ty = LogicalType::Null;
            proj_exprs.push(ex.lit_expr(ScalarValue::Null));
        }
    }
    let proj_id = plan.add_named_node(
        dialect,
        PlanOp::Project {
            input: agg_id,
            exprs: proj_exprs,
        },
        proj_schema,
        win_names,
    );
    stats.top_n_windows_eliminated += 1;
    Ok(Some(wrap_filter(plan, proj_id, residual, dialect)?))
}

/// Extracts `(upper_limit, fully_subsumed)` from a 1-based `ROW_NUMBER()` predicate.
fn extract_rn_limit(arena: &ExprArena, pred: ExprId, rn_col: usize) -> Option<(usize, bool)> {
    let as_i64 = |id: ExprId| match arena.node(id)? {
        ExprNode::Lit(i) => match arena.lit(i)? {
            ScalarValue::Int64(v) => Some(*v),
            ScalarValue::Int32(v) => Some(i64::from(*v)),
            _ => None,
        },
        _ => None,
    };
    let is_rn = |id: ExprId| col_ref(arena, id) == Some(rn_col);
    match arena.node(pred)? {
        ExprNode::Binary(op, l, r) => {
            let (eff_op, k) = if is_rn(l) {
                (op, as_i64(r)?)
            } else if is_rn(r) {
                let flipped = match op {
                    BinaryOp::Ge => BinaryOp::Le,
                    BinaryOp::Gt => BinaryOp::Lt,
                    BinaryOp::Eq => BinaryOp::Eq,
                    _ => return None,
                };
                (flipped, as_i64(l)?)
            } else {
                return None;
            };
            match eff_op {
                BinaryOp::Le => Some((usize::try_from(k.max(0)).ok()?, true)),
                BinaryOp::Lt => Some((usize::try_from(k.saturating_sub(1).max(0)).ok()?, true)),
                BinaryOp::Eq if k <= 0 => Some((0, true)),
                BinaryOp::Eq if k == 1 => Some((1, true)),
                BinaryOp::Eq => Some((usize::try_from(k).ok()?, false)),
                _ => None,
            }
        }
        ExprNode::Between(col, lo, hi, false, symmetric) if is_rn(col) => {
            let (mut a, mut b) = (as_i64(lo)?, as_i64(hi)?);
            if symmetric && a > b {
                core::mem::swap(&mut a, &mut b);
            }
            if a > b || b < 1 {
                return Some((0, true));
            }
            Some((usize::try_from(b).ok()?, a <= 1))
        }
        ExprNode::InList(col, start, n) if is_rn(col) && n > 0 => {
            let vals: Vec<i64> = arena
                .args(start, n)
                .iter()
                .map(|&a| as_i64(a))
                .collect::<Option<_>>()?;
            let max_v = vals.iter().copied().max().unwrap_or(0);
            if max_v < 1 {
                return Some((0, true));
            }
            let max_u = usize::try_from(max_v).ok()?;
            let subsumed = vals.len() <= max_u
                && vals.iter().all(|&v| v >= 1)
                && (1..=max_v).all(|t| vals.contains(&t));
            Some((max_u, subsumed))
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Predicate pushdown & Union-Find equi-join transfer
// ---------------------------------------------------------------------------

fn count_plan_refs(plan: &PlanArena, root: PlanId) -> Vec<u32> {
    fn walk(plan: &PlanArena, id: PlanId, counts: &mut [u32]) {
        if let Some(c) = counts.get_mut(id.0 as usize) {
            *c = c.saturating_add(1);
            if *c > 1 {
                return;
            }
        }
        if let Some(n) = plan.node(id) {
            n.op.for_each_child(|ch| walk(plan, ch, counts));
        }
    }
    let mut refs = vec![0u32; plan.len()];
    walk(plan, root, &mut refs);
    refs
}

fn pushdown_predicates_and_transfer(
    plan: &mut PlanArena,
    id: PlanId,
    refs: &[u32],
    stats: &mut OptStats,
) -> Result<PlanId, EngineError> {
    let Some(node) = plan.node(id).cloned() else {
        return Ok(id);
    };
    match node.op {
        PlanOp::Filter { input, predicate } => {
            let mut conjs = Vec::new();
            plan.exprs().split_and(predicate, &mut conjs);
            push_conjuncts_into(plan, input, &conjs, node.dialect, refs, stats)
        }
        PlanOp::HashJoin { left, right, spec } => {
            let nl = pushdown_predicates_and_transfer(plan, left, refs, stats)?;
            let nr = pushdown_predicates_and_transfer(plan, right, refs, stats)?;
            if matches!(spec.kind, JoinKind::Inner | JoinKind::Semi) {
                transfer_scan_key_preds(plan, nl, nr, &spec, refs, stats);
            }
            if (nl != left || nr != right)
                && let Some(n) = plan.node_mut(id)
            {
                n.op = PlanOp::HashJoin {
                    left: nl,
                    right: nr,
                    spec,
                };
            }
            Ok(id)
        }
        other => map_node_children(plan, id, other, |p, c| {
            pushdown_predicates_and_transfer(p, c, refs, stats)
        }),
    }
}

#[allow(clippy::too_many_arguments)]
fn push_mapped_unary(
    plan: &mut PlanArena,
    target: PlanId,
    input: PlanId,
    conjuncts: &[ExprId],
    dialect: EvalDialect,
    refs: &[u32],
    stats: &mut OptStats,
    map_col: impl Fn(usize) -> Option<usize>,
) -> Result<PlanId, EngineError> {
    let (mut push, mut stay) = (Vec::new(), Vec::new());
    for &c in conjuncts {
        let cols = collect_expr_cols(plan.exprs(), c);
        if !cols.is_empty() && cols.iter().all(|&col| map_col(col).is_some()) {
            push.push(
                plan.exprs_mut()
                    .remap_cols(c, |col| map_col(col).unwrap_or(col)),
            );
            stats.predicates_pushed += 1;
        } else {
            stay.push(c);
        }
    }
    let ni = push_conjuncts_into(plan, input, &push, dialect, refs, stats)?;
    set_unary_input(plan, target, input, ni);
    wrap_filter(plan, target, &stay, dialect)
}

fn push_conjuncts_into(
    plan: &mut PlanArena,
    target: PlanId,
    conjuncts: &[ExprId],
    dialect: EvalDialect,
    refs: &[u32],
    stats: &mut OptStats,
) -> Result<PlanId, EngineError> {
    if conjuncts.is_empty() {
        return pushdown_predicates_and_transfer(plan, target, refs, stats);
    }
    let Some(t_node) = plan.node(target).cloned() else {
        return Ok(target);
    };
    let is_unique = refs.get(target.0 as usize).copied().unwrap_or(1) <= 1;
    if !is_unique {
        let nt = pushdown_predicates_and_transfer(plan, target, refs, stats)?;
        return wrap_filter(plan, nt, conjuncts, dialect);
    }
    match t_node.op {
        PlanOp::Scan {
            source,
            projection,
            mut pushed_predicates,
            limit: None,
        } => {
            let mut residual = Vec::new();
            for &c in conjuncts {
                if let Some(sp) = try_lower_arena_conjunct_with(
                    plan.exprs(),
                    c,
                    |col| t_node.output_schema.get(col),
                    dialect,
                ) {
                    if !pushed_predicates.contains(&sp) {
                        pushed_predicates.push(sp);
                        stats.predicates_pushed += 1;
                    }
                } else {
                    residual.push(c);
                }
            }
            if let Some(n) = plan.node_mut(target) {
                n.op = PlanOp::Scan {
                    source,
                    projection,
                    pushed_predicates,
                    limit: None,
                };
            }
            wrap_filter(plan, target, &residual, dialect)
        }
        PlanOp::Filter { input, predicate } if t_node.dialect == dialect => {
            let mut combined = Vec::new();
            plan.exprs().split_and(predicate, &mut combined);
            combined.extend_from_slice(conjuncts);
            push_conjuncts_into(plan, input, &combined, dialect, refs, stats)
        }
        PlanOp::HashJoin { .. } => {
            push_join_conjuncts(plan, target, t_node, conjuncts, dialect, refs, stats)
        }
        PlanOp::HashAggregate { input, ref spec } if spec.grouping_sets.is_empty() => {
            push_mapped_unary(
                plan,
                target,
                input,
                conjuncts,
                dialect,
                refs,
                stats,
                |col| spec.group_by.get(col).copied(),
            )
        }
        PlanOp::Project { input, ref exprs } => {
            let map: Vec<Option<usize>> = exprs.iter().map(|&e| col_ref(plan.exprs(), e)).collect();
            push_mapped_unary(
                plan,
                target,
                input,
                conjuncts,
                dialect,
                refs,
                stats,
                |col| map.get(col).copied().flatten(),
            )
        }
        PlanOp::Distinct { input, ref on_cols } => push_mapped_unary(
            plan,
            target,
            input,
            conjuncts,
            dialect,
            refs,
            stats,
            |col| (on_cols.is_empty() || on_cols.contains(&col)).then_some(col),
        ),
        PlanOp::Window { input, ref spec } => {
            // Only `partition_by`-only conjuncts are partition-invariant under SQL3VL.
            push_mapped_unary(
                plan,
                target,
                input,
                conjuncts,
                dialect,
                refs,
                stats,
                |col| spec.partition_by.contains(&col).then_some(col),
            )
        }
        PlanOp::Sort { input, .. } => {
            stats.predicates_pushed += conjuncts.len();
            let ni = push_conjuncts_into(plan, input, conjuncts, dialect, refs, stats)?;
            set_unary_input(plan, target, input, ni);
            Ok(target)
        }
        PlanOp::SetOp {
            kind: SetOpKind::Union,
            left,
            right,
            all,
        } => {
            let (ls, rs) = (node_schema_vec(plan, left), node_schema_vec(plan, right));
            let us = &t_node.output_schema;
            let aligned = ls.len() == us.len() && rs.len() == us.len();
            let (mut lc, mut rc, mut stay) = (Vec::new(), Vec::new(), Vec::new());
            for &c in conjuncts {
                let cols = collect_expr_cols(plan.exprs(), c);
                if aligned
                    && !cols.is_empty()
                    && let (Some(le), Some(re)) = (
                        remap_union_branch_expr(plan.exprs_mut(), c, &cols, &ls, us),
                        remap_union_branch_expr(plan.exprs_mut(), c, &cols, &rs, us),
                    )
                {
                    lc.push(le);
                    rc.push(re);
                    stats.predicates_pushed += 1;
                } else {
                    stay.push(c);
                }
            }
            let (nl, nr) = if left == right {
                let nl = push_conjuncts_into(plan, left, &lc, dialect, refs, stats)?;
                (nl, nl)
            } else {
                (
                    push_conjuncts_into(plan, left, &lc, dialect, refs, stats)?,
                    push_conjuncts_into(plan, right, &rc, dialect, refs, stats)?,
                )
            };
            if (nl != left || nr != right)
                && let Some(n) = plan.node_mut(target)
            {
                n.op = PlanOp::SetOp {
                    kind: SetOpKind::Union,
                    left: nl,
                    right: nr,
                    all,
                };
            }
            wrap_filter(plan, target, &stay, dialect)
        }
        _ => {
            let nt = pushdown_predicates_and_transfer(plan, target, refs, stats)?;
            wrap_filter(plan, nt, conjuncts, dialect)
        }
    }
}

fn join_key_types_compatible(lt: Option<&LogicalType>, rt: Option<&LogicalType>) -> bool {
    let (Some(lt), Some(rt)) = (lt, rt) else {
        return false;
    };
    let (lt, rt) = (
        crate::engine::unwrap_dict_type(lt),
        crate::engine::unwrap_dict_type(rt),
    );
    lt == rt && !matches!(lt, LogicalType::Variant | LogicalType::Null)
}

fn push_join_conjuncts(
    plan: &mut PlanArena,
    target: PlanId,
    t_node: crate::ir::PlanNode,
    conjuncts: &[ExprId],
    dialect: EvalDialect,
    refs: &[u32],
    stats: &mut OptStats,
) -> Result<PlanId, EngineError> {
    let PlanOp::HashJoin {
        left,
        right,
        mut spec,
    } = t_node.op
    else {
        unreachable!();
    };
    let left_schema = node_schema_vec(plan, left);
    let right_schema = node_schema_vec(plan, right);
    let l_len = left_schema.len();
    let mut uf = ColUnionFind::new(t_node.output_schema.len());
    if matches!(spec.kind, JoinKind::Inner | JoinKind::Semi) {
        for (&lk, &rk) in spec.left_keys.iter().zip(&spec.right_keys) {
            uf.union(lk, l_len + rk);
        }
    }
    let try_transfer = |exprs: &mut ExprArena,
                        spec: &JoinSpec,
                        uf: &mut ColUnionFind,
                        c: ExprId,
                        cols: &BTreeSet<usize>,
                        left_to_right: bool,
                        dst: &mut Vec<ExprId>|
     -> bool {
        if cols.len() != 1 {
            return false;
        }
        let c0 = *cols.iter().next().unwrap();
        let pair = if left_to_right {
            spec.left_keys
                .iter()
                .zip(&spec.right_keys)
                .find(|&(&lk, _)| uf.find(lk) == uf.find(c0))
                .map(|(_, &rk)| (left_schema.get(c0), right_schema.get(rk), rk))
        } else {
            spec.left_keys
                .iter()
                .zip(&spec.right_keys)
                .find(|&(_, &rk)| uf.find(l_len + rk) == uf.find(c0))
                .map(|(&lk, _)| (right_schema.get(c0 - l_len), left_schema.get(lk), lk))
        };
        if let Some((st, dt, dk)) = pair
            && can_transfer_join_pred(exprs, c, c0, st, dt)
        {
            dst.push(exprs.remap_cols(c, |x| if x == c0 { dk } else { x }));
            return true;
        }
        false
    };

    let (mut lc, mut rc, mut stay) = (Vec::new(), Vec::new(), Vec::new());
    for &c in conjuncts {
        let cols = collect_expr_cols(plan.exprs(), c);
        if cols.is_empty() {
            stay.push(c);
        } else if cols.iter().all(|&col| col < l_len)
            && matches!(
                spec.kind,
                JoinKind::Inner
                    | JoinKind::Left
                    | JoinKind::AsofInner
                    | JoinKind::AsofLeft
                    | JoinKind::Semi
                    | JoinKind::Anti
            )
        {
            lc.push(c);
            stats.predicates_pushed += 1;
            if matches!(spec.kind, JoinKind::Inner | JoinKind::Semi)
                && try_transfer(plan.exprs_mut(), &spec, &mut uf, c, &cols, true, &mut rc)
            {
                stats.predicates_pushed += 1;
            }
        } else if cols.iter().all(|&col| col >= l_len)
            && matches!(spec.kind, JoinKind::Inner | JoinKind::Right)
        {
            rc.push(plan.exprs_mut().remap_cols(c, |x| x - l_len));
            stats.predicates_pushed += 1;
            if spec.kind == JoinKind::Inner
                && try_transfer(plan.exprs_mut(), &spec, &mut uf, c, &cols, false, &mut lc)
            {
                stats.predicates_pushed += 1;
            }
        } else if spec.kind == JoinKind::Inner
            && matches!(dialect, EvalDialect::Sql3vl | EvalDialect::Jq2vl)
            && let Some(ExprNode::Binary(BinaryOp::Eq, el, er)) = plan.exprs().node(c)
            && let (Some(a), Some(b)) = (col_ref(plan.exprs(), el), col_ref(plan.exprs(), er))
            && (a < l_len) != (b < l_len)
            && {
                let (lk, rk) = if a < l_len {
                    (a, b - l_len)
                } else {
                    (b, a - l_len)
                };
                join_key_types_compatible(left_schema.get(lk), right_schema.get(rk))
            }
        {
            let (lk, rk) = if a < l_len {
                (a, b - l_len)
            } else {
                (b, a - l_len)
            };
            let prev_len = spec.left_keys.len();
            spec.left_keys.push(lk);
            spec.right_keys.push(rk);
            if dialect == EvalDialect::Jq2vl {
                if spec.null_eq.len() < prev_len {
                    spec.null_eq.resize(prev_len, false);
                }
                spec.null_eq.push(true);
            } else if !spec.null_eq.is_empty() {
                spec.null_eq.resize(prev_len, false);
                spec.null_eq.push(false);
            }
            stats.predicates_pushed += 1;
        } else {
            stay.push(c);
        }
    }
    let nl = push_conjuncts_into(plan, left, &lc, dialect, refs, stats)?;
    let nr = push_conjuncts_into(plan, right, &rc, dialect, refs, stats)?;
    if let Some(n) = plan.node_mut(target) {
        n.op = PlanOp::HashJoin {
            left: nl,
            right: nr,
            spec,
        };
    }
    wrap_filter(plan, target, &stay, dialect)
}

fn remap_union_branch_expr(
    exprs: &mut ExprArena,
    pred: ExprId,
    cols: &BTreeSet<usize>,
    branch_schema: &[LogicalType],
    union_schema: &[LogicalType],
) -> Option<ExprId> {
    let mut needs_cast = false;
    for &c in cols {
        let bt = crate::engine::unwrap_dict_type(branch_schema.get(c)?);
        let ut = crate::engine::unwrap_dict_type(union_schema.get(c)?);
        if bt != ut {
            if matches!(
                (&bt, &ut),
                (LogicalType::Null, _)
                    | (
                        LogicalType::Int32,
                        LogicalType::Int64 | LogicalType::Float64
                    )
                    | (LogicalType::Int64, LogicalType::Float64)
            ) {
                needs_cast = true;
            } else {
                return None;
            }
        }
    }
    if !needs_cast {
        return Some(exprs.remap_cols(pred, |c| c));
    }
    Some(exprs.rewrite_expr(pred, &mut |arena, _, node| match node {
        ExprNode::Col(ColId(c)) => {
            let idx = c as usize;
            let bt = crate::engine::unwrap_dict_type(&branch_schema[idx]);
            let ut = crate::engine::unwrap_dict_type(&union_schema[idx]);
            (bt != ut).then(|| {
                let col_e = arena.col(ColId(c));
                arena.cast(col_e, ut)
            })
        }
        _ => None,
    }))
}

fn transfer_scan_key_preds(
    plan: &mut PlanArena,
    left: PlanId,
    right: PlanId,
    spec: &JoinSpec,
    refs: &[u32],
    stats: &mut OptStats,
) {
    let scan_info = |id: PlanId| {
        let n = plan.node(id)?;
        match &n.op {
            PlanOp::Scan {
                pushed_predicates,
                limit: None,
                ..
            } => Some((n.output_schema.clone(), pushed_predicates.clone())),
            _ => None,
        }
    };
    let (Some((ls, lp)), Some((rs, rp))) = (scan_info(left), scan_info(right)) else {
        return;
    };
    let mut copy_key_preds = |dst: PlanId,
                              src_preds: &[crate::model::columnar::ScanPredicate],
                              src_k: usize,
                              dst_k: usize| {
        if refs.get(dst.0 as usize).copied().unwrap_or(2) > 1 {
            return;
        }
        let Some(n) = plan.node_mut(dst) else { return };
        let PlanOp::Scan {
            pushed_predicates,
            limit: None,
            ..
        } = &mut n.op
        else {
            return;
        };
        for p in src_preds.iter().filter(|p| p.col == src_k) {
            let mut c = p.clone();
            c.col = dst_k;
            if !pushed_predicates.contains(&c) {
                pushed_predicates.push(c);
                stats.predicates_pushed += 1;
            }
        }
    };
    for (&lk, &rk) in spec.left_keys.iter().zip(&spec.right_keys) {
        let (Some(lt), Some(rt)) = (ls.get(lk), rs.get(rk)) else {
            continue;
        };
        if crate::engine::unwrap_dict_type(lt) != crate::engine::unwrap_dict_type(rt) {
            continue;
        }
        copy_key_preds(right, &lp, lk, rk);
        if spec.kind == JoinKind::Inner {
            copy_key_preds(left, &rp, rk, lk);
        }
    }
}

struct ColUnionFind {
    parent: Vec<usize>,
}
impl ColUnionFind {
    fn new(n: usize) -> Self {
        Self {
            parent: (0..n).collect(),
        }
    }
    fn find(&mut self, mut x: usize) -> usize {
        while x < self.parent.len() && self.parent[x] != x {
            self.parent[x] = self.parent[self.parent[x]];
            x = self.parent[x];
        }
        x
    }
    fn union(&mut self, a: usize, b: usize) {
        if a < self.parent.len() && b < self.parent.len() {
            let (ra, rb) = (self.find(a), self.find(b));
            if ra != rb {
                self.parent[rb] = ra;
            }
        }
    }
}

fn wrap_filter(
    plan: &mut PlanArena,
    input: PlanId,
    conjs: &[ExprId],
    dialect: EvalDialect,
) -> Result<PlanId, EngineError> {
    if conjs.is_empty() {
        return Ok(input);
    }
    let pred = conjs[1..].iter().fold(conjs[0], |acc, &c| {
        plan.exprs_mut().binary(BinaryOp::And, acc, c)
    });
    let in_n = plan
        .node(input)
        .cloned()
        .ok_or(EngineError::InvalidPlan("missing filter input"))?;
    Ok(plan.add_named_node(
        dialect,
        PlanOp::Filter {
            input,
            predicate: pred,
        },
        in_n.output_schema,
        in_n.output_names,
    ))
}

// ---------------------------------------------------------------------------
// Scan limit pushdown & cardinality estimation
// ---------------------------------------------------------------------------

fn lookup_source_map<'a, V>(source: &ScanSourceId, map: &'a BTreeMap<String, V>) -> Option<&'a V> {
    match source {
        ScanSourceId::Named(s) => map
            .get(s.as_str())
            .or_else(|| map.get(s.to_ascii_lowercase().as_str())),
        ScanSourceId::Input(_) => map.get("input"),
    }
}

fn scan_base_rows<'a>(
    source: &ScanSourceId,
    cfg: &'a OptimizerConfig,
) -> (Option<&'a crate::model::columnar::TableStats>, f64) {
    let tstats = lookup_source_map(source, &cfg.table_stats);
    let base = tstats.map_or_else(
        || {
            lookup_source_map(source, &cfg.source_row_estimates)
                .copied()
                .unwrap_or(10_000) as f64
        },
        |ts| ts.row_count as f64,
    );
    (tstats, base)
}

fn scan_orig_col(projection: Option<&[usize]>, col: usize) -> usize {
    projection.and_then(|p| p.get(col).copied()).unwrap_or(col)
}

/// Returns `true` when `id` emits rows guaranteed to satisfy `keys` in exact ascending order.
///
/// Sources advertising `TableStats::sorted_prefix` must emit rows in strict monotonic order
/// (`suggested_parallelism() == 1` for streaming sinks) under SQL total order (non-`Float64` /
/// non-`Variant`), with nulls sorted first when nullable.
fn is_input_sorted_by(
    plan: &PlanArena,
    mut id: PlanId,
    keys: &[crate::ir::SortKey],
    cfg: &OptimizerConfig,
) -> bool {
    if keys.is_empty() || keys.iter().any(|k| k.descending) {
        return false;
    }
    let mut col_map: Vec<usize> = keys.iter().map(|k| k.col).collect();
    for _ in 0..16 {
        let Some(node) = plan.node(id) else {
            return false;
        };
        match &node.op {
            PlanOp::Limit { input, .. } => id = *input,
            PlanOp::Project { input, exprs } => {
                for mc in &mut col_map {
                    let Some(c) = exprs.get(*mc).and_then(|&e| col_ref(plan.exprs(), e)) else {
                        return false;
                    };
                    *mc = c;
                }
                id = *input;
            }
            PlanOp::Scan {
                source,
                projection,
                pushed_predicates,
                ..
            } => {
                let Some(tstats) = lookup_source_map(source, &cfg.table_stats) else {
                    return false;
                };
                if col_map.len() > tstats.sorted_prefix.len() {
                    return false;
                }
                // Guard against pushed predicates switching to a secondary index or unordered
                // batch `InList` probe whose emission order differs from `sorted_prefix`.
                let may_reorder = pushed_predicates.iter().any(|sp| {
                    let orig = scan_orig_col(projection.as_deref(), sp.col);
                    matches!(sp.op, PredicateOp::InList(_))
                        || tstats.indexes.iter().any(|idx| idx.cols.contains(&orig))
                });
                if may_reorder {
                    return false;
                }
                return col_map.iter().zip(keys).enumerate().all(|(i, (&mc, key))| {
                    let orig = scan_orig_col(projection.as_deref(), mc);
                    if orig != tstats.sorted_prefix[i] {
                        return false;
                    }
                    if node.output_schema.get(mc).is_some_and(|t| {
                        matches!(t.unwrap_dict(), LogicalType::Float64 | LogicalType::Variant)
                    }) {
                        return false;
                    }
                    key.nulls_first
                        || tstats.columns.get(orig).and_then(|c| c.null_count) == Some(0)
                });
            }
            _ => return false,
        }
    }
    false
}

fn eliminate_redundant_sorts(
    plan: &mut PlanArena,
    id: PlanId,
    cfg: &OptimizerConfig,
    changed: &mut bool,
) -> PlanId {
    let Some(node) = plan.node(id).cloned() else {
        return id;
    };
    let Ok(op) = node
        .op
        .try_map_children(&mut |c| Ok::<_, ()>(eliminate_redundant_sorts(plan, c, cfg, changed)))
    else {
        return id;
    };
    match op {
        PlanOp::Sort { input, keys } if is_input_sorted_by(plan, input, &keys, cfg) => {
            *changed = true;
            return input;
        }
        PlanOp::TopK { input, keys, limit } if is_input_sorted_by(plan, input, &keys, cfg) => {
            *changed = true;
            if let Some(n) = plan.node_mut(id) {
                n.op = PlanOp::Limit {
                    input,
                    limit: Some(limit),
                    offset: 0,
                };
            }
            return id;
        }
        other => {
            if let Some(n) = plan.node_mut(id) {
                n.op = other;
            }
        }
    }
    id
}

fn pushdown_scan_limits(plan: &mut PlanArena, root: PlanId) -> PlanId {
    fn count_refs(plan: &PlanArena, id: PlanId, counts: &mut [u32]) {
        if let Some(c) = counts.get_mut(id.0 as usize) {
            *c = c.saturating_add(1);
            if *c > 1 {
                return;
            }
        }
        if let Some(n) = plan.node(id) {
            n.op.for_each_child(|ch| count_refs(plan, ch, counts));
        }
    }
    fn push(plan: &mut PlanArena, mut id: PlanId, cap: usize, refs: &[u32]) -> bool {
        while refs.get(id.0 as usize).copied().unwrap_or(2) == 1 {
            match plan.node(id).map(|n| &n.op) {
                Some(PlanOp::Scan {
                    pushed_predicates, ..
                }) if pushed_predicates.is_empty() => {
                    if let Some(n) = plan.node_mut(id)
                        && let PlanOp::Scan { limit, .. } = &mut n.op
                    {
                        *limit = Some(limit.map_or(cap, |p| p.min(cap)));
                        return true;
                    }
                    return false;
                }
                Some(PlanOp::Project { input, .. }) => id = *input,
                _ => return false,
            }
        }
        false
    }
    fn rewrite(plan: &mut PlanArena, id: PlanId, refs: &[u32]) -> PlanId {
        let Some(node) = plan.node(id).cloned() else {
            return id;
        };
        if let PlanOp::Limit {
            input,
            limit: Some(n),
            offset,
        } = node.op
        {
            let ni = rewrite(plan, input, refs);
            if refs.get(id.0 as usize).copied().unwrap_or(2) == 1
                && push(plan, ni, offset.saturating_add(n), refs)
                && offset == 0
            {
                return ni;
            }
            set_unary_input(plan, id, input, ni);
            return id;
        }
        let mapped = node
            .op
            .try_map_children(&mut |c| Ok::<_, ()>(rewrite(plan, c, refs)))
            .unwrap();
        if let Some(s) = plan.node_mut(id) {
            s.op = mapped;
        }
        id
    }
    let mut refs = alloc::vec![0u32; plan.len()];
    count_refs(plan, root, &mut refs);
    rewrite(plan, root, &refs)
}

fn estimate_cardinality(plan: &PlanArena, id: PlanId, cfg: &OptimizerConfig) -> f64 {
    let Some(node) = plan.node(id) else {
        return 1_000.0;
    };
    match &node.op {
        PlanOp::Scan {
            source,
            projection,
            pushed_predicates,
            limit,
        } => {
            let (tstats, base) = scan_base_rows(source, cfg);
            let sel: f64 = pushed_predicates
                .iter()
                .map(|pred| {
                    let orig = scan_orig_col(projection.as_deref(), pred.col);
                    tstats
                        .and_then(|ts| ts.columns.get(orig).map(|cs| (ts.row_count, cs)))
                        .map_or(0.25, |(rc, cs)| {
                            if let (Some(min), Some(max)) = (&cs.min, &cs.max)
                                && !eval_stats_may_match(
                                    pred,
                                    min,
                                    max,
                                    cs.null_count.unwrap_or(0),
                                    rc,
                                )
                            {
                                return 0.0;
                            }
                            match &pred.op {
                                PredicateOp::IsNull if rc > 0 => {
                                    cs.null_count.map_or(0.1, |nc| nc as f64 / rc as f64)
                                }
                                PredicateOp::IsNotNull if rc > 0 => cs
                                    .null_count
                                    .map_or(0.9, |nc| rc.saturating_sub(nc) as f64 / rc as f64),
                                PredicateOp::Cmp(CmpOp::Eq, _) => {
                                    cs.ndv.map_or(0.25, |ndv| 1.0 / ndv.max(1) as f64)
                                }
                                PredicateOp::InList(vs) => cs.ndv.map_or(0.25, |ndv| {
                                    (vs.len() as f64 / ndv.max(1) as f64).min(1.0)
                                }),
                                _ => 0.25,
                            }
                        })
                })
                .product();
            let est = (base * sel).max(1.0);
            limit.map_or(est, |l| est.min(l as f64))
        }
        PlanOp::Values { rows } => rows.len().max(1) as f64,
        PlanOp::Filter { input, .. } => (estimate_cardinality(plan, *input, cfg) * 0.25).max(1.0),
        PlanOp::Limit { input, limit, .. } => {
            let est = estimate_cardinality(plan, *input, cfg);
            limit.map_or(est, |l| est.min(l as f64))
        }
        PlanOp::TopK { input, limit, .. } => {
            estimate_cardinality(plan, *input, cfg).min(*limit as f64)
        }
        PlanOp::HashAggregate { input, spec } => {
            if spec.group_by.is_empty() {
                1.0
            } else {
                (estimate_cardinality(plan, *input, cfg) * 0.1).max(1.0)
            }
        }
        PlanOp::HashJoin { left, right, spec } => {
            let (l, r) = (
                estimate_cardinality(plan, *left, cfg),
                estimate_cardinality(plan, *right, cfg),
            );
            match spec.kind {
                JoinKind::Inner => (l.max(r) * 0.5).max(1.0),
                JoinKind::Semi | JoinKind::Anti => (l * 0.5).max(1.0),
                JoinKind::Left
                | JoinKind::AsofInner
                | JoinKind::AsofLeft
                | JoinKind::Mark
                | JoinKind::Single => l,
                JoinKind::Right => r,
                JoinKind::Full => l + r,
                _ => l.max(r),
            }
        }
        PlanOp::Project { input, .. }
        | PlanOp::Sort { input, .. }
        | PlanOp::Window { input, .. }
        | PlanOp::Distinct { input, .. } => estimate_cardinality(plan, *input, cfg),
        _ => 1_000.0,
    }
}

const DPHYP_MAX_RELS: usize = 12;

#[derive(Clone)]
struct JoinGraphLeaf {
    plan_id: PlanId,
    n_cols: usize,
    card: f64,
    base_card: f64,
    col_ndvs: Vec<Option<f64>>,
}

#[derive(Clone, Copy)]
struct JoinGraphEdge {
    a_rel: usize,
    a_col: usize,
    b_rel: usize,
    b_col: usize,
    null_eq: bool,
}

#[derive(Clone)]
enum JoinTree {
    Leaf(usize),
    Join {
        left: alloc::boxed::Box<JoinTree>,
        right: alloc::boxed::Box<JoinTree>,
    },
}

#[derive(Clone, Copy)]
struct DpEntry {
    card: f64,
    cost: f64,
    left: u32,
    right: u32,
}

// ---------------------------------------------------------------------------
// DPhyp / AdaptiveLinDP join ordering
// ---------------------------------------------------------------------------

fn is_eligible_inner_join(plan: &PlanArena, id: PlanId, root_dialect: EvalDialect) -> bool {
    plan.node(id).is_some_and(|n| {
        n.dialect == root_dialect
            && matches!(
                &n.op,
                PlanOp::HashJoin { spec, .. }
                    if spec.kind == JoinKind::Inner
                        && !spec.has_residual()
                        && spec.asof.is_none()
                        && spec.range.is_none()
                        && !spec.left_keys.is_empty()
            )
    })
}

fn extract_leaf_stats(
    plan: &PlanArena,
    id: PlanId,
    cfg: &OptimizerConfig,
) -> (f64, Vec<Option<f64>>) {
    let mut cur = id;
    let out_len = plan.node(id).map_or(0, |n| n.output_schema.len());
    let mut col_map: Vec<Option<usize>> = (0..out_len).map(Some).collect();
    for _ in 0..16 {
        let Some(n) = plan.node(cur) else { break };
        match &n.op {
            PlanOp::Scan {
                source, projection, ..
            } => {
                let (tstats, base) = scan_base_rows(source, cfg);
                let ndvs = col_map
                    .into_iter()
                    .map(|mc| {
                        let orig = scan_orig_col(projection.as_deref(), mc?);
                        tstats?.columns.get(orig)?.ndv.map(|v| v.max(1) as f64)
                    })
                    .collect();
                return (base.max(1.0), ndvs);
            }
            PlanOp::Filter { input, .. }
            | PlanOp::Sort { input, .. }
            | PlanOp::TopK { input, .. }
            | PlanOp::Limit { input, .. }
            | PlanOp::Distinct { input, .. } => cur = *input,
            PlanOp::Project { input, exprs } => {
                for mc in &mut col_map {
                    *mc = mc.and_then(|c| col_ref(plan.exprs(), *exprs.get(c)?));
                }
                cur = *input;
            }
            _ => break,
        }
    }
    (
        estimate_cardinality(plan, id, cfg).max(1.0),
        alloc::vec![None; out_len],
    )
}

struct JoinGraphCollector<'a> {
    plan: &'a mut PlanArena,
    root_dialect: EvalDialect,
    cfg: &'a OptimizerConfig,
    stats: &'a mut OptStats,
    leaves: Vec<JoinGraphLeaf>,
    edges: Vec<JoinGraphEdge>,
    any_leaf_changed: bool,
}

impl JoinGraphCollector<'_> {
    fn collect(&mut self, id: PlanId) -> Result<(Vec<(usize, usize)>, JoinTree), EngineError> {
        let Some(node) = self.plan.node(id).cloned() else {
            return Err(EngineError::InvalidPlan("missing join node"));
        };
        if is_eligible_inner_join(self.plan, id, self.root_dialect)
            && let PlanOp::HashJoin { left, right, spec } = &node.op
        {
            let (mut l_map, l_tree) = self.collect(*left)?;
            let (r_map, r_tree) = self.collect(*right)?;
            for (ki, (&lk, &rk)) in spec.left_keys.iter().zip(&spec.right_keys).enumerate() {
                let &(a_rel, a_col) = l_map
                    .get(lk)
                    .ok_or(EngineError::InvalidPlan("join left key out of bounds"))?;
                let &(b_rel, b_col) = r_map
                    .get(rk)
                    .ok_or(EngineError::InvalidPlan("join right key out of bounds"))?;
                self.edges.push(JoinGraphEdge {
                    a_rel,
                    a_col,
                    b_rel,
                    b_col,
                    null_eq: spec.key_null_eq(ki),
                });
            }
            l_map.extend(r_map);
            return Ok((
                l_map,
                JoinTree::Join {
                    left: alloc::boxed::Box::new(l_tree),
                    right: alloc::boxed::Box::new(r_tree),
                },
            ));
        }
        if node.dialect == self.root_dialect
            && let PlanOp::Project { input, exprs } = &node.op
            && is_eligible_inner_join(self.plan, *input, self.root_dialect)
            && let Some(cols) = exprs
                .iter()
                .map(|&e| col_ref(self.plan.exprs(), e))
                .collect::<Option<Vec<_>>>()
        {
            let (inner_map, tree) = self.collect(*input)?;
            return Ok((cols.into_iter().map(|c| inner_map[c]).collect(), tree));
        }

        let opt_leaf = reorder_joins_dphyp(self.plan, id, self.cfg, self.stats)?;
        self.any_leaf_changed |= opt_leaf != id;
        let n_cols = self
            .plan
            .node(opt_leaf)
            .ok_or(EngineError::InvalidPlan("missing join leaf"))?
            .output_schema
            .len();
        let card = estimate_cardinality(self.plan, opt_leaf, self.cfg).max(1.0);
        let (base_card, col_ndvs) = extract_leaf_stats(self.plan, opt_leaf, self.cfg);
        let idx = self.leaves.len();
        self.leaves.push(JoinGraphLeaf {
            plan_id: opt_leaf,
            n_cols,
            card,
            base_card,
            col_ndvs,
        });
        Ok(((0..n_cols).map(|c| (idx, c)).collect(), JoinTree::Leaf(idx)))
    }
}

#[inline]
fn leaf_ndv(leaf: &JoinGraphLeaf, col: usize) -> f64 {
    leaf.col_ndvs
        .get(col)
        .copied()
        .flatten()
        .unwrap_or(leaf.base_card.max(leaf.card))
        .max(1.0)
}

#[inline]
fn join_step_cost(left_card: f64, right_card: f64, out_card: f64) -> f64 {
    left_card + 2.5 * right_card + 0.25 * out_card
}

#[inline]
fn best_join_order(c1: f64, cost1: f64, c2: f64, cost2: f64, out_card: f64) -> (bool, f64) {
    let base = cost1 + cost2;
    let lr = base + join_step_cost(c1, c2, out_card);
    let rl = base + join_step_cost(c2, c1, out_card);
    if rl < lr { (true, rl) } else { (false, lr) }
}

#[inline]
fn for_each_nonempty_subset(mask: u32, mut f: impl FnMut(u32)) {
    let mut sub = 0u32;
    loop {
        sub = sub.wrapping_sub(mask) & mask;
        if sub == 0 {
            break;
        }
        f(sub);
    }
}

fn estimate_subset_join_card(
    leaves: &[JoinGraphLeaf],
    edges: &[JoinGraphEdge],
    in_s1: impl Fn(usize) -> bool,
    in_s2: impl Fn(usize) -> bool,
    c1: f64,
    c2: f64,
) -> Option<f64> {
    let mut connected = false;
    let mut denom = 1.0f64;
    for e in edges {
        if (in_s1(e.a_rel) && in_s2(e.b_rel)) || (in_s1(e.b_rel) && in_s2(e.a_rel)) {
            connected = true;
            let ndv = leaf_ndv(&leaves[e.a_rel], e.a_col)
                .max(leaf_ndv(&leaves[e.b_rel], e.b_col))
                .max(1.0);
            denom = (denom * ndv).min(c1 * c2);
        }
    }
    connected.then(|| ((c1 * c2) / denom.max(1.0)).clamp(1.0, c1 * c2))
}

fn is_graph_connected(n: usize, edges: &[JoinGraphEdge]) -> bool {
    if n <= 1 {
        return true;
    }
    let mut seen = alloc::vec![false; n];
    let mut stack = alloc::vec![0usize];
    seen[0] = true;
    let mut count = 1usize;
    while let Some(u) = stack.pop() {
        for e in edges {
            let v = if e.a_rel == u {
                e.b_rel
            } else if e.b_rel == u {
                e.a_rel
            } else {
                continue;
            };
            if !seen[v] {
                seen[v] = true;
                count += 1;
                stack.push(v);
            }
        }
    }
    count == n
}

fn eval_tree_cost(
    tree: &JoinTree,
    leaves: &[JoinGraphLeaf],
    edges: &[JoinGraphEdge],
) -> (Vec<usize>, f64, f64) {
    fn rec(
        tree: &JoinTree,
        leaves: &[JoinGraphLeaf],
        edges: &[JoinGraphEdge],
        marks: &mut [u32],
        epoch: &mut u32,
    ) -> (Vec<usize>, f64, f64) {
        match tree {
            JoinTree::Leaf(i) => (alloc::vec![*i], leaves[*i].card, 0.0),
            JoinTree::Join { left, right } => {
                let (mut ls, lc, lcost) = rec(left, leaves, edges, marks, epoch);
                let (rs, rc, rcost) = rec(right, leaves, edges, marks, epoch);
                *epoch = epoch.wrapping_add(2);
                if *epoch < 2 {
                    marks.fill(0);
                    *epoch = 2;
                }
                let (l_tag, r_tag) = (*epoch - 1, *epoch);
                ls.iter().for_each(|&r| marks[r] = l_tag);
                rs.iter().for_each(|&r| marks[r] = r_tag);
                let out_card = estimate_subset_join_card(
                    leaves,
                    edges,
                    |r| marks[r] == l_tag,
                    |r| marks[r] == r_tag,
                    lc,
                    rc,
                )
                .unwrap_or_else(|| (lc * rc).max(1.0));
                let cost = lcost + rcost + join_step_cost(lc, rc, out_card);
                ls.extend(rs);
                (ls, out_card, cost)
            }
        }
    }
    let mut marks = alloc::vec![0u32; leaves.len()];
    let mut epoch = 0u32;
    rec(tree, leaves, edges, &mut marks, &mut epoch)
}

struct DpHypSolver<'a> {
    n: usize,
    leaves: &'a [JoinGraphLeaf],
    edges: &'a [JoinGraphEdge],
    adj: Vec<u32>,
    dp: Vec<Option<DpEntry>>,
}

impl<'a> DpHypSolver<'a> {
    fn solve(leaves: &'a [JoinGraphLeaf], edges: &'a [JoinGraphEdge]) -> Option<(JoinTree, f64)> {
        let n = leaves.len();
        let mut adj = alloc::vec![0u32; n];
        for e in edges {
            if e.a_rel != e.b_rel {
                adj[e.a_rel] |= 1u32 << e.b_rel;
                adj[e.b_rel] |= 1u32 << e.a_rel;
            }
        }
        let mut dp = alloc::vec![None; 1usize << n];
        for (i, leaf) in leaves.iter().enumerate() {
            dp[1usize << i] = Some(DpEntry {
                card: leaf.card,
                cost: 0.0,
                left: 0,
                right: 0,
            });
        }
        let mut solver = Self {
            n,
            leaves,
            edges,
            adj,
            dp,
        };
        for i in (0..n).rev() {
            let s = 1u32 << i;
            solver.emit_csg(s);
            solver.enumerate_rec(None, s, (1u32 << (i + 1)) - 1);
        }
        let full = (1u32 << n) - 1;
        let top = solver.dp[full as usize]?;
        Some((solver.build_tree(full), top.cost))
    }

    #[inline]
    fn neighbors(&self, mut s: u32, excluded: u32) -> u32 {
        let mut nb = 0u32;
        let orig = s;
        while s != 0 {
            nb |= self.adj[s.trailing_zeros() as usize];
            s &= s - 1;
        }
        nb & !(orig | excluded)
    }

    fn enumerate_rec(&mut self, pair_lhs: Option<u32>, s: u32, x: u32) {
        let ns = self.neighbors(s, x);
        if ns == 0 {
            return;
        }
        for_each_nonempty_subset(ns, |sub| {
            let cand = s | sub;
            if self.dp[cand as usize].is_some() {
                match pair_lhs {
                    None => self.emit_csg(cand),
                    Some(s1) => self.emit_csg_cmp(s1, cand),
                }
            }
        });
        let next_x = x | ns;
        for_each_nonempty_subset(ns, |sub| self.enumerate_rec(pair_lhs, s | sub, next_x));
    }

    fn emit_csg(&mut self, s1: u32) {
        let min_i = s1.trailing_zeros() as usize;
        let x = s1 | ((1u32 << (min_i + 1)) - 1);
        let n1 = self.neighbors(s1, x);
        if n1 == 0 {
            return;
        }
        for v in (min_i + 1..self.n).rev() {
            if (n1 & (1u32 << v)) == 0 {
                continue;
            }
            let s2 = 1u32 << v;
            if self.dp[s2 as usize].is_some() {
                self.emit_csg_cmp(s1, s2);
            }
            self.enumerate_rec(Some(s1), s2, x | (n1 & ((1u32 << (v + 1)) - 1)));
        }
    }

    fn emit_csg_cmp(&mut self, s1: u32, s2: u32) {
        let (Some(e1), Some(e2)) = (self.dp[s1 as usize], self.dp[s2 as usize]) else {
            return;
        };
        let Some(out_card) = estimate_subset_join_card(
            self.leaves,
            self.edges,
            |r| (s1 & (1u32 << r)) != 0,
            |r| (s2 & (1u32 << r)) != 0,
            e1.card,
            e2.card,
        ) else {
            return;
        };
        let (swap, best_cost) = best_join_order(e1.card, e1.cost, e2.card, e2.cost, out_card);
        let (left, right) = if swap { (s2, s1) } else { (s1, s2) };
        let union = (s1 | s2) as usize;
        if self.dp[union].is_none_or(|prev| best_cost < prev.cost) {
            self.dp[union] = Some(DpEntry {
                card: out_card,
                cost: best_cost,
                left,
                right,
            });
        }
    }

    fn build_tree(&self, mask: u32) -> JoinTree {
        if mask.count_ones() == 1 {
            return JoinTree::Leaf(mask.trailing_zeros() as usize);
        }
        let e = self.dp[mask as usize].expect("dp entry populated");
        JoinTree::Join {
            left: alloc::boxed::Box::new(self.build_tree(e.left)),
            right: alloc::boxed::Box::new(self.build_tree(e.right)),
        }
    }
}

fn solve_connected_greedy(
    leaves: &[JoinGraphLeaf],
    edges: &[JoinGraphEdge],
) -> Option<(JoinTree, f64)> {
    use alloc::collections::BinaryHeap;
    use core::cmp::Ordering;

    struct Comp {
        alive: bool,
        card: f64,
        cost: f64,
        tree: Option<JoinTree>,
        adj: BTreeMap<usize, f64>,
    }
    #[derive(Clone, Copy)]
    struct Cand {
        cost: f64,
        out_card: f64,
        u: usize,
        v: usize,
        swap: bool,
    }
    impl PartialEq for Cand {
        fn eq(&self, o: &Self) -> bool {
            self.cost.to_bits() == o.cost.to_bits() && self.u == o.u && self.v == o.v
        }
    }
    impl Eq for Cand {}
    impl Ord for Cand {
        fn cmp(&self, o: &Self) -> Ordering {
            o.cost
                .total_cmp(&self.cost)
                .then_with(|| o.u.cmp(&self.u))
                .then_with(|| o.v.cmp(&self.v))
        }
    }
    impl PartialOrd for Cand {
        fn partial_cmp(&self, o: &Self) -> Option<Ordering> {
            Some(self.cmp(o))
        }
    }
    let eval_pair = |u: usize, v: usize, cu: &Comp, cv: &Comp, denom: f64| -> Cand {
        let prod = cu.card * cv.card;
        let out_card = (prod / denom.min(prod).max(1.0)).clamp(1.0, prod);
        let (swap, cost) = best_join_order(cu.card, cu.cost, cv.card, cv.cost, out_card);
        Cand {
            cost,
            out_card,
            u,
            v,
            swap,
        }
    };

    let n = leaves.len();
    if n == 0 {
        return None;
    }
    let mut comps: Vec<Comp> = Vec::with_capacity(n.saturating_mul(2));
    for (i, l) in leaves.iter().enumerate() {
        comps.push(Comp {
            alive: true,
            card: l.card,
            cost: 0.0,
            tree: Some(JoinTree::Leaf(i)),
            adj: BTreeMap::new(),
        });
    }
    for e in edges {
        if e.a_rel != e.b_rel {
            let ndv = leaf_ndv(&leaves[e.a_rel], e.a_col)
                .max(leaf_ndv(&leaves[e.b_rel], e.b_col))
                .max(1.0);
            *comps[e.a_rel].adj.entry(e.b_rel).or_insert(1.0) *= ndv;
            *comps[e.b_rel].adj.entry(e.a_rel).or_insert(1.0) *= ndv;
        }
    }

    let mut heap = BinaryHeap::new();
    for u in 0..n {
        for (&v, &d) in &comps[u].adj {
            if u < v {
                heap.push(eval_pair(u, v, &comps[u], &comps[v], d));
            }
        }
    }

    let mut last_idx = 0usize;
    for _ in 1..n {
        let cand = loop {
            let c = heap.pop()?;
            if comps[c.u].alive && comps[c.v].alive {
                break c;
            }
        };
        let (u, v) = (cand.u, cand.v);
        comps[u].alive = false;
        comps[v].alive = false;
        let mut take_adj = |a: usize, other: usize| {
            let mut adj = core::mem::take(&mut comps[a].adj);
            adj.remove(&other);
            for &nb in adj.keys() {
                comps[nb].adj.remove(&a);
            }
            adj
        };
        let (adj_u, adj_v) = (take_adj(u, v), take_adj(v, u));
        let (mut big, small) = if adj_u.len() >= adj_v.len() {
            (adj_u, adj_v)
        } else {
            (adj_v, adj_u)
        };
        for (nb, d) in small {
            *big.entry(nb).or_insert(1.0) *= d;
        }
        let w = comps.len();
        for (&nb, &d) in &big {
            comps[nb].adj.insert(w, d);
        }
        let (tu, tv) = (comps[u].tree.take()?, comps[v].tree.take()?);
        let (left_t, right_t) = if cand.swap { (tv, tu) } else { (tu, tv) };
        comps.push(Comp {
            alive: true,
            card: cand.out_card,
            cost: cand.cost,
            tree: Some(JoinTree::Join {
                left: alloc::boxed::Box::new(left_t),
                right: alloc::boxed::Box::new(right_t),
            }),
            adj: big,
        });
        for (&nb, &d) in &comps[w].adj {
            heap.push(eval_pair(w, nb, &comps[w], &comps[nb], d));
        }
        last_idx = w;
    }

    let root = comps.get_mut(last_idx)?;
    Some((root.tree.take()?, root.cost))
}

fn materialize_join_tree(
    plan: &mut PlanArena,
    tree: &JoinTree,
    leaves: &[JoinGraphLeaf],
    edges: &[JoinGraphEdge],
    dialect: EvalDialect,
) -> (PlanId, Vec<(usize, usize)>) {
    match tree {
        JoinTree::Leaf(idx) => {
            let l = &leaves[*idx];
            (l.plan_id, (0..l.n_cols).map(|c| (*idx, c)).collect())
        }
        JoinTree::Join { left, right } => {
            let (l_id, mut l_map) = materialize_join_tree(plan, left, leaves, edges, dialect);
            let (r_id, r_map) = materialize_join_tree(plan, right, leaves, edges, dialect);
            let l_rels: BTreeSet<usize> = l_map.iter().map(|&(r, _)| r).collect();
            let r_rels: BTreeSet<usize> = r_map.iter().map(|&(r, _)| r).collect();
            let (mut lk_vec, mut rk_vec, mut neq_vec) = (Vec::new(), Vec::new(), Vec::new());
            for e in edges {
                let (lp, rp) = if l_rels.contains(&e.a_rel) && r_rels.contains(&e.b_rel) {
                    ((e.a_rel, e.a_col), (e.b_rel, e.b_col))
                } else if l_rels.contains(&e.b_rel) && r_rels.contains(&e.a_rel) {
                    ((e.b_rel, e.b_col), (e.a_rel, e.a_col))
                } else {
                    continue;
                };
                if let (Some(lk), Some(rk)) = (
                    l_map.iter().position(|&p| p == lp),
                    r_map.iter().position(|&p| p == rp),
                ) && !lk_vec
                    .iter()
                    .zip(&rk_vec)
                    .any(|(&a, &b)| a == lk && b == rk)
                {
                    lk_vec.push(lk);
                    rk_vec.push(rk);
                    neq_vec.push(e.null_eq);
                }
            }
            let mut spec = JoinSpec::new(JoinKind::Inner, lk_vec, rk_vec).with_dialect(dialect);
            if neq_vec.iter().any(|&b| b) {
                spec = spec.with_null_eq(neq_vec);
            }
            let ln = plan.node(l_id).cloned().unwrap();
            let rn = plan.node(r_id).cloned().unwrap();
            let (s, nm) = PlanArena::join_output_meta(
                JoinKind::Inner,
                &ln.output_schema,
                &ln.output_names,
                &rn.output_schema,
                &rn.output_names,
            );
            let jid = plan.add_named_node(
                dialect,
                PlanOp::HashJoin {
                    left: l_id,
                    right: r_id,
                    spec,
                },
                s,
                nm,
            );
            l_map.extend(r_map);
            (jid, l_map)
        }
    }
}

fn reorder_joins_dphyp(
    plan: &mut PlanArena,
    id: PlanId,
    cfg: &OptimizerConfig,
    stats: &mut OptStats,
) -> Result<PlanId, EngineError> {
    let Some(node) = plan.node(id).cloned() else {
        return Ok(id);
    };
    let dialect = node.dialect;
    if !is_eligible_inner_join(plan, id, dialect) {
        return map_node_children(plan, id, node.op, |p, c| {
            reorder_joins_dphyp(p, c, cfg, stats)
        });
    }
    let PlanOp::HashJoin { left, right, spec } = node.op else {
        unreachable!();
    };
    let mut collector = JoinGraphCollector {
        plan,
        root_dialect: dialect,
        cfg,
        stats,
        leaves: Vec::new(),
        edges: Vec::new(),
        any_leaf_changed: false,
    };
    let (orig_col_map, orig_tree) = collector.collect(id)?;
    let (leaves, edges, any_leaf_changed) = (
        collector.leaves,
        collector.edges,
        collector.any_leaf_changed,
    );
    let n = leaves.len();
    if n < 2 || !is_graph_connected(n, &edges) {
        let nl = reorder_joins_dphyp(plan, left, cfg, stats)?;
        let nr = reorder_joins_dphyp(plan, right, cfg, stats)?;
        if (nl != left || nr != right)
            && let Some(nd) = plan.node_mut(id)
        {
            nd.op = PlanOp::HashJoin {
                left: nl,
                right: nr,
                spec,
            };
        }
        return Ok(id);
    }

    let best = if n == 2 {
        // 1.2x hysteresis on 2-way joins avoids churning near-equal sides.
        (leaves[0].card * 1.2 < leaves[1].card).then(|| {
            (
                JoinTree::Join {
                    left: alloc::boxed::Box::new(JoinTree::Leaf(1)),
                    right: alloc::boxed::Box::new(JoinTree::Leaf(0)),
                },
                0.0,
            )
        })
    } else {
        let (_, _, orig_cost) = eval_tree_cost(&orig_tree, &leaves, &edges);
        let solved = if n <= DPHYP_MAX_RELS {
            DpHypSolver::solve(&leaves, &edges)
        } else {
            solve_connected_greedy(&leaves, &edges)
        };
        solved.filter(|(_, best_cost)| *best_cost < orig_cost * 0.999)
    };

    let (chosen_tree, reordered) = match best {
        Some((t, _)) => (t, true),
        None if !any_leaf_changed => return Ok(id),
        None => (orig_tree, false),
    };

    let (new_root, new_col_map) =
        materialize_join_tree(plan, &chosen_tree, &leaves, &edges, dialect);
    if reordered {
        stats.joins_reordered += 1;
    }
    if new_col_map == orig_col_map {
        return Ok(new_root);
    }
    let proj: Vec<ExprId> = orig_col_map
        .iter()
        .map(|target| {
            let pos = new_col_map
                .iter()
                .position(|p| p == target)
                .expect("join output column preserved");
            plan.exprs_mut().col(ColId(pos as u32))
        })
        .collect();
    Ok(plan.add_named_node(
        dialect,
        PlanOp::Project {
            input: new_root,
            exprs: proj,
        },
        node.output_schema,
        node.output_names,
    ))
}

// ---------------------------------------------------------------------------
// Scan column pruning, Project simplification & cost-based dynamic filters
// ---------------------------------------------------------------------------

fn prune_unused_scan_columns(plan: &mut PlanArena, root: PlanId, stats: &mut OptStats) -> PlanId {
    let mut live: BTreeMap<PlanId, BTreeSet<usize>> = BTreeMap::new();
    let mut cte_live: BTreeMap<u32, BTreeSet<usize>> = BTreeMap::new();
    let mut cte_remaps: BTreeMap<u32, CtePruneInfo> = BTreeMap::new();
    let all: BTreeSet<usize> = (0..plan.node(root).map_or(0, |n| n.output_schema.len())).collect();
    let has_subquery = plan.nodes().iter().any(|n| {
        n.op.try_visit_exprs(plan.exprs(), &mut |a, e, _| {
            let mut hit = false;
            a.visit_expr(e, &mut |_, en| {
                if matches!(en, ExprNode::Subquery(_)) {
                    hit = true;
                }
            });
            if hit { Err(()) } else { Ok(()) }
        })
        .is_err()
    });
    mark_live(plan, root, &all, has_subquery, &mut live, &mut cte_live);
    let mut remaps: BTreeMap<PlanId, Option<Vec<Option<usize>>>> = BTreeMap::new();
    apply_pruning(plan, root, &live, &mut remaps, &mut cte_remaps, stats);
    root
}

fn visit_agg_op_cols(op: AggOp, mut f: impl FnMut(usize)) {
    match op {
        AggOp::Count(c)
        | AggOp::CountDistinct(c)
        | AggOp::Sum(c)
        | AggOp::SumDistinct(c)
        | AggOp::Min(c)
        | AggOp::Max(c)
        | AggOp::Avg(c)
        | AggOp::AvgDistinct(c)
        | AggOp::ApproxCountDistinct(c)
        | AggOp::ApproxQuantile { col: c, .. }
        | AggOp::ApproxQuantileRel { col: c, .. }
        | AggOp::AnyValue(c)
        | AggOp::BoolAnd(c)
        | AggOp::BoolOr(c)
        | AggOp::BitAnd(c)
        | AggOp::BitOr(c)
        | AggOp::BitXor(c)
        | AggOp::StddevSamp(c)
        | AggOp::StddevPop(c)
        | AggOp::VarSamp(c)
        | AggOp::VarPop(c)
        | AggOp::Median(c)
        | AggOp::QuantileCont { col: c, .. }
        | AggOp::QuantileDisc { col: c, .. } => f(c),
        AggOp::StringAgg { col, sep } => {
            f(col);
            f(sep);
        }
        AggOp::ArrayAgg { col, filter_col } => {
            f(col);
            if let Some(fc) = filter_col {
                f(fc);
            }
        }
        AggOp::ArgMin {
            val,
            ord,
            filter_col,
        }
        | AggOp::ArgMax {
            val,
            ord,
            filter_col,
        } => {
            f(val);
            f(ord);
            if let Some(fc) = filter_col {
                f(fc);
            }
        }
        AggOp::CountStar | AggOp::Grouping(_) | AggOp::GroupingOrdered { .. } => {}
    }
}

fn agg_op_col(op: AggOp) -> Option<usize> {
    match op {
        AggOp::Count(c)
        | AggOp::CountDistinct(c)
        | AggOp::Sum(c)
        | AggOp::SumDistinct(c)
        | AggOp::Min(c)
        | AggOp::Max(c)
        | AggOp::Avg(c)
        | AggOp::AvgDistinct(c)
        | AggOp::ApproxCountDistinct(c)
        | AggOp::ApproxQuantile { col: c, .. }
        | AggOp::ApproxQuantileRel { col: c, .. }
        | AggOp::AnyValue(c)
        | AggOp::BoolAnd(c)
        | AggOp::BoolOr(c)
        | AggOp::BitAnd(c)
        | AggOp::BitOr(c)
        | AggOp::BitXor(c)
        | AggOp::StddevSamp(c)
        | AggOp::StddevPop(c)
        | AggOp::VarSamp(c)
        | AggOp::VarPop(c)
        | AggOp::Median(c)
        | AggOp::QuantileCont { col: c, .. }
        | AggOp::QuantileDisc { col: c, .. } => Some(c),
        AggOp::StringAgg { .. }
        | AggOp::ArrayAgg { .. }
        | AggOp::ArgMin { .. }
        | AggOp::ArgMax { .. }
        | AggOp::CountStar
        | AggOp::Grouping(_)
        | AggOp::GroupingOrdered { .. } => None,
    }
}

fn replace_agg_col(op: AggOp, c: usize) -> AggOp {
    match op {
        AggOp::Count(_) => AggOp::Count(c),
        AggOp::CountDistinct(_) => AggOp::CountDistinct(c),
        AggOp::Sum(_) => AggOp::Sum(c),
        AggOp::SumDistinct(_) => AggOp::SumDistinct(c),
        AggOp::Min(_) => AggOp::Min(c),
        AggOp::Max(_) => AggOp::Max(c),
        AggOp::Avg(_) => AggOp::Avg(c),
        AggOp::AvgDistinct(_) => AggOp::AvgDistinct(c),
        AggOp::ApproxCountDistinct(_) => AggOp::ApproxCountDistinct(c),
        AggOp::ApproxQuantile { q, .. } => AggOp::ApproxQuantile { col: c, q },
        AggOp::ApproxQuantileRel { q, alpha, .. } => AggOp::ApproxQuantileRel { col: c, q, alpha },
        AggOp::AnyValue(_) => AggOp::AnyValue(c),
        AggOp::BoolAnd(_) => AggOp::BoolAnd(c),
        AggOp::BoolOr(_) => AggOp::BoolOr(c),
        AggOp::BitAnd(_) => AggOp::BitAnd(c),
        AggOp::BitOr(_) => AggOp::BitOr(c),
        AggOp::BitXor(_) => AggOp::BitXor(c),
        AggOp::StddevSamp(_) => AggOp::StddevSamp(c),
        AggOp::StddevPop(_) => AggOp::StddevPop(c),
        AggOp::VarSamp(_) => AggOp::VarSamp(c),
        AggOp::VarPop(_) => AggOp::VarPop(c),
        AggOp::Median(_) => AggOp::Median(c),
        AggOp::QuantileCont { q, .. } => AggOp::QuantileCont { col: c, q },
        AggOp::QuantileDisc { q, .. } => AggOp::QuantileDisc { col: c, q },
        other => other,
    }
}

#[inline]
fn remap_col(map: &[Option<usize>], c: usize) -> usize {
    map.get(c).copied().flatten().unwrap_or(0)
}

fn remap_agg_op(op: AggOp, mut f: impl FnMut(usize) -> usize) -> AggOp {
    match op {
        AggOp::StringAgg { col, sep } => AggOp::StringAgg {
            col: f(col),
            sep: f(sep),
        },
        AggOp::ArrayAgg { col, filter_col } => AggOp::ArrayAgg {
            col: f(col),
            filter_col: filter_col.map(&mut f),
        },
        AggOp::ArgMin {
            val,
            ord,
            filter_col,
        } => AggOp::ArgMin {
            val: f(val),
            ord: f(ord),
            filter_col: filter_col.map(&mut f),
        },
        AggOp::ArgMax {
            val,
            ord,
            filter_col,
        } => AggOp::ArgMax {
            val: f(val),
            ord: f(ord),
            filter_col: filter_col.map(&mut f),
        },
        other => agg_op_col(other).map_or(other, |c| replace_agg_col(other, f(c))),
    }
}

fn remap_agg_spec(spec: &mut AggregateSpec, mut f: impl FnMut(usize) -> usize) {
    spec.group_by.iter_mut().for_each(|g| *g = f(*g));
    for gs in &mut spec.grouping_sets {
        gs.iter_mut().for_each(|g| *g = f(*g));
    }
    spec.aggs
        .iter_mut()
        .for_each(|a| *a = remap_agg_op(*a, &mut f));
}

#[derive(Clone)]
struct CtePruneInfo {
    map: Option<Vec<Option<usize>>>,
    def_schema: Vec<LogicalType>,
    def_names: Vec<String>,
}

fn copy_input_meta(plan: &mut PlanArena, id: PlanId, input: PlanId, new_op: Option<PlanOp>) {
    let in_n = plan.node(input).cloned().unwrap();
    if let Some(n) = plan.node_mut(id) {
        if let Some(op) = new_op {
            n.op = op;
        }
        n.output_schema = in_n.output_schema;
        n.output_names = in_n.output_names;
    }
}

fn apply_pruning(
    plan: &mut PlanArena,
    id: PlanId,
    live: &BTreeMap<PlanId, BTreeSet<usize>>,
    remaps: &mut BTreeMap<PlanId, Option<Vec<Option<usize>>>>,
    cte_remaps: &mut BTreeMap<u32, CtePruneInfo>,
    stats: &mut OptStats,
) -> Option<Vec<Option<usize>>> {
    if let Some(existing) = remaps.get(&id) {
        return existing.clone();
    }
    let node = plan.node(id).cloned()?;
    let res = match node.op {
        PlanOp::Scan {
            source,
            projection: None,
            mut pushed_predicates,
            limit,
        } => {
            let mut need = live.get(&id).cloned().unwrap_or_default();
            need.extend(pushed_predicates.iter().map(|sp| sp.col));
            if need.len() < node.output_schema.len() {
                let kept: Vec<usize> = need.into_iter().collect();
                let mut map = alloc::vec![None; node.output_schema.len()];
                for (new_i, &old_i) in kept.iter().enumerate() {
                    map[old_i] = Some(new_i);
                }
                pushed_predicates
                    .iter_mut()
                    .for_each(|sp| sp.col = remap_col(&map, sp.col));
                let new_schema = kept
                    .iter()
                    .map(|&c| node.output_schema[c].clone())
                    .collect();
                let new_names = kept
                    .iter()
                    .filter_map(|&c| node.output_names.get(c).cloned())
                    .collect();
                if let Some(n) = plan.node_mut(id) {
                    n.op = PlanOp::Scan {
                        source,
                        projection: Some(kept),
                        pushed_predicates,
                        limit,
                    };
                    n.output_schema = new_schema;
                    n.output_names = new_names;
                }
                stats.scans_pruned += 1;
                Some(map)
            } else {
                None
            }
        }
        PlanOp::Filter { input, .. }
        | PlanOp::Sort { input, .. }
        | PlanOp::TopK { input, .. }
        | PlanOp::Limit { input, .. } => {
            if let Some(map) = apply_pruning(plan, input, live, remaps, cte_remaps, stats) {
                let new_op = match node.op {
                    PlanOp::Filter { predicate, .. } => Some(PlanOp::Filter {
                        input,
                        predicate: plan
                            .exprs_mut()
                            .remap_cols(predicate, |c| remap_col(&map, c)),
                    }),
                    PlanOp::Sort { mut keys, .. } => {
                        keys.iter_mut().for_each(|k| k.col = remap_col(&map, k.col));
                        Some(PlanOp::Sort { input, keys })
                    }
                    PlanOp::TopK {
                        mut keys, limit, ..
                    } => {
                        keys.iter_mut().for_each(|k| k.col = remap_col(&map, k.col));
                        Some(PlanOp::TopK { input, keys, limit })
                    }
                    PlanOp::Limit { .. } => None,
                    _ => unreachable!(),
                };
                copy_input_meta(plan, id, input, new_op);
                Some(map)
            } else {
                if plan
                    .node(input)
                    .is_some_and(|in_n| in_n.output_schema != node.output_schema)
                {
                    copy_input_meta(plan, id, input, None);
                }
                None
            }
        }
        PlanOp::Project { input, exprs } => {
            let map = apply_pruning(plan, input, live, remaps, cte_remaps, stats);
            let live_set = live.get(&id);
            let has_dead_slots =
                live_set.is_some_and(|s| (0..exprs.len()).any(|i| !s.contains(&i)));
            if map.is_some() || has_dead_slots {
                let ne: Vec<_> = exprs
                    .into_iter()
                    .enumerate()
                    .map(|(i, e)| {
                        if live_set.is_none_or(|s| s.contains(&i)) {
                            if let Some(ref m) = map {
                                plan.exprs_mut().remap_cols(e, |c| remap_col(m, c))
                            } else {
                                e
                            }
                        } else {
                            plan.exprs_mut().lit_expr(ScalarValue::Null)
                        }
                    })
                    .collect();
                if let Some(n) = plan.node_mut(id) {
                    n.op = PlanOp::Project { input, exprs: ne };
                    if let Some(s) = live_set {
                        for (i, ty) in n.output_schema.iter_mut().enumerate() {
                            if !s.contains(&i) {
                                *ty = LogicalType::Null;
                            }
                        }
                    }
                }
            }
            None
        }
        PlanOp::HashAggregate { input, mut spec } => {
            if let Some(map) = apply_pruning(plan, input, live, remaps, cte_remaps, stats) {
                remap_agg_spec(&mut spec, |c| remap_col(&map, c));
                if let Some(n) = plan.node_mut(id) {
                    n.op = PlanOp::HashAggregate { input, spec };
                }
            }
            None
        }
        PlanOp::Pivot {
            input,
            mut on_col,
            in_values,
            mut group_by,
            mut aggs,
            dynamic,
        } => {
            if let Some(map) = apply_pruning(plan, input, live, remaps, cte_remaps, stats) {
                on_col = remap_col(&map, on_col);
                group_by.iter_mut().for_each(|g| *g = remap_col(&map, *g));
                aggs.iter_mut()
                    .for_each(|(op, _)| *op = remap_agg_op(*op, |c| remap_col(&map, c)));
                if let Some(n) = plan.node_mut(id) {
                    n.op = PlanOp::Pivot {
                        input,
                        on_col,
                        in_values,
                        group_by,
                        aggs,
                        dynamic,
                    };
                }
            }
            None
        }
        PlanOp::HashJoin {
            left,
            right,
            mut spec,
        } => {
            let old_ll = plan.node(left).map_or(0, |n| n.output_schema.len());
            let old_rl = plan.node(right).map_or(0, |n| n.output_schema.len());
            let lmap = apply_pruning(plan, left, live, remaps, cte_remaps, stats);
            let rmap = apply_pruning(plan, right, live, remaps, cte_remaps, stats);
            let ln = plan.node(left).cloned().unwrap();
            let rn = plan.node(right).cloned().unwrap();
            let new_ll = ln.output_schema.len();
            let new_rl = rn.output_schema.len();
            let emits_right =
                !matches!(spec.kind, JoinKind::Semi | JoinKind::Anti | JoinKind::Mark);
            if let Some(needed) = live.get(&id) {
                let mut l_live = alloc::vec![false; new_ll];
                let mut r_live = alloc::vec![false; new_rl];
                for &c in needed {
                    if c < old_ll {
                        if let Some(nc) = lmap
                            .as_ref()
                            .map_or(Some(c), |m| m.get(c).copied().flatten())
                            && nc < new_ll
                        {
                            l_live[nc] = true;
                        }
                    } else if emits_right {
                        let rc = c - old_ll;
                        if rc < old_rl
                            && let Some(nrc) = rmap
                                .as_ref()
                                .map_or(Some(rc), |m| m.get(rc).copied().flatten())
                            && nrc < new_rl
                        {
                            r_live[nrc] = true;
                        }
                    }
                }
                spec.left_output_live = l_live.iter().any(|&b| !b).then_some(l_live);
                spec.right_output_live =
                    (emits_right && r_live.iter().any(|&b| !b)).then_some(r_live);
            }
            if lmap.is_none() && rmap.is_none() {
                let (ns, nn) = PlanArena::join_output_meta(
                    spec.kind,
                    &ln.output_schema,
                    &ln.output_names,
                    &rn.output_schema,
                    &rn.output_names,
                );
                let schema_changed = ns != node.output_schema;
                if (spec.left_output_live.is_some()
                    || spec.right_output_live.is_some()
                    || schema_changed)
                    && let Some(n) = plan.node_mut(id)
                {
                    n.op = PlanOp::HashJoin { left, right, spec };
                    if schema_changed {
                        n.output_schema = ns;
                        n.output_names = nn;
                    }
                }
                None
            } else {
                if let Some(ref lm) = lmap {
                    spec.left_keys
                        .iter_mut()
                        .for_each(|k| *k = remap_col(lm, *k));
                    if let Some(ref mut asof) = spec.asof {
                        asof.left_col = remap_col(lm, asof.left_col);
                    }
                    if let Some(ref mut range) = spec.range {
                        match range {
                            crate::ir::RangeJoinSpec::Between { left_col, .. }
                            | crate::ir::RangeJoinSpec::Inequality { left_col, .. } => {
                                *left_col = remap_col(lm, *left_col);
                            }
                        }
                    }
                }
                if let Some(ref rm) = rmap {
                    spec.right_keys
                        .iter_mut()
                        .for_each(|k| *k = remap_col(rm, *k));
                    if let Some(ref mut asof) = spec.asof {
                        asof.right_col = remap_col(rm, asof.right_col);
                    }
                    if let Some(ref mut range) = spec.range {
                        match range {
                            crate::ir::RangeJoinSpec::Between {
                                right_lo, right_hi, ..
                            } => {
                                *right_lo = remap_col(rm, *right_lo);
                                *right_hi = remap_col(rm, *right_hi);
                            }
                            crate::ir::RangeJoinSpec::Inequality { right_col, .. } => {
                                *right_col = remap_col(rm, *right_col);
                            }
                        }
                    }
                }
                if let Some((ref mut ra, ref mut rid)) = spec.residual {
                    *rid = ra.remap_cols(*rid, |c| {
                        if c < old_ll {
                            lmap.as_ref().map_or(c, |m| remap_col(m, c))
                        } else {
                            let rc = c - old_ll;
                            new_ll + rmap.as_ref().map_or(rc, |m| remap_col(m, rc))
                        }
                    });
                }
                let (ns, nn) = PlanArena::join_output_meta(
                    spec.kind,
                    &ln.output_schema,
                    &ln.output_names,
                    &rn.output_schema,
                    &rn.output_names,
                );
                let mut out_map: Vec<Option<usize>> =
                    lmap.unwrap_or_else(|| (0..old_ll).map(Some).collect());
                match spec.kind {
                    JoinKind::Semi | JoinKind::Anti => {}
                    JoinKind::Mark => out_map.push(Some(new_ll)),
                    _ => {
                        let rm: Vec<Option<usize>> =
                            rmap.unwrap_or_else(|| (0..old_rl).map(Some).collect());
                        out_map.extend(rm.into_iter().map(|c| c.map(|x| new_ll + x)));
                    }
                }
                if let Some(n) = plan.node_mut(id) {
                    n.op = PlanOp::HashJoin { left, right, spec };
                    n.output_schema = ns;
                    n.output_names = nn;
                }
                Some(out_map)
            }
        }
        PlanOp::WithCte { cte_id, def, body } => {
            let def_map = apply_pruning(plan, def, live, remaps, cte_remaps, stats);
            let (def_schema, def_names) = plan
                .node(def)
                .map(|dn| (dn.output_schema.clone(), dn.output_names.clone()))
                .unwrap_or_default();
            let prev = cte_remaps.insert(
                cte_id,
                CtePruneInfo {
                    map: def_map,
                    def_schema,
                    def_names,
                },
            );
            let b_map = apply_pruning(plan, body, live, remaps, cte_remaps, stats);
            if let Some(p) = prev {
                cte_remaps.insert(cte_id, p);
            } else {
                cte_remaps.remove(&cte_id);
            }
            if let Some(bn) = plan.node(body).cloned()
                && (b_map.is_some() || bn.output_schema != node.output_schema)
                && let Some(n) = plan.node_mut(id)
            {
                n.output_schema = bn.output_schema;
                n.output_names = bn.output_names;
            }
            b_map
        }
        PlanOp::SharedCteScan { cte_id } => {
            if let Some(info) = cte_remaps.get(&cte_id).cloned() {
                if let Some(map) = info.map {
                    let mut kept: Vec<(usize, usize)> = map
                        .iter()
                        .enumerate()
                        .filter_map(|(old_i, new_opt)| new_opt.map(|new_i| (new_i, old_i)))
                        .collect();
                    kept.sort_unstable_by_key(|&(ni, _)| ni);
                    let new_schema = if info.def_schema.len() == kept.len() {
                        info.def_schema
                    } else {
                        kept.iter()
                            .filter_map(|&(_, oi)| node.output_schema.get(oi).cloned())
                            .collect()
                    };
                    let new_names = kept
                        .iter()
                        .enumerate()
                        .filter_map(|(pos, &(_, oi))| {
                            node.output_names
                                .get(oi)
                                .or_else(|| info.def_names.get(pos))
                                .cloned()
                        })
                        .collect();
                    if let Some(n) = plan.node_mut(id) {
                        n.output_schema = new_schema;
                        n.output_names = new_names;
                    }
                    Some(map)
                } else {
                    if !info.def_schema.is_empty()
                        && info.def_schema != node.output_schema
                        && let Some(n) = plan.node_mut(id)
                    {
                        n.output_schema = info.def_schema;
                    }
                    None
                }
            } else {
                None
            }
        }
        other => {
            other.for_each_child(|c| {
                let _ = apply_pruning(plan, c, live, remaps, cte_remaps, stats);
            });
            None
        }
    };
    remaps.insert(id, res.clone());
    res
}

fn mark_live(
    plan: &PlanArena,
    id: PlanId,
    needed: &BTreeSet<usize>,
    has_subquery: bool,
    out: &mut BTreeMap<PlanId, BTreeSet<usize>>,
    cte_live: &mut BTreeMap<u32, BTreeSet<usize>>,
) {
    let entry = out.entry(id).or_default();
    let before = entry.len();
    entry.extend(needed.iter().copied());
    if entry.len() == before && before > 0 {
        return;
    }
    let Some(node) = plan.node(id) else {
        return;
    };
    let all_cols = |c: PlanId| -> BTreeSet<usize> {
        (0..plan.node(c).map_or(0, |n| n.output_schema.len())).collect()
    };
    match &node.op {
        PlanOp::SharedCteScan { cte_id } => {
            cte_live
                .entry(*cte_id)
                .or_default()
                .extend(needed.iter().copied());
            return;
        }
        PlanOp::WithCte { cte_id, def, body } => {
            mark_live(plan, *body, needed, has_subquery, out, cte_live);
            let def_need = if has_subquery {
                all_cols(*def)
            } else {
                cte_live
                    .get(cte_id)
                    .cloned()
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| all_cols(*def))
            };
            mark_live(plan, *def, &def_need, has_subquery, out, cte_live);
            return;
        }
        _ => {}
    }
    let mut children = [PlanId(0); 2];
    let mut nc = 0usize;
    node.op.for_each_child(|c| {
        if nc < 2 {
            children[nc] = c;
            nc += 1;
        }
    });
    match child_demand(plan, &node.op, Some(needed), false) {
        ChildDemand::Unary(cn) if nc == 1 => {
            let need = cn.unwrap_or_else(|| all_cols(children[0]));
            mark_live(plan, children[0], &need, has_subquery, out, cte_live);
        }
        ChildDemand::Binary(ln, rn) if nc == 2 => {
            let l = ln.unwrap_or_else(|| all_cols(children[0]));
            let r = rn.unwrap_or_else(|| all_cols(children[1]));
            mark_live(plan, children[0], &l, has_subquery, out, cte_live);
            mark_live(plan, children[1], &r, has_subquery, out, cte_live);
        }
        _ => node
            .op
            .for_each_child(|c| mark_live(plan, c, &all_cols(c), has_subquery, out, cte_live)),
    }
}

fn is_identity_project(
    plan: &PlanArena,
    input: PlanId,
    exprs: &[ExprId],
    out_schema: &[LogicalType],
) -> bool {
    plan.node(input).is_some_and(|in_n| {
        exprs.len() == in_n.output_schema.len()
            && out_schema == in_n.output_schema.as_slice()
            && exprs
                .iter()
                .enumerate()
                .all(|(i, &e)| col_ref(plan.exprs(), e) == Some(i))
    })
}

fn can_fuse_projects(arena: &ExprArena, inner: &[ExprId], outer: &[ExprId]) -> bool {
    let mut counts = alloc::vec![0usize; inner.len()];
    let mut oob = false;
    for &e in outer {
        arena.visit_expr(e, &mut |_, n| {
            if let ExprNode::Col(ColId(c)) = n {
                if let Some(slot) = counts.get_mut(c as usize) {
                    *slot += 1;
                } else {
                    oob = true;
                }
            }
        });
    }
    !oob && inner.iter().enumerate().all(|(i, &ie)| {
        counts[i] == 1 || matches!(arena.node(ie), Some(ExprNode::Col(_) | ExprNode::Lit(_)))
    })
}

fn simplify_projects(plan: &mut PlanArena, id: PlanId) -> Result<PlanId, EngineError> {
    let Some(node) = plan.node(id).cloned() else {
        return Ok(id);
    };
    match node.op {
        PlanOp::Project { input, mut exprs } => {
            let mut cur_in = simplify_projects(plan, input)?;
            while let Some(in_n) = plan.node(cur_in).cloned() {
                if let PlanOp::Project {
                    input: grand_in,
                    exprs: inner_exprs,
                } = in_n.op
                    && can_fuse_projects(plan.exprs(), &inner_exprs, &exprs)
                {
                    for e in &mut exprs {
                        *e = plan.exprs_mut().rewrite_expr(*e, &mut |_, _, n| match n {
                            ExprNode::Col(ColId(c)) => inner_exprs.get(c as usize).copied(),
                            _ => None,
                        });
                    }
                    cur_in = grand_in;
                    continue;
                }
                break;
            }
            if is_identity_project(plan, cur_in, &exprs, &node.output_schema) {
                if let Some(in_n) = plan.node_mut(cur_in)
                    && !node.output_names.is_empty()
                    && node.output_names.len() == in_n.output_schema.len()
                    && !in_n.output_names.iter().any(|n| n == "_delim_match")
                {
                    in_n.output_names = node.output_names;
                }
                return Ok(cur_in);
            }
            if let Some(n) = plan.node_mut(id) {
                n.op = PlanOp::Project {
                    input: cur_in,
                    exprs,
                };
            }
            Ok(id)
        }
        PlanOp::HashAggregate { input, mut spec } => {
            let mut cur_in = simplify_projects(plan, input)?;
            if let Some(in_n) = plan.node(cur_in).cloned()
                && let PlanOp::Project {
                    input: grand_in,
                    exprs,
                } = in_n.op
                && let Some(map) = exprs
                    .iter()
                    .map(|&e| col_ref(plan.exprs(), e))
                    .collect::<Option<Vec<_>>>()
            {
                remap_agg_spec(&mut spec, |c| map[c]);
                cur_in = grand_in;
            }
            if let Some(n) = plan.node_mut(id) {
                n.op = PlanOp::HashAggregate {
                    input: cur_in,
                    spec,
                };
            }
            Ok(id)
        }
        other => map_node_children(plan, id, other, simplify_projects),
    }
}

fn is_scan_backed(plan: &PlanArena, mut id: PlanId) -> bool {
    loop {
        match plan.node(id).map(|n| &n.op) {
            Some(PlanOp::Scan { .. }) => return true,
            Some(PlanOp::Filter { input, .. } | PlanOp::Project { input, .. }) => id = *input,
            _ => return false,
        }
    }
}

fn has_selective_filter(plan: &PlanArena, mut id: PlanId) -> bool {
    loop {
        match plan.node(id).map(|n| &n.op) {
            Some(PlanOp::Filter { .. } | PlanOp::Limit { .. } | PlanOp::TopK { .. }) => {
                return true;
            }
            Some(PlanOp::Scan {
                pushed_predicates,
                limit,
                ..
            }) => return !pushed_predicates.is_empty() || limit.is_some(),
            Some(PlanOp::Project { input, .. }) => id = *input,
            _ => return false,
        }
    }
}

fn enable_cost_based_dynamic_filters(
    plan: &mut PlanArena,
    id: PlanId,
    cfg: &OptimizerConfig,
    stats: &mut OptStats,
) {
    let Some(node) = plan.node(id).cloned() else {
        return;
    };
    node.op
        .for_each_child(|c| enable_cost_based_dynamic_filters(plan, c, cfg, stats));
    if let PlanOp::HashJoin {
        left,
        right,
        mut spec,
    } = node.op
    {
        let eligible = matches!(spec.kind, JoinKind::Inner | JoinKind::Semi)
            && spec.asof.is_none()
            && spec.range.is_none()
            && !spec.left_keys.is_empty()
            && !spec.key_null_eq(0);
        let (left_est, right_est) = (
            estimate_cardinality(plan, left, cfg),
            estimate_cardinality(plan, right, cfg),
        );
        let enable =
            eligible && (right_est <= left_est * 0.60 || has_selective_filter(plan, right));
        let high_leverage = right_est > 0.0 && (left_est / right_est) >= 25.0;
        spec.dynamic_filter = DynamicFilterPushdown {
            enabled: enable,
            high_penalty_pushdown: enable && is_scan_backed(plan, left) && high_leverage,
        };
        if enable {
            stats.dynamic_filters_enabled += 1;
        }
        if let Some(n) = plan.node_mut(id) {
            n.op = PlanOp::HashJoin { left, right, spec };
        }
    }
}

fn can_transfer_join_pred(
    arena: &ExprArena,
    pred: ExprId,
    col_idx: usize,
    src_ty: Option<&LogicalType>,
    dst_ty: Option<&LogicalType>,
) -> bool {
    let (Some(st), Some(dt)) = (src_ty, dst_ty) else {
        return false;
    };
    let (st, dt) = (
        crate::engine::unwrap_dict_type(st),
        crate::engine::unwrap_dict_type(dt),
    );
    if st != dt || matches!(st, LogicalType::Variant) {
        return false;
    }
    let is_col = |id: ExprId| col_ref(arena, id) == Some(col_idx);
    let is_lit = |id: ExprId| matches!(arena.node(id), Some(ExprNode::Lit(_)));
    match arena.node(pred) {
        Some(ExprNode::Unary(UnaryOp::IsNotNull, a)) => is_col(a),
        Some(ExprNode::Binary(op, l, r)) if op.to_cmp_op().is_some() => {
            (is_col(l) && is_lit(r)) || (is_lit(l) && is_col(r))
        }
        Some(ExprNode::Between(a, lo, hi, _, _)) => is_col(a) && is_lit(lo) && is_lit(hi),
        Some(ExprNode::InList(a, start, n)) => {
            is_col(a) && arena.args(start, n).iter().all(|&id| is_lit(id))
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    fn make_join_plan(
        left_ty: LogicalType,
        right_ty: LogicalType,
        build_pred: impl FnOnce(&mut ExprArena) -> ExprId,
    ) -> (PlanArena, PlanId, PlanId) {
        let mut plan = PlanArena::new();
        let l = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("l")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![left_ty.clone()],
            vec![String::from("a")],
        );
        let r = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("r")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![right_ty.clone()],
            vec![String::from("b")],
        );
        let j = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: l,
                right: r,
                spec: JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            },
            vec![left_ty.clone(), right_ty.clone()],
            vec![String::from("a"), String::from("b")],
        );
        let pred = build_pred(plan.exprs_mut());
        let f = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: j,
                predicate: pred,
            },
            vec![left_ty, right_ty],
            vec![String::from("a"), String::from("b")],
        );
        plan.set_root(f);
        (plan, l, r)
    }

    #[test]
    fn join_predicate_transfer_guards_heterogeneous_and_cast_exprs() {
        // 1. Matching Int64 keys + direct comparison transfers to right scan.
        let (mut plan, _l, r) = make_join_plan(LogicalType::Int64, LogicalType::Int64, |a| {
            let c0 = a.col(ColId(0));
            let ten = a.lit_expr(ScalarValue::Int64(10));
            a.binary(BinaryOp::Gt, c0, ten)
        });
        let mut stats = OptStats::default();
        let cfg = OptimizerConfig {
            enable_join_reorder: false,
            ..OptimizerConfig::default()
        };
        run_relational_passes(&mut plan, &cfg, &mut stats).unwrap();
        let PlanOp::Scan {
            pushed_predicates, ..
        } = &plan.node(r).unwrap().op
        else {
            panic!("expected right scan");
        };
        assert_eq!(pushed_predicates.len(), 1);

        // 2. Heterogeneous Int64 vs Float64 keys must NOT transfer predicate across keys.
        let (mut het_plan, _l2, r2) =
            make_join_plan(LogicalType::Int64, LogicalType::Float64, |a| {
                let c0 = a.col(ColId(0));
                let ten = a.lit_expr(ScalarValue::Int64(10));
                a.binary(BinaryOp::Gt, c0, ten)
            });
        let mut stats2 = OptStats::default();
        run_relational_passes(&mut het_plan, &cfg, &mut stats2).unwrap();
        let PlanOp::Scan {
            pushed_predicates: rp2,
            ..
        } = &het_plan.node(r2).unwrap().op
        else {
            panic!("expected right scan");
        };
        assert!(rp2.is_empty());

        // 3. Float64 CAST predicate (sensitive to -0.0 vs +0.0) must NOT transfer to right side.
        let (mut f_plan, _l3, r3) =
            make_join_plan(LogicalType::Float64, LogicalType::Float64, |a| {
                let c0 = a.col(ColId(0));
                let cast = a.cast(c0, LogicalType::Utf8);
                let neg_zero = a.lit_expr(ScalarValue::Utf8(String::from("-0.0")));
                a.binary(BinaryOp::Eq, cast, neg_zero)
            });
        let mut stats3 = OptStats::default();
        run_relational_passes(&mut f_plan, &cfg, &mut stats3).unwrap();
        // Right child of HashJoin must still be bare Scan (no Filter pushed onto right).
        let root_node = f_plan.node(f_plan.root().unwrap()).unwrap();
        let PlanOp::HashJoin { right, .. } = root_node.op else {
            panic!("expected HashJoin root");
        };
        assert_eq!(right, r3);
        let PlanOp::Scan {
            pushed_predicates: rp3,
            ..
        } = &f_plan.node(r3).unwrap().op
        else {
            panic!("expected right scan");
        };
        assert!(rp3.is_empty());
    }

    #[test]
    fn count_star_prunes_scan_to_zero_columns() {
        let mut plan = PlanArena::new();
        let scan = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("events")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Float64],
            vec![String::from("id"), String::from("tag"), String::from("val")],
        );
        let agg = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashAggregate {
                input: scan,
                spec: AggregateSpec::new(Vec::new(), vec![AggOp::CountStar]),
            },
            vec![LogicalType::Int64],
            vec![String::from("cnt")],
        );
        plan.set_root(agg);

        let mut stats = OptStats::default();
        run_relational_passes(&mut plan, &OptimizerConfig::default(), &mut stats).unwrap();
        assert_eq!(stats.scans_pruned, 1);
        let PlanOp::Scan { projection, .. } = &plan.node(scan).unwrap().op else {
            panic!("expected scan");
        };
        assert_eq!(projection.as_deref(), Some(&[][..]));
        assert!(plan.node(scan).unwrap().output_schema.is_empty());
    }

    #[test]
    fn scan_limit_pushdown_and_table_stats_join_reorder() {
        use crate::model::columnar::{ColumnStats, IndexStats, TableStats};

        // 1. Limit(Project(Scan)) with offset=0 pushes limit into Scan and drops Limit.
        let mut p = PlanArena::new();
        let sc = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
            vec![String::from("a")],
        );
        let c0 = p.exprs_mut().col(ColId(0));
        let one = p.exprs_mut().lit_expr(ScalarValue::Int64(1));
        let add = p.exprs_mut().binary(BinaryOp::Add, c0, one);
        let pr = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: sc,
                exprs: vec![add],
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        let lim = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Limit {
                input: pr,
                limit: Some(5),
                offset: 0,
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        p.set_root(lim);
        let mut stats = OptStats::default();
        run_relational_passes(&mut p, &OptimizerConfig::default(), &mut stats).unwrap();
        assert_eq!(p.root(), Some(pr));
        assert!(matches!(
            p.node(sc).unwrap().op,
            PlanOp::Scan { limit: Some(5), .. }
        ));

        // 2. Limit(Scan) with offset > 0 pushes cap = offset + limit and preserves Limit.
        let mut p2 = PlanArena::new();
        let sc2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
            vec![String::from("a")],
        );
        let lim2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Limit {
                input: sc2,
                limit: Some(5),
                offset: 10,
            },
            vec![LogicalType::Int64],
            vec![String::from("a")],
        );
        p2.set_root(lim2);
        run_relational_passes(&mut p2, &OptimizerConfig::default(), &mut stats).unwrap();
        assert_eq!(p2.root(), Some(lim2));
        assert!(matches!(
            p2.node(sc2).unwrap().op,
            PlanOp::Scan {
                limit: Some(15),
                ..
            }
        ));

        // 3. TableStats drives join reorder (swaps small-left / large-right).
        let (mut jp, _l, _r) = make_join_plan(LogicalType::Int64, LogicalType::Int64, |a| {
            a.lit_expr(ScalarValue::Bool(true))
        });
        let mut cfg = OptimizerConfig::default();
        cfg.table_stats.insert(
            String::from("l"),
            TableStats {
                row_count: 100,
                columns: vec![ColumnStats {
                    ndv: Some(50),
                    null_count: Some(0),
                    min: Some(ScalarValue::Int64(1)),
                    max: Some(ScalarValue::Int64(100)),
                }],
                sorted_prefix: vec![0],
                indexes: vec![IndexStats {
                    name: String::from("pk_l"),
                    cols: vec![0],
                    unique: true,
                }],
            },
        );
        cfg.table_stats.insert(
            String::from("r"),
            TableStats {
                row_count: 100_000,
                ..TableStats::default()
            },
        );
        let mut jstats = OptStats::default();
        run_relational_passes(&mut jp, &cfg, &mut jstats).unwrap();
        assert_eq!(jstats.joins_reordered, 1);
    }

    #[test]
    fn dphyp_reorders_multiway_chain_and_greedy_large_graph() {
        let mut plan = PlanArena::new();
        let make_scan = |p: &mut PlanArena, name: &str| {
            p.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: ScanSourceId::Named(String::from(name)),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec![alloc::format!("{name}_k1"), alloc::format!("{name}_k2")],
            )
        };
        let a = make_scan(&mut plan, "a");
        let b = make_scan(&mut plan, "b");
        let c = make_scan(&mut plan, "c");
        // Original left-deep chain: (A ⋈ B) ⋈ C where A=1_000_000, B=10_000, C=10.
        let ab = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: a,
                right: b,
                spec: JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            },
            vec![LogicalType::Int64; 4],
            vec![
                String::from("a_k1"),
                String::from("a_k2"),
                String::from("b_k1"),
                String::from("b_k2"),
            ],
        );
        let abc = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: ab,
                right: c,
                spec: JoinSpec::new(JoinKind::Inner, vec![3], vec![0]),
            },
            vec![LogicalType::Int64; 6],
            vec![
                String::from("a_k1"),
                String::from("a_k2"),
                String::from("b_k1"),
                String::from("b_k2"),
                String::from("c_k1"),
                String::from("c_k2"),
            ],
        );
        plan.set_root(abc);

        let mut cfg = OptimizerConfig::default();
        cfg.source_row_estimates
            .insert(String::from("a"), 1_000_000);
        cfg.source_row_estimates.insert(String::from("b"), 10_000);
        cfg.source_row_estimates.insert(String::from("c"), 10);

        let mut stats = OptStats::default();
        run_relational_passes(&mut plan, &cfg, &mut stats).unwrap();
        assert_eq!(stats.joins_reordered, 1);

        // Root (or inner join under column-reordering Project) should join B with C first
        // and use A as probe side against the tiny (B ⋈ C) build side!
        let root_id = plan.root().unwrap();
        let top_join = match &plan.node(root_id).unwrap().op {
            PlanOp::Project { input, .. } => *input,
            _ => root_id,
        };
        let PlanOp::HashJoin { left, right, .. } = plan.node(top_join).unwrap().op else {
            panic!("expected top HashJoin");
        };
        assert_eq!(left, a);
        assert!(matches!(
            plan.node(right).unwrap().op,
            PlanOp::HashJoin { .. }
        ));

        // Large 14-relation chain triggers connected greedy fallback (> DPHYP_MAX_RELS).
        let n_large = 14usize;
        let mut lp = PlanArena::new();
        let mut lcfg = OptimizerConfig::default();
        let mut cur = make_scan(&mut lp, "t0");
        lcfg.source_row_estimates
            .insert(String::from("t0"), 1_000_000);
        for i in 1..n_large {
            let name = alloc::format!("t{i}");
            let sc = make_scan(&mut lp, &name);
            let rows = if i == n_large - 1 {
                5
            } else {
                (n_large - i) * 5_000
            };
            lcfg.source_row_estimates.insert(name, rows);
            let prev_len = lp.node(cur).unwrap().output_schema.len();
            let mut s = lp.node(cur).unwrap().output_schema.clone();
            s.extend(vec![LogicalType::Int64; 2]);
            let mut nm = lp.node(cur).unwrap().output_names.clone();
            nm.extend(lp.node(sc).unwrap().output_names.clone());
            cur = lp.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::HashJoin {
                    left: cur,
                    right: sc,
                    spec: JoinSpec::new(JoinKind::Inner, vec![prev_len - 1], vec![0]),
                },
                s,
                nm,
            );
        }
        lp.set_root(cur);
        let mut lstats = OptStats::default();
        run_relational_passes(&mut lp, &lcfg, &mut lstats).unwrap();
        assert_eq!(lstats.joins_reordered, 1);
        assert_eq!(
            lp.node(lp.root().unwrap()).unwrap().output_schema.len(),
            n_large * 2
        );
    }

    #[test]
    fn pushdown_through_window_union_distinct_and_sort() {
        use crate::ir::{SortKey, WindowFrame, WindowSpec};

        // 1. Window: partition_by predicate pushes into Scan; non-partition predicate stays above.
        let mut pw = PlanArena::new();
        let sc = pw.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("emp")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("dept"), String::from("sal")],
        );
        let win = pw.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Window {
                input: sc,
                spec: WindowSpec::new(
                    vec![0],
                    vec![SortKey::desc(1)],
                    WindowFrame::default(),
                    vec![WindowOp::RowNumber],
                ),
            },
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            vec![
                String::from("dept"),
                String::from("sal"),
                String::from("rn"),
            ],
        );
        let c_dept = pw.exprs_mut().col(ColId(0));
        let c_sal = pw.exprs_mut().col(ColId(1));
        let l5 = pw.exprs_mut().lit_expr(ScalarValue::Int64(5));
        let l100 = pw.exprs_mut().lit_expr(ScalarValue::Int64(100));
        let p_dept = pw.exprs_mut().binary(BinaryOp::Eq, c_dept, l5);
        let p_sal = pw.exprs_mut().binary(BinaryOp::Gt, c_sal, l100);
        let both = pw.exprs_mut().binary(BinaryOp::And, p_dept, p_sal);
        let flt = pw.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: win,
                predicate: both,
            },
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            vec![
                String::from("dept"),
                String::from("sal"),
                String::from("rn"),
            ],
        );
        pw.set_root(flt);
        let mut stw = OptStats::default();
        run_relational_passes(&mut pw, &OptimizerConfig::default(), &mut stw).unwrap();
        let PlanOp::Scan {
            pushed_predicates, ..
        } = &pw.node(sc).unwrap().op
        else {
            panic!("expected scan");
        };
        assert_eq!(pushed_predicates.len(), 1);
        assert_eq!(pushed_predicates[0].col, 0);
        // Non-partition `sal > 100` must remain above `Window`.
        assert!(matches!(
            pw.node(pw.root().unwrap()).unwrap().op,
            PlanOp::Filter { .. }
        ));

        // 2. Union: predicate pushes into both branches.
        let mut pu = PlanArena::new();
        let s1 = pu.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("u1")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        let s2 = pu.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("u2")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        let un = pu.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::SetOp {
                kind: SetOpKind::Union,
                left: s1,
                right: s2,
                all: true,
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        let cx = pu.exprs_mut().col(ColId(0));
        let l10 = pu.exprs_mut().lit_expr(ScalarValue::Int64(10));
        let px = pu.exprs_mut().binary(BinaryOp::Gt, cx, l10);
        let fu = pu.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: un,
                predicate: px,
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        pu.set_root(fu);
        let mut stu = OptStats::default();
        run_relational_passes(&mut pu, &OptimizerConfig::default(), &mut stu).unwrap();
        assert!(matches!(
            pu.node(pu.root().unwrap()).unwrap().op,
            PlanOp::SetOp { .. }
        ));
        for sid in [s1, s2] {
            let PlanOp::Scan {
                pushed_predicates, ..
            } = &pu.node(sid).unwrap().op
            else {
                panic!("expected scan");
            };
            assert_eq!(pushed_predicates.len(), 1);
        }

        // 3. Distinct + Sort: predicate pushes all the way into Scan.
        let mut pds = PlanArena::new();
        let sds = pds.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("ds")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("k"), String::from("v")],
        );
        let dist = pds.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Distinct {
                input: sds,
                on_cols: Vec::new(),
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("k"), String::from("v")],
        );
        let srt = pds.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Sort {
                input: dist,
                keys: vec![SortKey::asc(0)],
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("k"), String::from("v")],
        );
        let ck = pds.exprs_mut().col(ColId(0));
        let l7 = pds.exprs_mut().lit_expr(ScalarValue::Int64(7));
        let pk = pds.exprs_mut().binary(BinaryOp::Ge, ck, l7);
        let fds = pds.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: srt,
                predicate: pk,
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("k"), String::from("v")],
        );
        pds.set_root(fds);
        let mut stds = OptStats::default();
        run_relational_passes(&mut pds, &OptimizerConfig::default(), &mut stds).unwrap();
        assert!(matches!(
            pds.node(pds.root().unwrap()).unwrap().op,
            PlanOp::Sort { .. }
        ));
        let PlanOp::Scan {
            pushed_predicates, ..
        } = &pds.node(sds).unwrap().op
        else {
            panic!("expected scan");
        };
        assert_eq!(pushed_predicates.len(), 1);
    }

    #[test]
    fn top_n_window_elim_handles_payloads_distinct_on_and_refuses_rank() {
        use crate::ir::{SortKey, WindowFrame, WindowSpec};

        // 1. Unpartitioned ROW_NUMBER() <= 5 with payload columns and dead `rn` drops Window completely.
        let mut p1 = PlanArena::new();
        let sc1 = p1.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Float64],
            vec![
                String::from("k"),
                String::from("name"),
                String::from("score"),
            ],
        );
        let w1 = p1.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Window {
                input: sc1,
                spec: WindowSpec::new(
                    Vec::new(),
                    vec![SortKey::desc(2)],
                    WindowFrame::default(),
                    vec![WindowOp::RowNumber],
                ),
            },
            vec![
                LogicalType::Int64,
                LogicalType::Utf8,
                LogicalType::Float64,
                LogicalType::Int64,
            ],
            vec![
                String::from("k"),
                String::from("name"),
                String::from("score"),
                String::from("rn"),
            ],
        );
        let rn = p1.exprs_mut().col(ColId(3));
        let five = p1.exprs_mut().lit_expr(ScalarValue::Int64(5));
        let pred = p1.exprs_mut().binary(BinaryOp::Le, rn, five);
        let f1 = p1.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: w1,
                predicate: pred,
            },
            vec![
                LogicalType::Int64,
                LogicalType::Utf8,
                LogicalType::Float64,
                LogicalType::Int64,
            ],
            vec![
                String::from("k"),
                String::from("name"),
                String::from("score"),
                String::from("rn"),
            ],
        );
        let e0 = p1.exprs_mut().col(ColId(0));
        let e1 = p1.exprs_mut().col(ColId(1));
        let e2 = p1.exprs_mut().col(ColId(2));
        let pr1 = p1.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: f1,
                exprs: vec![e0, e1, e2],
            },
            vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Float64],
            vec![
                String::from("k"),
                String::from("name"),
                String::from("score"),
            ],
        );
        p1.set_root(pr1);
        let mut st1 = OptStats::default();
        run_relational_passes(&mut p1, &OptimizerConfig::default(), &mut st1).unwrap();
        assert_eq!(st1.top_n_windows_eliminated, 1);
        // Window node is completely eliminated: root is TopK directly (identity Project simplified).
        assert!(matches!(
            p1.node(p1.root().unwrap()).unwrap().op,
            PlanOp::TopK { limit: 5, .. }
        ));

        // 2. DISTINCT ON (k) with multi-key ORDER BY (k, o1 DESC, o2 ASC) selecting (k, o1)
        //    lowers directly to HashAggregate.
        let mut p2 = PlanArena::new();
        let sc2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t2")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            vec![String::from("k"), String::from("o1"), String::from("o2")],
        );
        let w2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Window {
                input: sc2,
                spec: WindowSpec::new(
                    vec![0],
                    vec![SortKey::asc(0), SortKey::desc(1), SortKey::asc(2)],
                    WindowFrame::default(),
                    vec![WindowOp::RowNumber],
                ),
            },
            vec![LogicalType::Int64; 4],
            vec![
                String::from("k"),
                String::from("o1"),
                String::from("o2"),
                String::from("rn"),
            ],
        );
        let rn2 = p2.exprs_mut().col(ColId(3));
        let one2 = p2.exprs_mut().lit_expr(ScalarValue::Int64(1));
        let eq2 = p2.exprs_mut().binary(BinaryOp::Eq, rn2, one2);
        let f2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: w2,
                predicate: eq2,
            },
            vec![LogicalType::Int64; 4],
            vec![
                String::from("k"),
                String::from("o1"),
                String::from("o2"),
                String::from("rn"),
            ],
        );
        let c0 = p2.exprs_mut().col(ColId(0));
        let c1 = p2.exprs_mut().col(ColId(1));
        let pr2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: f2,
                exprs: vec![c0, c1],
            },
            vec![LogicalType::Int64; 2],
            vec![String::from("k"), String::from("o1")],
        );
        p2.set_root(pr2);
        let mut st2 = OptStats::default();
        run_relational_passes(&mut p2, &OptimizerConfig::default(), &mut st2).unwrap();
        assert_eq!(st2.top_n_windows_eliminated, 1);
        assert!(matches!(
            p2.node(p2.root().unwrap()).unwrap().op,
            PlanOp::HashAggregate { .. }
        ));

        // 3. RANK() <= 5 and DENSE_RANK() <= 5 MUST NOT be rewritten (ties change row count!).
        for op in [WindowOp::Rank, WindowOp::DenseRank] {
            let mut pr = PlanArena::new();
            let scr = pr.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: ScanSourceId::Named(String::from("tr")),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64],
                vec![String::from("x")],
            );
            let wr = pr.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Window {
                    input: scr,
                    spec: WindowSpec::new(
                        Vec::new(),
                        vec![SortKey::desc(0)],
                        WindowFrame::default(),
                        vec![op],
                    ),
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec![String::from("x"), String::from("rk")],
            );
            let rk = pr.exprs_mut().col(ColId(1));
            let five_r = pr.exprs_mut().lit_expr(ScalarValue::Int64(5));
            let pred_r = pr.exprs_mut().binary(BinaryOp::Le, rk, five_r);
            let fr = pr.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Filter {
                    input: wr,
                    predicate: pred_r,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec![String::from("x"), String::from("rk")],
            );
            pr.set_root(fr);
            let mut strk = OptStats::default();
            run_relational_passes(&mut pr, &OptimizerConfig::default(), &mut strk).unwrap();
            assert_eq!(strk.top_n_windows_eliminated, 0);
        }
    }

    #[test]
    fn dynamic_and_wide_pivot_push_streaming_preagg_and_prune_scan_cols() {
        // 1. Dynamic PIVOT with SUM pushes HashAggregate(group_by=[cat, part], aggs=[SUM(val)])
        //    and prunes unused scan columns (ts, tag).
        let mut p = PlanArena::new();
        let scan = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("events")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![
                LogicalType::Int64,
                LogicalType::Int64,
                LogicalType::Utf8,
                LogicalType::Int64,
                LogicalType::Float64,
            ],
            vec![
                String::from("ts"),
                String::from("cat"),
                String::from("tag"),
                String::from("part"),
                String::from("val"),
            ],
        );
        let piv = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Pivot {
                input: scan,
                on_col: 3,
                in_values: Vec::new(),
                group_by: vec![1],
                aggs: vec![(AggOp::Sum(4), String::from("sum"))],
                dynamic: true,
            },
            vec![LogicalType::Int64],
            vec![String::from("cat")],
        );
        p.set_root(piv);
        let mut st = OptStats::default();
        run_relational_passes(&mut p, &OptimizerConfig::default(), &mut st).unwrap();
        assert_eq!(st.scans_pruned, 1);
        let root_node = p.node(p.root().unwrap()).unwrap();
        let PlanOp::Pivot {
            input: agg_id,
            on_col,
            group_by,
            aggs,
            ..
        } = &root_node.op
        else {
            panic!("expected Pivot root");
        };
        assert_eq!(*group_by, vec![0]);
        assert_eq!(*on_col, 1);
        assert_eq!(aggs.len(), 1);
        assert!(matches!(aggs[0].0, AggOp::Sum(2)));
        let PlanOp::HashAggregate {
            input: sc_id, spec, ..
        } = &p.node(*agg_id).unwrap().op
        else {
            panic!("expected pushed HashAggregate below Pivot");
        };
        assert_eq!(spec.group_by.len(), 2);
        let PlanOp::Scan {
            projection: Some(proj),
            ..
        } = &p.node(*sc_id).unwrap().op
        else {
            panic!("expected pruned Scan below HashAggregate");
        };
        assert_eq!(proj, &vec![1, 3, 4]);

        // 2. Dynamic PIVOT with COUNT(*) cannot coalesce unknown dynamic columns, so it stays
        //    PlanOp::Pivot directly over Scan while still pruning unused Scan columns.
        let mut p2 = PlanArena::new();
        let sc2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("events")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![
                LogicalType::Int64,
                LogicalType::Int64,
                LogicalType::Utf8,
                LogicalType::Int64,
            ],
            vec![
                String::from("ts"),
                String::from("cat"),
                String::from("tag"),
                String::from("part"),
            ],
        );
        let piv2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Pivot {
                input: sc2,
                on_col: 3,
                in_values: Vec::new(),
                group_by: vec![1],
                aggs: vec![(AggOp::CountStar, String::from("cnt"))],
                dynamic: true,
            },
            vec![LogicalType::Int64],
            vec![String::from("cat")],
        );
        p2.set_root(piv2);
        let mut st2 = OptStats::default();
        run_relational_passes(&mut p2, &OptimizerConfig::default(), &mut st2).unwrap();
        assert_eq!(st2.scans_pruned, 1);
        let PlanOp::Scan {
            projection: Some(proj2),
            ..
        } = &p2.node(sc2).unwrap().op
        else {
            panic!("expected pruned Scan under dynamic COUNT(*) Pivot");
        };
        assert_eq!(proj2, &vec![1, 3]);

        // 3. Programmatic static wide COUNT(*) Pivot with empty out_names skips the Project
        //    coalesce wrapper so exec_dynamic_pivot derives column names; named Pivot wraps cleanly.
        let mut p3 = PlanArena::new();
        let sc3 = p3.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("events")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("cat"), String::from("part")],
        );
        let in_vals: Vec<ScalarValue> = (0..3).map(ScalarValue::Int64).collect();
        let piv3 = p3.add_node(
            EvalDialect::Sql3vl,
            PlanOp::Pivot {
                input: sc3,
                on_col: 1,
                in_values: in_vals.clone(),
                group_by: vec![0],
                aggs: vec![(AggOp::CountStar, String::from("cnt"))],
                dynamic: true,
            },
            vec![LogicalType::Int64; 4],
        );
        p3.set_root(piv3);
        run_relational_passes(
            &mut p3,
            &OptimizerConfig {
                pivot_static_limit: 1,
                ..OptimizerConfig::default()
            },
            &mut OptStats::default(),
        )
        .unwrap();
        assert!(matches!(
            p3.node(p3.root().unwrap()).unwrap().op,
            PlanOp::Pivot { .. }
        ));

        let mut p4 = PlanArena::new();
        let sc4 = p4.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("events")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("cat"), String::from("part")],
        );
        let expected_names = vec![
            String::from("cat"),
            String::from("0"),
            String::from("1"),
            String::from("2"),
        ];
        let piv4 = p4.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Pivot {
                input: sc4,
                on_col: 1,
                in_values: in_vals,
                group_by: vec![0],
                aggs: vec![(AggOp::CountStar, String::from("cnt"))],
                dynamic: true,
            },
            vec![LogicalType::Int64; 4],
            expected_names.clone(),
        );
        p4.set_root(piv4);
        run_relational_passes(
            &mut p4,
            &OptimizerConfig {
                pivot_static_limit: 1,
                ..OptimizerConfig::default()
            },
            &mut OptStats::default(),
        )
        .unwrap();
        let r4 = p4.node(p4.root().unwrap()).unwrap();
        assert!(matches!(r4.op, PlanOp::Project { .. }));
        assert_eq!(r4.output_names, expected_names);
    }

    #[test]
    fn greedy_join_solver_scales_to_512_relations_and_typecheck_is_linear() {
        let n = if cfg!(miri) { 32 } else { 512 };
        let leaves: Vec<JoinGraphLeaf> = (0..n)
            .map(|i| JoinGraphLeaf {
                plan_id: PlanId(i as u32),
                n_cols: 2,
                card: ((i % 7) + 1) as f64 * 100.0,
                base_card: 1000.0,
                col_ndvs: vec![Some(500.0), Some(500.0)],
            })
            .collect();
        let edges: Vec<JoinGraphEdge> = (0..n - 1)
            .map(|i| JoinGraphEdge {
                a_rel: i,
                a_col: 1,
                b_rel: i + 1,
                b_col: 0,
                null_eq: false,
            })
            .collect();
        let (tree, cost) = solve_connected_greedy(&leaves, &edges).expect("greedy plan");
        assert!(cost.is_finite() && cost > 0.0);
        let (all, _, eval_cost) = eval_tree_cost(&tree, &leaves, &edges);
        assert_eq!(all.len(), n);
        assert!((cost - eval_cost).abs() <= cost * 1e-9 + 1e-6);

        // Verify O(N) typecheck_plan on an 800-deep fused arithmetic expression tree.
        let depth = if cfg!(miri) { 64 } else { 800 };
        let mut p = PlanArena::new();
        let sc = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
            vec![String::from("a")],
        );
        let mut expr = p.exprs_mut().col(ColId(0));
        let one = p.exprs_mut().lit_expr(ScalarValue::Int64(1));
        for _ in 0..depth {
            expr = p.exprs_mut().binary(BinaryOp::Add, expr, one);
        }
        let proj = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: sc,
                exprs: vec![expr],
            },
            vec![LogicalType::Int64],
            vec![String::from("a")],
        );
        p.set_root(proj);
        super::super::typecheck_plan(&mut p);
        assert_eq!(
            p.exprs().expr_type(expr).map(|t| &t.ty),
            Some(&LogicalType::Int64)
        );
    }

    #[test]
    fn dead_project_slots_replaced_with_null_when_join_prunes_outputs() {
        let mut p = PlanArena::new();
        let sa = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("a")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Utf8, LogicalType::Int64],
            vec![String::from("k"), String::from("x")],
        );
        let sb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("b")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Utf8],
            vec![String::from("k")],
        );
        let join = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: sa,
                right: sb,
                spec: JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
            },
            vec![LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("ak"), String::from("x"), String::from("bk")],
        );
        // Inner project keeps `x` (col 1) and computes a dead fallible expression on `bk` (col 2).
        let x_col = p.exprs_mut().col(ColId(1));
        let bk_col = p.exprs_mut().col(ColId(2));
        let is_null = p.exprs_mut().unary(UnaryOp::IsNull, bk_col);
        let one = p.exprs_mut().lit_expr(ScalarValue::Int64(1));
        let zero = p.exprs_mut().lit_expr(ScalarValue::Int64(0));
        let div_zero = p.exprs_mut().binary(BinaryOp::Div, one, zero);
        let guard = p.exprs_mut().case_expr(&[(is_null, div_zero)], Some(one));
        let inner_proj = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: join,
                exprs: vec![x_col, guard],
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("x"), String::from("guard")],
        );
        let lim = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Limit {
                input: inner_proj,
                offset: 0,
                limit: Some(10),
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("x"), String::from("guard")],
        );
        let out_x = p.exprs_mut().col(ColId(0));
        let outer_proj = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: lim,
                exprs: vec![out_x],
            },
            vec![LogicalType::Int64],
            vec![String::from("x")],
        );
        p.set_root(outer_proj);

        let mut stats = OptStats::default();
        prune_unused_scan_columns(&mut p, outer_proj, &mut stats);

        // Both scans had all columns needed (keys + x), so HashJoin pruned outputs in-place
        // without changing scan schemas; InnerProject MUST still replace dead slot 1 with Null
        // and ancestor Limit MUST refresh its output_schema to stay synchronized.
        let inner = p.node(inner_proj).unwrap();
        let PlanOp::Project { exprs, .. } = &inner.op else {
            panic!("expected Project");
        };
        assert_eq!(inner.output_schema[1], LogicalType::Null);
        assert_eq!(p.node(lim).unwrap().output_schema[1], LogicalType::Null);
        assert!(matches!(
            p.exprs().node(exprs[1]),
            Some(ExprNode::Lit(lid)) if p.exprs().lit(lid) == Some(&ScalarValue::Null)
        ));
        let jn = p.node(join).unwrap();
        let PlanOp::HashJoin { spec, .. } = &jn.op else {
            panic!("expected HashJoin");
        };
        assert_eq!(spec.left_output_live.as_deref(), Some(&[false, true][..]));
        assert_eq!(spec.right_output_live.as_deref(), Some(&[false][..]));
    }

    #[test]
    fn eliminate_redundant_sorts_guards() {
        use crate::ir::SortKey;
        use crate::model::columnar::{ColumnStats, IndexStats, ScanPredicate, TableStats};

        let make_cfg = |null_count: Option<u64>, with_sec_idx: bool| {
            let mut cfg = OptimizerConfig::default();
            cfg.table_stats.insert(
                String::from("t"),
                TableStats {
                    row_count: 100,
                    columns: vec![
                        ColumnStats {
                            null_count,
                            ..ColumnStats::default()
                        },
                        ColumnStats::default(),
                    ],
                    sorted_prefix: vec![0],
                    indexes: if with_sec_idx {
                        vec![IndexStats {
                            name: String::from("idx_b"),
                            cols: vec![1],
                            unique: false,
                        }]
                    } else {
                        Vec::new()
                    },
                },
            );
            cfg
        };
        let run =
            |preds: Vec<ScanPredicate>, sort_key: SortKey, is_topk: bool, cfg: &OptimizerConfig| {
                let mut p = PlanArena::new();
                let sc = p.add_named_node(
                    EvalDialect::Sql3vl,
                    PlanOp::Scan {
                        source: ScanSourceId::Named(String::from("t")),
                        projection: None,
                        pushed_predicates: preds,
                        limit: None,
                    },
                    vec![LogicalType::Int64, LogicalType::Int64],
                    vec![String::from("a"), String::from("b")],
                );
                let op = if is_topk {
                    PlanOp::TopK {
                        input: sc,
                        keys: vec![sort_key],
                        limit: 5,
                    }
                } else {
                    PlanOp::Sort {
                        input: sc,
                        keys: vec![sort_key],
                    }
                };
                let root = p.add_named_node(
                    EvalDialect::Sql3vl,
                    op,
                    vec![LogicalType::Int64, LogicalType::Int64],
                    vec![String::from("a"), String::from("b")],
                );
                p.set_root(root);
                let mut changed = false;
                let nr = eliminate_redundant_sorts(&mut p, root, cfg, &mut changed);
                p.set_root(nr);
                (p, changed)
            };

        // 1. `WHERE pk_col = a AND sec_col = b ORDER BY pk_col` must KEEP Sort.
        let cfg_sec = make_cfg(Some(0), true);
        let (_, c1) = run(
            vec![
                ScanPredicate {
                    col: 0,
                    op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(1)),
                },
                ScanPredicate {
                    col: 1,
                    op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(2)),
                },
            ],
            SortKey::asc(0),
            false,
            &cfg_sec,
        );
        assert!(!c1);

        // 2. `WHERE pk_col IN (...) ORDER BY pk_col` must KEEP Sort.
        let cfg_plain = make_cfg(Some(0), false);
        let (_, c2) = run(
            vec![ScanPredicate {
                col: 0,
                op: PredicateOp::InList(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
            }],
            SortKey::asc(0),
            false,
            &cfg_plain,
        );
        assert!(!c2);

        // 3. Nullable PK with `NULLS LAST` must KEEP Sort; `NULLS FIRST` may eliminate.
        let cfg_null = make_cfg(None, false);
        let (_, c3_last) = run(Vec::new(), SortKey::asc(0), false, &cfg_null);
        assert!(!c3_last);
        let mut nf = SortKey::asc(0);
        nf.nulls_first = true;
        let (_, c3_first) = run(Vec::new(), nf, false, &cfg_null);
        assert!(c3_first);

        // 4. `TopK -> Limit` followed by `pushdown_scan_limits` pushes limit cleanly.
        let (mut p4, c4) = run(Vec::new(), SortKey::asc(0), true, &cfg_plain);
        assert!(c4);
        assert!(matches!(
            p4.node(p4.root().unwrap()).unwrap().op,
            PlanOp::Limit {
                limit: Some(5),
                offset: 0,
                ..
            }
        ));
        let r4 = p4.root().unwrap();
        let nr4 = pushdown_scan_limits(&mut p4, r4);
        p4.set_root(nr4);
        assert!(matches!(
            p4.node(PlanId(0)).unwrap().op,
            PlanOp::Scan { limit: Some(5), .. }
        ));
    }

    #[test]
    fn pushdown_respects_filter_dialect_shared_scan_and_join_key_types() {
        // 1. Filter dialect mismatch (`Sql3vl` over `Jq2vl`) must NOT be merged into one Filter.
        let mut p1 = PlanArena::new();
        let sc = p1.add_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: crate::ir::ScanSourceId::Named("t".into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
        );
        let c0 = p1.exprs_mut().col(ColId(0));
        let l1 = p1.exprs_mut().lit_expr(ScalarValue::Int64(1));
        let p_jq = p1.exprs_mut().binary(BinaryOp::Eq, c0, l1);
        let f_jq = p1.add_node(
            EvalDialect::Jq2vl,
            PlanOp::Filter {
                input: sc,
                predicate: p_jq,
            },
            vec![LogicalType::Int64],
        );
        let l2 = p1.exprs_mut().lit_expr(ScalarValue::Int64(2));
        let p_sql = p1.exprs_mut().binary(BinaryOp::Lt, c0, l2);
        let f_sql = p1.add_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: f_jq,
                predicate: p_sql,
            },
            vec![LogicalType::Int64],
        );
        p1.set_root(f_sql);
        let mut st = OptStats::default();
        let refs = count_plan_refs(&p1, f_sql);
        let r = pushdown_predicates_and_transfer(&mut p1, f_sql, &refs, &mut st).unwrap();
        let n = p1.node(r).unwrap();
        assert_eq!(n.dialect, EvalDialect::Sql3vl);
        assert!(matches!(n.op, PlanOp::Filter { .. }));

        // 2. Shared `Scan` (`refs > 1`) must NOT be mutated in-place by one branch's filter.
        let mut p2 = PlanArena::new();
        let sc2 = p2.add_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: crate::ir::ScanSourceId::Named("shared".into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64],
        );
        let c0 = p2.exprs_mut().col(ColId(0));
        let l5 = p2.exprs_mut().lit_expr(ScalarValue::Int64(5));
        let pred = p2.exprs_mut().binary(BinaryOp::Eq, c0, l5);
        let f_branch = p2.add_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: sc2,
                predicate: pred,
            },
            vec![LogicalType::Int64],
        );
        let u = p2.add_node(
            EvalDialect::Sql3vl,
            PlanOp::SetOp {
                kind: SetOpKind::Union,
                left: f_branch,
                right: sc2,
                all: true,
            },
            vec![LogicalType::Int64],
        );
        p2.set_root(u);
        let refs2 = count_plan_refs(&p2, u);
        let _ = pushdown_predicates_and_transfer(&mut p2, u, &refs2, &mut st).unwrap();
        let PlanOp::Scan {
            pushed_predicates, ..
        } = &p2.node(sc2).unwrap().op
        else {
            panic!("expected Scan");
        };
        assert!(
            pushed_predicates.is_empty(),
            "shared Scan must not be mutated in-place"
        );

        // 3. `push_join_conjuncts` declines incompatible key types (`Int64 = Utf8`).
        let (mut p3, _, _) = make_join_plan(LogicalType::Int64, LogicalType::Utf8, |e| {
            let l = e.col(ColId(0));
            let r = e.col(ColId(1));
            e.binary(BinaryOp::Eq, l, r)
        });
        let root3 = p3.root().unwrap();
        let refs3 = count_plan_refs(&p3, root3);
        let _ = pushdown_predicates_and_transfer(&mut p3, root3, &refs3, &mut st).unwrap();
        let PlanOp::HashJoin { spec, .. } = &p3.node(PlanId(2)).unwrap().op else {
            panic!("expected HashJoin");
        };
        assert_eq!(
            spec.left_keys.len(),
            1,
            "incompatible Int64 = Utf8 must not be added to join keys"
        );
    }
}
