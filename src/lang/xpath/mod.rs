//! Complete W3C XPath 1.0 compiler (all 13 axes, all node tests, all operators, all 27 §4
//! core functions, namespace prefix bindings, and §3.7 lexical disambiguation) lowering onto
//! [`crate::ir::nav::NavPlan`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::nav::{
    AttrCase, AttrOp, NavArithOp, NavAxis, NavCmpOp, NavDialect, NavOp, NavPlan, NavPred, NodeTest,
    XPathFunc,
};
use crate::lang::{
    CompileError, CompileErrorKind, DEFAULT_MAX_QUERY_DEPTH, EmbedTok, is_ascii_ws, scan_embed,
    scan_embed_compile_err,
};
use crate::model::facts::XML_NAMESPACE_URI;

#[inline]
const fn syn(offset: usize, msg: &'static str) -> CompileError {
    CompileError::new(offset, CompileErrorKind::Syntax, msg)
}

#[inline]
const fn sem(offset: usize, msg: &'static str) -> CompileError {
    CompileError::new(offset, CompileErrorKind::Semantic, msg)
}

#[inline]
fn is_node_type_test(name: &str) -> bool {
    matches!(name, "node" | "text" | "comment" | "processing-instruction")
}

/// Compilation options for W3C XPath 1.0 queries (static namespace prefix bindings & depth cap).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XPathOptions {
    /// Static `(prefix, namespace_uri)` bindings visible to QName node tests.
    pub namespaces: Vec<(String, String)>,
    /// Maximum expression nesting depth.
    pub max_depth: usize,
}

impl Default for XPathOptions {
    #[inline]
    fn default() -> Self {
        Self {
            namespaces: Vec::new(),
            max_depth: DEFAULT_MAX_QUERY_DEPTH,
        }
    }
}

/// Compiles a W3C XPath 1.0 expression with default options into a [`NavPlan`].
pub fn compile(src: &str) -> Result<NavPlan, CompileError> {
    compile_with_options(src, &XPathOptions::default())
}

/// Compiles a W3C XPath 1.0 expression with explicit namespace bindings and depth options.
pub fn compile_with_options(src: &str, opts: &XPathOptions) -> Result<NavPlan, CompileError> {
    let (tokens, embed_count) = tokenize_with_depth(src, opts.max_depth)?;
    if tokens.is_empty() {
        return Err(syn(0, "empty XPath"));
    }
    if embed_count == tokens.len()
        && tokens
            .iter()
            .all(|(t, _)| matches!(t, Tok::Embed(eb) if eb.target.is_none()))
    {
        let mut plan = NavPlan::with_ops(NavDialect::XPath, vec![NavOp::Root]);
        plan.set_post_embeds(
            tokens
                .into_iter()
                .filter_map(|(t, _)| match t {
                    Tok::Embed(eb) => Some(eb.spec),
                    _ => None,
                })
                .collect(),
        );
        return Ok(plan);
    }
    let has_pred_embed = embed_count > 0;
    let mut p = Parser {
        tokens,
        pos: 0,
        opts,
        depth: 0,
    };
    let expr = p.parse_expr()?;
    let mut post_embeds = Vec::new();
    while let Some(Tok::Embed(eb)) = p.peek().cloned() {
        if eb.target.is_some() {
            return Err(syn(
                p.off(),
                "target expressions are not supported on trailing embeds",
            ));
        }
        post_embeds.push(eb.spec);
        p.pos += 1;
    }
    if p.pos != p.tokens.len() {
        return Err(syn(p.tokens[p.pos].1, "unexpected trailing token"));
    }
    let mut plan = match expr {
        NavPred::Query { plan, .. } => plan,
        other => NavPlan::with_ops(NavDialect::XPath, vec![NavOp::EvalExpr(other)]),
    };
    if has_pred_embed {
        plan.has_embeds = true;
    }
    plan.set_post_embeds(post_embeds);
    Ok(plan)
}

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Slash,
    SlashSlash,
    Dot,
    DotDot,
    At,
    ColonColon,
    Pipe,
    LParen,
    RParen,
    LBracket,
    RBracket,
    Comma,
    Plus,
    Minus,
    Star,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    And,
    Or,
    Div,
    Mod,
    Num(f64),
    Str(String),
    Name(String),
    Embed(Box<EmbedTok>),
}

