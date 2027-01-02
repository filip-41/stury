//! CSS Selectors Level 4 attribute, class, id, and pseudo-class matchers.

#![forbid(unsafe_code)]

use alloc::string::String;

const MAX_CSS_REGEX_CACHE: usize = 64;

use crate::ir::nav::{
    AttrCase, AttrOp, CssPseudo, NameTest, NavDialect, NavPred, compile_css_regex,
};
use crate::model::NodeKind;

use super::super::NavError;
use super::super::eval::{EvalCtx, eval_plan_from, eval_relative_has_contains};
use super::super::index::{ElementView, TapeIndex, attr_ns_uri, is_vns};
use super::{elem_allows_html_ci, eval_inline_step_pred, is_css_ws, match_name_test};

/// HTML Living Standard §4.16.3: 46 HTML attribute names matching ASCII case-insensitively
/// (strictly sorted in ASCII lexicographical order for O(log 46) binary search).
const HTML_CI_ATTRS: [&[u8]; 46] = [
    b"accept",
    b"accept-charset",
    b"align",
    b"alink",
    b"axis",
    b"bgcolor",
    b"charset",
    b"checked",
    b"clear",
    b"codetype",
    b"color",
    b"compact",
    b"declare",
    b"defer",
    b"dir",
    b"direction",
    b"disabled",
    b"enctype",
    b"face",
    b"frame",
    b"hreflang",
    b"http-equiv",
    b"lang",
    b"language",
    b"link",
    b"media",
    b"method",
    b"multiple",
    b"nohref",
    b"noresize",
    b"noshade",
    b"nowrap",
    b"readonly",
    b"rel",
    b"rev",
    b"rules",
    b"scope",
    b"scrolling",
    b"selected",
    b"shape",
    b"target",
    b"text",
    b"type",
    b"valign",
    b"valuetype",
    b"vlink",
];

#[inline(always)]
const fn html_ci_hash6(s: &[u8]) -> u32 {
    let len = s.len();
    if len == 0 {
        return 0;
    }
    let (a, b) = ((s[0] | 0x20) as u32, (s[len - 1] | 0x20) as u32);
    (a.wrapping_mul(31) ^ b.wrapping_mul(17) ^ (len as u32).wrapping_mul(7)) & 63
}

const HTML_CI_ATTR_MASK: u64 = {
    let (mut mask, mut i) = (0u64, 0usize);
    while i < HTML_CI_ATTRS.len() {
        mask |= 1u64 << html_ci_hash6(HTML_CI_ATTRS[i]);
        i += 1;
    }
    mask
};

#[inline]
pub(crate) fn is_html_ci_attr(name: &[u8]) -> bool {
    let len = name.len();
    if !(3..=14).contains(&len) || (HTML_CI_ATTR_MASK & (1u64 << html_ci_hash6(name))) == 0 {
        return false;
    }
    let mut buf = [0u8; 14];
    let Some(lower) = crate::model::lower_ascii_into(name, &mut buf) else {
        return false;
    };
    HTML_CI_ATTRS.binary_search(&lower).is_ok()
}

