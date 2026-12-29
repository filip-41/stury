//! Unified preorder-tape navigation evaluator dispatching fast paths to the 4 linear-guaranteed
//! automata, `DedupDocOrder` vs `PreserveList`, and RFC 9535 §2.7 normalized path tracking.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use regex_automata::nfa::thompson::pikevm::{self, PikeVM};

use crate::ir::nav::{
    HasScope, NavAxis, NavCmpOp, NavDialect, NavOp, NavPlan, NavPred, NavResultOrder, NodeTest,
    XPathFunc,
};
use crate::model::{NodeKind, NodeRole, hash_name16};

use super::automata::{
    BLOOM_CLASS, BLOOM_ID, BLOOM_TAG, MAX_BITPAR_STEPS, MAX_INTERVAL_STEPS, bloom_bit,
    eval_ancestor_bloom_dfs, eval_bit_parallel_chain, eval_interval_descendant_chain,
    eval_relative_has_fold, eval_staircase_axis,
};
use super::index::{TapeBitSet, TapeIndex, decode_node_str, is_vns, push_normalized_key};
use super::iregexp::{IRegexp, IRegexpScratch};
use super::pred::{
    XPathVal, eval_css_pred_single, eval_inline_step_pred, eval_json_pred, eval_xpath_expr,
    eval_xpath_pred, is_inline_step_pred, json_array_nth, match_json_key, matches_node_test,
};
use super::{NavError, NavOptions, NavResult, NavValue};

pub(crate) struct EvalCtx<'a, 'b, 'src> {
    pub(crate) idx: &'a TapeIndex<'a, 'src>,
    pub(crate) steps: usize,
    pub(crate) max_steps: usize,
    pub(crate) html_mode: bool,
    pub(crate) quirks_mode: bool,
    pub(crate) has_cache: Vec<(HasScope, *const NavPlan, TapeBitSet)>,
    pub(crate) iregexp_cache: BTreeMap<String, Option<IRegexp>>,
    pub(crate) iregexp_scratch: IRegexpScratch,
    pub(crate) css_regex_cache: Vec<(String, u8, Option<PikeVM>)>,
    pub(crate) css_regex_scratch: Option<pikevm::Cache>,
    pub(crate) css_regex_last_idx: Option<usize>,
    pub(crate) css_text_buf: String,
    pub(crate) child_elems_cache: BTreeMap<u32, Vec<u32>>,
    #[cfg(feature = "__columnar")]
    pub(crate) embed_hook: Option<&'b mut dyn super::NavEmbedHook>,
    #[cfg(not(feature = "__columnar"))]
    pub(crate) _embed_hook_lt: core::marker::PhantomData<&'b ()>,
}

impl<'a, 'b, 'src> EvalCtx<'a, 'b, 'src> {
    #[inline(always)]
    pub(crate) fn charge_step(&mut self) -> Result<(), NavError> {
        self.steps += 1;
        if self.steps > self.max_steps {
            Err(NavError::StepLimitExceeded)
        } else {
            Ok(())
        }
    }

    /// Returns all direct `NodeKind::Element` children of `parent` in document order, cached per
    /// parent so structural pseudo-classes (`:nth-child`, `:first-child`, etc.) run in `O(K log K)`.
    pub(crate) fn child_elements(&mut self, parent: u32) -> Result<&[u32], NavError> {
        if !self.child_elems_cache.contains_key(&parent) {
            let nodes = self.idx.tape().nodes();
            let p_end = self.idx.node_end(parent);
            let mut kids = Vec::new();
            let mut cur = self.idx.first_content(parent);
            while cur < p_end {
                self.charge_step()?;
                if nodes[cur as usize].kind() == Some(NodeKind::Element) {
                    kids.push(cur);
                }
                cur = self.idx.node_end(cur);
            }
            self.child_elems_cache.insert(parent, kids);
        }
        Ok(self
            .child_elems_cache
            .get(&parent)
            .map_or(&[], Vec::as_slice))
    }
}

#[inline]
fn op_step(op: &NavOp) -> Option<(NavAxis, &NodeTest, &[NavPred])> {
    match op {
        NavOp::Step { axis, test } => Some((*axis, test, &[])),
        NavOp::StepFiltered { axis, test, preds } => Some((*axis, test, preds.as_slice())),
        _ => None,
    }
}

fn auto_step_ok(ax: NavAxis, t: &NodeTest, ps: &[NavPred], d: NavDialect) -> bool {
    matches!(ax, NavAxis::Child | NavAxis::Descendant)
        && !matches!(
            t,
            NodeTest::Key { .. } | NodeTest::Index(_) | NodeTest::Slice { .. }
        )
        && ps.iter().all(|p| is_inline_step_pred(p, d))
}

struct AutomataChain<'a> {
    axes: Vec<NavAxis>,
    tests: Vec<&'a NodeTest>,
    step_hashes: [u16; MAX_BITPAR_STEPS],
    needs_attr_mask: u64,
    preds_flat: Vec<&'a NavPred>,
    pred_ranges: Vec<(usize, usize)>,
    all_desc: bool,
    all_elem: bool,
    has_preds: bool,
}

fn analyze_automata_chain<'a>(ops: &'a [NavOp], dialect: NavDialect) -> Option<AutomataChain<'a>> {
    if ops.is_empty() {
        return None;
    }
    let mut c = AutomataChain {
        axes: Vec::with_capacity(ops.len()),
        tests: Vec::with_capacity(ops.len()),
        step_hashes: [0u16; MAX_BITPAR_STEPS],
        needs_attr_mask: 0,
        preds_flat: Vec::new(),
        pred_ranges: Vec::with_capacity(ops.len()),
        all_desc: true,
        all_elem: true,
        has_preds: false,
    };
    for op in ops {
        let (axis, test, preds) = if let Some(s) = op_step(op) {
            s
        } else if let NavOp::Filter(pred) = op
            && !c.axes.is_empty()
            && is_inline_step_pred(pred, dialect)
        {
            c.has_preds = true;
            let s = c.axes.len() - 1;
            if s < MAX_BITPAR_STEPS && pred_needs_attr(pred) {
                c.needs_attr_mask |= 1u64 << s;
            }
            c.preds_flat.push(pred);
            c.pred_ranges.last_mut().unwrap().1 += 1;
            continue;
        } else {
            return None;
        };
        if !auto_step_ok(axis, test, preds, dialect) {
            return None;
        }
        let s = c.axes.len();
        if s < MAX_BITPAR_STEPS {
            if let NodeTest::Element(nt) = test {
                c.step_hashes[s] = nt.hash16;
            }
            if preds.iter().any(pred_needs_attr) {
                c.needs_attr_mask |= 1u64 << s;
            }
        }
        c.all_desc &= axis == NavAxis::Descendant;
        c.all_elem &= matches!(test, NodeTest::Element(_));
        c.has_preds |= !preds.is_empty();
        c.axes.push(axis);
        c.tests.push(test);
        let p0 = c.preds_flat.len();
        c.preds_flat.extend(preds.iter());
        c.pred_ranges.push((p0, c.preds_flat.len()));
    }
    if c.axes.is_empty() || (c.axes.len() == 1 && !c.has_preds && !c.all_elem) {
        return None;
    }
    Some(c)
}