fn eat_ncname(src: &str, pos: &mut usize) -> bool {
    let mut chars = src[*pos..].chars();
    let Some(c0) = chars.next().filter(|&c| c.is_alphabetic() || c == '_') else {
        return false;
    };
    *pos += c0.len_utf8();
    for c in chars {
        if c.is_alphabetic() || c.is_ascii_digit() || matches!(c, '_' | '-' | '.') {
            *pos += c.len_utf8();
        } else {
            break;
        }
    }
    true
}

fn tokenize_with_depth(
    src: &str,
    max_depth: usize,
) -> Result<(Vec<(Tok, usize)>, usize), CompileError> {
    let (bytes, mut i, mut out, mut embed_count) = (src.as_bytes(), 0usize, Vec::new(), 0usize);
    let forces_name = |v: &[(Tok, usize)]| {
        !matches!(
            v.last().map(|(k, _)| k),
            Some(
                Tok::Dot
                    | Tok::DotDot
                    | Tok::RParen
                    | Tok::RBracket
                    | Tok::Num(_)
                    | Tok::Str(_)
                    | Tok::Name(_)
                    | Tok::Embed(_)
            )
        )
    };
    while i < bytes.len() {
        let b = bytes[i];
        if is_ascii_ws(b) {
            i += 1;
            continue;
        }
        let off = i;
        let next = bytes.get(i + 1).copied();
        let tok = if let Some(t) = match (b, next) {
            (b'/', Some(b'/')) => Some(Tok::SlashSlash),
            (b'.', Some(b'.')) => Some(Tok::DotDot),
            (b':', Some(b':')) => Some(Tok::ColonColon),
            (b'!', Some(b'=')) => Some(Tok::Ne),
            (b'<', Some(b'=')) => Some(Tok::Le),
            (b'>', Some(b'=')) => Some(Tok::Ge),
            _ => None,
        } {
            i += 2;
            t
        } else if let Some(t) = match b {
            b'/' => Some(Tok::Slash),
            b'@' => Some(Tok::At),
            b'|' => Some(Tok::Pipe),
            b'(' => Some(Tok::LParen),
            b')' => Some(Tok::RParen),
            b'[' => Some(Tok::LBracket),
            b']' => Some(Tok::RBracket),
            b',' => Some(Tok::Comma),
            b'+' => Some(Tok::Plus),
            b'-' => Some(Tok::Minus),
            b'=' => Some(Tok::Eq),
            b'<' => Some(Tok::Lt),
            b'>' => Some(Tok::Gt),
            b'.' if !next.is_some_and(|d| d.is_ascii_digit()) => Some(Tok::Dot),
            b'*' => Some(if forces_name(&out) {
                Tok::Name(String::from("*"))
            } else {
                Tok::Star
            }),
            _ => None,
        } {
            i += 1;
            t
        } else if b == b'~' {
            let sc = scan_embed(src, off, max_depth).map_err(scan_embed_compile_err)?;
            i = sc.next_pos;
            out.push((
                Tok::Embed(Box::new(EmbedTok {
                    spec: sc.spec,
                    target: sc.target_expr.map(|t| (t, sc.target_offset)),
                })),
                off,
            ));
            embed_count += 1;
            continue;
        } else if matches!(b, b'\'' | b'"') {
            i += 1;
            let rel = bytes[i..]
                .iter()
                .position(|&c| c == b)
                .ok_or_else(|| syn(off, "unterminated string"))?;
            let s = String::from(&src[i..i + rel]);
            i += rel + 1;
            Tok::Str(s)
        } else if b == b'.' || b.is_ascii_digit() {
            while bytes.get(i).is_some_and(u8::is_ascii_digit) {
                i += 1;
            }
            if bytes.get(i) == Some(&b'.') {
                i += 1;
                while bytes.get(i).is_some_and(u8::is_ascii_digit) {
                    i += 1;
                }
            }
            Tok::Num(src[off..i].parse().map_err(|_| syn(off, "bad number"))?)
        } else {
            if !eat_ncname(src, &mut i) {
                return Err(syn(off, "unexpected char"));
            }
            if bytes.get(i) == Some(&b':') && bytes.get(i + 1) != Some(&b':') {
                i += 1;
                if bytes.get(i) == Some(&b'*') {
                    i += 1;
                } else if !eat_ncname(src, &mut i) {
                    return Err(syn(i, "bad local name"));
                }
            }
            let word = &src[off..i];
            match (!forces_name(&out)).then_some(word) {
                Some("and") => Tok::And,
                Some("or") => Tok::Or,
                Some("div") => Tok::Div,
                Some("mod") => Tok::Mod,
                _ => Tok::Name(String::from(word)),
            }
        };
        out.push((tok, off));
    }
    Ok((out, embed_count))
}

