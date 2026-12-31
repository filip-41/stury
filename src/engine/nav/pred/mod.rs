//! Predicate and expression evaluators for XPath 1.0, RFC 9535 JSONPath, and CSS Selectors.

#![forbid(unsafe_code)]

mod css;
mod jsonpath;
mod xpath;

use crate::ir::nav::{NameTest, NavAxis, NavDialect, NavPred, NodeTest};
use crate::model::facts::NamespaceTable;
use crate::model::{Node, NodeKind, NodeRole, node_ns};

use super::index::{TapeIndex, attr_ns_uri, elem_ns_uri, elem_tag_qname, is_vns, prev_node_bytes};

pub(crate) use css::eval_css_pred_single;
#[allow(unused_imports)]
pub(crate) use css::{is_html_ci_attr, match_attr_value, matches_an_plus_b};
pub(crate) use jsonpath::{eval_json_pred, json_array_nth, match_json_key};
pub(crate) use xpath::{XPathVal, eval_xpath_expr, eval_xpath_pred};

#[cfg(not(feature = "__columnar"))]
pub(crate) fn no_columnar_embed_err() -> super::NavError {
    super::NavError::Embed(alloc::string::String::from(
        "embedded query requires columnar runtime support",
    ))
}

#[cfg(feature = "__columnar")]
pub(crate) fn node_to_embed_scalar(
    idx: &TapeIndex<'_, '_>,
    h: u32,
    lang: &str,
    xpath_string: bool,
) -> crate::model::columnar::ScalarValue {
    use crate::model::columnar::ScalarValue;
    let tape = idx.tape();
    match tape.nodes().get(h as usize).and_then(|nd| nd.kind()) {
        Some(NodeKind::Element) if matches!(lang, "xpath" | "css") => {
            ScalarValue::Utf8(super::display::node_html(tape, h as usize))
        }
        Some(
            NodeKind::Element | NodeKind::Text | NodeKind::Attr | NodeKind::Comment | NodeKind::Pi,
        ) if xpath_string => ScalarValue::Utf8(idx.xpath_string_value(h)),
        _ => tape.to_scalar(h as usize),
    }
}

#[cfg(feature = "__columnar")]
pub(crate) fn nodes_to_embed_scalar(
    ns: &[u32],
    single: impl Fn(u32) -> crate::model::columnar::ScalarValue,
) -> crate::model::columnar::ScalarValue {
    use crate::model::columnar::ScalarValue;
    match ns {
        [] => ScalarValue::Null,
        &[h] => single(h),
        _ => ScalarValue::List(ns.iter().copied().map(single).collect()),
    }
}

#[cfg(feature = "__columnar")]
pub(crate) fn invoke_embed_scalar<'a, 'b>(
    hook: Option<&'a mut (dyn super::NavEmbedHook + 'b)>,
    spec: &crate::ir::EmbedSpec,
    input: &crate::model::columnar::ScalarValue,
) -> Result<Option<crate::model::columnar::ScalarValue>, super::NavError> {
    let Some(hook) = hook else {
        return Err(super::NavError::Embed(alloc::format!(
            "~{}{{{}}} requires an embed runtime hook",
            spec.lang,
            spec.body
        )));
    };
    let out = hook
        .eval_embed(spec, input)
        .map_err(super::NavError::Embed)?;
    match out.len() {
        0 => Ok(None),
        1 => Ok(out.into_iter().next()),
        _ => Err(super::NavError::Embed(alloc::string::String::from(
            "scalar embed returned more than one value; use :table to collect into an array",
        ))),
    }
}

#[inline(always)]
pub(crate) const fn is_css_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n' | 0x0C)
}

/// Returns `true` when `pred` can be evaluated inline per candidate element inside
/// `eval_bit_parallel_chain` without `pos`/`last` context or `EvalCtx` cache mutation.
#[inline]
pub(crate) fn is_inline_step_pred(pred: &NavPred, dialect: NavDialect) -> bool {
    match pred {
        NavPred::AttrMatch { .. } | NavPred::Bool(_) => true,
        NavPred::Class(_) | NavPred::Id(_) | NavPred::NodeTest(_) => dialect == NavDialect::Css,
        NavPred::Not(inner) => is_inline_step_pred(inner, dialect),
        NavPred::And(l, r) | NavPred::Or(l, r) => {
            is_inline_step_pred(l, dialect) && is_inline_step_pred(r, dialect)
        }
        _ => false,
    }
}