pub(crate) fn classify_strategy(plan: &NavPlan) -> &'static str {
    use NavOp as O;
    use NavPred as P;
    if plan.dialect == NavDialect::JsonPath
        || plan.order != NavResultOrder::DedupDocOrder
        || matches!(plan.ops.as_slice(), [O::EvalExpr(_)])
    {
        return "Eval";
    }
    let ops = plan.ops.strip_prefix(&[O::Root]).unwrap_or(&plan.ops);
    if let Some(c) = analyze_automata_chain(ops, plan.dialect) {
        if c.all_desc && !c.has_preds && !c.all_elem && c.axes.len() <= MAX_INTERVAL_STEPS {
            return "IntervalAsta";
        }
        if c.axes.len() <= MAX_BITPAR_STEPS {
            return "BitParallelAsta";
        }
    }
    let fold = plan.ops.iter().any(|o| match o {
        O::RelativeHas { .. } | O::Filter(P::RelativeHas { .. }) => true,
        O::Filter(P::Not(x)) => matches!(x.as_ref(), P::RelativeHas { .. }),
        O::StepFiltered { preds, .. } => preds.iter().any(|p| matches!(p, P::RelativeHas { .. })),
        _ => false,
    });
    if fold {
        return "SiblingFold";
    }
    if plan
        .ops
        .iter()
        .any(|o| op_step(o).is_some_and(|(axis, _, _)| ((0x0666u16 >> (axis as u8)) & 1) != 0))
    {
        "GrustStaircase"
    } else {
        "Eval"
    }
}

pub(crate) fn execute_plan<'a>(
    idx: &'a TapeIndex<'a, '_>,
    plan: &NavPlan,
    opts: &NavOptions,
    #[cfg(feature = "__columnar")] embed_hook: Option<&mut dyn super::NavEmbedHook>,
) -> Result<NavResult, NavError> {
    let mut ctx = EvalCtx {
        idx,
        steps: 0,
        max_steps: opts.max_steps,
        html_mode: plan.html_mode || opts.html_mode,
        quirks_mode: plan.quirks_mode || opts.quirks_mode,
        has_cache: Vec::new(),
        iregexp_cache: BTreeMap::new(),
        iregexp_scratch: IRegexpScratch::new(),
        css_regex_cache: Vec::new(),
        css_regex_scratch: None,
        css_regex_last_idx: None,
        css_text_buf: String::new(),
        child_elems_cache: BTreeMap::new(),
        #[cfg(feature = "__columnar")]
        embed_hook,
        #[cfg(not(feature = "__columnar"))]
        _embed_hook_lt: core::marker::PhantomData,
    };
    let mut normalized_paths = Vec::new();
    let value = if idx.is_empty() {
        NavValue::NodeSet(Vec::new())
    } else if let [NavOp::EvalExpr(pred)] = plan.ops.as_slice() {
        match eval_xpath_expr(&mut ctx, 0, 1, 1, pred)? {
            XPathVal::NodeSet(ns) => NavValue::NodeSet(ns),
            XPathVal::Bool(b) => NavValue::Boolean(b),
            XPathVal::Num(n) => NavValue::Number(n),
            XPathVal::Str(s) => NavValue::String(s),
        }
    } else if plan.dialect == NavDialect::JsonPath {
        let mut nodes = vec![0u32];
        let mut paths = (plan.track_normalized_paths || opts.track_normalized_paths)
            .then(|| vec![String::from("$")]);
        eval_json_ops(&mut ctx, &mut nodes, paths.as_mut(), &plan.ops)?;
        normalized_paths = paths.unwrap_or_default();
        NavValue::NodeSet(nodes)
    } else {
        NavValue::NodeSet(eval_plan_from(&mut ctx, &[0], plan)?)
    };
    Ok(NavResult {
        value,
        normalized_paths,
        display_suffix: plan.display_suffix.clone(),
    })
}

pub(crate) fn eval_plan_from(
    ctx: &mut EvalCtx<'_, '_, '_>,
    start_nodes: &[u32],
    plan: &NavPlan,
) -> Result<Vec<u32>, NavError> {
    ctx.charge_step()?;
    if ctx.idx.is_empty()
        || (start_nodes.is_empty()
            && !matches!(plan.ops.first(), Some(NavOp::Root | NavOp::Union(_))))
    {
        return Ok(Vec::new());
    }
    if plan.dialect == NavDialect::JsonPath {
        let mut nodes = start_nodes.to_vec();
        eval_json_ops(ctx, &mut nodes, None, &plan.ops)?;
        return Ok(nodes);
    }
    if plan.order == NavResultOrder::DedupDocOrder {
        if let Some(fast) = try_automata_fast_path(ctx, start_nodes, plan)? {
            return Ok(fast);
        }
        if let Some(fast) = try_ancestor_bloom_fast_path(ctx, plan)? {
            return Ok(fast);
        }
    }
    eval_ops_from(ctx, start_nodes, &plan.ops, plan.dialect, plan.order)
}

fn eval_ops_from(
    ctx: &mut EvalCtx<'_, '_, '_>,
    start_nodes: &[u32],
    ops: &[NavOp],
    dialect: NavDialect,
    order: NavResultOrder,
) -> Result<Vec<u32>, NavError> {
    let mut cur = start_nodes.to_vec();
    for op in ops {
        ctx.charge_step()?;
        if cur.is_empty() && !matches!(op, NavOp::Root | NavOp::Union(_)) {
            break;
        }
        cur = eval_op(ctx, &cur, op, dialect, order)?;
    }
    Ok(cur)
}

#[inline]
fn pred_needs_attr(pred: &NavPred) -> bool {
    match pred {
        NavPred::Class(_) | NavPred::Id(_) | NavPred::AttrMatch { .. } => true,
        NavPred::And(l, r) => pred_needs_attr(l) || pred_needs_attr(r),
        _ => false,
    }
}

fn pred_is_pos_free(pred: &NavPred) -> bool {
    match pred {
        NavPred::Bool(_)
        | NavPred::String(_)
        | NavPred::Null
        | NavPred::AttrMatch { .. }
        | NavPred::Query { .. }
        | NavPred::RelativeHas { .. } => true,
        NavPred::Not(e) => pred_is_pos_free(e),
        NavPred::And(l, r) | NavPred::Or(l, r) => pred_is_pos_free(l) && pred_is_pos_free(r),
        _ => false,
    }
}

