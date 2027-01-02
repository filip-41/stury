//! XPath 1.0 expression, predicate, existential comparison, and §4 function evaluators.

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::nav::{AttrOp, NavArithOp, NavCmpOp, NavPred, XPathFunc};
use crate::model::NodeKind;
use crate::model::facts::NamespaceTable;

use super::super::NavError;
use super::super::eval::{EvalCtx, eval_plan_from, eval_relative_has_contains};
use super::super::index::{
    ElementView, TapeIndex, attr_ns_uri, elem_ns_uri, elem_tag_qname, is_vns, prev_node_bytes,
};

#[inline]
fn is_exact_int_f64(x: f64) -> bool {
    x.is_nan() || x.is_infinite() || x == 0.0 || x.abs() >= 4_503_599_627_370_496.0
}

#[inline]
pub(crate) fn floor_f64(x: f64) -> f64 {
    if is_exact_int_f64(x) {
        return x;
    }
    let t = (x as i64) as f64;
    if t > x { t - 1.0 } else { t }
}

#[inline]
pub(crate) fn ceil_f64(x: f64) -> f64 {
    if is_exact_int_f64(x) {
        return x;
    }
    let t = (x as i64) as f64;
    if t < x {
        t + 1.0
    } else if t == 0.0 && x.is_sign_negative() {
        -0.0
    } else {
        t
    }
}

#[inline]
pub(crate) fn xpath_round_f64(x: f64) -> f64 {
    if is_exact_int_f64(x) {
        return x;
    }
    if (-0.5..0.0).contains(&x) {
        return -0.0;
    }
    let f = floor_f64(x);
    if x - f >= 0.5 { f + 1.0 } else { f }
}

#[inline]
fn is_xml_ws(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\r' | '\n')
}

pub(crate) fn parse_xpath_number(s: &str) -> f64 {
    let t = s.trim_matches(is_xml_ws);
    if t.is_empty() {
        return f64::NAN;
    }
    let bytes = t.as_bytes();
    let (mut i, mut digits, mut dot) = (usize::from(bytes[0] == b'-'), 0usize, false);
    while i < bytes.len() {
        match bytes[i] {
            b'0'..=b'9' => digits += 1,
            b'.' if !dot => dot = true,
            _ => return f64::NAN,
        }
        i += 1;
    }
    if digits == 0 {
        f64::NAN
    } else {
        t.parse::<f64>().unwrap_or(f64::NAN)
    }
}

