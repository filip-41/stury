//! Streaming CSS4 selector compiler and O(P * D) ancestor matcher reusing
//! [`crate::lang::css::compile_with_options`] and [`crate::ir::nav`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::html::atoms::{Namespace, TagAtom};
use crate::formats::html::tokenizer::is_html_ws;
use crate::ir::nav::{
    AttrCase, AttrOp, CssPseudo, DisplaySuffix, NameTest, NavAxis, NavOp, NavPlan, NavPred,
    NodeTest,
};
use crate::lang::css::{CssOptions, compile_with_options};

use super::tokens::AttrSpan;
use super::{OpenFrame, RewriterError};

const MAX_SELECTOR_PARTS: usize = 64;
const MAX_SELECTOR_DEPTH: usize = 32;

/// HTML Living Standard §4.16.3: 46 HTML attribute names matching ASCII case-insensitively.
const HTML_CI_ATTRS: &str = "\
accept accept-charset align alink axis bgcolor charset checked clear codetype color compact \
declare defer dir direction disabled enctype face frame hreflang http-equiv lang language link \
media method multiple nohref noresize noshade nowrap readonly rel rev rules scope scrolling \
selected shape target text type valign valuetype vlink";

#[inline]
fn is_html_ci_attr(name: &[u8]) -> bool {
    (3..=14).contains(&name.len())
        && HTML_CI_ATTRS
            .split(' ')
            .any(|s| s.as_bytes().eq_ignore_ascii_case(name))
}

#[inline]
fn bad_sel(msg: impl Into<String>) -> RewriterError {
    RewriterError::InvalidSelector(msg.into())
}

#[inline]
pub(super) fn find_attr<'a>(attrs: &'a [(String, String)], name: &str) -> Option<&'a str> {
    attrs
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

#[derive(Debug, Clone, Copy, Default)]
pub(super) struct TagFilter {
    any: bool,
    atoms: [u64; 2],
    custom: bool,
}

impl TagFilter {
    #[inline(always)]
    pub(super) fn accepts(&self, atom: TagAtom) -> bool {
        if self.any {
            return true;
        }
        if atom == TagAtom::Other {
            return self.custom;
        }
        let idx = atom as usize;
        if idx < 128 {
            (self.atoms[idx >> 6] & (1u64 << (idx & 63))) != 0
        } else {
            true
        }
    }

    pub(super) fn merge(&mut self, other: Self) {
        self.any |= other.any;
        self.atoms[0] |= other.atoms[0];
        self.atoms[1] |= other.atoms[1];
        self.custom |= other.custom;
    }

    fn insert_node_test(&mut self, nt: &CompiledNodeTest) {
        match nt {
            CompiledNodeTest::Any
            | CompiledNodeTest::Element {
                atom: None,
                local: None,
                ..
            } => self.any = true,
            CompiledNodeTest::Element {
                atom: Some(atom), ..
            } => {
                let idx = *atom as usize;
                if idx < 128 {
                    self.atoms[idx >> 6] |= 1u64 << (idx & 63);
                } else {
                    self.any = true;
                }
            }
            CompiledNodeTest::Element {
                atom: None,
                local: Some(_),
                ..
            } => self.custom = true,
            CompiledNodeTest::Never => {}
        }
    }
}

#[derive(Debug, Clone)]
enum CompiledNodeTest {
    Any,
    Element {
        ns_mask: u8,
        atom: Option<TagAtom>,
        local: Option<Box<str>>,
        ascii_ci: bool,
    },
    Never,
}