fn extract_anc_bloom(pred: &NavPred, in_anc: bool, m: &mut u64, f: &mut u8) {
    match pred {
        NavPred::Class(c) if in_anc => {
            *m |= bloom_bit(hash_name16(c.as_bytes()), 0x5A3C);
            *f |= BLOOM_CLASS;
        }
        NavPred::Id(id) if in_anc => {
            *m |= bloom_bit(hash_name16(id.as_bytes()), 0xA5C3);
            *f |= BLOOM_ID;
        }
        NavPred::And(l, r) => {
            extract_anc_bloom(l, in_anc, m, f);
            extract_anc_bloom(r, in_anc, m, f);
        }
        NavPred::Query { plan, .. } if !in_anc => {
            let mut on_anc = false;
            for op in &plan.ops {
                let (ax, test, preds) = if let Some((a, t, ps)) = op_step(op) {
                    (a, Some(t), ps)
                } else if let NavOp::Filter(p) = op
                    && on_anc
                {
                    (NavAxis::SelfNode, None, core::slice::from_ref(p))
                } else {
                    break;
                };
                if matches!(ax, NavAxis::Ancestor | NavAxis::Parent) {
                    on_anc = true;
                    if let Some(NodeTest::Element(nt)) = test
                        && nt.hash16 != 0
                    {
                        *m |= bloom_bit(nt.hash16, 0);
                        *f |= BLOOM_TAG;
                    }
                } else if ax != NavAxis::SelfNode {
                    break;
                }
                if on_anc {
                    for p in preds {
                        extract_anc_bloom(p, true, m, f);
                    }
                }
            }
        }
        _ => {}
    }
}

fn try_ancestor_bloom_fast_path(
    ctx: &mut EvalCtx<'_, '_, '_>,
    plan: &NavPlan,
) -> Result<Option<Vec<u32>>, NavError> {
    let [NavOp::Root, first, rest @ ..] = plan.ops.as_slice() else {
        return Ok(None);
    };
    let Some((NavAxis::Descendant, test @ NodeTest::Element(nt), first_preds)) = op_step(first)
    else {
        return Ok(None);
    };
    let mut filters: Vec<&NavPred> = first_preds.iter().collect();
    for op in rest {
        let NavOp::Filter(p) = op else {
            return Ok(None);
        };
        filters.push(p);
    }
    if filters.is_empty()
        || (plan.dialect == NavDialect::XPath && !filters.iter().all(|p| pred_is_pos_free(p)))
    {
        return Ok(None);
    }
    let (mut pos_m, mut flags, mut neg) = (0u64, 0u8, None);
    for (fi, &f) in filters.iter().enumerate() {
        let (mut m, mut fl) = (0u64, 0u8);
        extract_anc_bloom(f, false, &mut m, &mut fl);
        if m != 0 {
            (pos_m, flags) = (pos_m | m, flags | fl);
        } else if neg.is_none()
            && let NavPred::Not(inner) = f
        {
            extract_anc_bloom(inner, false, &mut m, &mut fl);
            if m != 0 {
                (neg, flags) = (Some((fi, m)), flags | fl);
            }
        }
    }
    let (req_mask, neg_idx) = match (pos_m, neg) {
        (m, _) if m != 0 => (m, usize::MAX),
        (_, Some((fi, m))) => (m, fi),
        _ => return Ok(None),
    };
    let mut out = Vec::new();
    eval_ancestor_bloom_dfs(
        ctx,
        nt.hash16,
        req_mask,
        flags,
        |idx, u| matches_node_test(idx, u, NavAxis::Descendant, test),
        |ctx, u, hit| {
            if neg_idx == usize::MAX && !hit {
                return Ok(false);
            }
            for (fi, &f) in filters.iter().enumerate() {
                if fi == neg_idx && !hit {
                    continue;
                }
                let ok = if plan.dialect == NavDialect::Css {
                    eval_css_pred_single(ctx, u, f)?
                } else {
                    eval_xpath_pred(ctx, u, 1, 1, f)?
                };
                if !ok {
                    return Ok(false);
                }
            }
            Ok(true)
        },
        &mut out,
    )?;
    Ok(Some(out))
}

fn try_automata_fast_path(
    ctx: &mut EvalCtx<'_, '_, '_>,
    start_nodes: &[u32],
    plan: &NavPlan,
) -> Result<Option<Vec<u32>>, NavError> {
    let (root, ops) = match plan.ops.first() {
        Some(NavOp::Root) => (0u32, &plan.ops[1..]),
        _ if start_nodes.len() == 1 && !is_vns(start_nodes[0]) => {
            (start_nodes[0], plan.ops.as_slice())
        }
        _ => return Ok(None),
    };
    let Some(c) = analyze_automata_chain(ops, plan.dialect) else {
        return Ok(None);
    };
    let (mut out, idx, k) = (Vec::new(), ctx.idx, c.axes.len());
    if c.all_desc && !c.has_preds && !c.all_elem && k <= MAX_INTERVAL_STEPS {
        eval_interval_descendant_chain(
            idx,
            idx.first_content(root),
            idx.node_end(root),
            k,
            &mut ctx.steps,
            ctx.max_steps,
            |s, u| matches_node_test(idx, u, NavAxis::Descendant, c.tests[s]),
            &mut out,
        )?;
        return Ok(Some(out));
    }
    if k <= MAX_BITPAR_STEPS {
        let (dialect, html_mode, quirks_mode) = (plan.dialect, ctx.html_mode, ctx.quirks_mode);
        eval_bit_parallel_chain(
            idx,
            root,
            &c.axes,
            &c.step_hashes[..k],
            c.needs_attr_mask,
            c.all_elem,
            &mut ctx.steps,
            ctx.max_steps,
            |s, u| {
                let (p0, p1) = c.pred_ranges[s];
                matches_node_test(idx, u, c.axes[s], c.tests[s])
                    && c.preds_flat[p0..p1]
                        .iter()
                        .all(|&p| eval_inline_step_pred(idx, u, p, dialect, html_mode, quirks_mode))
            },
            &mut out,
        )?;
        return Ok(Some(out));
    }
    Ok(None)
}

pub(crate) fn eval_relative_has_cached(
    ctx: &mut EvalCtx<'_, '_, '_>,
    scope: HasScope,
    sub: &NavPlan,
) -> Result<usize, NavError> {
    let ptr = core::ptr::from_ref(sub);
    let Some(pos) = ctx
        .has_cache
        .iter()
        .position(|(sc, p, _)| *sc == scope && core::ptr::eq(*p, ptr))
    else {
        let bs = eval_relative_has_bitset(ctx, scope, sub)?;
        ctx.has_cache.push((scope, ptr, bs));
        return Ok(ctx.has_cache.len() - 1);
    };
    Ok(pos)
}

pub(crate) fn eval_relative_has_contains(
    ctx: &mut EvalCtx<'_, '_, '_>,
    scope: HasScope,
    sub: &NavPlan,
    handle: u32,
) -> Result<bool, NavError> {
    if is_vns(handle) {
        return Ok(false);
    }
    let cache_idx = eval_relative_has_cached(ctx, scope, sub)?;
    Ok(ctx.has_cache[cache_idx].2.contains(handle as usize))
}

