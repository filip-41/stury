//! Streaming CSS4 selector compiler and O(P * D) ancestor matcher reusing
//! [`crate::lang::css::compile_with_options`] and [`crate::ir::nav`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeSet;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::engine::nav::{is_html_ci_attr, match_attr_value, matches_an_plus_b};
use crate::formats::html::atoms::{
    Namespace, TagAtom, adjust_foreign_attr, adjust_svg_attr_name, adjust_svg_tag_name,
};
use crate::formats::html::tokenizer::is_html_ws;
use crate::ir::nav::{
    AttrCase, AttrOp, CssPseudo, DisplaySuffix, NavAxis, NavOp, NavPlan, NavPred, NodeTest,
};
use crate::lang::css::{CssOptions, compile_with_options};

use super::tokens::AttrSpan;
use super::{OpenFrame, RewriterError};

const MAX_SELECTOR_PARTS: usize = 64;
const MAX_SELECTOR_DEPTH: usize = 32;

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
            CompiledNodeTest::Any => self.any = true,
            CompiledNodeTest::Atom { atom, .. } => {
                let idx = *atom as usize;
                if idx < 128 {
                    self.atoms[idx >> 6] |= 1u64 << (idx & 63);
                } else {
                    self.any = true;
                }
            }
            CompiledNodeTest::Custom { .. } => self.custom = true,
            CompiledNodeTest::Never => {}
        }
    }
}

const NS_HTML: u8 = 1 << 0;
const NS_SVG: u8 = 1 << 1;
const NS_MATHML: u8 = 1 << 2;

#[inline(always)]
const fn elem_ns_bit(ns: Namespace) -> u8 {
    match ns {
        Namespace::Html => NS_HTML,
        Namespace::Svg => NS_SVG,
        Namespace::MathMl => NS_MATHML,
    }
}

#[derive(Debug, Clone)]
enum CompiledNodeTest {
    Any,
    Atom { atom: TagAtom, ns_mask: u8 },
    Custom { lower: Box<str>, ns_mask: u8 },
    Never,
}