impl CompiledNodeTest {
    fn from_nav(nt: &NodeTest) -> Self {
        match nt {
            NodeTest::Any | NodeTest::Node => Self::Any,
            NodeTest::Element(name) => {
                let ns_mask = if name.ns_any {
                    0b111
                } else {
                    match name.ns_uri.as_deref() {
                        Some("http://www.w3.org/1999/xhtml") => 0b001,
                        Some("http://www.w3.org/2000/svg") => 0b010,
                        Some("http://www.w3.org/1998/Math/MathML") => 0b100,
                        _ => 0,
                    }
                };
                if ns_mask == 0 {
                    return Self::Never;
                }
                let Some(ref w) = name.local else {
                    return Self::Element {
                        ns_mask,
                        atom: None,
                        local: None,
                        ascii_ci: name.ascii_ci,
                    };
                };
                let atom = TagAtom::from_ascii_ci(w.as_bytes());
                if atom != TagAtom::Other {
                    if !name.ascii_ci && w.as_bytes() != atom.as_bytes() {
                        Self::Never
                    } else {
                        Self::Element {
                            ns_mask,
                            atom: Some(atom),
                            local: None,
                            ascii_ci: name.ascii_ci,
                        }
                    }
                } else {
                    Self::Element {
                        ns_mask,
                        atom: None,
                        local: Some(Box::from(w.as_str())),
                        ascii_ci: name.ascii_ci,
                    }
                }
            }
            _ => Self::Never,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Combinator {
    Descendant,
    Child,
}

#[derive(Debug, Clone)]
struct Compound {
    elem: CompiledNodeTest,
    preds: Vec<NavPred>,
}

#[derive(Debug, Clone)]
struct ComplexSelector(Vec<(Option<Combinator>, Compound)>);

#[derive(Debug, Clone)]
pub(super) struct StreamingSelectorList {
    selectors: Vec<ComplexSelector>,
    tag_filter: TagFilter,
    needs_ancestor_attrs: bool,
}

/// Read-only view over either zero-allocation parsed start-tag spans or owned ancestor attributes.
#[derive(Clone, Copy)]
pub(super) enum AttrsRef<'a> {
    Spans {
        raw: &'a [u8],
        dec: &'a [u8],
        spans: &'a [AttrSpan],
        preserve_case: bool,
    },
    Owned(&'a [(String, String)]),
}

impl<'a> AttrsRef<'a> {
    #[inline]
    fn get_ci(self, name: &str) -> Option<&'a [u8]> {
        self.get_matching(name, true)
    }

    #[inline]
    fn get_matching(self, name: &str, ascii_ci: bool) -> Option<&'a [u8]> {
        let nb = name.as_bytes();
        match self {
            Self::Spans {
                raw,
                dec,
                spans,
                preserve_case,
            } => {
                for s in spans {
                    let k = s.name_bytes(raw, dec);
                    let eq = if ascii_ci {
                        k.eq_ignore_ascii_case(nb)
                    } else if !preserve_case && s.has_upper_name {
                        bytes_eq_lower_lhs(k, nb)
                    } else {
                        k == nb
                    };
                    if eq {
                        return Some(s.val_bytes(raw, dec));
                    }
                }
                None
            }
            Self::Owned(attrs) => attrs
                .iter()
                .find(|(k, _)| bytes_eq(k.as_bytes(), nb, ascii_ci))
                .map(|(_, v)| v.as_bytes()),
        }
    }
}

/// Element metadata evaluated against compiled CSS4 selectors on start tags and open ancestors.
pub(super) struct ElementView<'a> {
    pub(super) atom: TagAtom,
    pub(super) tag_lower: &'a [u8],
    pub(super) attrs: AttrsRef<'a>,
    pub(super) ns: Namespace,
    pub(super) child_index: u32,
    pub(super) is_first_legend: bool,
}

/// Compiles a CSS4 selector string via [`crate::lang::css::compile_with_options`] and validates
/// that all operators and pseudo-classes are streamable in O(1) memory per open ancestor frame.
pub(super) fn compile_streaming_selector(
    selector: &str,
) -> Result<StreamingSelectorList, RewriterError> {
    let opts = CssOptions {
        html_mode: true,
        quirks_mode: false,
        max_depth: MAX_SELECTOR_DEPTH,
        ..CssOptions::default()
    };
    let plan = compile_with_options(selector, &opts).map_err(|e| bad_sel(format!("{e}")))?;
    if plan.display_suffix != DisplaySuffix::Default {
        return Err(bad_sel(
            "CSS display suffixes are not supported in streaming HTML rewriter",
        ));
    }
    let plans = match plan.ops.as_slice() {
        [NavOp::Union(subs)] => subs.as_slice(),
        _ => core::slice::from_ref(&plan),
    };
    let selectors = plans
        .iter()
        .map(lower_complex_plan)
        .collect::<Result<Vec<_>, _>>()?;
    let mut tag_filter = TagFilter::default();
    let mut needs_ancestor_attrs = false;
    for sel in &selectors {
        let last = sel.0.len() - 1;
        tag_filter.insert_node_test(&sel.0[last].1.elem);
        if !needs_ancestor_attrs {
            needs_ancestor_attrs = sel.0[..last]
                .iter()
                .any(|(_, c)| c.preds.iter().any(pred_needs_any_attr))
                || sel.0[last].1.preds.iter().any(pred_needs_ancestor_attr);
        }
    }
    Ok(StreamingSelectorList {
        selectors,
        tag_filter,
        needs_ancestor_attrs,
    })
}