struct Parser<'a> {
    tokens: Vec<(Tok, usize)>,
    pos: usize,
    opts: &'a XPathOptions,
    depth: usize,
}

fn qpred(plan: NavPlan) -> NavPred {
    NavPred::Query {
        plan,
        singular: false,
    }
}

impl<'a> Parser<'a> {
    #[inline]
    fn peek(&self) -> Option<&Tok> {
        self.tokens.get(self.pos).map(|t| &t.0)
    }
    #[inline]
    fn peek_n(&self, n: usize) -> Option<&Tok> {
        self.tokens.get(self.pos + n).map(|t| &t.0)
    }
    #[inline]
    fn off(&self) -> usize {
        self.tokens
            .get(self.pos)
            .or_else(|| self.tokens.last())
            .map_or(0, |t| t.1)
    }
    #[inline]
    fn eat(&mut self, want: Tok) -> bool {
        if self.peek() == Some(&want) {
            self.pos += 1;
            true
        } else {
            false
        }
    }
    #[inline]
    fn depth_err(&self) -> CompileError {
        CompileError::new(
            self.off(),
            CompileErrorKind::Depth,
            "XPath exceeds max depth",
        )
    }

    fn expect(&mut self, want: Tok, msg: &'static str) -> Result<(), CompileError> {
        self.eat(want)
            .then_some(())
            .ok_or_else(|| syn(self.off(), msg))
    }

    fn resolve_prefix(&self, pfx: &str) -> Result<String, CompileError> {
        if pfx == "xml" {
            return Ok(String::from(
                core::str::from_utf8(XML_NAMESPACE_URI).unwrap_or(""),
            ));
        }
        self.opts
            .namespaces
            .iter()
            .find(|(p, _)| p == pfx)
            .map(|(_, u)| u.clone())
            .ok_or_else(|| sem(self.off(), "unbound namespace prefix"))
    }

    fn parse_expr(&mut self) -> Result<NavPred, CompileError> {
        self.depth += 1;
        if self.depth > self.opts.max_depth {
            return Err(self.depth_err());
        }
        let r = self.parse_prec(1);
        self.depth -= 1;
        r
    }