impl CompiledNodeTest {
    fn from_nav(nt: &NodeTest) -> Self {
        match nt {
            NodeTest::Any | NodeTest::Node => Self::Any,
            NodeTest::Element(name) => {
                if !name.ns_any {
                    return Self::Never;
                }
                let Some(ref w) = name.local else {
                    return Self::Any;
                };
                let has_upper = w.bytes().any(|b| b.is_ascii_uppercase());
                let mut ns_mask = NS_HTML;
                if !has_upper {
                    ns_mask |= NS_MATHML;
                }
                if adjust_svg_tag_name(w.as_bytes()).map_or(!has_upper, |adj| w.as_str() == adj) {
                    ns_mask |= NS_SVG;
                }
                let atom = TagAtom::from_ascii_ci(w.as_bytes());
                if atom != TagAtom::Other {
                    Self::Atom { atom, ns_mask }
                } else {
                    let lower = if has_upper {
                        w.to_ascii_lowercase().into_boxed_str()
                    } else {
                        Box::from(w.as_str())
                    };
                    Self::Custom { lower, ns_mask }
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

#[derive(Debug, Clone, Copy)]
enum CompiledPseudo {
    Root,
    FirstChild,
    NthChild { a: i32, b: i32 },
    Checked,
    Disabled,
    Enabled,
}

#[derive(Debug, Clone)]
enum CompiledPred {
    Bool(bool),
    Not(Box<CompiledPred>),
    And(Box<CompiledPred>, Box<CompiledPred>),
    Or(Box<CompiledPred>, Box<CompiledPred>),
    NodeTest(CompiledNodeTest),
    Class(Box<str>),
    Id(Box<str>),
    AttrMatch {
        local: Box<str>,
        op: AttrOp,
        value: Box<str>,
        case: AttrCase,
        ns_any: bool,
    },
    Pseudo(CompiledPseudo),
    Ancestors(Box<[(Option<Combinator>, Compound)]>),
}

#[derive(Debug, Clone)]
struct Compound {
    elem: CompiledNodeTest,
    preds: Vec<CompiledPred>,
}

#[derive(Debug, Clone)]
struct ComplexSelector(Vec<(Option<Combinator>, Compound)>);

#[derive(Debug, Clone)]
pub(super) struct StreamingSelectorList {
    selectors: Vec<ComplexSelector>,
    tag_filter: TagFilter,
    needs_ancestor_attrs: bool,
    ancestor_attr_names: BTreeSet<Box<str>>,
}

/// Read-only view over either zero-allocation parsed start-tag spans or owned ancestor attributes.
#[derive(Clone, Copy)]
pub(super) enum AttrsRef<'a> {
    Spans {
        raw: &'a [u8],
        dec: &'a [u8],
        spans: &'a [AttrSpan],
    },
    Owned(&'a [(String, String)]),
}

impl<'a> AttrsRef<'a> {
    #[inline]
    fn get_ci(self, name: &str) -> Option<&'a [u8]> {
        let nb = name.as_bytes();
        match self {
            Self::Spans { raw, dec, spans } => {
                for s in spans {
                    if s.name_bytes(raw, dec).eq_ignore_ascii_case(nb) {
                        return Some(s.val_bytes(raw, dec));
                    }
                }
                None
            }
            Self::Owned(attrs) => attrs
                .iter()
                .find(|(k, _)| k.as_bytes().eq_ignore_ascii_case(nb))
                .map(|(_, v)| v.as_bytes()),
        }
    }

    #[inline]
    fn any_matching(
        self,
        name: &str,
        ns: Namespace,
        ns_any: bool,
        mut pred: impl FnMut(&'a [u8]) -> bool,
    ) -> bool {
        let nb = name.as_bytes();
        match self {
            Self::Spans { raw, dec, spans } => spans.iter().any(|s| {
                attr_name_matches_ns(s.name_bytes(raw, dec), nb, ns, ns_any)
                    && pred(s.val_bytes(raw, dec))
            }),
            Self::Owned(attrs) => attrs.iter().any(|(k, v)| {
                attr_name_matches_ns(k.as_bytes(), nb, ns, ns_any) && pred(v.as_bytes())
            }),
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
    if plan.has_embeds || !plan.post_embeds_slice().is_empty() {
        return Err(bad_sel(
            "cross-language embeds are not supported in streaming HTML rewriter",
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
    let mut ancestor_attr_names = BTreeSet::new();
    for sel in &selectors {
        let last = sel.0.len() - 1;
        tag_filter.insert_node_test(&sel.0[last].1.elem);
        for (_, c) in &sel.0[..last] {
            for pred in &c.preds {
                collect_pred_attrs(pred, &mut ancestor_attr_names);
            }
        }
        for pred in &sel.0[last].1.preds {
            collect_ancestor_pred_attrs(pred, &mut ancestor_attr_names);
        }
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
        ancestor_attr_names,
    })
}

fn collect_pred_attrs(pred: &CompiledPred, out: &mut BTreeSet<Box<str>>) {
    match pred {
        CompiledPred::Class(_) => {
            out.insert(Box::from("class"));
        }
        CompiledPred::Id(_) => {
            out.insert(Box::from("id"));
        }
        CompiledPred::AttrMatch { local, .. } => {
            out.insert(local.to_ascii_lowercase().into_boxed_str());
        }
        CompiledPred::Pseudo(CompiledPseudo::Checked) => {
            out.insert(Box::from("checked"));
            out.insert(Box::from("selected"));
            out.insert(Box::from("type"));
        }
        CompiledPred::Pseudo(CompiledPseudo::Disabled | CompiledPseudo::Enabled) => {
            out.insert(Box::from("disabled"));
        }
        CompiledPred::Ancestors(parts) => {
            for (_, c) in parts {
                for p in &c.preds {
                    collect_pred_attrs(p, out);
                }
            }
        }
        CompiledPred::Not(inner) => collect_pred_attrs(inner, out),
        CompiledPred::And(a, b) | CompiledPred::Or(a, b) => {
            collect_pred_attrs(a, out);
            collect_pred_attrs(b, out);
        }
        _ => {}
    }
}

fn collect_ancestor_pred_attrs(pred: &CompiledPred, out: &mut BTreeSet<Box<str>>) {
    match pred {
        CompiledPred::Pseudo(CompiledPseudo::Disabled | CompiledPseudo::Enabled) => {
            out.insert(Box::from("disabled"));
        }
        CompiledPred::Ancestors(parts) => {
            for (_, c) in parts {
                for p in &c.preds {
                    collect_pred_attrs(p, out);
                }
            }
        }
        CompiledPred::Not(inner) => collect_ancestor_pred_attrs(inner, out),
        CompiledPred::And(a, b) | CompiledPred::Or(a, b) => {
            collect_ancestor_pred_attrs(a, out);
            collect_ancestor_pred_attrs(b, out);
        }
        _ => {}
    }
}

fn pred_needs_any_attr(pred: &CompiledPred) -> bool {
    match pred {
        CompiledPred::Class(_)
        | CompiledPred::Id(_)
        | CompiledPred::AttrMatch { .. }
        | CompiledPred::Pseudo(
            CompiledPseudo::Checked | CompiledPseudo::Disabled | CompiledPseudo::Enabled,
        ) => true,
        CompiledPred::Ancestors(parts) => parts
            .iter()
            .any(|(_, c)| c.preds.iter().any(pred_needs_any_attr)),
        CompiledPred::Not(inner) => pred_needs_any_attr(inner),
        CompiledPred::And(a, b) | CompiledPred::Or(a, b) => {
            pred_needs_any_attr(a) || pred_needs_any_attr(b)
        }
        _ => false,
    }
}

fn pred_needs_ancestor_attr(pred: &CompiledPred) -> bool {
    match pred {
        CompiledPred::Pseudo(CompiledPseudo::Disabled | CompiledPseudo::Enabled) => true,
        CompiledPred::Ancestors(parts) => parts
            .iter()
            .any(|(_, c)| c.preds.iter().any(pred_needs_any_attr)),
        CompiledPred::Not(inner) => pred_needs_ancestor_attr(inner),
        CompiledPred::And(a, b) | CompiledPred::Or(a, b) => {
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
                let compiled = compile_pred(pred)?;
                parts.last_mut().expect("part").1.preds.push(compiled);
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

fn compile_pred(pred: &NavPred) -> Result<CompiledPred, RewriterError> {
    match pred {
        NavPred::Bool(b) => Ok(CompiledPred::Bool(*b)),
        NavPred::Class(c) => Ok(CompiledPred::Class(Box::from(c.as_str()))),
        NavPred::Id(id) => Ok(CompiledPred::Id(Box::from(id.as_str()))),
        NavPred::AttrMatch {
            name,
            op,
            value,
            case,
        } => {
            let (None, Some(local)) = (name.ns_uri.as_ref(), name.local.as_deref()) else {
                return Ok(CompiledPred::Bool(false));
            };
            Ok(CompiledPred::AttrMatch {
                local: Box::from(local),
                op: *op,
                value: Box::from(value.as_str()),
                case: *case,
                ns_any: name.ns_any,
            })
        }
        NavPred::NodeTest(nt) => Ok(CompiledPred::NodeTest(CompiledNodeTest::from_nav(nt))),
        NavPred::CssPseudo(p) => Ok(CompiledPred::Pseudo(match p {
            CssPseudo::Root => CompiledPseudo::Root,
            CssPseudo::FirstChild => CompiledPseudo::FirstChild,
            CssPseudo::Checked => CompiledPseudo::Checked,
            CssPseudo::Disabled => CompiledPseudo::Disabled,
            CssPseudo::Enabled => CompiledPseudo::Enabled,
            CssPseudo::NthChild {
                a,
                b,
                from_end: false,
                of_filter: None,
            } => CompiledPseudo::NthChild { a: *a, b: *b },
            _ => {
                return Err(bad_sel(
                    "pseudo-class requires lookahead or unbounded sibling state in streaming HTML rewriter",
                ));
            }
        })),
        NavPred::Not(inner) => Ok(CompiledPred::Not(Box::new(compile_pred(inner)?))),
        NavPred::And(a, b) => Ok(CompiledPred::And(
            Box::new(compile_pred(a)?),
            Box::new(compile_pred(b)?),
        )),
        NavPred::Or(a, b) => Ok(CompiledPred::Or(
            Box::new(compile_pred(a)?),
            Box::new(compile_pred(b)?),
        )),
        NavPred::Query { plan, .. } => {
            let mut rev: Vec<(Combinator, Compound)> = Vec::new();
            for op in &plan.ops {
                match op {
                    NavOp::Step {
                        axis: axis @ (NavAxis::Parent | NavAxis::Ancestor),
                        test,
                    } => {
                        if rev.len() + 1 >= MAX_SELECTOR_PARTS {
                            return Err(bad_sel("nested selector exceeds maximum depth"));
                        }
                        rev.push((
                            if *axis == NavAxis::Parent {
                                Combinator::Child
                            } else {
                                Combinator::Descendant
                            },
                            Compound {
                                elem: CompiledNodeTest::from_nav(test),
                                preds: Vec::new(),
                            },
                        ));
                    }
                    NavOp::Filter(inner) => {
                        let compiled = compile_pred(inner)?;
                        if let Some((_, comp)) = rev.last_mut() {
                            comp.preds.push(compiled);
                        }
                    }
                    _ => {
                        return Err(bad_sel(
                            "sibling combinator inside :is()/:not() is not supported in streaming HTML rewriter",
                        ));
                    }
                }
            }
            if rev.is_empty() {
                return Ok(CompiledPred::Bool(true));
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
            Ok(CompiledPred::Ancestors(forward.into_boxed_slice()))
        }
        NavPred::RelativeHas { .. } => Err(bad_sel(
            ":has() pseudo-class is not supported in streaming HTML rewriter",
        )),
        _ => Err(bad_sel(
            "unsupported CSS predicate in streaming HTML rewriter",
        )),
    }
}

#[inline]
fn attr_name_matches_ns(raw_name: &[u8], want: &[u8], ns: Namespace, ns_any: bool) -> bool {
    if matches!(ns, Namespace::Svg | Namespace::MathMl) {
        if (5..=13).contains(&raw_name.len()) && matches!(raw_name[0], b'x' | b'X') {
            let mut low = [0u8; 16];
            for (dst, &b) in low.iter_mut().zip(raw_name) {
                *dst = b.to_ascii_lowercase();
            }
            if let Some((adj, _)) = adjust_foreign_attr(&low[..raw_name.len()]) {
                let local = adj.split_once(':').map_or(adj, |(_, l)| l);
                return ns_any && want == local.as_bytes();
            }
        }
        if !raw_name.eq_ignore_ascii_case(want) {
            return false;
        }
        return match ns {
            Namespace::Svg => match adjust_svg_attr_name(raw_name) {
                Some(adj) => want == adj.as_bytes(),
                None => !want.iter().any(u8::is_ascii_uppercase),
            },
            Namespace::MathMl => {
                if raw_name.eq_ignore_ascii_case(b"definitionurl") {
                    want == b"definitionURL"
                } else {
                    !want.iter().any(u8::is_ascii_uppercase)
                }
            }
            Namespace::Html => unreachable!(),
        };
    }
    raw_name.eq_ignore_ascii_case(want)
}

#[inline(always)]
fn match_compiled_node_test(nt: &CompiledNodeTest, elem: &ElementView<'_>) -> bool {
    match nt {
        CompiledNodeTest::Any => true,
        CompiledNodeTest::Atom { atom, ns_mask } => {
            elem.atom == *atom && (*ns_mask & elem_ns_bit(elem.ns)) != 0
        }
        CompiledNodeTest::Custom { lower, ns_mask } => {
            elem.atom == TagAtom::Other
                && (*ns_mask & elem_ns_bit(elem.ns)) != 0
                && elem.tag_lower == lower.as_bytes()
        }
        CompiledNodeTest::Never => false,
    }
}

fn match_attr_pred(
    attr_name: &str,
    op: AttrOp,
    want: &str,
    case: AttrCase,
    ns_any: bool,
    elem: &ElementView<'_>,
) -> bool {
    let ci = match case {
        AttrCase::Sensitive => false,
        AttrCase::Insensitive => true,
        AttrCase::HtmlAuto => elem.ns == Namespace::Html && is_html_ci_attr(attr_name.as_bytes()),
    };
    elem.attrs.any_matching(attr_name, elem.ns, ns_any, |vb| {
        match_attr_value(vb, want.as_bytes(), op, ci)
    })
}

fn is_element_disabled(elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    if elem.attrs.get_ci("disabled").is_some() {
        return true;
    }
    if elem.atom == TagAtom::Option {
        return ancestors.last().is_some_and(|p| {
            p.ns == Namespace::Html
                && p.atom == TagAtom::Optgroup
                && find_attr(&p.attrs, "disabled").is_some()
        });
    }
    if matches!(
        elem.atom,
        TagAtom::Button | TagAtom::Input | TagAtom::Select | TagAtom::Textarea
    ) {
        return ancestors.iter().enumerate().rev().any(|(i, anc)| {
            anc.ns == Namespace::Html
                && anc.atom == TagAtom::Fieldset
                && find_attr(&anc.attrs, "disabled").is_some()
                && !ancestors
                    .get(i + 1)
                    .map_or(elem.is_first_legend, |c| c.is_first_legend)
        });
    }
    false
}

fn match_pseudo(pseudo: CompiledPseudo, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match pseudo {
        CompiledPseudo::Root => ancestors.is_empty(),
        CompiledPseudo::FirstChild => elem.child_index == 1,
        CompiledPseudo::NthChild { a, b } => matches_an_plus_b(elem.child_index as i32, a, b),
        CompiledPseudo::Checked => {
            if elem.ns != Namespace::Html {
                return false;
            }
            match elem.atom {
                TagAtom::Option => elem.attrs.get_ci("selected").is_some(),
                TagAtom::Input => {
                    let ty = elem.attrs.get_ci("type").unwrap_or(b"");
                    (ty.eq_ignore_ascii_case(b"checkbox") || ty.eq_ignore_ascii_case(b"radio"))
                        && elem.attrs.get_ci("checked").is_some()
                }
                _ => false,
            }
        }
        CompiledPseudo::Disabled | CompiledPseudo::Enabled => {
            elem.ns == Namespace::Html
                && matches!(
                    elem.atom,
                    TagAtom::Button
                        | TagAtom::Input
                        | TagAtom::Select
                        | TagAtom::Textarea
                        | TagAtom::Optgroup
                        | TagAtom::Option
                        | TagAtom::Fieldset
                )
                && (is_element_disabled(elem, ancestors)
                    == matches!(pseudo, CompiledPseudo::Disabled))
        }
    }
}

#[inline]
fn match_pred(pred: &CompiledPred, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match pred {
        CompiledPred::Bool(b) => *b,
        CompiledPred::Not(inner) => !match_pred(inner, elem, ancestors),
        CompiledPred::And(a, b) => match_pred(a, elem, ancestors) && match_pred(b, elem, ancestors),
        CompiledPred::Or(a, b) => match_pred(a, elem, ancestors) || match_pred(b, elem, ancestors),
        CompiledPred::NodeTest(nt) => match_compiled_node_test(nt, elem),
        CompiledPred::Class(want) => {
            let wb = want.as_bytes();
            !wb.is_empty()
                && !wb.iter().copied().any(is_html_ws)
                && elem.attrs.get_ci("class").is_some_and(|c| {
                    c == wb || (c.len() > wb.len() && c.split(|&b| is_html_ws(b)).any(|t| t == wb))
                })
        }
        CompiledPred::Id(want) => elem.attrs.get_ci("id") == Some(want.as_bytes()),
        CompiledPred::AttrMatch {
            local,
            op,
            value,
            case,
            ns_any,
        } => match_attr_pred(local, *op, value, *case, *ns_any, elem),
        CompiledPred::Pseudo(p) => match_pseudo(*p, elem, ancestors),
        CompiledPred::Ancestors(forward) => match_ancestors(forward, ancestors),
    }
}

#[inline(always)]
fn match_compound(comp: &Compound, elem: &ElementView<'_>, ancestors: &[OpenFrame]) -> bool {
    match_compiled_node_test(&comp.elem, elem)
        && comp.preds.iter().all(|p| match_pred(p, elem, ancestors))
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
    pub(super) fn ancestor_attr_names(&self) -> &BTreeSet<Box<str>> {
        &self.ancestor_attr_names
    }

    #[inline]
    pub(super) fn matches(&self, ancestors: &[OpenFrame], cur: &ElementView<'_>) -> bool {
        self.selectors.iter().any(|c| {
            match_compound(&c.0[c.0.len() - 1].1, cur, ancestors)
                && (c.0.len() == 1 || match_ancestors(&c.0, ancestors))
        })
    }
}