fn pred_needs_any_attr(pred: &NavPred) -> bool {
    match pred {
        NavPred::Class(_)
        | NavPred::Id(_)
        | NavPred::AttrMatch { .. }
        | NavPred::CssPseudo(CssPseudo::Checked | CssPseudo::Disabled | CssPseudo::Enabled)
        | NavPred::Query { .. } => true,
        NavPred::Not(inner) => pred_needs_any_attr(inner),
        NavPred::And(a, b) | NavPred::Or(a, b) => pred_needs_any_attr(a) || pred_needs_any_attr(b),
        _ => false,
    }
}

fn pred_needs_ancestor_attr(pred: &NavPred) -> bool {
    match pred {
        NavPred::CssPseudo(CssPseudo::Disabled | CssPseudo::Enabled) => true,
        NavPred::Query { plan, .. } => plan.ops.iter().any(|op| match op {
            NavOp::Filter(inner) => pred_needs_any_attr(inner),
            _ => false,
        }),
        NavPred::Not(inner) => pred_needs_ancestor_attr(inner),
        NavPred::And(a, b) | NavPred::Or(a, b) => {
            pred_needs_ancestor_attr(a) || pred_needs_ancestor_attr(b)
        }
        _ => false,
    }
}

fn lower_complex_plan(plan: &NavPlan) -> Result<ComplexSelector, RewriterError> {
    let mut ops = plan.ops.iter();
    if !matches!(ops.next(), Some(NavOp::Root)) {
        return Err(bad_sel("expected rooted CSS selector plan"));
    }
    let Some(NavOp::Step {
        axis: NavAxis::Descendant,
        test,
    }) = ops.next()
    else {
        return Err(bad_sel("expected initial CSS element test"));
    };
    let mut parts = vec![(
        None,
        Compound {
            elem: CompiledNodeTest::from_nav(test),
            preds: Vec::new(),
        },
    )];
    for op in ops {
        match op {
            NavOp::Filter(pred) => {
                validate_pred(pred)?;
                parts.last_mut().expect("part").1.preds.push(pred.clone());
            }
            NavOp::Step {
                axis: axis @ (NavAxis::Descendant | NavAxis::Child),
                test,
            } => {
                if parts.len() >= MAX_SELECTOR_PARTS {
                    return Err(bad_sel("selector exceeds maximum depth"));
                }
                let comb = if *axis == NavAxis::Child {
                    Combinator::Child
                } else {
                    Combinator::Descendant
                };
                parts.push((
                    Some(comb),
                    Compound {
                        elem: CompiledNodeTest::from_nav(test),
                        preds: Vec::new(),
                    },
                ));
            }
            _ => {
                let msg = match op {
                    NavOp::NextElemSibling(_) => {
                        "adjacent sibling combinator '+' is not supported in streaming HTML rewriter"
                    }
                    NavOp::Step {
                        axis: NavAxis::FollowingSibling,
                        ..
                    } => {
                        "general sibling combinator '~' is not supported in streaming HTML rewriter"
                    }
                    NavOp::RelativeHas { .. } => {
                        ":has() pseudo-class is not supported in streaming HTML rewriter"
                    }
                    _ => "unsupported CSS selector operator in streaming HTML rewriter",
                };
                return Err(bad_sel(msg));
            }
        }
    }
    Ok(ComplexSelector(parts))
}