fn eval_relative_has_bitset(
    ctx: &mut EvalCtx<'_, '_, '_>,
    scope: HasScope,
    sub: &NavPlan,
) -> Result<TapeBitSet, NavError> {
    if let Some(folded) = try_fold_multi_step_has(ctx, scope, sub)? {
        return Ok(folded);
    }
    let nodes = ctx.idx.tape().nodes();
    let mut target_hits = TapeBitSet::new(nodes.len());
    for (i, &node) in nodes.iter().enumerate() {
        ctx.charge_step()?;
        if node.kind() == Some(NodeKind::Element)
            && !eval_ops_from(
                ctx,
                &[i as u32],
                &sub.ops,
                NavDialect::Css,
                NavResultOrder::DedupDocOrder,
            )?
            .is_empty()
        {
            target_hits.set(i);
        }
    }
    Ok(eval_relative_has_fold(ctx.idx, scope, &target_hits))
}

fn try_fold_multi_step_has(
    ctx: &mut EvalCtx<'_, '_, '_>,
    outer_scope: HasScope,
    sub: &NavPlan,
) -> Result<Option<TapeBitSet>, NavError> {
    if sub.ops.len() == 1
        && let NavOp::Union(branches) = &sub.ops[0]
    {
        let mut combined = TapeBitSet::new(ctx.idx.len());
        for b in branches {
            let cache_idx = eval_relative_has_cached(ctx, outer_scope, b)?;
            combined.union_with(&ctx.has_cache[cache_idx].2);
        }
        return Ok(Some(combined));
    }
    let mut segs: Vec<(Option<HasScope>, Vec<&NavOp>)> = Vec::new();
    let mut cur_ops: Vec<&NavOp> = Vec::new();
    let mut cur_scope: Option<HasScope> = None;
    for op in &sub.ops {
        let next_sc = match op {
            NavOp::Step {
                axis: NavAxis::SelfNode,
                ..
            }
            | NavOp::Filter(_)
            | NavOp::RelativeHas { .. } => {
                cur_ops.push(op);
                continue;
            }
            NavOp::Step { axis, .. } => match axis {
                NavAxis::Child => HasScope::Child,
                NavAxis::Descendant => HasScope::Descendant,
                NavAxis::FollowingSibling => HasScope::SubsequentSibling,
                _ => return Ok(None),
            },
            NavOp::NextElemSibling(_) => HasScope::NextSibling,
            _ => return Ok(None),
        };
        if !cur_ops.is_empty() {
            segs.push((cur_scope, core::mem::take(&mut cur_ops)));
        }
        cur_scope = Some(next_sc);
        cur_ops.push(op);
    }
    if !cur_ops.is_empty() {
        segs.push((cur_scope, cur_ops));
    }
    if segs.is_empty() {
        return Ok(None);
    }

    let nodes = ctx.idx.tape().nodes();
    let mut active = TapeBitSet::new(nodes.len());
    for (seg_idx, (incoming, ops)) in segs.iter().enumerate().rev() {
        let mut hits = TapeBitSet::new(nodes.len());
        for (i, &node) in nodes.iter().enumerate() {
            ctx.charge_step()?;
            if node.kind() != Some(NodeKind::Element)
                || (seg_idx + 1 < segs.len() && !active.contains(i))
            {
                continue;
            }
            let mut matched = true;
            for &op in ops {
                matched = match op {
                    NavOp::Step { test, .. } | NavOp::NextElemSibling(test) => {
                        matches_node_test(ctx.idx, i as u32, NavAxis::Child, test)
                    }
                    NavOp::Filter(p) => eval_css_pred_single(ctx, i as u32, p)?,
                    NavOp::RelativeHas { scope, sub } => {
                        eval_relative_has_contains(ctx, *scope, sub, i as u32)?
                    }
                    _ => true,
                };
                if !matched {
                    break;
                }
            }
            if matched {
                hits.set(i);
            }
        }
        if let Some(inc) = incoming {
            active = eval_relative_has_fold(ctx.idx, *inc, &hits);
            if seg_idx == 0 {
                active = eval_relative_has_fold(ctx.idx, outer_scope, &active);
            }
        } else {
            active = eval_relative_has_fold(ctx.idx, outer_scope, &hits);
        }
    }
    Ok(Some(active))
}

fn eval_op(
    ctx: &mut EvalCtx<'_, '_, '_>,
    cur: &[u32],
    op: &NavOp,
    dialect: NavDialect,
    order: NavResultOrder,
) -> Result<Vec<u32>, NavError> {
    let mut out = match op {
        NavOp::Root => return Ok(vec![0]),
        NavOp::Step { axis, test } => return eval_step(ctx, cur, *axis, test, dialect, order),
        NavOp::StepFiltered { axis, test, preds } => {
            return eval_xpath_step_filtered(ctx, cur, *axis, test, preds);
        }
        NavOp::Filter(pred) => return eval_filter(ctx, cur, pred, dialect),
        NavOp::DescendantApply(_) | NavOp::JsonFilterChildren(_) => return Ok(Vec::new()),
        NavOp::RelativeHas { scope, sub } => {
            let cache_idx = eval_relative_has_cached(ctx, *scope, sub)?;
            let hits = &ctx.has_cache[cache_idx].2;
            return Ok(cur
                .iter()
                .copied()
                .filter(|&h| !is_vns(h) && hits.contains(h as usize))
                .collect());
        }
        NavOp::NextElemSibling(test) => {
            let nodes = ctx.idx.tape().nodes();
            let mut out = Vec::new();
            for &h in cur {
                ctx.charge_step()?;
                let Some(p) = (!is_vns(h) && !ctx.idx.is_attr(h))
                    .then(|| ctx.idx.parent_of(h))
                    .flatten()
                else {
                    continue;
                };
                let (mut c, p_end) = (ctx.idx.node_end(h), ctx.idx.node_end(p));
                while c < p_end {
                    if nodes[c as usize].kind() == Some(NodeKind::Element) {
                        if matches_node_test(ctx.idx, c, NavAxis::FollowingSibling, test) {
                            out.push(c);
                        }
                        break;
                    }
                    c = ctx.idx.node_end(c);
                }
            }
            out
        }
        NavOp::Union(branches) => {
            let mut out = Vec::new();
            for b in branches {
                out.extend(eval_plan_from(ctx, cur, b)?);
            }
            out
        }
        NavOp::EvalExpr(pred) => {
            let mut out = Vec::new();
            let last = cur.len();
            for (i, &h) in cur.iter().enumerate() {
                match eval_xpath_expr(ctx, h, i + 1, last, pred)? {
                    XPathVal::NodeSet(ns) => out.extend(ns),
                    _ => return Err(NavError::TypeError("path expression requires a node-set")),
                }
            }
            out
        }
    };
    if order == NavResultOrder::DedupDocOrder {
        ctx.idx.sort_dedup_doc_order(&mut out);
    }
    Ok(out)
}