pub(crate) fn eval_simple_attr(
    idx: &TapeIndex<'_, '_>,
    handle: u32,
    attr: &[u8],
    want: &str,
    split_ws: bool,
    html_mode: bool,
    quirks: bool,
) -> bool {
    if (split_ws && want.is_empty()) || is_vns(handle) {
        return false;
    }
    let Some(&elem) = idx.tape().nodes().get(handle as usize) else {
        return false;
    };
    let cmp = |t: &[u8]| {
        if quirks {
            t.eq_ignore_ascii_case(want.as_bytes())
        } else {
            t == want.as_bytes()
        }
    };
    idx.element_view(handle)
        .attr_value(attr, elem_allows_html_ci(elem, html_mode))
        .is_some_and(|val| {
            if split_ws {
                val.split(|&b| is_css_ws(b)).any(cmp)
            } else {
                cmp(val)
            }
        })
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn eval_attr_match(
    idx: &TapeIndex<'_, '_>,
    handle: u32,
    nt: &NameTest,
    op: AttrOp,
    want: &str,
    case: AttrCase,
    html_mode: bool,
    allow_html_fold: bool,
) -> bool {
    if is_vns(handle) {
        return false;
    }
    let (tape, nodes) = (idx.tape(), idx.tape().nodes());
    let Some(&elem) = nodes
        .get(handle as usize)
        .filter(|e| e.kind() == Some(NodeKind::Element) && e.has_attr_or_ns())
    else {
        return false;
    };
    let Some(name) = nt.local.as_deref() else {
        return false;
    };
    let is_html = allow_html_fold && elem_allows_html_ci(elem, html_mode);
    let can_fold_name = is_html && nt.ascii_ci && nt.ns_uri.is_none();
    let fc = tape.first_content(handle);
    for cur in (handle as usize + 2..fc.saturating_sub(1)).step_by(2) {
        let (k_node, v_node) = (nodes[cur], nodes[cur + 1]);
        if nt.hash16 != 0 {
            let nh = k_node.name_hash16();
            if nh != 0 && nh != nt.hash16 {
                continue;
            }
        }
        let uri = (can_fold_name && nt.ns_any).then(|| attr_ns_uri(tape, handle, (cur + 1) as u32));
        let fold_name = uri.map_or(can_fold_name, <[u8]>::is_empty);
        if match_name_test(
            k_node,
            || tape.raw_bytes(k_node).unwrap_or(b""),
            nt,
            fold_name,
            || uri.unwrap_or_else(|| attr_ns_uri(tape, handle, (cur + 1) as u32)),
        ) {
            if op == AttrOp::Exists {
                return true;
            }
            let fold_val = match case {
                AttrCase::Sensitive => false,
                AttrCase::Insensitive => true,
                AttrCase::HtmlAuto => fold_name && is_html_ci_attr(name.as_bytes()),
            };
            if match_attr_value(
                tape.raw_bytes(v_node).unwrap_or(b""),
                want.as_bytes(),
                op,
                fold_val,
            ) {
                return true;
            }
        }
    }
    false
}

pub(crate) fn match_attr_value(val: &[u8], want: &[u8], op: AttrOp, ci: bool) -> bool {
    let eq = |a: &[u8], b: &[u8]| {
        if ci {
            a.eq_ignore_ascii_case(b)
        } else {
            a == b
        }
    };
    match op {
        AttrOp::Exists => true,
        AttrOp::Eq => eq(val, want),
        AttrOp::Includes => {
            !want.is_empty()
                && !want.iter().any(|&b| is_css_ws(b))
                && val.split(|&b| is_css_ws(b)).any(|t| eq(t, want))
        }
        AttrOp::DashMatch => {
            eq(val, want)
                || (val.len() > want.len()
                    && val[want.len()] == b'-'
                    && eq(&val[..want.len()], want))
        }
        AttrOp::Prefix => {
            !want.is_empty() && val.len() >= want.len() && eq(&val[..want.len()], want)
        }
        AttrOp::Suffix => {
            !want.is_empty() && val.len() >= want.len() && eq(&val[val.len() - want.len()..], want)
        }
        AttrOp::Substring => {
            !want.is_empty()
                && val.len() >= want.len()
                && val.windows(want.len()).any(|w| eq(w, want))
        }
    }
}

#[inline]
pub(crate) fn matches_an_plus_b(index: i32, a: i32, b: i32) -> bool {
    if a == 0 {
        return index == b;
    }
    let (d, a) = (i64::from(index) - i64::from(b), i64::from(a));
    !((d < 0 && a > 0) || (d > 0 && a < 0)) && d % a == 0
}

pub(crate) fn eval_css_pseudo(
    ctx: &mut EvalCtx<'_, '_, '_>,
    handle: u32,
    pseudo: &CssPseudo,
) -> Result<bool, NavError> {
    if is_vns(handle) {
        return Ok(false);
    }
    let nodes = ctx.idx.tape().nodes();
    if nodes.get(handle as usize).and_then(|n| n.kind()) != Some(NodeKind::Element) {
        return Ok(false);
    }
    match pseudo {
        CssPseudo::Root => {
            let p = ctx.idx.parent_of(handle);
            Ok(p.is_none()
                || p.is_some_and(|pi| nodes[pi as usize].kind() == Some(NodeKind::Document)))
        }
        CssPseudo::Empty => Ok(ctx.idx.element_view(handle).is_empty_element()),
        CssPseudo::Checked => {
            let v = ctx.idx.element_view(handle);
            let loc = v.local_name();
            if loc.eq_ignore_ascii_case(b"option") {
                return Ok(v.attr_value(b"selected", true).is_some());
            }
            if loc.eq_ignore_ascii_case(b"input") {
                let ty = v.attr_value(b"type", true).unwrap_or(b"");
                return Ok((ty.eq_ignore_ascii_case(b"checkbox")
                    || ty.eq_ignore_ascii_case(b"radio"))
                    && v.attr_value(b"checked", true).is_some());
            }
            Ok(false)
        }
        CssPseudo::Disabled | CssPseudo::Enabled => {
            let view = ctx.idx.element_view(handle);
            let loc = view.local_name();
            const CTRLS: [&[u8]; 7] = [
                b"button",
                b"input",
                b"select",
                b"textarea",
                b"optgroup",
                b"option",
                b"fieldset",
            ];
            if !CTRLS.iter().any(|&t| loc.eq_ignore_ascii_case(t)) {
                return Ok(false);
            }
            Ok(is_element_disabled(ctx, handle)? == matches!(pseudo, CssPseudo::Disabled))
        }
        CssPseudo::Contains(sub)
        | CssPseudo::IContains(sub)
        | CssPseudo::DirectContains(sub)
        | CssPseudo::DirectIContains(sub) => {
            ctx.css_text_buf.clear();
            let direct = matches!(
                pseudo,
                CssPseudo::DirectContains(_) | CssPseudo::DirectIContains(_)
            );
            let ci = matches!(
                pseudo,
                CssPseudo::IContains(_) | CssPseudo::DirectIContains(_)
            );
            if direct {
                super::super::index::collect_direct_text_skip_sections(
                    ctx.idx.tape(),
                    handle,
                    &mut ctx.css_text_buf,
                );
            } else {
                ctx.idx
                    .element_view(handle)
                    .collect_text(&mut ctx.css_text_buf);
            }
            Ok(if ci {
                contains_ci(&ctx.css_text_buf, sub)
            } else {
                ctx.css_text_buf.contains(sub.as_str())
            })
        }
        CssPseudo::Matches {
            pattern,
            case_insensitive,
            dot_all,
            multiline,
        } => {
            let mut text = core::mem::take(&mut ctx.css_text_buf);
            text.clear();
            ctx.idx.element_view(handle).collect_text(&mut text);
            let res = eval_css_regex(ctx, &text, pattern, *case_insensitive, *dot_all, *multiline);
            ctx.css_text_buf = text;
            res
        }
        _ => eval_css_structural(ctx, handle, pseudo),
    }
}

fn contains_ci(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return true;
    }
    if haystack.is_ascii() && needle.is_ascii() {
        let (hb, nb) = (haystack.as_bytes(), needle.as_bytes());
        if hb.len() < nb.len() {
            return false;
        }
        let lo = nb[0].to_ascii_lowercase();
        let hi = nb[0].to_ascii_uppercase();
        let end = hb.len() - nb.len() + 1;
        let mut pos = 0usize;
        while let Some(rel) = memchr::memchr2(lo, hi, &hb[pos..end]) {
            let i = pos + rel;
            if hb[i + 1..i + nb.len()].eq_ignore_ascii_case(&nb[1..]) {
                return true;
            }
            pos = i + 1;
        }
        return false;
    }
    let h_lower = haystack.to_lowercase();
    if needle
        .chars()
        .all(|c| c.to_lowercase().eq(core::iter::once(c)))
    {
        h_lower.contains(needle)
    } else {
        h_lower.contains(&needle.to_lowercase())
    }
}