fn validate_pred(pred: &NavPred) -> Result<(), RewriterError> {
    match pred {
        NavPred::Bool(_)
        | NavPred::Class(_)
        | NavPred::Id(_)
        | NavPred::AttrMatch { .. }
        | NavPred::NodeTest(_)
        | NavPred::CssPseudo(
            CssPseudo::Root
            | CssPseudo::FirstChild
            | CssPseudo::Checked
            | CssPseudo::Disabled
            | CssPseudo::Enabled
            | CssPseudo::NthChild {
                from_end: false,
                of_filter: None,
                ..
            },
        ) => Ok(()),
        NavPred::Not(inner) => validate_pred(inner),
        NavPred::And(a, b) | NavPred::Or(a, b) => {
            validate_pred(a)?;
            validate_pred(b)
        }
        NavPred::Query { plan, .. } => {
            let mut steps = 0usize;
            for op in &plan.ops {
                match op {
                    NavOp::Step {
                        axis: NavAxis::Parent | NavAxis::Ancestor,
                        ..
                    } => {
                        steps += 1;
                        if steps >= MAX_SELECTOR_PARTS {
                            return Err(bad_sel("nested selector exceeds maximum depth"));
                        }
                    }
                    NavOp::Filter(inner) => validate_pred(inner)?,
                    _ => {
                        return Err(bad_sel(
                            "sibling combinator inside :is()/:not() is not supported in streaming HTML rewriter",
                        ));
                    }
                }
            }
            Ok(())
        }
        NavPred::CssPseudo(_) => Err(bad_sel(
            "pseudo-class requires lookahead or unbounded sibling state in streaming HTML rewriter",
        )),
        NavPred::RelativeHas { .. } => Err(bad_sel(
            ":has() pseudo-class is not supported in streaming HTML rewriter",
        )),
        _ => Err(bad_sel(
            "unsupported CSS predicate in streaming HTML rewriter",
        )),
    }
}

#[inline(always)]
const fn ns_bit(ns: Namespace) -> u8 {
    1u8 << (ns as u8)
}

#[inline(always)]
fn bytes_eq(a: &[u8], b: &[u8], ci: bool) -> bool {
    if ci {
        a.eq_ignore_ascii_case(b)
    } else {
        a == b
    }
}

#[inline]
fn bytes_eq_lower_lhs(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(&x, &y)| x.to_ascii_lowercase() == y)
}

#[inline]
fn matches_an_plus_b(index: i32, a: i32, b: i32) -> bool {
    if a == 0 {
        return index == b;
    }
    let (d, a) = (i64::from(index) - i64::from(b), i64::from(a));
    !((d < 0 && a > 0) || (d > 0 && a < 0)) && d % a == 0
}

#[inline(always)]
fn match_compiled_node_test(nt: &CompiledNodeTest, elem: &ElementView<'_>) -> bool {
    match nt {
        CompiledNodeTest::Any => true,
        CompiledNodeTest::Element {
            ns_mask,
            atom,
            local,
            ascii_ci,
        } => {
            if (*ns_mask & ns_bit(elem.ns)) == 0 {
                return false;
            }
            if let Some(want_atom) = *atom {
                elem.atom == want_atom
            } else if let Some(w) = local.as_deref() {
                elem.atom == TagAtom::Other && bytes_eq(elem.tag_lower, w.as_bytes(), *ascii_ci)
            } else {
                true
            }
        }
        CompiledNodeTest::Never => false,
    }
}