fn eval_filter(
    ctx: &mut EvalCtx<'_, '_, '_>,
    cur: &[u32],
    pred: &NavPred,
    dialect: NavDialect,
) -> Result<Vec<u32>, NavError> {
    if cur.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::with_capacity(cur.len());
    if dialect == NavDialect::Css {
        for &h in cur {
            if eval_css_pred_single(ctx, h, pred)? {
                out.push(h);
            }
        }
    } else {
        let last = cur.len();
        for (i, &h) in cur.iter().enumerate() {
            if eval_xpath_pred(ctx, h, i + 1, last, pred)? {
                out.push(h);
            }
        }
    }
    Ok(out)
}

fn eval_step(
    ctx: &mut EvalCtx<'_, '_, '_>,
    cur: &[u32],
    axis: NavAxis,
    test: &NodeTest,
    _dialect: NavDialect,
    order: NavResultOrder,
) -> Result<Vec<u32>, NavError> {
    let mut out = Vec::new();
    if order == NavResultOrder::DedupDocOrder
        && matches!(
            axis,
            NavAxis::Descendant
                | NavAxis::DescendantOrSelf
                | NavAxis::Ancestor
                | NavAxis::AncestorOrSelf
                | NavAxis::Following
                | NavAxis::Preceding
        )
    {
        eval_staircase_axis(
            ctx.idx,
            cur,
            axis,
            &mut ctx.steps,
            ctx.max_steps,
            |u| matches_node_test(ctx.idx, u, axis, test),
            &mut out,
        )?;
        return Ok(out);
    }
    let nodes = ctx.idx.tape().nodes();
    for &h in cur {
        ctx.charge_step()?;
        match axis {
            NavAxis::SelfNode | NavAxis::Parent => {
                let cand = if axis == NavAxis::SelfNode {
                    Some(h)
                } else {
                    ctx.idx.parent_of(h)
                };
                if let Some(c) = cand
                    && matches_node_test(ctx.idx, c, axis, test)
                {
                    out.push(c);
                }
            }
            NavAxis::Child | NavAxis::FollowingSibling => {
                if is_vns(h) || ctx.idx.is_attr(h) {
                    continue;
                }
                let (mut c, end) = if axis == NavAxis::Child {
                    (ctx.idx.first_content(h), ctx.idx.node_end(h))
                } else {
                    let Some(p) = ctx.idx.parent_of(h) else {
                        continue;
                    };
                    (ctx.idx.node_end(h), ctx.idx.node_end(p))
                };
                while c < end {
                    ctx.charge_step()?;
                    let val = ctx.idx.value_at(c);
                    if matches_node_test(ctx.idx, val, axis, test) {
                        out.push(val);
                    }
                    c = ctx.idx.node_end(val);
                }
            }
            NavAxis::Attribute => {
                if !is_vns(h)
                    && nodes.get(h as usize).and_then(|n| n.kind()) == Some(NodeKind::Element)
                {
                    for c in (h + 2..ctx.idx.first_content(h).saturating_sub(1)).step_by(2) {
                        ctx.charge_step()?;
                        if matches_node_test(ctx.idx, c + 1, axis, test) {
                            out.push(c + 1);
                        }
                    }
                }
            }
            NavAxis::Namespace | NavAxis::PrecedingSibling => {
                let start = out.len();
                if axis == NavAxis::Namespace {
                    ctx.idx.namespaces_of(h, &mut out);
                } else {
                    ctx.idx.collect_preceding_siblings_doc_order(h, &mut out);
                }
                let mut write = start;
                for read in start..out.len() {
                    ctx.charge_step()?;
                    let c = out[read];
                    if matches_node_test(ctx.idx, c, axis, test) {
                        out[write] = c;
                        write += 1;
                    }
                }
                out.truncate(write);
            }
            _ => eval_staircase_axis(
                ctx.idx,
                &[h],
                axis,
                &mut ctx.steps,
                ctx.max_steps,
                |u| matches_node_test(ctx.idx, u, axis, test),
                &mut out,
            )?,
        }
    }
    if order == NavResultOrder::DedupDocOrder {
        ctx.idx.sort_dedup_doc_order(&mut out);
    }
    Ok(out)
}

#[inline]
fn reverse_pos_kind(pred: &NavPred) -> Option<bool> {
    use NavPred as P;
    let is_fn = |p: &P, f: XPathFunc| matches!(p, P::XPathFunc(x, a) if *x == f && a.is_empty());
    let is_one = |p: &P| matches!(p, P::Int(1) | P::Number(1.0));
    match pred {
        p if is_one(p) => Some(false),
        p if is_fn(p, XPathFunc::Last) => Some(true),
        P::CmpXPath(NavCmpOp::Eq, l, r)
            if (is_fn(l, XPathFunc::Position) && is_one(r))
                || (is_fn(r, XPathFunc::Position) && is_one(l)) =>
        {
            Some(false)
        }
        P::CmpXPath(NavCmpOp::Eq, l, r)
            if (is_fn(l, XPathFunc::Position) && is_fn(r, XPathFunc::Last))
                || (is_fn(r, XPathFunc::Position) && is_fn(l, XPathFunc::Last)) =>
        {
            Some(true)
        }
        _ => None,
    }
}

fn eval_reverse_pos_fast(
    ctx: &mut EvalCtx<'_, '_, '_>,
    h: u32,
    axis: NavAxis,
    test: &NodeTest,
    want_last: bool,
) -> Result<Option<u32>, NavError> {
    let (idx, nodes) = (ctx.idx, ctx.idx.tape().nodes());
    match (axis, want_last) {
        (NavAxis::PrecedingSibling, false) => {
            let mut walk = h;
            while let Some(sib) = idx.prev_sibling(walk) {
                ctx.charge_step()?;
                if matches_node_test(idx, sib, axis, test) {
                    return Ok(Some(sib));
                }
                walk = sib;
            }
            Ok(None)
        }
        (NavAxis::PrecedingSibling, true) => {
            let Some(p) = (!is_vns(h) && h > 0 && !idx.is_attr(h))
                .then(|| idx.parent_of(h))
                .flatten()
            else {
                return Ok(None);
            };
            let first = idx.first_content(p);
            let stop = idx.logical_start(p, h, first);
            let mut cur = first;
            while cur < stop {
                ctx.charge_step()?;
                let val = idx.value_at(cur);
                if matches_node_test(idx, val, axis, test) {
                    return Ok(Some(val));
                }
                cur = idx.node_end(val);
            }
            Ok(None)
        }
        (NavAxis::Preceding, _) => {
            let bound = idx.attr_or_vns_owner(h).unwrap_or(h);
            for k in 0..bound {
                let cur = if want_last { k } else { bound - 1 - k };
                ctx.charge_step()?;
                let n = nodes[cur as usize];
                if idx.node_end(cur) <= bound
                    && n.role() != Some(NodeRole::Key)
                    && n.kind() != Some(NodeKind::Attr)
                    && matches_node_test(idx, cur, axis, test)
                {
                    return Ok(Some(cur));
                }
            }
            Ok(None)
        }
        (NavAxis::Ancestor | NavAxis::AncestorOrSelf, _) => {
            let (mut cur, mut hit) = (
                if axis == NavAxis::AncestorOrSelf {
                    Some(h)
                } else {
                    idx.parent_of(h)
                },
                None,
            );
            while let Some(c) = cur {
                ctx.charge_step()?;
                if matches_node_test(idx, c, axis, test) {
                    if !want_last {
                        return Ok(Some(c));
                    }
                    hit = Some(c);
                }
                cur = idx.parent_of(c);
            }
            Ok(hit)
        }
        _ => Ok(None),
    }
}