/// Evaluates an inline-eligible predicate (`is_inline_step_pred == true`) directly against `handle`.
#[inline]
pub(crate) fn eval_inline_step_pred(
    idx: &TapeIndex<'_, '_>,
    handle: u32,
    pred: &NavPred,
    dialect: NavDialect,
    html_mode: bool,
    quirks_mode: bool,
) -> bool {
    match pred {
        NavPred::Bool(b) => *b,
        NavPred::Not(inner) => {
            !eval_inline_step_pred(idx, handle, inner, dialect, html_mode, quirks_mode)
        }
        NavPred::And(l, r) => {
            eval_inline_step_pred(idx, handle, l, dialect, html_mode, quirks_mode)
                && eval_inline_step_pred(idx, handle, r, dialect, html_mode, quirks_mode)
        }
        NavPred::Or(l, r) => {
            eval_inline_step_pred(idx, handle, l, dialect, html_mode, quirks_mode)
                || eval_inline_step_pred(idx, handle, r, dialect, html_mode, quirks_mode)
        }
        NavPred::AttrMatch {
            name,
            op,
            value,
            case,
        } => {
            let is_css = dialect == NavDialect::Css;
            css::eval_attr_match(
                idx,
                handle,
                name,
                *op,
                value,
                *case,
                is_css && html_mode,
                is_css,
            )
        }
        NavPred::Class(c) => {
            css::eval_simple_attr(idx, handle, b"class", c, true, html_mode, quirks_mode)
        }
        NavPred::Id(id) => {
            css::eval_simple_attr(idx, handle, b"id", id, false, html_mode, quirks_mode)
        }
        NavPred::NodeTest(nt) => matches_node_test(idx, handle, NavAxis::Child, nt),
        _ => false,
    }
}

#[inline]
pub(crate) const fn elem_allows_html_ci(elem: Node, html_mode: bool) -> bool {
    elem.is_html_ns() || (html_mode && elem.ns_id() == node_ns::NONE)
}

#[inline]
pub(crate) fn match_name_test<'a>(
    node: Node,
    get_qname: impl FnOnce() -> &'a [u8],
    nt: &NameTest,
    fold: bool,
    get_uri: impl FnOnce() -> &'a [u8],
) -> bool {
    if nt.hash16 != 0 {
        let nh = node.name_hash16();
        if nh != 0 && nh != nt.hash16 {
            return false;
        }
    }
    if let Some(want) = &nt.local {
        let (_, local) = NamespaceTable::split_qname(get_qname());
        let ok = if fold {
            local.eq_ignore_ascii_case(want.as_bytes())
        } else {
            local == want.as_bytes()
        };
        if !ok {
            return false;
        }
    }
    nt.ns_any
        || match &nt.ns_uri {
            None => get_uri().is_empty(),
            Some(u) => get_uri() == u.as_bytes(),
        }
}

/// Evaluates whether `handle` satisfies `test` on `axis`.
#[inline]
pub(crate) fn matches_node_test(
    idx: &TapeIndex<'_, '_>,
    handle: u32,
    axis: NavAxis,
    test: &NodeTest,
) -> bool {
    let tape = idx.tape();
    let nodes = tape.nodes();
    if is_vns(handle) {
        return match test {
            NodeTest::Node => true,
            NodeTest::Any => axis == NavAxis::Namespace,
            NodeTest::Namespace(None) => true,
            NodeTest::Namespace(Some(p)) => idx
                .vns_prefix_bytes(handle)
                .is_some_and(|b| b == p.as_bytes()),
            _ => false,
        };
    }
    let Some(&node) = nodes.get(handle as usize) else {
        return false;
    };
    let Some(kind) = node.kind() else {
        return false;
    };
    match test {
        NodeTest::Any => match axis {
            NavAxis::Attribute => kind == NodeKind::Attr,
            NavAxis::Namespace => false,
            _ => {
                kind == NodeKind::Element
                    || (!kind.is_markup() && node.role() == Some(NodeRole::Value))
            }
        },
        NodeTest::Node => kind != NodeKind::Doctype && node.role() == Some(NodeRole::Value),
        NodeTest::Text => kind == NodeKind::Text,
        NodeTest::Comment => kind == NodeKind::Comment,
        NodeTest::Pi(target) => {
            kind == NodeKind::Pi
                && target
                    .as_deref()
                    .is_none_or(|w| handle > 0 && prev_node_bytes(tape, handle) == w.as_bytes())
        }
        NodeTest::Element(nt) => {
            kind == NodeKind::Element
                && match_name_test(
                    node,
                    || elem_tag_qname(tape, handle),
                    nt,
                    nt.ascii_ci && elem_allows_html_ci(node, true),
                    || elem_ns_uri(tape, handle),
                )
        }
        NodeTest::Attr(nt) => {
            kind == NodeKind::Attr
                && match_name_test(
                    node,
                    || prev_node_bytes(tape, handle),
                    nt,
                    nt.ascii_ci && elem_allows_html_ci(node, true),
                    || attr_ns_uri(tape, idx.parent_of(handle).unwrap_or(0), handle),
                )
        }
        NodeTest::Namespace(_)
        | NodeTest::Key { .. }
        | NodeTest::Index(_)
        | NodeTest::Slice { .. } => false,
    }
}