fn match_attr_pred(
    nt: &NameTest,
    op: AttrOp,
    want: &str,
    case: AttrCase,
    elem: &ElementView<'_>,
) -> bool {
    let (None, Some(attr_name)) = (nt.ns_uri.as_ref(), nt.local.as_deref()) else {
        return false;
    };
    let Some(vb) = elem.attrs.get_matching(attr_name, nt.ascii_ci) else {
        return false;
    };
    let ci = match case {
        AttrCase::Sensitive => false,
        AttrCase::Insensitive => true,
        AttrCase::HtmlAuto => elem.ns == Namespace::Html && is_html_ci_attr(attr_name.as_bytes()),
    };
    let nb = want.as_bytes();
    match op {
        AttrOp::Exists => true,
        AttrOp::Eq => bytes_eq(vb, nb, ci),
        AttrOp::Includes => {
            !nb.is_empty()
                && !nb.iter().copied().any(is_html_ws)
                && vb.split(|&b| is_html_ws(b)).any(|w| bytes_eq(w, nb, ci))
        }
        AttrOp::DashMatch => {
            bytes_eq(vb, nb, ci)
                || (vb.len() > nb.len()
                    && vb[nb.len()] == b'-'
                    && bytes_eq(&vb[..nb.len()], nb, ci))
        }
        AttrOp::Prefix => {
            !nb.is_empty() && vb.len() >= nb.len() && bytes_eq(&vb[..nb.len()], nb, ci)
        }
        AttrOp::Suffix => {
            !nb.is_empty() && vb.len() >= nb.len() && bytes_eq(&vb[vb.len() - nb.len()..], nb, ci)
        }
        AttrOp::Substring => {
            !nb.is_empty()
                && vb.len() >= nb.len()
                && vb.windows(nb.len()).any(|w| bytes_eq(w, nb, ci))
        }
    }
}

fn is_element_disabled(elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    elem.attrs.get_ci("disabled").is_some()
        || (elem.atom == TagAtom::Option
            && ancestors.last().is_some_and(|p| {
                p.atom == TagAtom::Optgroup && find_attr(&p.attrs, "disabled").is_some()
            }))
        || ancestors.iter().enumerate().rev().any(|(i, anc)| {
            anc.atom == TagAtom::Fieldset
                && find_attr(&anc.attrs, "disabled").is_some()
                && !ancestors
                    .get(i + 1)
                    .map_or(elem.is_first_legend, |c| c.is_first_legend)
        })
}

fn match_pseudo(pseudo: &CssPseudo, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match pseudo {
        CssPseudo::Root => ancestors.is_empty(),
        CssPseudo::FirstChild => elem.child_index == 1,
        CssPseudo::NthChild {
            a,
            b,
            from_end: false,
            of_filter: None,
        } => matches_an_plus_b(elem.child_index as i32, *a, *b),
        CssPseudo::Checked => match elem.atom {
            TagAtom::Option => elem.attrs.get_ci("selected").is_some(),
            TagAtom::Input => {
                let ty = elem.attrs.get_ci("type").unwrap_or(b"");
                (ty.eq_ignore_ascii_case(b"checkbox") || ty.eq_ignore_ascii_case(b"radio"))
                    && elem.attrs.get_ci("checked").is_some()
            }
            _ => false,
        },
        CssPseudo::Disabled | CssPseudo::Enabled => {
            matches!(
                elem.atom,
                TagAtom::Button
                    | TagAtom::Input
                    | TagAtom::Select
                    | TagAtom::Textarea
                    | TagAtom::Optgroup
                    | TagAtom::Option
                    | TagAtom::Fieldset
            ) && (is_element_disabled(elem, ancestors) == matches!(pseudo, CssPseudo::Disabled))
        }
        _ => false,
    }
}

#[inline]
fn match_pred(pred: &NavPred, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match pred {
        NavPred::Bool(b) => *b,
        NavPred::Not(inner) => !match_pred(inner, elem, ancestors),
        NavPred::And(a, b) => match_pred(a, elem, ancestors) && match_pred(b, elem, ancestors),
        NavPred::Or(a, b) => match_pred(a, elem, ancestors) || match_pred(b, elem, ancestors),
        NavPred::NodeTest(nt) => {
            let compiled = CompiledNodeTest::from_nav(nt);
            match_compiled_node_test(&compiled, elem)
        }
        NavPred::Class(want) => {
            let wb = want.as_bytes();
            !wb.is_empty()
                && elem.attrs.get_ci("class").is_some_and(|c| {
                    c == wb || (c.len() > wb.len() && c.split(|&b| is_html_ws(b)).any(|t| t == wb))
                })
        }
        NavPred::Id(want) => elem.attrs.get_ci("id") == Some(want.as_bytes()),
        NavPred::AttrMatch {
            name,
            op,
            value,
            case,
        } => match_attr_pred(name, *op, value, *case, elem),
        NavPred::CssPseudo(p) => match_pseudo(p, elem, ancestors),
        NavPred::Query { plan, .. } => match_reverse_ancestor_plan(plan, ancestors),
        _ => false,
    }
}