fn eval_xpath_step_filtered(
    ctx: &mut EvalCtx<'_, '_, '_>,
    cur: &[u32],
    axis: NavAxis,
    test: &NodeTest,
    preds: &[NavPred],
) -> Result<Vec<u32>, NavError> {
    let mut out = Vec::new();
    let rev_pos = axis
        .is_reverse()
        .then(|| preds.first().and_then(reverse_pos_kind))
        .flatten();
    for &h in cur {
        let (mut nodes, pred_start) = if let Some(want_last) = rev_pos {
            (
                eval_reverse_pos_fast(ctx, h, axis, test, want_last)?
                    .into_iter()
                    .collect(),
                1,
            )
        } else {
            let mut n = eval_step(
                ctx,
                &[h],
                axis,
                test,
                NavDialect::XPath,
                NavResultOrder::DedupDocOrder,
            )?;
            if axis.is_reverse() {
                n.reverse();
            }
            (n, 0)
        };
        for pred in &preds[pred_start..] {
            nodes = eval_filter(ctx, &nodes, pred, NavDialect::XPath)?;
            if nodes.is_empty() {
                break;
            }
        }
        out.extend(nodes);
    }
    if cur.len() > 1 || axis.is_reverse() {
        ctx.idx.sort_dedup_doc_order(&mut out);
    }
    Ok(out)
}

fn slice_indices(len: usize, start: Option<i64>, end: Option<i64>, step: i64) -> Vec<usize> {
    if step == 0 || len == 0 {
        return Vec::new();
    }
    let (len_i, st, mut out) = (len as i128, i128::from(step), Vec::new());
    let norm = |v: i64| {
        let vi = i128::from(v);
        if vi >= 0 { vi } else { len_i + vi }
    };
    let (mut i, e) = if step > 0 {
        (
            norm(start.unwrap_or(0)).clamp(0, len_i),
            norm(end.unwrap_or(len as i64)).clamp(0, len_i),
        )
    } else {
        (
            start.map_or(len_i - 1, norm).clamp(-1, len_i - 1),
            end.map_or(-1, norm).clamp(-1, len_i - 1),
        )
    };
    while (step > 0 && i < e) || (step < 0 && i > e) {
        out.push(i as usize);
        i += st;
    }
    out
}

#[inline]
fn for_each_json_child<E>(
    idx: &TapeIndex<'_, '_>,
    h: u32,
    path: Option<&str>,
    mut emit: impl FnMut(u32, Option<String>) -> Result<(), E>,
) -> Result<(), E> {
    let tape = idx.tape();
    let Some(&n) = tape.nodes().get(h as usize) else {
        return Ok(());
    };
    let end = idx.node_end(h) as usize;
    match n.kind() {
        Some(NodeKind::Object) => {
            let nodes = tape.nodes();
            let mut c = h as usize + 1;
            while c + 1 < end {
                let v = (c + 1) as u32;
                let cp = path.map(|p| {
                    let mut s = String::from(p);
                    push_normalized_key(&mut s, &decode_node_str(tape, nodes[c]));
                    s
                });
                emit(v, cp)?;
                c = idx.node_end(v) as usize;
            }
        }
        Some(NodeKind::Array) => {
            let (mut c, mut i) = (h as usize + 1, 0usize);
            while c < end {
                emit(c as u32, path.map(|p| format!("{p}[{i}]")))?;
                c = idx.node_end(c as u32) as usize;
                i += 1;
            }
        }
        _ => {}
    }
    Ok(())
}

/// Unified JSON child step emitter serving both plain evaluation (`path = None`) and RFC 9535
/// §2.7 normalized path tracking (`path = Some(base)`).
#[inline]
fn emit_json_step(
    idx: &TapeIndex<'_, '_>,
    h: u32,
    path: Option<&str>,
    test: &NodeTest,
    mut emit: impl FnMut(u32, Option<String>),
) {
    let tape = idx.tape();
    let nodes = tape.nodes();
    let Some(&n) = nodes.get(h as usize) else {
        return;
    };
    let end = idx.node_end(h) as usize;
    let mk_idx_path = |i: usize| path.map(|p| format!("{p}[{i}]"));
    match (n.kind(), test) {
        (Some(NodeKind::Object), NodeTest::Key { name, hash16 }) => {
            let mut c = h as usize + 1;
            while c + 1 < end {
                let v = (c + 1) as u32;
                if match_json_key(tape, nodes[c], name, *hash16) {
                    emit(
                        v,
                        path.map(|p| {
                            let mut s = String::from(p);
                            push_normalized_key(&mut s, name);
                            s
                        }),
                    );
                }
                c = idx.node_end(v) as usize;
            }
        }
        (Some(NodeKind::Array), NodeTest::Index(k)) => {
            if let Some((elem, target)) = json_array_nth(tape, h, *k) {
                emit(elem, mk_idx_path(target));
            }
        }
        (
            Some(NodeKind::Array),
            NodeTest::Slice {
                start,
                end: e,
                step,
            },
        ) => {
            let len = tape.container_len(h).unwrap_or(0) as usize;
            let indices = slice_indices(len, *start, *e, *step);
            if indices.is_empty() {
                return;
            }
            if tape.is_all_scalar_array(h) {
                for pos in indices {
                    emit(h + 1 + pos as u32, mk_idx_path(pos));
                }
                return;
            }
            let (mut items, mut c) = (Vec::with_capacity(len), h as usize + 1);
            while c < end {
                items.push(c as u32);
                c = idx.node_end(c as u32) as usize;
            }
            for pos in indices {
                if let Some(&id) = items.get(pos) {
                    emit(id, mk_idx_path(pos));
                }
            }
        }
        (Some(NodeKind::Object | NodeKind::Array), NodeTest::Any) => {
            let _ = for_each_json_child::<()>(idx, h, path, |c, cp| {
                emit(c, cp);
                Ok(())
            });
        }
        _ => {}
    }
}

fn eval_json_branches(
    ctx: &mut EvalCtx<'_, '_, '_>,
    h: u32,
    path: Option<&str>,
    branches: &[NavPlan],
    out_nodes: &mut Vec<u32>,
    mut out_paths: Option<&mut Vec<String>>,
) -> Result<(), NavError> {
    let mut sub_n = Vec::with_capacity(8);
    let mut sub_p = path.map(|_| Vec::with_capacity(8));
    for b in branches {
        sub_n.clear();
        sub_n.push(h);
        if let (Some(sp), Some(p)) = (sub_p.as_mut(), path) {
            sp.clear();
            sp.push(String::from(p));
        }
        eval_json_ops(ctx, &mut sub_n, sub_p.as_mut(), &b.ops)?;
        out_nodes.extend_from_slice(&sub_n);
        if let (Some(np), Some(sp)) = (out_paths.as_deref_mut(), sub_p.as_mut()) {
            np.append(sp);
        }
    }
    Ok(())
}