fn eval_css_regex(
    ctx: &mut EvalCtx<'_, '_, '_>,
    text: &str,
    pattern: &str,
    case_insensitive: bool,
    dot_all: bool,
    multiline: bool,
) -> Result<bool, NavError> {
    let run_css_vm = |ctx: &mut EvalCtx<'_, '_, '_>,
                      vm: &regex_automata::nfa::thompson::pikevm::PikeVM,
                      should_reset: bool,
                      text: &str| {
        let mut created = false;
        let cache = ctx.css_regex_scratch.get_or_insert_with(|| {
            created = true;
            vm.create_cache()
        });
        if !created && should_reset {
            cache.reset(vm);
        }
        vm.is_match(cache, text)
    };
    let flags = u8::from(case_insensitive) | (u8::from(dot_all) << 1) | (u8::from(multiline) << 2);
    if let Some(idx) = ctx
        .css_regex_cache
        .iter()
        .position(|(p, f, _)| *f == flags && p == pattern)
    {
        if ctx.css_regex_cache[idx].2.is_none() {
            return Err(NavError::TypeError("invalid regex in :matches()"));
        }
        let vm = ctx.css_regex_cache[idx].2.as_ref().unwrap().clone();
        let should_reset = ctx.css_regex_last_idx != Some(idx);
        ctx.css_regex_last_idx = Some(idx);
        return Ok(run_css_vm(ctx, &vm, should_reset, text));
    }
    let Some(vm) = compile_css_regex(pattern, case_insensitive, dot_all, multiline) else {
        if ctx.css_regex_cache.len() < MAX_CSS_REGEX_CACHE {
            ctx.css_regex_cache
                .push((String::from(pattern), flags, None));
        }
        return Err(NavError::TypeError("invalid regex in :matches()"));
    };
    let matched = run_css_vm(ctx, &vm, true, text);
    if ctx.css_regex_cache.len() < MAX_CSS_REGEX_CACHE {
        let idx = ctx.css_regex_cache.len();
        ctx.css_regex_cache
            .push((String::from(pattern), flags, Some(vm)));
        ctx.css_regex_last_idx = Some(idx);
    } else {
        ctx.css_regex_last_idx = None;
    }
    Ok(matched)
}

