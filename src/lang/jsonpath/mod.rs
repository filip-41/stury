//! Strict RFC 9535 JSONPath compiler (including Errata 8343 & 8352, singular-query rules,
//! negative slices, §2.4 function type checking, and §2.7 normalized paths) lowering onto
//! [`crate::ir::nav::NavPlan`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::nav::{
    JsonPathFunc, NavAxis, NavCmpOp, NavDialect, NavOp, NavPlan, NavPred, NodeTest,
};
use crate::lang::{
    CompileError, CompileErrorKind, DEFAULT_MAX_QUERY_DEPTH, decode_json_unicode_escape,
    is_ascii_ws, scan_embed, scan_embed_compile_err, scan_trailing_embeds,
};

const MAX_SAFE_INT: i64 = (1i64 << 53) - 1;

fn wrap_json_step(desc: bool, test: NodeTest) -> NavOp {
    let s = NavOp::Step {
        axis: NavAxis::Child,
        test,
    };
    if desc {
        NavOp::DescendantApply(vec![NavPlan::with_ops(NavDialect::JsonPath, vec![s])])
    } else {
        s
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ExprType {
    Value,
    Logical,
    Nodes,
}

/// Compiles an RFC 9535 JSONPath query string into a [`NavPlan`].
pub fn compile(src: &str) -> Result<NavPlan, CompileError> {
    compile_inner(src, false, DEFAULT_MAX_QUERY_DEPTH)
}

/// Compiles an RFC 9535 JSONPath query string with §2.7 normalized path tracking enabled.
pub fn compile_with_paths(src: &str) -> Result<NavPlan, CompileError> {
    compile_inner(src, true, DEFAULT_MAX_QUERY_DEPTH)
}

/// Compiles an RFC 9535 JSONPath query string enforcing an explicit maximum nesting depth.
pub fn compile_with_depth(input: &str, max_depth: usize) -> Result<NavPlan, CompileError> {
    compile_inner(input, false, max_depth)
}

fn compile_inner(src: &str, track_paths: bool, max_depth: usize) -> Result<NavPlan, CompileError> {
    let mut p = Parser {
        src,
        bytes: src.as_bytes(),
        pos: 0,
        depth: 0,
        max_depth,
        has_embed: false,
    };
    if p.peek() == Some(b'~') {
        let post_embeds = scan_trailing_embeds(src, p.pos, max_depth)?;
        let mut plan = NavPlan::with_ops(NavDialect::JsonPath, vec![NavOp::Root]);
        plan.track_normalized_paths = track_paths;
        plan.set_post_embeds(post_embeds);
        return Ok(plan);
    }
    if p.peek() != Some(b'$') {
        return Err(p.syn("JSONPath query must start with '$'"));
    }
    p.pos += 1;
    let (mut plan, _) = p.parse_query(true)?;
    if p.has_embed {
        plan.has_embeds = true;
    }
    let after_query = p.pos;
    p.skip_s();
    if p.peek() == Some(b'~') {
        let post = scan_trailing_embeds(src, p.pos, max_depth)?;
        plan.set_post_embeds(post);
        p.pos = p.bytes.len();
    } else {
        p.pos = after_query;
    }
    if p.pos != p.bytes.len() {
        return Err(p.syn("unexpected trailing characters"));
    }
    plan.track_normalized_paths = track_paths;
    Ok(plan)
}

struct Parser<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
    max_depth: usize,
    has_embed: bool,
}

impl<'a> Parser<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }
    #[inline]
    fn syn(&self, m: &'static str) -> CompileError {
        CompileError::new(self.pos, CompileErrorKind::Syntax, m)
    }
    #[inline]
    fn sem(&self, m: &'static str) -> CompileError {
        CompileError::new(self.pos, CompileErrorKind::Semantic, m)
    }
    #[inline]
    fn syn_at(off: usize, m: &'static str) -> CompileError {
        CompileError::new(off, CompileErrorKind::Syntax, m)
    }

    #[inline]
    fn skip_s(&mut self) -> bool {
        let start = self.pos;
        while self.peek().is_some_and(is_ascii_ws) {
            self.pos += 1;
        }
        self.pos > start
    }

    fn with_depth<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<T, CompileError>,
    ) -> Result<T, CompileError> {
        self.depth += 1;
        if self.depth > self.max_depth {
            self.depth -= 1;
            return Err(CompileError::new(
                self.pos,
                CompileErrorKind::Depth,
                "JSONPath exceeds maximum nesting depth",
            ));
        }
        let res = f(self);
        self.depth -= 1;
        res
    }

    fn eat_digits(&mut self, msg: &'static str) -> Result<(), CompileError> {
        let p = self.pos;
        while self.peek().is_some_and(|b| b.is_ascii_digit()) {
            self.pos += 1;
        }
        (self.pos > p).then_some(()).ok_or_else(|| self.syn(msg))
    }

    fn parse_query(&mut self, is_root: bool) -> Result<(NavPlan, bool), CompileError> {
        self.with_depth(|p| {
            let (mut ops, mut singular) = (
                if is_root {
                    vec![NavOp::Root]
                } else {
                    Vec::new()
                },
                true,
            );
            loop {
                let saved = p.pos;
                p.skip_s();
                match p.peek() {
                    Some(b'[') => {
                        p.pos += 1;
                        let (op, seg_s) = p.parse_bracket(false)?;
                        singular &= seg_s;
                        ops.push(op);
                    }
                    Some(b'.') => {
                        let desc = p.bytes.get(p.pos + 1) == Some(&b'.');
                        p.pos += 1 + usize::from(desc);
                        singular &= !desc;
                        match p.peek() {
                            Some(b'[') if desc => {
                                p.pos += 1;
                                ops.push(p.parse_bracket(true)?.0);
                            }
                            Some(b'*') => {
                                p.pos += 1;
                                singular = false;
                                ops.push(wrap_json_step(desc, NodeTest::Any));
                            }
                            Some(_) => {
                                ops.push(wrap_json_step(desc, NodeTest::key(p.parse_shorthand()?)))
                            }
                            None => return Err(p.syn("unexpected end of query after '.'")),
                        }
                    }
                    _ => {
                        p.pos = saved;
                        break;
                    }
                }
            }
            Ok((NavPlan::with_ops(NavDialect::JsonPath, ops), singular))
        })
    }

    fn parse_bracket(&mut self, is_desc: bool) -> Result<(NavOp, bool), CompileError> {
        let mut has_ws = self.skip_s();
        if self.peek() == Some(b']') {
            return Err(self.syn("empty '[]' is not allowed"));
        }
        let (mut branches, mut first_ni) = (Vec::new(), false);
        loop {
            let (op, ni) = match self.peek() {
                Some(b'\'' | b'"') => (
                    wrap_json_step(false, NodeTest::key(self.parse_str()?)),
                    true,
                ),
                Some(b'*') => {
                    self.pos += 1;
                    (wrap_json_step(false, NodeTest::Any), false)
                }
                Some(b'?') => {
                    self.pos += 1;
                    self.skip_s();
                    let (pred, ty) = self.parse_or(false)?;
                    if ty == ExprType::Value {
                        return Err(self.sem("ValueType cannot be filter test"));
                    }
                    (NavOp::JsonFilterChildren(pred), false)
                }
                Some(b':' | b'-' | b'0'..=b'9') => {
                    let (test, is_idx) = self.parse_index_or_slice()?;
                    (wrap_json_step(false, test), is_idx)
                }
                _ => return Err(self.syn("expected selector inside '['")),
            };
            if branches.is_empty() {
                first_ni = ni;
            }
            branches.push(op);
            has_ws |= self.skip_s();
            if self.peek() == Some(b']') {
                self.pos += 1;
                break;
            }
            if self.peek() != Some(b',') {
                return Err(self.syn("expected ',' or ']'"));
            }
            self.pos += 1;
            has_ws |= self.skip_s();
            if self.peek() == Some(b']') {
                return Err(self.syn("trailing comma before ']'"));
            }
        }
        let singular = !is_desc && branches.len() == 1 && first_ni && !has_ws;
        let wrap = |v: Vec<NavOp>| {
            v.into_iter()
                .map(|o| NavPlan::with_ops(NavDialect::JsonPath, vec![o]))
                .collect()
        };
        let op = if is_desc {
            NavOp::DescendantApply(wrap(branches))
        } else if branches.len() == 1 {
            branches.pop().unwrap()
        } else {
            NavOp::Union(wrap(branches))
        };
        Ok((op, singular))
    }

    fn parse_shorthand(&mut self) -> Result<String, CompileError> {
        let start = self.pos;
        let mut chars = self.src[self.pos..].chars();
        let first = chars
            .next()
            .filter(|&c| c.is_ascii_alphabetic() || c == '_' || (c as u32) >= 0x80)
            .ok_or_else(|| self.syn("invalid member-name-shorthand"))?;
        self.pos += first.len_utf8();
        for ch in chars {
            if ch.is_ascii_alphanumeric() || ch == '_' || (ch as u32) >= 0x80 {
                self.pos += ch.len_utf8();
            } else {
                break;
            }
        }
        Ok(String::from(&self.src[start..self.pos]))
    }

    fn parse_index_or_slice(&mut self) -> Result<(NodeTest, bool), CompileError> {
        let opt_int = |p: &mut Self| {
            matches!(p.peek(), Some(b'-' | b'0'..=b'9'))
                .then(|| p.parse_rfc_int())
                .transpose()
        };
        let start = opt_int(self)?;
        let saved = self.pos;
        self.skip_s();
        if self.peek() != Some(b':') {
            self.pos = saved;
            return Ok((NodeTest::Index(start.unwrap()), true));
        }
        self.pos += 1;
        self.skip_s();
        let end = opt_int(self)?;
        let saved2 = self.pos;
        self.skip_s();
        let step = if self.peek() == Some(b':') {
            self.pos += 1;
            self.skip_s();
            opt_int(self)?.unwrap_or(1)
        } else {
            self.pos = saved2;
            1
        };
        Ok((NodeTest::Slice { start, end, step }, false))
    }

    fn parse_rfc_int(&mut self) -> Result<i64, CompileError> {
        let start = self.pos;
        let neg = self.peek() == Some(b'-');
        if neg {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => {
                if neg {
                    return Err(Self::syn_at(start, "'-0' not allowed"));
                }
                self.pos += 1;
                if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    return Err(Self::syn_at(start, "leading zeros not allowed"));
                }
                Ok(0)
            }
            Some(b'1'..=b'9') => {
                let mut val = 0i64;
                while let Some(b) = self.peek().filter(u8::is_ascii_digit) {
                    self.pos += 1;
                    val = val
                        .checked_mul(10)
                        .and_then(|v| v.checked_add(i64::from(b - b'0')))
                        .filter(|&v| v <= MAX_SAFE_INT)
                        .ok_or_else(|| Self::syn_at(start, "integer out of range"))?;
                }
                Ok(if neg { -val } else { val })
            }
            _ => Err(self.syn("expected integer")),
        }
    }

    fn parse_str(&mut self) -> Result<String, CompileError> {
        let q = self
            .peek()
            .filter(|&b| b == b'\'' || b == b'"')
            .ok_or_else(|| self.syn("expected string"))?;
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == q {
                self.pos += 1;
                return Ok(out);
            }
            if b < 0x20 {
                return Err(self.syn("unescaped control character"));
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = self.peek().ok_or_else(|| self.syn("unterminated escape"))?;
                self.pos += 1;
                let ch = match esc {
                    b'\\' | b'/' => esc as char,
                    b'b' => '\u{0008}',
                    b'f' => '\u{000C}',
                    b'n' => '\n',
                    b'r' => '\r',
                    b't' => '\t',
                    b'"' | b'\'' if esc == q => q as char,
                    b'u' => decode_json_unicode_escape(self.bytes, &mut self.pos, false)
                        .map_err(|msg| self.syn(msg))?,
                    _ => return Err(self.syn("invalid escape sequence")),
                };
                out.push(ch);
                continue;
            }
            let ch = self.src[self.pos..].chars().next().unwrap();
            out.push(ch);
            self.pos += ch.len_utf8();
        }
        Err(self.syn("unterminated string literal"))
    }

    // Filter expressions (RFC 9535 §2.3.5 + Errata 8343 & 8352).
    fn parse_or(&mut self, allow_bare: bool) -> Result<(NavPred, ExprType), CompileError> {
        self.parse_logic(allow_bare, false)
    }

    fn parse_logic(
        &mut self,
        allow_bare: bool,
        is_and: bool,
    ) -> Result<(NavPred, ExprType), CompileError> {
        self.with_depth(|p| {
            let (first, mut ty) = if is_and {
                p.parse_basic(allow_bare)?
            } else {
                p.parse_logic(allow_bare, true)?
            };
            let mut terms = alloc::vec![first];
            let tok = if is_and { b"&&" } else { b"||" };
            loop {
                let saved = p.pos;
                p.skip_s();
                if p.bytes.get(p.pos..p.pos + 2) != Some(tok.as_slice()) {
                    p.pos = saved;
                    break;
                }
                if ty == ExprType::Value {
                    return Err(p.sem("ValueType operand in logical operator"));
                }
                p.pos += 2;
                p.skip_s();
                let (rhs, rty) = if is_and {
                    p.parse_basic(false)?
                } else {
                    p.parse_logic(false, true)?
                };
                if rty == ExprType::Value {
                    return Err(p.sem("ValueType operand in logical operator"));
                }
                terms.push(rhs);
                ty = ExprType::Logical;
            }
            // Balanced-fold flat `&&`/`||` chains so tree depth stays O(log N) while preserving
            // exact left-to-right short-circuit evaluation order.
            while terms.len() > 1 {
                let mut next = Vec::with_capacity(terms.len().div_ceil(2));
                let mut it = terms.into_iter();
                while let Some(a) = it.next() {
                    if let Some(b) = it.next() {
                        next.push(if is_and {
                            NavPred::And(Box::new(a), Box::new(b))
                        } else {
                            NavPred::Or(Box::new(a), Box::new(b))
                        });
                    } else {
                        next.push(a);
                    }
                }
                terms = next;
            }
            Ok((terms.pop().unwrap(), ty))
        })
    }

    fn finish_cmp(
        &mut self,
        lhs: NavPred,
        op: NavCmpOp,
    ) -> Result<(NavPred, ExprType), CompileError> {
        self.skip_s();
        Ok((
            NavPred::CmpJson(op, Box::new(lhs), Box::new(self.parse_comparable()?)),
            ExprType::Logical,
        ))
    }

    fn parse_embed_pred(&mut self) -> Result<NavPred, CompileError> {
        self.with_depth(|p| {
            p.has_embed = true;
            let rem = p.max_depth.saturating_sub(p.depth);
            let sc = scan_embed(p.src, p.pos, rem).map_err(scan_embed_compile_err)?;
            p.pos = sc.next_pos;
            let target = sc
                .target_expr
                .map(|tsrc| {
                    if tsrc.is_empty() {
                        return Err(Self::syn_at(
                            sc.target_offset,
                            "empty embed target expression",
                        ));
                    }
                    let mut sub = Parser {
                        src: &tsrc,
                        bytes: tsrc.as_bytes(),
                        pos: 0,
                        depth: 0,
                        max_depth: rem,
                        has_embed: false,
                    };
                    sub.skip_s();
                    let expr = match sub.peek() {
                        Some(c @ (b'$' | b'@')) => {
                            sub.pos += 1;
                            let (plan, singular) =
                                sub.parse_query(c == b'$').map_err(|mut e| {
                                    e.offset = e.offset.saturating_add(sc.target_offset);
                                    e
                                })?;
                            NavPred::Query { plan, singular }
                        }
                        _ => sub.parse_comparable().map_err(|mut e| {
                            e.offset = e.offset.saturating_add(sc.target_offset);
                            e
                        })?,
                    };
                    sub.skip_s();
                    if sub.pos != sub.bytes.len() {
                        return Err(Self::syn_at(
                            sc.target_offset.saturating_add(sub.pos),
                            "unexpected trailing token in embed target expression",
                        ));
                    }
                    Ok(Box::new(expr))
                })
                .transpose()?;
            Ok(NavPred::Embed {
                target,
                spec: sc.spec,
            })
        })
    }

    fn parse_basic(&mut self, allow_bare: bool) -> Result<(NavPred, ExprType), CompileError> {
        self.with_depth(|p| {
            let neg = p.peek() == Some(b'!');
            if neg {
                p.pos += 1;
                p.skip_s();
            }
            let c = p.peek().ok_or_else(|| p.syn("unexpected end of filter"))?;
            if c == b'(' {
                p.pos += 1;
                p.skip_s();
                let (inner, ty) = p.parse_or(false)?;
                if ty == ExprType::Value {
                    return Err(p.sem("ValueType inside parens"));
                }
                p.skip_s();
                if p.peek() != Some(b')') {
                    return Err(p.syn("expected ')'"));
                }
                p.pos += 1;
                let e = if neg {
                    NavPred::Not(Box::new(inner))
                } else {
                    inner
                };
                return Ok((e, ExprType::Logical));
            }
            let (expr, ty) = if c == b'~' {
                (p.parse_embed_pred()?, ExprType::Logical)
            } else if c == b'$' || c == b'@' {
                p.pos += 1;
                let (plan, singular) = p.parse_query(c == b'$')?;
                (NavPred::Query { plan, singular }, ExprType::Nodes)
            } else if !neg && p.starts_literal() {
                (p.parse_literal()?, ExprType::Value)
            } else if c.is_ascii_lowercase() && (!neg || !p.starts_kw_literal()) {
                p.parse_func()?
            } else {
                return Err(p.syn("unexpected token in filter"));
            };
            if neg {
                if ty == ExprType::Value {
                    return Err(p.sem("cannot negate ValueType function"));
                }
                return Ok((NavPred::Not(Box::new(expr)), ExprType::Logical));
            }
            if let Some(op) = p.try_cmp_op() {
                match &expr {
                    NavPred::Query {
                        singular: false, ..
                    } => {
                        return Err(p.sem("non-singular query in comparison"));
                    }
                    NavPred::Query { .. } | NavPred::Embed { .. } => {}
                    _ if ty != ExprType::Value => {
                        return Err(p.sem("comparison requires ValueType function"));
                    }
                    _ => {}
                }
                return p.finish_cmp(expr, op);
            }
            if !allow_bare && ty == ExprType::Value {
                return Err(if matches!(expr, NavPred::JsonPathFunc(..)) {
                    p.sem("ValueType function cannot be bare test")
                } else {
                    p.syn("bare literal not allowed as test")
                });
            }
            Ok((expr, ty))
        })
    }

    fn parse_comparable(&mut self) -> Result<NavPred, CompileError> {
        match self.peek() {
            Some(b'~') => self.parse_embed_pred(),
            Some(c @ (b'$' | b'@')) => {
                self.pos += 1;
                let (plan, singular) = self.parse_query(c == b'$')?;
                if !singular {
                    return Err(self.sem("non-singular query in comparison"));
                }
                Ok(NavPred::Query {
                    plan,
                    singular: true,
                })
            }
            Some(_) if self.starts_literal() => self.parse_literal(),
            Some(c) if c.is_ascii_lowercase() => {
                let (f, ty) = self.parse_func()?;
                if ty != ExprType::Value {
                    return Err(self.sem("comparison requires ValueType function"));
                }
                Ok(f)
            }
            _ => Err(self.syn("expected comparable expression")),
        }
    }

    fn try_cmp_op(&mut self) -> Option<NavCmpOp> {
        let saved = self.pos;
        self.skip_s();
        for &(tok, op) in &[
            (b"==".as_slice(), NavCmpOp::Eq),
            (b"!=", NavCmpOp::Ne),
            (b"<=", NavCmpOp::Le),
            (b">=", NavCmpOp::Ge),
            (b"<", NavCmpOp::Lt),
            (b">", NavCmpOp::Gt),
        ] {
            if self.bytes[self.pos..].starts_with(tok) {
                self.pos += tok.len();
                return Some(op);
            }
        }
        self.pos = saved;
        None
    }

    fn peek_kw(&self, kw: &[u8]) -> bool {
        let rest = &self.bytes[self.pos..];
        rest.starts_with(kw)
            && !rest
                .get(kw.len())
                .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_')
    }

    fn starts_kw_literal(&self) -> bool {
        self.peek_kw(b"true") || self.peek_kw(b"false") || self.peek_kw(b"null")
    }

    fn starts_literal(&self) -> bool {
        matches!(self.peek(), Some(b'\'' | b'"' | b'-' | b'0'..=b'9')) || self.starts_kw_literal()
    }

    fn parse_literal(&mut self) -> Result<NavPred, CompileError> {
        if matches!(self.peek(), Some(b'\'' | b'"')) {
            return Ok(NavPred::String(self.parse_str()?));
        }
        if matches!(self.peek(), Some(b'-' | b'0'..=b'9')) {
            return self.parse_number();
        }
        for (kw, pred) in [
            (b"true".as_slice(), NavPred::Bool(true)),
            (b"false", NavPred::Bool(false)),
            (b"null", NavPred::Null),
        ] {
            if self.peek_kw(kw) {
                self.pos += kw.len();
                return Ok(pred);
            }
        }
        Err(self.syn("expected literal"))
    }

    fn parse_number(&mut self) -> Result<NavPred, CompileError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => {
                self.pos += 1;
                if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    return Err(self.syn("leading zero"));
                }
            }
            Some(b'1'..=b'9') => self.eat_digits("invalid number")?,
            _ => return Err(self.syn("invalid number")),
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            self.eat_digits("expected fraction digits")?;
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            self.eat_digits("expected exponent digits")?;
        }
        let raw = &self.src[start..self.pos];
        if !is_float
            && raw != "-0"
            && let Ok(i) = raw.parse::<i64>()
        {
            return Ok(NavPred::Int(i));
        }
        raw.parse::<f64>()
            .map(NavPred::Number)
            .map_err(|_| self.syn("invalid float"))
    }

    fn parse_func(&mut self) -> Result<(NavPred, ExprType), CompileError> {
        let start = self.pos;
        while self
            .peek()
            .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        {
            self.pos += 1;
        }
        let name = &self.src[start..self.pos];
        if self.peek() != Some(b'(') {
            return Err(self.syn("expected '(' immediately after function name"));
        }
        self.pos += 1;
        use ExprType::{Logical as L, Nodes as N, Value as V};
        let (func, ret, sig): (JsonPathFunc, ExprType, &[ExprType]) = match name {
            "length" => (JsonPathFunc::Length, V, &[V]),
            "count" => (JsonPathFunc::Count, V, &[N]),
            "match" => (JsonPathFunc::Match, L, &[V, V]),
            "search" => (JsonPathFunc::Search, L, &[V, V]),
            "value" => (JsonPathFunc::Value, V, &[N]),
            _ => {
                return Err(CompileError::new(
                    start,
                    CompileErrorKind::Semantic,
                    "unknown JSONPath function",
                ));
            }
        };
        self.skip_s();
        let mut args = Vec::with_capacity(sig.len());
        if self.peek() != Some(b')') {
            loop {
                let (mut a, aty) = self.parse_or(true)?;
                if let Some(&want) = sig.get(args.len()) {
                    let ok = want == aty
                        || (want == L && aty == N)
                        || (want == V
                            && aty == N
                            && matches!(a, NavPred::Query { singular: true, .. }));
                    if !ok {
                        return Err(self.sem("function argument type mismatch"));
                    }
                    if want == V
                        && let NavPred::Query { singular, .. } = &mut a
                    {
                        *singular = true;
                    }
                }
                args.push(a);
                self.skip_s();
                match self.peek() {
                    Some(b',') => {
                        self.pos += 1;
                        self.skip_s();
                    }
                    Some(b')') => break,
                    _ => return Err(self.syn("expected ',' or ')'")),
                }
            }
        }
        self.pos += 1;
        if args.len() != sig.len() {
            return Err(CompileError::new(
                start,
                CompileErrorKind::Semantic,
                "wrong argument count",
            ));
        }
        let expr = match func {
            JsonPathFunc::Match | JsonPathFunc::Search => NavPred::IRegexpMatch {
                input: Box::new(args.remove(0)),
                pattern: Box::new(args.remove(0)),
                anchored: func == JsonPathFunc::Match,
            },
            _ => NavPred::JsonPathFunc(func, args),
        };
        Ok((expr, ret))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jsonpath_compile_with_depth_enforces_custom_limit() {
        assert!(compile_with_depth("$.a.b", 8).is_ok());
        let err = compile_with_depth("$[?(((@.a == 1)))]", 2).unwrap_err();
        assert_eq!(err.kind, CompileErrorKind::Depth);
    }

    #[test]
    fn jsonpath_flat_logical_chain_balanced_fold_avoids_stack_overflow() {
        let mut q = String::from("$[?@.a == 1");
        for _ in 0..4000 {
            q.push_str(" && @.a == 1");
        }
        q.push(']');
        assert!(compile(&q).is_ok());
    }
}