/// Unified JSONPath evaluator serving both plain evaluation (`paths = None`, zero `String`
/// allocations) and RFC 9535 §2.7 normalized path tracking (`paths = Some(...)`).
fn eval_json_ops(
    ctx: &mut EvalCtx<'_, '_, '_>,
    cur: &mut Vec<u32>,
    mut paths: Option<&mut Vec<String>>,
    ops: &[NavOp],
) -> Result<(), NavError> {
    for op in ops {
        ctx.charge_step()?;
        if cur.is_empty() && !matches!(op, NavOp::Root | NavOp::Union(_)) {
            break;
        }
        let mut next_nodes = Vec::new();
        let mut next_paths = paths.as_ref().map(|_| Vec::new());
        let mut push_hit = |c: u32, cp: Option<String>| {
            next_nodes.push(c);
            if let (Some(np), Some(s)) = (next_paths.as_mut(), cp) {
                np.push(s);
            }
        };
        match op {
            NavOp::Root => push_hit(0, paths.is_some().then(|| String::from("$"))),
            NavOp::Step { test, .. } => {
                for (i, &h) in cur.iter().enumerate() {
                    ctx.charge_step()?;
                    let p = paths.as_deref().map(|ps| ps[i].as_str());
                    emit_json_step(ctx.idx, h, p, test, &mut push_hit);
                }
            }
            NavOp::Union(branches) => {
                for (i, &h) in cur.iter().enumerate() {
                    let p = paths.as_deref().map(|ps| ps[i].as_str());
                    eval_json_branches(ctx, h, p, branches, &mut next_nodes, next_paths.as_mut())?;
                }
            }
            NavOp::JsonFilterChildren(pred) => {
                let idx = ctx.idx;
                for (i, &h) in cur.iter().enumerate() {
                    let p = paths.as_deref().map(|ps| ps[i].as_str());
                    for_each_json_child(idx, h, p, |c, cp| {
                        if eval_json_pred(ctx, c, pred)? {
                            push_hit(c, cp);
                        }
                        Ok(())
                    })?;
                }
            }
            NavOp::DescendantApply(branches) => {
                if let Some(cur_paths) = paths.as_deref() {
                    let np = next_paths.as_mut().unwrap();
                    for (&root, root_p) in cur.iter().zip(cur_paths.iter()) {
                        let mut stack = vec![(root, root_p.clone())];
                        while let Some((h, p)) = stack.pop() {
                            ctx.charge_step()?;
                            eval_json_branches(
                                ctx,
                                h,
                                Some(&p),
                                branches,
                                &mut next_nodes,
                                Some(np),
                            )?;
                            let mut kids = Vec::new();
                            emit_json_step(ctx.idx, h, Some(&p), &NodeTest::Any, |c, cp| {
                                kids.push((c, cp.unwrap()))
                            });
                            stack.extend(kids.into_iter().rev());
                        }
                    }
                } else {
                    let single_step = match branches.as_slice() {
                        [b] => match b.ops.as_slice() {
                            [NavOp::Step { test, .. }] => Some(test),
                            _ => None,
                        },
                        _ => None,
                    };
                    let skip_scalar_arr = matches!(single_step, Some(NodeTest::Key { .. }));
                    let (tape, nodes) = (ctx.idx.tape(), ctx.idx.tape().nodes());
                    for &root in cur.iter() {
                        let (mut i, end) = (root as usize, ctx.idx.node_end(root) as usize);
                        while i < end {
                            ctx.charge_step()?;
                            let n = nodes[i];
                            if skip_scalar_arr
                                && n.kind() == Some(NodeKind::Array)
                                && tape.is_all_scalar_array(i as u32)
                            {
                                i = ctx.idx.node_end(i as u32) as usize;
                                continue;
                            }
                            if n.role() != Some(NodeRole::Key) && n.kind() != Some(NodeKind::Attr) {
                                if let Some(test) = single_step {
                                    emit_json_step(ctx.idx, i as u32, None, test, |c, _| {
                                        next_nodes.push(c);
                                    });
                                } else {
                                    eval_json_branches(
                                        ctx,
                                        i as u32,
                                        None,
                                        branches,
                                        &mut next_nodes,
                                        None,
                                    )?;
                                }
                            }
                            i += 1;
                        }
                    }
                }
            }
            NavOp::Filter(pred) => {
                for (i, &h) in cur.iter().enumerate() {
                    if eval_json_pred(ctx, h, pred)? {
                        push_hit(h, paths.as_deref().map(|cp| cp[i].clone()));
                    }
                }
            }
            _ => {}
        }
        *cur = next_nodes;
        if let (Some(dst), Some(src)) = (paths.as_deref_mut(), next_paths) {
            *dst = src;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::nav::{AttrCase, AttrOp, CssPseudo, NameTest, XPathFunc};
    use crate::model::{Node, TreeTape, node_ns, pack_span_meta};

    type TestElem<'a> = (&'a [u8], u8, &'a [(&'a [u8], &'a [u8])]);

    fn make_elem_tape(children: &[TestElem<'_>]) -> (Vec<u8>, Vec<Node>) {
        let mut buf = Vec::new();
        let mut nodes = Vec::new();
        let push_span = |buf: &mut Vec<u8>, bytes: &[u8]| -> (u64, u32) {
            let off = buf.len() as u64;
            buf.extend_from_slice(bytes);
            (off, bytes.len() as u32)
        };
        nodes.push(Node::new_raw(0, 0, NodeKind::Document, NodeRole::Value, 0));
        let root_idx = nodes.len();
        nodes.push(Node::new_raw(0, 0, NodeKind::Element, NodeRole::Value, 0));
        let (ro, rl) = push_span(&mut buf, b"root");
        nodes.push(Node::new_raw(
            pack_span_meta(ro, node_ns::NONE, 0),
            rl,
            NodeKind::String,
            NodeRole::Key,
            0,
        ));
        for &(tag, ns_id, attrs) in children {
            let e_idx = nodes.len();
            let elem_flags = if attrs.is_empty() { 0u8 } else { 1u8 }
                | if ns_id == node_ns::HTML { 2u8 } else { 0u8 };
            let lo = (attrs.len() as u64) | ((elem_flags as u64) << 32) | ((ns_id as u64) << 40);
            nodes.push(Node::new_raw(lo, 0, NodeKind::Element, NodeRole::Value, 0));
            let (to, tl) = push_span(&mut buf, tag);
            nodes.push(Node::new_raw(
                pack_span_meta(to, node_ns::NONE, 0),
                tl,
                NodeKind::String,
                NodeRole::Key,
                0,
            ));
            for &(ak, av) in attrs {
                let (ko, kl) = push_span(&mut buf, ak);
                nodes.push(Node::new_raw(
                    pack_span_meta(ko, node_ns::NONE, 0),
                    kl,
                    NodeKind::String,
                    NodeRole::Key,
                    0,
                ));
                let (vo, vl) = push_span(&mut buf, av);
                nodes.push(Node::new_raw(
                    pack_span_meta(vo, node_ns::NONE, 0),
                    vl,
                    NodeKind::Attr,
                    NodeRole::Value,
                    0,
                ));
            }
            let width = (nodes.len() - e_idx) as u32;
            nodes[e_idx] = Node::new_raw(lo, width, NodeKind::Element, NodeRole::Value, 0);
        }
        let root_w = (nodes.len() - root_idx) as u32;
        nodes[root_idx] = Node::new_raw(0, root_w, NodeKind::Element, NodeRole::Value, 0);
        let doc_w = nodes.len() as u32;
        nodes[0] = Node::new_raw(0, doc_w, NodeKind::Document, NodeRole::Value, 0);
        (buf, nodes)
    }

    #[test]
    fn css_nth_child_cached_and_step_limit_enforced() {
        let items: Vec<TestElem<'_>> = vec![(b"item", node_ns::NONE, &[]); 500];
        let (buf, nodes) = make_elem_tape(&items);
        let tape = TreeTape::from_parallel_parts(&buf, nodes, Vec::new(), Vec::new(), 0);

        let mut plan = NavPlan::with_ops(
            NavDialect::Css,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: NodeTest::element(None, true, Some(String::from("item")), false),
                },
                NavOp::Filter(NavPred::CssPseudo(CssPseudo::NthChild {
                    a: 2,
                    b: 0,
                    from_end: false,
                    of_filter: None,
                })),
            ],
        );
        plan.order = NavResultOrder::DedupDocOrder;
        let opts = NavOptions {
            max_steps: 4_000,
            ..NavOptions::default()
        };
        let res = crate::engine::nav::eval_plan(&tape, &plan, &opts).unwrap();
        assert_eq!(res.value.as_nodes().unwrap().len(), 250);

        let tiny = NavOptions {
            max_steps: 20,
            ..NavOptions::default()
        };
        assert_eq!(
            crate::engine::nav::eval_plan(&tape, &plan, &tiny),
            Err(NavError::StepLimitExceeded)
        );
        let id_plan = NavPlan::with_ops(
            NavDialect::XPath,
            vec![NavOp::EvalExpr(NavPred::XPathFunc(
                XPathFunc::Id,
                vec![NavPred::String(String::from("missing"))],
            ))],
        );
        assert_eq!(
            crate::engine::nav::eval_plan(&tape, &id_plan, &tiny),
            Err(NavError::StepLimitExceeded)
        );
    }

    #[test]
    fn html_case_folding_skips_foreign_svg_namespace() {
        let foreign_ns = node_ns::FIRST_INTERNED;
        let items: &[TestElem<'_>] = &[
            (b"DIV", node_ns::HTML, &[(b"VIEWBOX", b"1")]),
            (b"linearGradient", foreign_ns, &[(b"viewBox", b"0 0 10 10")]),
        ];
        let (buf, nodes) = make_elem_tape(items);
        let tape = TreeTape::from_parallel_parts(&buf, nodes, Vec::new(), Vec::new(), 0);
        let html_opts = NavOptions {
            html_mode: true,
            ..NavOptions::default()
        };

        let div_plan = NavPlan::with_ops(
            NavDialect::Css,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: NodeTest::element(None, true, Some(String::from("div")), true),
                },
                NavOp::Filter(NavPred::AttrMatch {
                    name: NameTest::new(None, false, Some(String::from("viewbox")), true),
                    op: AttrOp::Eq,
                    value: String::from("1"),
                    case: AttrCase::HtmlAuto,
                }),
            ],
        );
        assert_eq!(
            crate::engine::nav::eval_plan(&tape, &div_plan, &html_opts)
                .unwrap()
                .value
                .as_nodes()
                .unwrap()
                .len(),
            1
        );

        let svg_wrong = NavPlan::with_ops(
            NavDialect::Css,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: NodeTest::element(None, true, Some(String::from("lineargradient")), true),
                },
            ],
        );
        assert!(
            crate::engine::nav::eval_plan(&tape, &svg_wrong, &html_opts)
                .unwrap()
                .value
                .as_nodes()
                .unwrap()
                .is_empty()
        );

        let svg_exact = NavPlan::with_ops(
            NavDialect::Css,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: NodeTest::element(None, true, Some(String::from("linearGradient")), true),
                },
                NavOp::Filter(NavPred::AttrMatch {
                    name: NameTest::new(None, false, Some(String::from("viewbox")), true),
                    op: AttrOp::Exists,
                    value: String::new(),
                    case: AttrCase::HtmlAuto,
                }),
            ],
        );
        assert!(
            crate::engine::nav::eval_plan(&tape, &svg_exact, &html_opts)
                .unwrap()
                .value
                .as_nodes()
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn xpath_nodeset_cmp_and_following_sibling_honor_max_steps() {
        use crate::ir::nav::NavCmpOp;
        use alloc::boxed::Box;

        let mut items_storage: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
        for i in 0..300 {
            items_storage.push((alloc::format!("item{i}").into_bytes(), Vec::new()));
        }
        let items: Vec<TestElem<'_>> = items_storage
            .iter()
            .map(|(n, _)| (n.as_slice(), node_ns::NONE, &[][..]))
            .collect();
        let (buf, nodes) = make_elem_tape(&items);
        let tape = TreeTape::from_parallel_parts(&buf, nodes, Vec::new(), Vec::new(), 0);
        let any_elem = NodeTest::element(None, true, None, false);

        let all_elems = NavPlan::with_ops(
            NavDialect::XPath,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: any_elem.clone(),
                },
            ],
        );
        // `//* < //*` compares every pair of nodes when all string values are non-numeric (`NaN`).
        let cmp_plan = NavPlan::with_ops(
            NavDialect::XPath,
            vec![NavOp::EvalExpr(NavPred::CmpXPath(
                NavCmpOp::Lt,
                Box::new(NavPred::Query {
                    plan: all_elems.clone(),
                    singular: false,
                }),
                Box::new(NavPred::Query {
                    plan: all_elems,
                    singular: false,
                }),
            ))],
        );
        let sib_plan = NavPlan::with_ops(
            NavDialect::XPath,
            vec![
                NavOp::Root,
                NavOp::Step {
                    axis: NavAxis::Descendant,
                    test: any_elem.clone(),
                },
                NavOp::Step {
                    axis: NavAxis::FollowingSibling,
                    test: any_elem,
                },
            ],
        );
        let opts = NavOptions {
            max_steps: 2_000,
            ..NavOptions::default()
        };
        assert_eq!(
            crate::engine::nav::eval_plan(&tape, &cmp_plan, &opts),
            Err(NavError::StepLimitExceeded)
        );
        assert_eq!(
            crate::engine::nav::eval_plan(&tape, &sib_plan, &opts),
            Err(NavError::StepLimitExceeded)
        );
    }
}