fn is_disabled_elem(idx: &TapeIndex<'_, '_>, h: u32, tag: &[u8]) -> bool {
    idx.tape().nodes().get(h as usize).and_then(|n| n.kind()) == Some(NodeKind::Element) && {
        let v = idx.element_view(h);
        v.local_name().eq_ignore_ascii_case(tag) && v.attr_value(b"disabled", true).is_some()
    }
}

fn is_element_disabled(ctx: &mut EvalCtx<'_, '_, '_>, handle: u32) -> Result<bool, NavError> {
    let idx = ctx.idx;
    let view = idx.element_view(handle);
    if view.attr_value(b"disabled", true).is_some() {
        return Ok(true);
    }
    if view.local_name().eq_ignore_ascii_case(b"option")
        && idx
            .parent_of(handle)
            .is_some_and(|p| is_disabled_elem(idx, p, b"optgroup"))
    {
        return Ok(true);
    }
    let nodes = idx.tape().nodes();
    let mut cur = handle;
    while let Some(p) = idx.parent_of(cur) {
        ctx.charge_step()?;
        if is_disabled_elem(idx, p, b"fieldset") {
            let (mut c, end, mut first_leg) = (idx.first_content(p), idx.node_end(p), None);
            while c < end {
                ctx.charge_step()?;
                if nodes[c as usize].kind() == Some(NodeKind::Element)
                    && idx
                        .element_view(c)
                        .local_name()
                        .eq_ignore_ascii_case(b"legend")
                {
                    first_leg = Some(c);
                    break;
                }
                c = idx.node_end(c);
            }
            if first_leg != Some(cur) {
                return Ok(true);
            }
        }
        cur = p;
    }
    Ok(false)
}

fn match_structural_pos(pseudo: &CssPseudo, pos: i32, total: i32) -> bool {
    match *pseudo {
        CssPseudo::FirstChild | CssPseudo::FirstOfType => pos == 1,
        CssPseudo::LastChild | CssPseudo::LastOfType => pos == total,
        CssPseudo::OnlyChild | CssPseudo::OnlyOfType => total == 1,
        CssPseudo::NthChild { a, b, from_end, .. } | CssPseudo::NthOfType { a, b, from_end } => {
            matches_an_plus_b(if from_end { total - pos + 1 } else { pos }, a, b)
        }
        _ => false,
    }
}