pub(crate) fn format_xpath_number(n: f64) -> String {
    if n.is_nan() {
        String::from("NaN")
    } else if n == 0.0 {
        String::from("0")
    } else if n.is_infinite() {
        String::from(if n.is_sign_negative() {
            "-Infinity"
        } else {
            "Infinity"
        })
    } else if n.abs() < 9_007_199_254_740_992.0 && floor_f64(n) == n {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum XPathVal {
    NodeSet(Vec<u32>),
    Bool(bool),
    Num(f64),
    Str(String),
}

impl XPathVal {
    pub(crate) fn to_bool(&self) -> bool {
        match self {
            Self::NodeSet(ns) => !ns.is_empty(),
            Self::Bool(b) => *b,
            Self::Num(n) => *n != 0.0 && !n.is_nan(),
            Self::Str(s) => !s.is_empty(),
        }
    }
    pub(crate) fn to_string(&self, idx: &TapeIndex<'_, '_>) -> String {
        match self {
            Self::NodeSet(ns) => ns
                .first()
                .map_or_else(String::new, |&h| idx.xpath_string_value(h)),
            Self::Bool(b) => String::from(if *b { "true" } else { "false" }),
            Self::Num(n) => format_xpath_number(*n),
            Self::Str(s) => s.clone(),
        }
    }
    pub(crate) fn to_num(&self, idx: &TapeIndex<'_, '_>) -> f64 {
        match self {
            Self::NodeSet(_) => parse_xpath_number(&self.to_string(idx)),
            Self::Bool(b) => f64::from(u8::from(*b)),
            Self::Num(n) => *n,
            Self::Str(s) => parse_xpath_number(s),
        }
    }
}

pub(crate) fn eval_xpath_pred(
    ctx: &mut EvalCtx<'_, '_, '_>,
    node: u32,
    pos: usize,
    last: usize,
    pred: &NavPred,
) -> Result<bool, NavError> {
    Ok(match eval_xpath_expr(ctx, node, pos, last, pred)? {
        XPathVal::Num(n) => n == (pos as f64),
        v => v.to_bool(),
    })
}

pub(crate) fn eval_xpath_expr(
    c: &mut EvalCtx<'_, '_, '_>,
    n: u32,
    p: usize,
    l: usize,
    expr: &NavPred,
) -> Result<XPathVal, NavError> {
    c.charge_step()?;
    let ev = eval_xpath_expr;
    match expr {
        NavPred::Bool(b) => Ok(XPathVal::Bool(*b)),
        NavPred::Number(v) => Ok(XPathVal::Num(*v)),
        NavPred::Int(i) => Ok(XPathVal::Num(*i as f64)),
        NavPred::String(s) => Ok(XPathVal::Str(s.clone())),
        NavPred::Null => Ok(XPathVal::Str(String::new())),
        NavPred::Not(e) => Ok(XPathVal::Bool(!ev(c, n, p, l, e)?.to_bool())),
        NavPred::And(a, b) => Ok(XPathVal::Bool(
            ev(c, n, p, l, a)?.to_bool() && ev(c, n, p, l, b)?.to_bool(),
        )),
        NavPred::Or(a, b) => Ok(XPathVal::Bool(
            ev(c, n, p, l, a)?.to_bool() || ev(c, n, p, l, b)?.to_bool(),
        )),
        NavPred::Neg(e) => Ok(XPathVal::Num(-ev(c, n, p, l, e)?.to_num(c.idx))),
        NavPred::Arith(op, a, b) => {
            let (x, y) = (
                ev(c, n, p, l, a)?.to_num(c.idx),
                ev(c, n, p, l, b)?.to_num(c.idx),
            );
            Ok(XPathVal::Num(match op {
                NavArithOp::Add => x + y,
                NavArithOp::Sub => x - y,
                NavArithOp::Mul => x * y,
                NavArithOp::Div => x / y,
                NavArithOp::Mod => x % y,
            }))
        }
        NavPred::CmpXPath(op, a, b) => {
            let (lv, rv) = (ev(c, n, p, l, a)?, ev(c, n, p, l, b)?);
            Ok(XPathVal::Bool(cmp_xpath(c, *op, &lv, &rv)?))
        }
        NavPred::AttrMatch {
            name,
            op,
            value,
            case,
        } => Ok(XPathVal::Bool(super::css::eval_attr_match(
            c.idx, n, name, *op, value, *case, false, false,
        ))),
        NavPred::Query { plan, .. } => Ok(XPathVal::NodeSet(eval_plan_from(c, &[n], plan)?)),
        NavPred::RelativeHas { scope, sub } => Ok(XPathVal::Bool(eval_relative_has_contains(
            c, *scope, sub, n,
        )?)),
        NavPred::XPathFunc(func, args) => eval_xpath_func(c, n, p, l, *func, args),
        NavPred::Embed { target, spec } => eval_xpath_embed(c, n, p, l, target.as_deref(), spec),
        _ => Ok(XPathVal::Bool(false)),
    }
}

fn eval_xpath_embed(
    c: &mut EvalCtx<'_, '_, '_>,
    n: u32,
    p: usize,
    l: usize,
    target: Option<&NavPred>,
    spec: &crate::ir::EmbedSpec,
) -> Result<XPathVal, NavError> {
    #[cfg(not(feature = "__columnar"))]
    {
        let _ = (c, n, p, l, target, spec);
        Err(super::no_columnar_embed_err())
    }
    #[cfg(feature = "__columnar")]
    {
        use crate::model::columnar::ScalarValue;
        let input_sv = match target {
            Some(t) => match eval_xpath_expr(c, n, p, l, t)? {
                XPathVal::NodeSet(ns) => super::nodes_to_embed_scalar(&ns, |h| {
                    super::node_to_embed_scalar(c.idx, h, &spec.lang, true)
                }),
                XPathVal::Bool(b) => ScalarValue::Bool(b),
                XPathVal::Num(x) => ScalarValue::Float64(x),
                XPathVal::Str(s) => ScalarValue::Utf8(s),
            },
            None => super::node_to_embed_scalar(c.idx, n, &spec.lang, true),
        };
        Ok(
            match super::invoke_embed_scalar(c.embed_hook.as_deref_mut(), spec, &input_sv)? {
                None => XPathVal::NodeSet(Vec::new()),
                Some(ScalarValue::Null | ScalarValue::Absent) => XPathVal::Bool(false),
                Some(ScalarValue::Bool(b)) => XPathVal::Bool(b),
                Some(ScalarValue::Int64(i)) => XPathVal::Num(i as f64),
                Some(ScalarValue::Int32(i)) => XPathVal::Num(f64::from(i)),
                Some(ScalarValue::UInt64(u)) => XPathVal::Num(u as f64),
                Some(ScalarValue::Float64(f)) => XPathVal::Num(f),
                Some(ScalarValue::Utf8(s)) => XPathVal::Str(s),
                Some(other) => {
                    let mut out = String::new();
                    crate::model::write::format_scalar_json(&other, &mut out);
                    XPathVal::Str(out)
                }
            },
        )
    }
}

fn eval_xpath_func(
    c: &mut EvalCtx<'_, '_, '_>,
    n: u32,
    p: usize,
    l: usize,
    func: XPathFunc,
    args: &[NavPred],
) -> Result<XPathVal, NavError> {
    let idx = c.idx;
    let ev = eval_xpath_expr;
    let str_or_self = |c: &mut EvalCtx<'_, '_, '_>| -> Result<String, NavError> {
        args.first().map_or_else(
            || Ok(idx.xpath_string_value(n)),
            |a| Ok(ev(c, n, p, l, a)?.to_string(idx)),
        )
    };
    match func {
        XPathFunc::Last => Ok(XPathVal::Num(l as f64)),
        XPathFunc::Position => Ok(XPathVal::Num(p as f64)),
        XPathFunc::True | XPathFunc::False => Ok(XPathVal::Bool(func == XPathFunc::True)),
        XPathFunc::Count | XPathFunc::Sum => match ev(c, n, p, l, &args[0])? {
            XPathVal::NodeSet(ns) => Ok(XPathVal::Num(if func == XPathFunc::Count {
                ns.len() as f64
            } else {
                ns.into_iter()
                    .map(|h| parse_xpath_number(&idx.xpath_string_value(h)))
                    .sum()
            })),
            _ => Err(NavError::TypeError("function requires a node-set")),
        },
        XPathFunc::Id => {
            let mut ids: BTreeSet<String> = BTreeSet::new();
            let mut push = |s: &str| {
                ids.extend(
                    s.split(is_xml_ws)
                        .filter(|t| !t.is_empty())
                        .map(String::from),
                );
            };
            match ev(c, n, p, l, &args[0])? {
                XPathVal::NodeSet(ns) => ns
                    .into_iter()
                    .for_each(|h| push(&idx.xpath_string_value(h))),
                other => push(&other.to_string(idx)),
            }
            let mut out = Vec::new();
            if !ids.is_empty() {
                for (i, nd) in idx.tape().nodes().iter().enumerate() {
                    c.charge_step()?;
                    if nd.kind() != Some(NodeKind::Element) {
                        continue;
                    }
                    let v = idx.element_view(i as u32);
                    if [b"id".as_slice(), b"xml:id"].iter().any(|a| {
                        v.attr_value(a, false).is_some_and(|val| {
                            core::str::from_utf8(val).is_ok_and(|s| ids.contains(s))
                        })
                    }) {
                        out.push(i as u32);
                    }
                }
            }
            Ok(XPathVal::NodeSet(out))
        }
        XPathFunc::LocalName | XPathFunc::NamespaceUri | XPathFunc::Name => {
            let target = match args.first() {
                None => Some(n),
                Some(a) => match ev(c, n, p, l, a)? {
                    XPathVal::NodeSet(ns) => ns.first().copied(),
                    _ => return Err(NavError::TypeError("name function requires a node-set")),
                },
            };
            Ok(XPathVal::Str(target.map_or_else(String::new, |h| {
                xpath_node_name_part(idx, h, func)
            })))
        }
        XPathFunc::String => Ok(XPathVal::Str(str_or_self(c)?)),
        XPathFunc::Concat => {
            let mut out = String::new();
            for a in args {
                out.push_str(&ev(c, n, p, l, a)?.to_string(idx));
            }
            Ok(XPathVal::Str(out))
        }
        XPathFunc::StartsWith
        | XPathFunc::Contains
        | XPathFunc::SubstringBefore
        | XPathFunc::SubstringAfter => {
            let a = ev(c, n, p, l, &args[0])?.to_string(idx);
            let b = ev(c, n, p, l, &args[1])?.to_string(idx);
            Ok(match func {
                XPathFunc::StartsWith => XPathVal::Bool(a.starts_with(b.as_str())),
                XPathFunc::Contains => XPathVal::Bool(a.contains(b.as_str())),
                XPathFunc::SubstringBefore => XPathVal::Str(
                    a.find(b.as_str())
                        .map_or_else(String::new, |k| a[..k].into()),
                ),
                _ => XPathVal::Str(
                    a.find(b.as_str())
                        .map_or_else(String::new, |k| a[k + b.len()..].into()),
                ),
            })
        }
        XPathFunc::Substring => {
            let s = ev(c, n, p, l, &args[0])?.to_string(idx);
            let start = xpath_round_f64(ev(c, n, p, l, &args[1])?.to_num(idx));
            let end = args
                .get(2)
                .map(|a| Ok(start + xpath_round_f64(ev(c, n, p, l, a)?.to_num(idx))))
                .transpose()?;
            Ok(XPathVal::Str(
                s.chars()
                    .enumerate()
                    .filter_map(|(i, ch)| {
                        let k = (i + 1) as f64;
                        (k >= start && end.is_none_or(|e| k < e)).then_some(ch)
                    })
                    .collect(),
            ))
        }
        XPathFunc::StringLength => Ok(XPathVal::Num(str_or_self(c)?.chars().count() as f64)),
        XPathFunc::NormalizeSpace => Ok(XPathVal::Str(
            str_or_self(c)?
                .split(is_xml_ws)
                .filter(|t| !t.is_empty())
                .collect::<Vec<_>>()
                .join(" "),
        )),
        XPathFunc::Translate => {
            let s = ev(c, n, p, l, &args[0])?.to_string(idx);
            let from_s = ev(c, n, p, l, &args[1])?.to_string(idx);
            let to_s = ev(c, n, p, l, &args[2])?.to_string(idx);
            if s.is_ascii() && from_s.is_ascii() && to_s.is_ascii() {
                // 0..127 = mapped byte, 0xFF = deleted
                let mut map = [0u8; 128];
                for (i, slot) in map.iter_mut().enumerate() {
                    *slot = i as u8;
                }
                let mut seen = [false; 128];
                let to_b = to_s.as_bytes();
                for (i, &fb) in from_s.as_bytes().iter().enumerate() {
                    let k = fb as usize;
                    if !seen[k] {
                        seen[k] = true;
                        map[k] = to_b.get(i).copied().unwrap_or(0xFF);
                    }
                }
                let mut out = Vec::with_capacity(s.len());
                for &b in s.as_bytes() {
                    let m = map[b as usize];
                    if m != 0xFF {
                        out.push(m);
                    }
                }
                return Ok(XPathVal::Str(String::from_utf8(out).unwrap_or_default()));
            }
            let from: Vec<char> = from_s.chars().collect();
            let to: Vec<char> = to_s.chars().collect();
            Ok(XPathVal::Str(
                s.chars()
                    .filter_map(|ch| {
                        from.iter()
                            .position(|&f| f == ch)
                            .map_or(Some(ch), |i| to.get(i).copied())
                    })
                    .collect(),
            ))
        }
        XPathFunc::Boolean | XPathFunc::Not => Ok(XPathVal::Bool(
            ev(c, n, p, l, &args[0])?.to_bool() ^ (func == XPathFunc::Not),
        )),
        XPathFunc::Lang => {
            let (want, mut cur) = (ev(c, n, p, l, &args[0])?.to_string(idx), Some(n));
            while let Some(u) = cur {
                if !is_vns(u)
                    && idx.tape().nodes().get(u as usize).and_then(|x| x.kind())
                        == Some(NodeKind::Element)
                    && let Some(val) = idx.element_view(u).attr_value(b"xml:lang", false)
                {
                    return Ok(XPathVal::Bool(super::css::match_attr_value(
                        val,
                        want.as_bytes(),
                        AttrOp::DashMatch,
                        true,
                    )));
                }
                cur = idx.parent_of(u);
            }
            Ok(XPathVal::Bool(false))
        }
        XPathFunc::Number => Ok(XPathVal::Num(match args.first() {
            Some(a) => ev(c, n, p, l, a)?.to_num(idx),
            None => parse_xpath_number(&idx.xpath_string_value(n)),
        })),
        XPathFunc::Floor | XPathFunc::Ceiling | XPathFunc::Round => {
            let v = ev(c, n, p, l, &args[0])?.to_num(idx);
            Ok(XPathVal::Num(match func {
                XPathFunc::Floor => floor_f64(v),
                XPathFunc::Ceiling => ceil_f64(v),
                _ => xpath_round_f64(v),
            }))
        }
    }
}

#[inline]
fn cmp_num(op: NavCmpOp, a: f64, b: f64) -> bool {
    match op {
        NavCmpOp::Eq => a == b,
        NavCmpOp::Ne => a != b,
        NavCmpOp::Lt => a < b,
        NavCmpOp::Le => a <= b,
        NavCmpOp::Gt => a > b,
        NavCmpOp::Ge => a >= b,
    }
}

#[inline]
fn flip_cmp(op: NavCmpOp) -> NavCmpOp {
    match op {
        NavCmpOp::Lt => NavCmpOp::Gt,
        NavCmpOp::Le => NavCmpOp::Ge,
        NavCmpOp::Gt => NavCmpOp::Lt,
        NavCmpOp::Ge => NavCmpOp::Le,
        other => other,
    }
}

fn cmp_xpath(
    ctx: &mut EvalCtx<'_, '_, '_>,
    op: NavCmpOp,
    lhs: &XPathVal,
    rhs: &XPathVal,
) -> Result<bool, NavError> {
    let is_eq = matches!(op, NavCmpOp::Eq | NavCmpOp::Ne);
    let cmp_str = |a: &str, b: &str| (a == b) == (op == NavCmpOp::Eq);
    match (lhs, rhs) {
        (XPathVal::NodeSet(ls), XPathVal::NodeSet(rs)) => {
            if ls.is_empty() || rs.is_empty() {
                return Ok(false);
            }
            if is_eq {
                let mut r_strs: Vec<Option<String>> = alloc::vec![None; rs.len()];
                for &a in ls {
                    let sa = ctx.idx.xpath_string_value(a);
                    for (j, &b) in rs.iter().enumerate() {
                        ctx.charge_step()?;
                        let sb = r_strs[j].get_or_insert_with(|| ctx.idx.xpath_string_value(b));
                        if cmp_str(&sa, sb) {
                            return Ok(true);
                        }
                    }
                }
            } else {
                let mut r_nums: Vec<Option<f64>> = alloc::vec![None; rs.len()];
                for &a in ls {
                    let na = parse_xpath_number(&ctx.idx.xpath_string_value(a));
                    for (j, &b) in rs.iter().enumerate() {
                        ctx.charge_step()?;
                        let nb = *r_nums[j].get_or_insert_with(|| {
                            parse_xpath_number(&ctx.idx.xpath_string_value(b))
                        });
                        if cmp_num(op, na, nb) {
                            return Ok(true);
                        }
                    }
                }
            }
            Ok(false)
        }
        (XPathVal::NodeSet(ls), XPathVal::Bool(_)) => {
            cmp_xpath(ctx, op, &XPathVal::Bool(!ls.is_empty()), rhs)
        }
        (XPathVal::NodeSet(ls), XPathVal::Num(rn)) => {
            for &a in ls {
                ctx.charge_step()?;
                if cmp_num(op, parse_xpath_number(&ctx.idx.xpath_string_value(a)), *rn) {
                    return Ok(true);
                }
            }
            Ok(false)
        }
        (XPathVal::NodeSet(ls), XPathVal::Str(rs)) => {
            let rn = if is_eq { 0.0 } else { parse_xpath_number(rs) };
            for &a in ls {
                ctx.charge_step()?;
                let sa = ctx.idx.xpath_string_value(a);
                if if is_eq {
                    cmp_str(&sa, rs)
                } else {
                    cmp_num(op, parse_xpath_number(&sa), rn)
                } {
                    return Ok(true);
                }
            }
            Ok(false)
        }
        (_, XPathVal::NodeSet(_)) => cmp_xpath(ctx, flip_cmp(op), rhs, lhs),
        _ if !is_eq => Ok(cmp_num(op, lhs.to_num(ctx.idx), rhs.to_num(ctx.idx))),
        _ if matches!(lhs, XPathVal::Bool(_)) || matches!(rhs, XPathVal::Bool(_)) => {
            Ok((lhs.to_bool() == rhs.to_bool()) == (op == NavCmpOp::Eq))
        }
        _ if matches!(lhs, XPathVal::Num(_)) || matches!(rhs, XPathVal::Num(_)) => {
            Ok(cmp_num(op, lhs.to_num(ctx.idx), rhs.to_num(ctx.idx)))
        }
        _ => Ok(cmp_str(&lhs.to_string(ctx.idx), &rhs.to_string(ctx.idx))),
    }
}

fn xpath_node_name_part(idx: &TapeIndex<'_, '_>, handle: u32, func: XPathFunc) -> String {
    if is_vns(handle) {
        return match func {
            XPathFunc::LocalName | XPathFunc::Name => idx
                .vns_prefix_bytes(handle)
                .map(|b| String::from_utf8_lossy(b).into_owned())
                .unwrap_or_default(),
            _ => String::new(),
        };
    }
    let tape = idx.tape();
    let kind = tape.nodes().get(handle as usize).and_then(|n| n.kind());
    let slice = match (kind, func) {
        (Some(NodeKind::Element), XPathFunc::NamespaceUri) => elem_ns_uri(tape, handle),
        (Some(NodeKind::Attr), XPathFunc::NamespaceUri) => {
            attr_ns_uri(tape, idx.parent_of(handle).unwrap_or(0), handle)
        }
        (
            Some(k @ (NodeKind::Element | NodeKind::Attr)),
            XPathFunc::Name | XPathFunc::LocalName,
        ) => {
            let q = if k == NodeKind::Element {
                elem_tag_qname(tape, handle)
            } else {
                prev_node_bytes(tape, handle)
            };
            if func == XPathFunc::LocalName {
                NamespaceTable::split_qname(q).1
            } else {
                q
            }
        }
        (Some(NodeKind::Pi), XPathFunc::Name | XPathFunc::LocalName) => {
            prev_node_bytes(tape, handle)
        }
        _ => b"",
    };
    String::from_utf8_lossy(slice).into_owned()
}