    /// Precedence-climbing parser for all W3C XPath 1.0 binary operators (`or` < `and` < `=`/`!=` <
    /// `<`/`<=`/`>`/`>=` < `+`/`-` < `*`/`div`/`mod`).
    fn parse_prec(&mut self, min_prec: u8) -> Result<NavPred, CompileError> {
        let mut lhs = self.parse_unary()?;
        let base_depth = self.depth;
        while let Some((prec, kind)) = self.peek().and_then(binop_info) {
            if prec < min_prec {
                break;
            }
            self.depth += 1;
            if self.depth > self.opts.max_depth {
                self.depth = base_depth;
                return Err(self.depth_err());
            }
            self.pos += 1;
            let rhs = match self.parse_prec(prec + 1) {
                Ok(r) => r,
                Err(e) => {
                    self.depth = base_depth;
                    return Err(e);
                }
            };
            lhs = match kind {
                BinOp::Or => NavPred::Or(Box::new(lhs), Box::new(rhs)),
                BinOp::And => NavPred::And(Box::new(lhs), Box::new(rhs)),
                BinOp::Eq => lower_xpath_eq(lhs, rhs),
                BinOp::Cmp(c) => NavPred::CmpXPath(c, Box::new(lhs), Box::new(rhs)),
                BinOp::Arith(a) => NavPred::Arith(a, Box::new(lhs), Box::new(rhs)),
            };
        }
        self.depth = base_depth;
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<NavPred, CompileError> {
        let mut neg_count = 0usize;
        while self.eat(Tok::Minus) {
            neg_count += 1;
            if self.depth + neg_count > self.opts.max_depth {
                return Err(self.depth_err());
            }
        }
        let base_depth = self.depth;
        self.depth += neg_count;
        let res = (|| {
            let first = self.parse_path()?;
            if self.eat(Tok::Pipe) {
                let mut branches = vec![
                    pred_to_plan(first, self.off())?,
                    pred_to_plan(self.parse_path()?, self.off())?,
                ];
                while self.eat(Tok::Pipe) {
                    branches.push(pred_to_plan(self.parse_path()?, self.off())?);
                }
                Ok(qpred(NavPlan::with_ops(
                    NavDialect::XPath,
                    vec![NavOp::Union(branches)],
                )))
            } else {
                Ok(first)
            }
        })();
        self.depth = base_depth;
        let mut expr = res?;
        for _ in 0..neg_count {
            expr = NavPred::Neg(Box::new(expr));
        }
        Ok(expr)
    }

    fn parse_path(&mut self) -> Result<NavPred, CompileError> {
        let is_primary = match self.peek() {
            Some(Tok::LParen | Tok::Str(_) | Tok::Num(_) | Tok::Embed(_)) => true,
            Some(Tok::Name(n)) => self.peek_n(1) == Some(&Tok::LParen) && !is_node_type_test(n),
            _ => false,
        };
        if !is_primary {
            return Ok(qpred(self.parse_loc_path()?));
        }
        let primary = self.parse_primary()?;
        if !matches!(
            self.peek(),
            Some(Tok::LBracket | Tok::Slash | Tok::SlashSlash)
        ) {
            return Ok(primary);
        }
        let mut plan = pred_to_plan(primary, self.off())?;
        while self.eat(Tok::LBracket) {
            let pred = self.parse_expr()?;
            self.expect(Tok::RBracket, "expected ']'")?;
            plan.ops.push(NavOp::Filter(pred));
        }
        self.parse_trailing_steps(&mut plan.ops)?;
        Ok(qpred(plan))
    }

    fn parse_primary(&mut self) -> Result<NavPred, CompileError> {
        match self.peek().cloned() {
            Some(Tok::LParen) => {
                self.pos += 1;
                let e = self.parse_expr()?;
                self.expect(Tok::RParen, "expected ')'")?;
                Ok(e)
            }
            Some(Tok::Str(s)) => {
                self.pos += 1;
                Ok(NavPred::String(s))
            }
            Some(Tok::Num(n)) => {
                self.pos += 1;
                Ok(NavPred::Number(n))
            }
            Some(Tok::Embed(eb)) => {
                self.pos += 1;
                let target = eb
                    .target
                    .map(|(tsrc, toff)| {
                        if tsrc.is_empty() {
                            return Err(syn(toff, "empty embed target expression"));
                        }
                        let rem = self.opts.max_depth.saturating_sub(self.depth);
                        let (sub_toks, _) = tokenize_with_depth(&tsrc, rem).map_err(|mut e| {
                            e.offset = e.offset.saturating_add(toff);
                            e
                        })?;
                        if sub_toks.is_empty() {
                            return Err(syn(toff, "empty embed target expression"));
                        }
                        let sub_opts = XPathOptions {
                            namespaces: self.opts.namespaces.clone(),
                            max_depth: rem,
                        };
                        let mut sub = Parser {
                            tokens: sub_toks,
                            pos: 0,
                            opts: &sub_opts,
                            depth: 0,
                        };
                        let e = sub.parse_expr().map_err(|mut err| {
                            err.offset = err.offset.saturating_add(toff);
                            err
                        })?;
                        if sub.pos != sub.tokens.len() {
                            return Err(syn(
                                toff.saturating_add(sub.tokens[sub.pos].1),
                                "unexpected trailing token in embed target expression",
                            ));
                        }
                        Ok(Box::new(e))
                    })
                    .transpose()?;
                Ok(NavPred::Embed {
                    target,
                    spec: eb.spec,
                })
            }
            Some(Tok::Name(name)) => {
                let off = self.off();
                self.pos += 1;
                self.expect(Tok::LParen, "expected '('")?;
                let mut args = Vec::new();
                if self.peek() != Some(&Tok::RParen) {
                    loop {
                        args.push(self.parse_expr()?);
                        if !self.eat(Tok::Comma) {
                            break;
                        }
                    }
                }
                self.expect(Tok::RParen, "expected ')'")?;
                let (func, min, max) = resolve_func(&name, off)?;
                if args.len() < usize::from(min)
                    || (max != u8::MAX && args.len() > usize::from(max))
                {
                    return Err(sem(off, "wrong XPath function arity"));
                }
                Ok(NavPred::XPathFunc(func, args))
            }
            _ => Err(syn(self.off(), "expected primary expression")),
        }
    }

    fn parse_loc_path(&mut self) -> Result<NavPlan, CompileError> {
        let mut ops = Vec::new();
        let after_ss = if matches!(self.peek(), Some(Tok::Slash | Tok::SlashSlash)) {
            let ss = self.peek() == Some(&Tok::SlashSlash);
            self.pos += 1;
            ops.push(NavOp::Root);
            if !ss
                && !matches!(
                    self.peek(),
                    Some(Tok::Dot | Tok::DotDot | Tok::At | Tok::Name(_))
                )
            {
                return Ok(NavPlan::with_ops(NavDialect::XPath, ops));
            }
            ss
        } else {
            false
        };
        self.parse_step(&mut ops, after_ss)?;
        self.parse_trailing_steps(&mut ops)?;
        Ok(NavPlan::with_ops(NavDialect::XPath, ops))
    }

    fn parse_trailing_steps(&mut self, ops: &mut Vec<NavOp>) -> Result<(), CompileError> {
        while let Some(desc) = match self.peek() {
            Some(Tok::Slash) => Some(false),
            Some(Tok::SlashSlash) => Some(true),
            _ => None,
        } {
            self.pos += 1;
            self.parse_step(ops, desc)?;
        }
        Ok(())
    }

    fn parse_step(&mut self, ops: &mut Vec<NavOp>, after_ss: bool) -> Result<(), CompileError> {
        let (mut axis, test) = match self.peek().cloned() {
            Some(Tok::Dot) => {
                self.pos += 1;
                (NavAxis::SelfNode, NodeTest::Node)
            }
            Some(Tok::DotDot) => {
                self.pos += 1;
                (NavAxis::Parent, NodeTest::Node)
            }
            Some(Tok::At) => {
                self.pos += 1;
                (
                    NavAxis::Attribute,
                    self.parse_node_test(NavAxis::Attribute)?,
                )
            }
            Some(Tok::Name(n)) if self.peek_n(1) == Some(&Tok::ColonColon) => {
                let ax = parse_axis(&n, self.off())?;
                self.pos += 2;
                (ax, self.parse_node_test(ax)?)
            }
            Some(Tok::Name(_)) => (NavAxis::Child, self.parse_node_test(NavAxis::Child)?),
            _ => return Err(syn(self.off(), "expected step")),
        };
        let mut preds = Vec::new();
        while self.eat(Tok::LBracket) {
            preds.push(self.parse_expr()?);
            self.expect(Tok::RBracket, "expected ']'")?;
        }
        if after_ss {
            if axis == NavAxis::Child && preds.iter().all(is_position_independent) {
                axis = NavAxis::Descendant;
            } else {
                ops.push(NavOp::Step {
                    axis: NavAxis::DescendantOrSelf,
                    test: NodeTest::Node,
                });
            }
        }
        ops.push(if preds.is_empty() {
            NavOp::Step { axis, test }
        } else {
            NavOp::StepFiltered { axis, test, preds }
        });
        Ok(())
    }

    fn parse_node_test(&mut self, axis: NavAxis) -> Result<NodeTest, CompileError> {
        let Some(Tok::Name(name)) = self.peek().cloned() else {
            return Err(syn(self.off(), "expected node test"));
        };
        if self.peek_n(1) == Some(&Tok::LParen) && is_node_type_test(&name) {
            self.pos += 2;
            let t = match name.as_str() {
                "node" => NodeTest::Node,
                "text" => NodeTest::Text,
                "comment" => NodeTest::Comment,
                _ => NodeTest::Pi(match self.peek().cloned() {
                    Some(Tok::Str(s)) => {
                        self.pos += 1;
                        Some(s)
                    }
                    _ => None,
                }),
            };
            self.expect(Tok::RParen, "expected ')'")?;
            return Ok(t);
        }
        if axis == NavAxis::Namespace {
            if let Some((pfx, _)) = name.split_once(':') {
                self.resolve_prefix(pfx)?;
                self.pos += 1;
                // Namespace nodes have no namespace URI, so prefixed QNames always select empty.
                return Ok(NodeTest::Text);
            }
            self.pos += 1;
            return Ok(NodeTest::Namespace((name != "*").then_some(name)));
        }
        if name == "*" {
            self.pos += 1;
            return Ok(if axis == NavAxis::Attribute {
                NodeTest::attr(None, true, None, false)
            } else {
                NodeTest::Any
            });
        }
        let (ns_uri, local) = match name.split_once(':') {
            Some((p, l)) => (
                Some(self.resolve_prefix(p)?),
                (l != "*").then(|| String::from(l)),
            ),
            None => (None, Some(name)),
        };
        self.pos += 1;
        Ok(if axis == NavAxis::Attribute {
            NodeTest::attr(ns_uri, false, local, false)
        } else {
            NodeTest::element(ns_uri, false, local, false)
        })
    }
}

fn single_attr_test(pred: &NavPred) -> Option<crate::ir::nav::NameTest> {
    let NavPred::Query { plan, .. } = pred else {
        return None;
    };
    match plan.ops.as_slice() {
        [
            NavOp::Step {
                axis: NavAxis::Attribute,
                test: NodeTest::Attr(nt),
            },
        ] if nt.local.is_some() => Some(nt.clone()),
        _ => None,
    }
}

/// Lowers `@attr = "lit"` / `"lit" = @attr` to a zero-alloc [`NavPred::AttrMatch`].
fn lower_xpath_eq(lhs: NavPred, rhs: NavPred) -> NavPred {
    if let (q, NavPred::String(v)) | (NavPred::String(v), q) = (&lhs, &rhs)
        && let Some(name) = single_attr_test(q)
    {
        return NavPred::AttrMatch {
            name,
            op: AttrOp::Eq,
            value: v.clone(),
            case: AttrCase::Sensitive,
        };
    }
    NavPred::CmpXPath(NavCmpOp::Eq, Box::new(lhs), Box::new(rhs))
}

fn uses_context_pos_or_last(pred: &NavPred) -> bool {
    match pred {
        NavPred::XPathFunc(XPathFunc::Position | XPathFunc::Last, _) => true,
        NavPred::XPathFunc(_, args) => args.iter().any(uses_context_pos_or_last),
        NavPred::Not(e) | NavPred::Neg(e) => uses_context_pos_or_last(e),
        NavPred::And(a, b)
        | NavPred::Or(a, b)
        | NavPred::Arith(_, a, b)
        | NavPred::CmpXPath(_, a, b) => uses_context_pos_or_last(a) || uses_context_pos_or_last(b),
        NavPred::Embed {
            target: Some(t), ..
        } => uses_context_pos_or_last(t),
        _ => false,
    }
}

/// Returns `true` iff `pred` cannot depend on `position()`/`last()` or numeric positional truth,
/// making `//child::test[pred]` semantically identical to `descendant::test[pred]`.
fn is_position_independent(pred: &NavPred) -> bool {
    !uses_context_pos_or_last(pred)
        && match pred {
            NavPred::Bool(_)
            | NavPred::String(_)
            | NavPred::Not(_)
            | NavPred::And(..)
            | NavPred::Or(..)
            | NavPred::CmpXPath(..)
            | NavPred::AttrMatch { .. }
            | NavPred::Query { .. }
            | NavPred::RelativeHas { .. } => true,
            NavPred::XPathFunc(f, _) => !matches!(
                f,
                XPathFunc::Last
                    | XPathFunc::Position
                    | XPathFunc::Count
                    | XPathFunc::StringLength
                    | XPathFunc::Number
                    | XPathFunc::Sum
                    | XPathFunc::Floor
                    | XPathFunc::Ceiling
                    | XPathFunc::Round
            ),
            _ => false,
        }
}

#[derive(Clone, Copy)]
enum BinOp {
    Or,
    And,
    Eq,
    Cmp(NavCmpOp),
    Arith(NavArithOp),
}

fn binop_info(tok: &Tok) -> Option<(u8, BinOp)> {
    Some(match tok {
        Tok::Or => (1, BinOp::Or),
        Tok::And => (2, BinOp::And),
        Tok::Eq => (3, BinOp::Eq),
        Tok::Ne => (3, BinOp::Cmp(NavCmpOp::Ne)),
        Tok::Lt => (4, BinOp::Cmp(NavCmpOp::Lt)),
        Tok::Le => (4, BinOp::Cmp(NavCmpOp::Le)),
        Tok::Gt => (4, BinOp::Cmp(NavCmpOp::Gt)),
        Tok::Ge => (4, BinOp::Cmp(NavCmpOp::Ge)),
        Tok::Plus => (5, BinOp::Arith(NavArithOp::Add)),
        Tok::Minus => (5, BinOp::Arith(NavArithOp::Sub)),
        Tok::Star => (6, BinOp::Arith(NavArithOp::Mul)),
        Tok::Div => (6, BinOp::Arith(NavArithOp::Div)),
        Tok::Mod => (6, BinOp::Arith(NavArithOp::Mod)),
        _ => return None,
    })
}

fn pred_to_plan(pred: NavPred, off: usize) -> Result<NavPlan, CompileError> {
    match pred {
        NavPred::Query { plan, .. } => Ok(plan),
        NavPred::XPathFunc(XPathFunc::Id, args) => Ok(NavPlan::with_ops(
            NavDialect::XPath,
            vec![NavOp::EvalExpr(NavPred::XPathFunc(XPathFunc::Id, args))],
        )),
        _ => Err(sem(off, "expected node-set expression")),
    }
}

fn parse_axis(name: &str, off: usize) -> Result<NavAxis, CompileError> {
    Ok(match name {
        "ancestor" => NavAxis::Ancestor,
        "ancestor-or-self" => NavAxis::AncestorOrSelf,
        "attribute" => NavAxis::Attribute,
        "child" => NavAxis::Child,
        "descendant" => NavAxis::Descendant,
        "descendant-or-self" => NavAxis::DescendantOrSelf,
        "following" => NavAxis::Following,
        "following-sibling" => NavAxis::FollowingSibling,
        "namespace" => NavAxis::Namespace,
        "parent" => NavAxis::Parent,
        "preceding" => NavAxis::Preceding,
        "preceding-sibling" => NavAxis::PrecedingSibling,
        "self" => NavAxis::SelfNode,
        _ => return Err(syn(off, "unknown XPath axis")),
    })
}

fn resolve_func(name: &str, off: usize) -> Result<(XPathFunc, u8, u8), CompileError> {
    Ok(match name {
        "last" => (XPathFunc::Last, 0, 0),
        "position" => (XPathFunc::Position, 0, 0),
        "count" => (XPathFunc::Count, 1, 1),
        "id" => (XPathFunc::Id, 1, 1),
        "local-name" => (XPathFunc::LocalName, 0, 1),
        "namespace-uri" => (XPathFunc::NamespaceUri, 0, 1),
        "name" => (XPathFunc::Name, 0, 1),
        "string" => (XPathFunc::String, 0, 1),
        "concat" => (XPathFunc::Concat, 2, u8::MAX),
        "starts-with" => (XPathFunc::StartsWith, 2, 2),
        "contains" => (XPathFunc::Contains, 2, 2),
        "substring-before" => (XPathFunc::SubstringBefore, 2, 2),
        "substring-after" => (XPathFunc::SubstringAfter, 2, 2),
        "substring" => (XPathFunc::Substring, 2, 3),
        "string-length" => (XPathFunc::StringLength, 0, 1),
        "normalize-space" => (XPathFunc::NormalizeSpace, 0, 1),
        "translate" => (XPathFunc::Translate, 3, 3),
        "boolean" => (XPathFunc::Boolean, 1, 1),
        "not" => (XPathFunc::Not, 1, 1),
        "true" => (XPathFunc::True, 0, 0),
        "false" => (XPathFunc::False, 0, 0),
        "lang" => (XPathFunc::Lang, 1, 1),
        "number" => (XPathFunc::Number, 0, 1),
        "sum" => (XPathFunc::Sum, 1, 1),
        "floor" => (XPathFunc::Floor, 1, 1),
        "ceiling" => (XPathFunc::Ceiling, 1, 1),
        "round" => (XPathFunc::Round, 1, 1),
        _ => return Err(sem(off, "unknown XPath function")),
    })
}

#[cfg(test)]
mod tests {
    use alloc::format;