fn eval_css_structural(
    ctx: &mut EvalCtx<'_, '_, '_>,
    handle: u32,
    pseudo: &CssPseudo,
) -> Result<bool, NavError> {
    let Some(parent) = ctx.idx.parent_of(handle) else {
        return Ok(false);
    };
    let of_filter = match pseudo {
        CssPseudo::NthChild { of_filter, .. } => of_filter.as_deref(),
        _ => None,
    };
    let by_type = matches!(
        pseudo,
        CssPseudo::FirstOfType
            | CssPseudo::LastOfType
            | CssPseudo::OnlyOfType
            | CssPseudo::NthOfType { .. }
    );
    if !by_type && of_filter.is_none() {
        let children = ctx.child_elements(parent)?;
        return Ok(children
            .binary_search(&handle)
            .is_ok_and(|i| match_structural_pos(pseudo, (i + 1) as i32, children.len() as i32)));
    }
    if let Some(f) = of_filter
        && !eval_css_pred_single(ctx, handle, f)?
    {
        return Ok(false);
    }
    let stop_at_self = matches!(
        pseudo,
        CssPseudo::FirstOfType
            | CssPseudo::NthChild {
                from_end: false,
                ..
            }
            | CssPseudo::NthOfType {
                from_end: false,
                ..
            }
    );
    let nodes = ctx.idx.tape().nodes();
    let my_view = ctx.idx.element_view(handle);
    let (my_local, my_uri) = (my_view.local_name(), my_view.ns_uri());
    let fold = elem_allows_html_ci(nodes[handle as usize], ctx.html_mode);
    let (mut pos, mut total, mut cur, p_end) = (
        0i32,
        0i32,
        ctx.idx.first_content(parent),
        ctx.idx.node_end(parent),
    );
    while cur < p_end {
        ctx.charge_step()?;
        if nodes[cur as usize].kind() == Some(NodeKind::Element) {
            let ok = cur == handle
                || if by_type {
                    let v = ctx.idx.element_view(cur);
                    v.ns_uri() == my_uri
                        && if fold {
                            v.local_name().eq_ignore_ascii_case(my_local)
                        } else {
                            v.local_name() == my_local
                        }
                } else {
                    eval_css_pred_single(ctx, cur, of_filter.unwrap())?
                };
            if ok {
                total += 1;
                if cur == handle {
                    pos = total;
                    if stop_at_self {
                        break;
                    }
                } else if (matches!(pseudo, CssPseudo::OnlyOfType) && total > 1)
                    || (matches!(pseudo, CssPseudo::LastOfType) && pos > 0)
                {
                    return Ok(false);
                }
            }
        }
        cur = ctx.idx.node_end(cur);
    }
    Ok(pos != 0 && match_structural_pos(pseudo, pos, total))
}

pub(crate) fn eval_css_pred_single(
    ctx: &mut EvalCtx<'_, '_, '_>,
    handle: u32,
    pred: &NavPred,
) -> Result<bool, NavError> {
    ctx.charge_step()?;
    match pred {
        NavPred::Bool(b) => Ok(*b),
        NavPred::Not(inner) => Ok(!eval_css_pred_single(ctx, handle, inner)?),
        NavPred::And(l, r) => {
            Ok(eval_css_pred_single(ctx, handle, l)? && eval_css_pred_single(ctx, handle, r)?)
        }
        NavPred::Or(l, r) => {
            Ok(eval_css_pred_single(ctx, handle, l)? || eval_css_pred_single(ctx, handle, r)?)
        }
        NavPred::NodeTest(_) | NavPred::AttrMatch { .. } | NavPred::Class(_) | NavPred::Id(_) => {
            Ok(eval_inline_step_pred(
                ctx.idx,
                handle,
                pred,
                NavDialect::Css,
                ctx.html_mode,
                ctx.quirks_mode,
            ))
        }
        NavPred::CssPseudo(p) => eval_css_pseudo(ctx, handle, p),
        NavPred::RelativeHas { scope, sub } => eval_relative_has_contains(ctx, *scope, sub, handle),
        NavPred::Query { plan, .. } => Ok(!eval_plan_from(ctx, &[handle], plan)?.is_empty()),
        _ => Ok(false),
    }
}