#[inline(always)]
fn match_compound(comp: &Compound, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match_compiled_node_test(&comp.elem, elem)
        && comp.preds.iter().all(|p| match_pred(p, elem, ancestors))
}

/// Evaluates reverse `Parent`/`Ancestor` plans produced by `lang::css` for complex selectors inside
/// `:is()`, `:where()`, and `:not()`.
fn match_reverse_ancestor_plan(plan: &NavPlan, ancestors: &[OpenFrame]) -> bool {
    let mut rev: Vec<(Combinator, Compound)> = Vec::new();
    for op in &plan.ops {
        match op {
            NavOp::Step {
                axis: axis @ (NavAxis::Parent | NavAxis::Ancestor),
                test,
            } => rev.push((
                if *axis == NavAxis::Parent {
                    Combinator::Child
                } else {
                    Combinator::Descendant
                },
                Compound {
                    elem: CompiledNodeTest::from_nav(test),
                    preds: Vec::new(),
                },
            )),
            NavOp::Filter(pred) => {
                if let Some((_, comp)) = rev.last_mut() {
                    comp.preds.push(pred.clone());
                }
            }
            _ => return false,
        }
    }
    if rev.is_empty() {
        return true;
    }
    let mut forward = Vec::with_capacity(rev.len() + 1);
    let mut pending = None;
    for (comb, comp) in rev.into_iter().rev() {
        forward.push((pending, comp));
        pending = Some(comb);
    }
    forward.push((
        pending,
        Compound {
            elem: CompiledNodeTest::Any,
            preds: Vec::new(),
        },
    ));
    match_ancestors(&forward, ancestors)
}

/// Iterative O(P * D) ancestor matcher: splits the selector into maximal `>` child-chains
/// separated by ` ` descendant combinators and greedily matches each chain at its rightmost
/// valid position (monotonicity guarantees optimality with zero backtracking or allocation).
fn match_ancestors(parts: &[(Option<Combinator>, Compound)], ancestors: &[OpenFrame]) -> bool {
    let (mut part_idx, mut limit) = (parts.len() - 1, ancestors.len());
    while part_idx > 0 {
        let comb = parts[part_idx].0.expect("combinator");
        let seg_end = part_idx - 1;
        let mut seg_start = seg_end;
        while seg_start > 0 && parts[seg_start].0 == Some(Combinator::Child) {
            seg_start -= 1;
        }
        let seg_len = seg_end - seg_start + 1;
        if limit < seg_len {
            return false;
        }
        let matches_at = |end_excl: usize| {
            (0..seg_len).all(|k| {
                let idx = end_excl - seg_len + k;
                let f = &ancestors[idx];
                let view = ElementView {
                    atom: f.atom,
                    tag_lower: f.tag_lower_bytes(),
                    attrs: AttrsRef::Owned(&f.attrs),
                    ns: f.ns,
                    child_index: f.child_index,
                    is_first_legend: f.is_first_legend,
                };
                match_compound(&parts[seg_start + k].1, &view, &ancestors[..idx])
            })
        };
        match comb {
            Combinator::Child if matches_at(limit) => limit -= seg_len,
            Combinator::Descendant => {
                let Some(found_end) = (seg_len..=limit).rev().find(|&e| matches_at(e)) else {
                    return false;
                };
                limit = found_end - seg_len;
            }
            Combinator::Child => return false,
        }
        part_idx = seg_start;
    }
    true
}

impl StreamingSelectorList {
    #[inline(always)]
    pub(super) const fn tag_filter(&self) -> TagFilter {
        self.tag_filter
    }

    #[inline(always)]
    pub(super) const fn needs_ancestor_attrs(&self) -> bool {
        self.needs_ancestor_attrs
    }

    #[inline]
    pub(super) fn matches(&self, ancestors: &[OpenFrame], cur: &ElementView<'_>) -> bool {
        self.selectors.iter().any(|c| {
            match_compound(&c.0[c.0.len() - 1].1, cur, ancestors)
                && (c.0.len() == 1 || match_ancestors(&c.0, ancestors))
        })
    }
}