    use super::*;

    #[test]
    fn xpath_folds_position_independent_descendant_and_lowers_attr_eq() {
        let plan = compile(r#"//section[@tier="gold"]//item[@status="error"]/title"#).unwrap();
        assert!(!plan.ops.iter().any(|op| matches!(
            op,
            NavOp::Step {
                axis: NavAxis::DescendantOrSelf,
                test: NodeTest::Node
            }
        )));
        assert!(matches!(
            &plan.ops[1],
            NavOp::StepFiltered {
                axis: NavAxis::Descendant,
                preds,
                ..
            } if matches!(
                preds.as_slice(),
                [NavPred::AttrMatch { op: AttrOp::Eq, value, case: AttrCase::Sensitive, .. }]
                if value == "gold"
            )
        ));

        // Position-dependent predicates must keep DescendantOrSelf + Child semantics.
        for q in [
            "//item[1]",
            "//item[position() = 1]",
            "//item[last()]",
            "//item[~sq(position()){.} = 1]",
            "//item[~sq(last()){.} = 1]",
        ] {
            let p = compile(q).unwrap();
            assert!(
                matches!(
                    p.ops.get(1),
                    Some(NavOp::Step {
                        axis: NavAxis::DescendantOrSelf,
                        test: NodeTest::Node
                    })
                ),
                "expected DescendantOrSelf for {q}"
            );
        }
    }

    #[test]
    fn xpath_embed_operators_namespace_and_depth_limit() {
        for q in ["~sq{.x} and ~sq{.y}", "~sq{.x} * 2", "~sq{.x} div 2"] {
            assert!(compile(q).is_ok(), "expected valid XPath for {q}");
        }

        assert!(compile("namespace::a:b").is_err());
        assert!(compile("namespace::a:*").is_err());
        assert!(compile("namespace::xml:foo").is_ok());
        assert!(compile("namespace::foo").is_ok());
        assert!(compile("namespace::*").is_ok());

        let mut chain = String::from("//a[1");
        for _ in 0..50_000 {
            chain.push_str("+1");
        }
        chain.push(']');
        let err = compile(&chain).expect_err("50k chain must hit depth limit");
        assert_eq!(err.kind, CompileErrorKind::Depth);

        let nested_neg = format!("{}({}(1))", "-".repeat(127), "-".repeat(126));
        let err = compile(&nested_neg).expect_err("nested unary negations must hit depth limit");
        assert_eq!(err.kind, CompileErrorKind::Depth);

        // Unbound prefix error offset points at `a:b`, not the next token.
        let ns_err = compile("namespace::a:b").expect_err("unbound prefix must fail");
        assert_eq!(ns_err.offset, "namespace::".len());
        let el_err = compile("//a:b/c").expect_err("unbound prefix must fail");
        assert_eq!(el_err.offset, 2);

        // `parse_unary` restores depth across sibling operands.
        let sibling_neg = format!("{}1 + {}1", "-".repeat(100), "-".repeat(100));
        assert!(compile(&sibling_neg).is_ok());

        // `self.depth + neg_count` carries into later `|` union branches (both parenthesized and
        // direct inside `parse_unary`'s `|` loop).
        let union_neg = format!(
            "{}(a | {}b{})",
            "-".repeat(120),
            "(".repeat(16),
            ")".repeat(16)
        );
        let err = compile(&union_neg).expect_err("union branch must hit depth limit");
        assert_eq!(err.kind, CompileErrorKind::Depth);

        let direct_union_neg = format!(
            "{}a | {}b{}",
            "-".repeat(120),
            "(".repeat(16),
            ")".repeat(16)
        );
        let err = compile(&direct_union_neg).expect_err("direct union branch must hit depth limit");
        assert_eq!(err.kind, CompileErrorKind::Depth);
    }
}
