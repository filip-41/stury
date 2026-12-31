//! Strictly iterative lossless Lua 5.4 data-table CST parser, number/string codecs, and projector.

#![forbid(unsafe_code)]

use alloc::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet},
    vec,
    vec::Vec,
};

use super::{LuaOptions, root_value_node};
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::helpers::{
    AdaptiveNameIndex, CstTapeProjector, dedup_entries_by_key, eol_len, hex_nibble,
    record_token_comments_to_facts,
};
use crate::model::cst::layout::EditError as EE;
use crate::model::cst::source::{SourceBuf, SpanRef};
use crate::model::cst::tree::{
    ChildId, CstBuilder, CstTree, NodeId, TokenId, TriviaKind as TrK, TriviaPiece as Tp,
    node_flags as NF, token_flags as TF,
};
use crate::model::cst::{CstLimitError, FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::{FactKind, FactStyle, TreeFacts};
use crate::model::write::{write_f64_json_bytes, write_i64_bytes, write_u64_bytes};
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind as NK, NodeRole as NR, SinkAction, TapeSink, TreeTape,
    ValidateSink, node_flags,
};

pub(crate) const FLAG_LONG_STR: u8 = TF::BLOCK_SCALAR;
const MAX_ALIAS_NODES: usize = 1_000_000;
const MAX_ALIAS_BYTES: usize = 16 * 1024 * 1024;
type TableEntry<'t> = (
    Cow<'t, [u8]>,
    Option<NodeId>,
    Option<TokenId>,
    NodeId,
    Option<TokenId>,
);

const LUA_KEYWORDS: &[&[u8]] = &[
    b"and",
    b"break",
    b"do",
    b"else",
    b"elseif",
    b"end",
    b"false",
    b"for",
    b"function",
    b"goto",
    b"if",
    b"in",
    b"local",
    b"nil",
    b"not",
    b"or",
    b"repeat",
    b"return",
    b"then",
    b"true",
    b"until",
    b"while",
];

macro_rules! lua_p_helpers {
    ($($vis:vis fn $name:ident $(<$lt:lifetime>)? ($($a:ident : $t:ty),*) -> $r:ty = $b:expr;)*) => {$( $vis fn $name $(<$lt>)? ($($a: $t),*) -> $r { $b } )*};
}
lua_p_helpers!(
    fn is_ident_start(b: u8) -> bool = b.is_ascii_alphabetic() || b == b'_';
    fn is_ident_cont(b: u8) -> bool = b.is_ascii_alphanumeric() || b == b'_';
    fn is_lua_ws(b: u8) -> bool = matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0B | 0x0C);
    fn hex_val(b: u8) -> Option<u8> = { let d = hex_nibble(b); (d < 16).then_some(d) };
    fn is_lua_keyword(s: &[u8]) -> bool = LUA_KEYWORDS.binary_search(&s).is_ok();
    pub(crate) fn is_valid_ident(s: &str) -> bool = { let b = s.as_bytes(); !b.is_empty() && is_ident_start(b[0]) && b[1..].iter().all(|&c| is_ident_cont(c)) && !is_lua_keyword(b) };
    fn match_long_open(b: &[u8], pos: usize) -> Option<(usize, usize)> = { if b.get(pos) != Some(&b'[') { return None; } let eq = b[pos + 1..].iter().take_while(|&&c| c == b'=').count(); (b.get(pos + 1 + eq) == Some(&b'[')).then_some((eq, eq + 2)) };
    fn find_long_close(b: &[u8], p: usize, eq: usize) -> Option<usize> = { let mut p = p; while p.saturating_add(eq + 1) < b.len() { if b[p] == b']' && b[p + 1 + eq] == b']' && b[p + 1..p + 1 + eq].iter().all(|&c| c == b'=') { return Some(p); } p += 1; } None };
    fn push_ltok(b: &mut CstBuilder, t: &LTok, tk: TK) -> Result<TokenId, EE> = Ok(b.push_token(tk, t.flags, SpanRef::source(t.start, t.end - t.start)?, &t.lead, &t.trail)?);
    pub(crate) fn is_array_table(tree: &CstTree, nid: NodeId) -> bool = { let mut has = false; for &c in tree.children_of(nid) { match c.as_node().and_then(|cn| tree.kind_of(cn)) { Some(SK::MEMBER) => return false, Some(SK::ITEM) => has = true, _ => {} } } has };
    pub(crate) fn member_key_token(tree: &CstTree, mn: NodeId) -> Option<TokenId> = { let kids = tree.children_of(mn); let t0 = kids.first()?.as_token()?; if tree.is_tok_kind(t0, TK::PUNCT) && tree.token_bytes(t0) == b"[" { kids.get(1)?.as_token() } else { Some(t0) } };
    pub(crate) fn entry_val_node(tree: &CstTree, en: NodeId) -> Option<NodeId> = tree.children_of(en).iter().find_map(|c| c.as_node());
    fn entry_delim_token(tree: &CstTree, en: NodeId) -> Option<TokenId> = tree.last_child_token(en).filter(|&t| tree.is_tok_kind(t, TK::PUNCT) && matches!(tree.token_bytes(t), b"," | b";"));
);

/// Parsed Lua numeric literal value.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum LuaNumber {
    /// Signed 64-bit integer.
    Int(i64),
    /// Unsigned 64-bit integer (`> i64::MAX`).
    Uint(u64),
    /// IEEE-754 64-bit floating-point number (including `NaN`, `+inf`, `-inf`).
    Float(f64),
}

/// Parses a Lua numeric literal (decimal, scientific, hex integer, hex float, or non-finite
/// expression `0/0`, `1/0`, `-1/0`, `math.huge`, `-math.huge`).
pub fn parse_lua_number(raw: &[u8]) -> Result<LuaNumber, EE> {
    if !raw.is_empty()
        && raw.len() <= 18
        && raw[0].is_ascii_digit()
        && !(raw.len() >= 2 && raw[0] == b'0' && matches!(raw[1], b'x' | b'X'))
    {
        let (mut v, mut all_d) = (0u64, true);
        for &b in raw {
            if !b.is_ascii_digit() {
                all_d = false;
                break;
            }
            v = v * 10 + u64::from(b - b'0');
        }
        if all_d {
            return Ok(LuaNumber::Int(v as i64));
        }
    }
    let s = core::str::from_utf8(raw)
        .map_err(|_| EE::SyntaxError)?
        .trim();
    if matches!(s, "math.huge" | "+math.huge") {
        return Ok(LuaNumber::Float(f64::INFINITY));
    }
    if s == "-math.huge" {
        return Ok(LuaNumber::Float(f64::NEG_INFINITY));
    }
    if let Some((l, r)) = s.split_once('/') {
        if !matches!(r.trim(), "0" | "0.0") {
            return Err(EE::SyntaxError);
        }
        return match l.trim() {
            "0" | "-0" | "+0" | "0.0" | "-0.0" => Ok(LuaNumber::Float(f64::NAN)),
            "1" | "+1" | "1.0" => Ok(LuaNumber::Float(f64::INFINITY)),
            "-1" | "-1.0" => Ok(LuaNumber::Float(f64::NEG_INFINITY)),
            _ => Err(EE::SyntaxError),
        };
    }
    let (neg, body) = s
        .strip_prefix('-')
        .map_or_else(|| (false, s.strip_prefix('+').unwrap_or(s)), |r| (true, r));
    let as_int = |v: u64| {
        if neg {
            (v <= (i64::MAX as u64) + 1).then_some(LuaNumber::Int(v.wrapping_neg() as i64))
        } else if v <= i64::MAX as u64 {
            Some(LuaNumber::Int(v as i64))
        } else {
            Some(LuaNumber::Uint(v))
        }
    };
    if let Some(hex) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X")) {
        if !hex.bytes().any(|c| matches!(c, b'.' | b'p' | b'P'))
            && let Ok(v) = u64::from_str_radix(hex, 16)
            && let Some(n) = as_int(v)
        {
            return Ok(n);
        }
        let f = parse_hex_float(hex.as_bytes())?;
        return Ok(LuaNumber::Float(if neg { -f } else { f }));
    }
    if !body.bytes().any(|c| matches!(c, b'.' | b'e' | b'E'))
        && let Ok(v) = body.parse::<u64>()
        && let Some(n) = as_int(v)
    {
        return Ok(n);
    }
    let f: f64 = s.parse().map_err(|_| EE::SyntaxError)?;
    f.is_finite()
        .then_some(LuaNumber::Float(f))
        .ok_or(EE::SyntaxError)
}

fn parse_hex_float(s: &[u8]) -> Result<f64, EE> {
    let (mut sig, mut bits, mut sticky, mut has_exp) = (0u64, 0usize, false, false);
    let (mut frac_n, mut in_f, mut nz, mut lz_f, mut p, mut digs) =
        (0i64, false, false, 0i64, 0, 0);
    while p < s.len() {
        let b = s[p];
        p += 1;
        if b == b'.' && !in_f {
            in_f = true;
            continue;
        }
        if matches!(b, b'p' | b'P') {
            has_exp = true;
            break;
        }
        let d = u64::from(hex_val(b).ok_or(EE::SyntaxError)?);
        digs += 1;
        if !nz && d == 0 {
            lz_f = lz_f.saturating_add(i64::from(in_f));
            continue;
        }
        nz = true;
        frac_n = frac_n.saturating_add(i64::from(in_f));
        if bits < 60 {
            (sig, bits) = ((sig << 4) | d, bits + 4);
        } else {
            sticky |= d != 0;
            frac_n = frac_n.saturating_sub(i64::from(!in_f));
        }
    }
    if digs == 0 {
        return Err(EE::SyntaxError);
    }
    let mut exp = 0i64;
    if has_exp {
        let eneg = s.get(p) == Some(&b'-');
        p += usize::from(matches!(s.get(p), Some(b'+' | b'-')));
        let es = p;
        while p < s.len() && s[p].is_ascii_digit() {
            exp = exp
                .saturating_mul(10)
                .saturating_add(i64::from(s[p] - b'0'))
                .min(1_000_000_000);
            p += 1;
        }
        if p == es || p != s.len() {
            return Err(EE::SyntaxError);
        }
        if eneg {
            exp = -exp;
        }
    }
    if !nz {
        return Ok(0.0);
    }
    let lz = i64::from(sig.leading_zeros());
    sig <<= lz as u32;
    let mut msb = exp
        .saturating_sub(4i64.saturating_mul(frac_n.saturating_add(lz_f)))
        .saturating_add(63 - lz);
    if msb > 1023 {
        return Err(EE::SyntaxError);
    }
    if msb < -1075 {
        return Ok(0.0);
    }
    let sh = if msb >= -1022 {
        11u32
    } else {
        (-1011 - msb) as u32
    };
    let (mut mant, half, stick) = if sh == 64 {
        (0u64, true, sticky || (sig & ((1u64 << 63) - 1)) != 0)
    } else {
        (
            sig >> sh,
            ((sig >> (sh - 1)) & 1) != 0,
            sticky || (sig & ((1u64 << (sh - 1)) - 1)) != 0,
        )
    };
    if half && (stick || (mant & 1) != 0) {
        mant += 1;
    }
    if msb < -1022 {
        return Ok(f64::from_bits(mant));
    }
    if mant == (1u64 << 53) {
        (mant, msb) = (mant >> 1, msb + 1);
        if msb > 1023 {
            return Err(EE::SyntaxError);
        }
    }
    Ok(f64::from_bits(
        (((msb + 1023) as u64) << 52) | (mant & ((1u64 << 52) - 1)),
    ))
}

fn decode_lua_escape(b: &[u8], i: usize, out: &mut Vec<u8>) -> Result<usize, EE> {
    let c = *b.get(i + 1).ok_or(EE::SyntaxError)?;
    match c {
        b'a' => {
            out.push(0x07);
            Ok(2)
        }
        b'b' => {
            out.push(0x08);
            Ok(2)
        }
        b'f' => {
            out.push(0x0C);
            Ok(2)
        }
        b'n' => {
            out.push(b'\n');
            Ok(2)
        }
        b'r' => {
            out.push(b'\r');
            Ok(2)
        }
        b't' => {
            out.push(b'\t');
            Ok(2)
        }
        b'v' => {
            out.push(0x0B);
            Ok(2)
        }
        b'\\' | b'"' | b'\'' => {
            out.push(c);
            Ok(2)
        }
        b'\n' | b'\r' => {
            out.push(b'\n');
            Ok(2 + usize::from(
                b.get(i + 2)
                    .is_some_and(|&x| matches!(x, b'\n' | b'\r') && x != c),
            ))
        }
        b'z' => Ok(2 + b[i + 2..].iter().take_while(|&&x| is_lua_ws(x)).count()),
        b'x' => {
            let (hi, lo) = (
                hex_val(*b.get(i + 2).ok_or(EE::SyntaxError)?).ok_or(EE::SyntaxError)?,
                hex_val(*b.get(i + 3).ok_or(EE::SyntaxError)?).ok_or(EE::SyntaxError)?,
            );
            out.push((hi << 4) | lo);
            Ok(4)
        }
        b'u' if b.get(i + 2) == Some(&b'{') => {
            let (mut p, mut cp) = (i + 3, 0u32);
            while p < b.len() && b[p] != b'}' {
                let nib = u32::from(hex_val(b[p]).ok_or(EE::SyntaxError)?);
                if cp > 0x10_FFFF {
                    return Err(EE::SyntaxError);
                }
                (cp, p) = ((cp << 4) | nib, p + 1);
            }
            if p >= b.len() || p == i + 3 {
                return Err(EE::SyntaxError);
            }
            let mut cbuf = [0u8; 4];
            out.extend_from_slice(
                char::from_u32(cp)
                    .ok_or(EE::SyntaxError)?
                    .encode_utf8(&mut cbuf)
                    .as_bytes(),
            );
            Ok(p + 1 - i)
        }
        b'0'..=b'9' => {
            let (mut val, mut p) = (u32::from(c - b'0'), i + 2);
            while p < (i + 4).min(b.len()) && b[p].is_ascii_digit() {
                (val, p) = (val * 10 + u32::from(b[p] - b'0'), p + 1);
            }
            if val > 255 {
                return Err(EE::SyntaxError);
            }
            out.push(val as u8);
            Ok(p - i)
        }
        _ => Err(EE::SyntaxError),
    }
}

/// Decodes a raw Lua string literal (`"..."`, `'...'`, or `[=[...]=]`) into UTF-8 bytes.
pub fn decode_lua_string(raw: &[u8], flags: u8) -> Result<Cow<'_, [u8]>, EE> {
    if (flags & FLAG_LONG_STR) != 0 {
        let (eq, olen) = match_long_open(raw, 0).ok_or(EE::SyntaxError)?;
        if raw.len() < olen + eq + 2 {
            return Err(EE::SyntaxError);
        }
        let mut inner = &raw[olen..raw.len() - eq - 2];
        if inner.starts_with(b"\r\n") || inner.starts_with(b"\n\r") {
            inner = &inner[2..];
        } else if matches!(inner.first(), Some(b'\n' | b'\r')) {
            inner = &inner[1..];
        }
        if !inner.contains(&b'\r') {
            return Ok(Cow::Borrowed(inner));
        }
        let (mut out, mut i) = (Vec::with_capacity(inner.len()), 0);
        while i < inner.len() {
            let pair = matches!(inner[i], b'\r' | b'\n')
                && inner
                    .get(i + 1)
                    .is_some_and(|&x| matches!(x, b'\r' | b'\n') && x != inner[i]);
            out.push(if pair || inner[i] == b'\r' {
                b'\n'
            } else {
                inner[i]
            });
            i += 1 + usize::from(pair);
        }
        return Ok(Cow::Owned(out));
    }
    let q = *raw.first().ok_or(EE::SyntaxError)?;
    let inner = (matches!(q, b'"' | b'\'') && raw.len() >= 2 && raw[raw.len() - 1] == q)
        .then(|| &raw[1..raw.len() - 1])
        .ok_or(EE::SyntaxError)?;
    if !inner.contains(&b'\\') {
        return Ok(Cow::Borrowed(inner));
    }
    let (mut out, mut i) = (Vec::with_capacity(inner.len()), 0);
    while i < inner.len() {
        if inner[i] == b'\\' {
            i += decode_lua_escape(inner, i, &mut out)?;
        } else {
            out.push(inner[i]);
            i += 1;
        }
    }
    core::str::from_utf8(&out).map_err(|_| EE::SyntaxError)?;
    Ok(Cow::Owned(out))
}

struct LTok {
    tk: TK,
    flags: u8,
    start: usize,
    end: usize,
    lead: Vec<Tp>,
    trail: Vec<Tp>,
}

fn scan_ws_comments(b: &[u8], mut i: usize, out: &mut Vec<Tp>) -> Result<usize, EE> {
    while i < b.len() {
        match b[i] {
            b' ' | b'\t' => {
                let (s, k) = (i, if b[i] == b'\t' { TrK::Tab } else { TrK::Space });
                while i < b.len() && b[i] == b[s] {
                    i += 1;
                }
                Tp::push_split(out, k, false, s, i - s)?;
            }
            0x0B | 0x0C => {
                out.push(Tp::new(TrK::Other, false, i, 1)?);
                i += 1;
            }
            b'\n' | b'\r' => {
                let l = eol_len(b, i);
                out.push(Tp::new(TrK::Newline, false, i, l)?);
                i += l;
            }
            b'-' if b.get(i + 1) == Some(&b'-') => {
                let s = i;
                i += 2;
                if let Some((eq, olen)) = match_long_open(b, i) {
                    i = find_long_close(b, i + olen, eq).ok_or(EE::SyntaxError)? + eq + 2;
                    Tp::push_split(out, TrK::BlockComment, false, s, i - s)?;
                } else {
                    i += b[i..]
                        .iter()
                        .take_while(|&&c| !matches!(c, b'\n' | b'\r'))
                        .count();
                    Tp::push_split(out, TrK::LineComment, false, s, i - s)?;
                }
            }
            _ => break,
        }
    }
    Ok(i)
}

fn scan_number_end(b: &[u8], start: usize) -> Result<usize, EE> {
    let mut p = start + usize::from(matches!(b.get(start), Some(b'+' | b'-')));
    if p >= b.len() {
        return Err(EE::SyntaxError);
    }
    if b[p..].starts_with(b"math.huge") && !b.get(p + 9).is_some_and(|&c| is_ident_cont(c)) {
        return Ok(p + 9);
    }
    let hex = b[p] == b'0' && matches!(b.get(p + 1), Some(b'x' | b'X'));
    p += usize::from(hex) * 2;
    let digs = |q: usize, h: bool| {
        q + b[q..]
            .iter()
            .take_while(|&&c| {
                if h {
                    hex_val(c).is_some()
                } else {
                    c.is_ascii_digit()
                }
            })
            .count()
    };
    let (is, np) = (p, digs(p, hex));
    p = np;
    let (id, mut fd) = (p - is, 0);
    if b.get(p) == Some(&b'.') {
        let fs = p + 1;
        p = digs(fs, hex);
        fd = p - fs;
    }
    if id == 0 && fd == 0 {
        return Err(EE::SyntaxError);
    }
    if b.get(p).is_some_and(|&c| {
        if hex {
            matches!(c, b'p' | b'P')
        } else {
            matches!(c, b'e' | b'E')
        }
    }) {
        let es = p + 1 + usize::from(matches!(b.get(p + 1), Some(b'+' | b'-')));
        p = digs(es, false);
        if p == es {
            return Err(EE::SyntaxError);
        }
    }
    if b.get(p).is_some_and(|&c| is_ident_cont(c)) {
        return Err(EE::SyntaxError);
    }
    if !hex {
        let q = p + b[p..]
            .iter()
            .take_while(|&&c| matches!(c, b' ' | b'\t'))
            .count();
        if b.get(q) == Some(&b'/') {
            let r = q
                + 1
                + b[q + 1..]
                    .iter()
                    .take_while(|&&c| matches!(c, b' ' | b'\t'))
                    .count();
            if b.get(r) == Some(&b'0') {
                let end = r + 1 + usize::from(b.get(r + 1..r + 3) == Some(b".0")) * 2;
                if !b.get(end).is_some_and(|&c| is_ident_cont(c))
                    && parse_lua_number(&b[start..end]).is_ok()
                {
                    return Ok(end);
                }
            }
        }
    }
    Ok(p)
}

fn lex_lua(b: &[u8]) -> Result<Vec<LTok>, (EE, usize)> {
    let mut err_pos = 0usize;
    lex_lua_inner(b, &mut err_pos).map_err(|e| (e, err_pos))
}

fn lex_lua_inner(b: &[u8], err_pos: &mut usize) -> Result<Vec<LTok>, EE> {
    let (n, mut pos, mut pending, mut toks) = (b.len(), 0usize, Vec::new(), Vec::<LTok>::new());
    if b.starts_with(&[0xEF, 0xBB, 0xBF]) {
        pending.push(Tp::new(TrK::Other, false, 0, 3)?);
        pos = 3;
    }
    if b[pos..].starts_with(b"#!") {
        let s = pos;
        pos += b[pos..]
            .iter()
            .take_while(|&&c| !matches!(c, b'\n' | b'\r'))
            .count();
        Tp::push_split(&mut pending, TrK::Directive, false, s, pos - s)?;
        if pos < n {
            let l = eol_len(b, pos);
            pending.push(Tp::new(TrK::Newline, false, pos, l)?);
            pos += l;
        }
    }
    loop {
        pos = scan_ws_comments(b, pos, &mut pending)?;
        if let Some(prev) = toks.last_mut() {
            let split = if let Some(nl) = pending.iter().position(|p| p.kind() == TrK::Newline) {
                nl + 1
            } else if pos >= n {
                pending.len()
            } else if prev.tk == TK::PUNCT && matches!(b[prev.start], b'=' | b',' | b';') {
                pending
                    .iter()
                    .take_while(|p| p.kind().is_horizontal_ws())
                    .count()
            } else {
                0
            };
            prev.trail.extend_from_slice(&pending[..split]);
            pending.drain(..split);
        }
        if pos >= n {
            toks.push(LTok {
                tk: TK::EOF,
                flags: 0,
                start: n,
                end: n,
                lead: pending,
                trail: Vec::new(),
            });
            return Ok(toks);
        }
        let (start, ch) = (pos, b[pos]);
        *err_pos = start;
        let (tk, flags, end) = match ch {
            b'{' | b'}' | b']' | b',' | b';' => (TK::PUNCT, 0, pos + 1),
            b'=' if b.get(pos + 1) != Some(&b'=') => (TK::PUNCT, 0, pos + 1),
            b'[' => match match_long_open(b, pos) {
                Some((eq, olen)) => (
                    TK::STRING,
                    FLAG_LONG_STR,
                    find_long_close(b, pos + olen, eq).ok_or(EE::SyntaxError)? + eq + 2,
                ),
                None => (TK::PUNCT, 0, pos + 1),
            },
            b'"' | b'\'' => {
                let (mut p, mut tmp) = (pos + 1, Vec::new());
                while p < n && b[p] != ch {
                    if matches!(b[p], b'\n' | b'\r') {
                        return Err(EE::SyntaxError);
                    }
                    p += if b[p] == b'\\' {
                        decode_lua_escape(b, p, &mut tmp)?
                    } else {
                        1
                    };
                }
                if p >= n {
                    return Err(EE::SyntaxError);
                }
                let fl = if ch == b'"' {
                    TF::DOUBLE_QUOTED
                } else {
                    TF::SINGLE_QUOTED
                };
                let _ = decode_lua_string(&b[pos..p + 1], fl)?;
                (TK::STRING, fl, p + 1)
            }
            b'0'..=b'9' | b'+' | b'-' | b'.' => {
                let e = scan_number_end(b, pos)?;
                let _ = parse_lua_number(&b[pos..e])?;
                (TK::NUMBER, 0, e)
            }
            c if is_ident_start(c) => {
                if b[pos..].starts_with(b"math.huge")
                    && !b.get(pos + 9).is_some_and(|&x| is_ident_cont(x))
                {
                    (TK::NUMBER, 0, pos + 9)
                } else {
                    let p = pos
                        + 1
                        + b[pos + 1..]
                            .iter()
                            .take_while(|&&x| is_ident_cont(x))
                            .count();
                    let tk = match &b[pos..p] {
                        b"true" | b"false" => TK::BOOL,
                        b"nil" => TK::NULL,
                        _ => TK::IDENT,
                    };
                    (tk, 0, p)
                }
            }
            _ => return Err(EE::SyntaxError),
        };
        toks.push(LTok {
            tk,
            flags,
            start,
            end,
            lead: core::mem::take(&mut pending),
            trail: Vec::new(),
        });
        pos = end;
    }
}

/// Parses `src` into a lossless Lua [`CstTree`] with default options.
pub fn parse_lua_cst(src: SourceBuf) -> Result<CstTree, EE> {
    parse_lua_cst_with_options(src, LuaOptions::default())
}

const FLAG_HAS_ESC: u8 = 1 << 7;
#[derive(Clone, Copy)]
struct STok {
    tk: TK,
    flags: u8,
    start: usize,
    end: usize,
}

struct LuaStreamLexer<'a> {
    b: &'a [u8],
    pos: usize,
    cur: STok,
    peek: Option<STok>,
    tmp: Vec<u8>,
}

impl<'a> LuaStreamLexer<'a> {
    fn new(b: &'a [u8]) -> Result<Self, (EE, usize)> {
        let mut pos = usize::from(b.starts_with(&[0xEF, 0xBB, 0xBF])) * 3;
        if b[pos..].starts_with(b"#!") {
            pos = memchr::memchr2(b'\n', b'\r', &b[pos..]).map_or(b.len(), |r| pos + r);
            if pos < b.len() {
                pos += eol_len(b, pos);
            }
        }
        let mut lex = Self {
            b,
            pos,
            cur: STok {
                tk: TK::EOF,
                flags: 0,
                start: b.len(),
                end: b.len(),
            },
            peek: None,
            tmp: Vec::new(),
        };
        lex.cur = lex.scan_one()?;
        Ok(lex)
    }
    #[inline]
    fn word(&self, t: STok) -> &'a [u8] {
        &self.b[t.start..t.end]
    }
    #[inline]
    fn is_p(&self, t: STok, ch: u8) -> bool {
        t.tk == TK::PUNCT && self.b[t.start] == ch
    }
    #[inline]
    fn peek_tok(&mut self) -> Result<STok, (EE, usize)> {
        if let Some(p) = self.peek {
            return Ok(p);
        }
        let p = self.scan_one()?;
        self.peek = Some(p);
        Ok(p)
    }
    #[inline]
    fn bump(&mut self) -> Result<STok, (EE, usize)> {
        let prev = self.cur;
        self.cur = match self.peek.take() {
            Some(p) => p,
            None => self.scan_one()?,
        };
        Ok(prev)
    }
    fn skip_ws_comments(&mut self) -> Result<(), (EE, usize)> {
        let (b, n) = (self.b, self.b.len());
        while self.pos < n {
            if is_lua_ws(b[self.pos]) {
                self.pos += 1;
            } else if b[self.pos..].starts_with(b"--") {
                let s = self.pos;
                self.pos += 2;
                if let Some((eq, olen)) = match_long_open(b, self.pos) {
                    self.pos = find_long_close(b, self.pos + olen, eq)
                        .ok_or((EE::SyntaxError, s))?
                        + eq
                        + 2;
                } else {
                    self.pos =
                        memchr::memchr2(b'\n', b'\r', &b[self.pos..]).map_or(n, |r| self.pos + r);
                }
            } else {
                break;
            }
        }
        Ok(())
    }
    fn scan_one(&mut self) -> Result<STok, (EE, usize)> {
        self.skip_ws_comments()?;
        let (b, n, start) = (self.b, self.b.len(), self.pos);
        if start >= n {
            return Ok(STok {
                tk: TK::EOF,
                flags: 0,
                start: n,
                end: n,
            });
        }
        let ch = b[start];
        let (tk, flags, end) = match ch {
            b'{' | b'}' | b']' | b',' | b';' => (TK::PUNCT, 0, start + 1),
            b'=' if b.get(start + 1) != Some(&b'=') => (TK::PUNCT, 0, start + 1),
            b'[' => match match_long_open(b, start) {
                Some((eq, olen)) => (
                    TK::STRING,
                    FLAG_LONG_STR,
                    find_long_close(b, start + olen, eq).ok_or((EE::SyntaxError, start))? + eq + 2,
                ),
                None => (TK::PUNCT, 0, start + 1),
            },
            b'"' | b'\'' => {
                let (mut p, mut has_esc) = (start + 1, false);
                while p < n {
                    let Some(rel) = memchr::memchr2(ch, b'\\', &b[p..]) else {
                        return Err((EE::SyntaxError, start));
                    };
                    if memchr::memchr2(b'\n', b'\r', &b[p..p + rel]).is_some() {
                        return Err((EE::SyntaxError, start));
                    }
                    p += rel;
                    if b[p] == ch {
                        break;
                    }
                    has_esc = true;
                    self.tmp.clear();
                    p += decode_lua_escape(b, p, &mut self.tmp).map_err(|e| (e, start))?;
                }
                if p >= n || b[p] != ch {
                    return Err((EE::SyntaxError, start));
                }
                let fl = if ch == b'"' {
                    TF::DOUBLE_QUOTED
                } else {
                    TF::SINGLE_QUOTED
                } | if has_esc { FLAG_HAS_ESC } else { 0 };
                (TK::STRING, fl, p + 1)
            }
            b'0'..=b'9' | b'+' | b'-' | b'.' => (
                TK::NUMBER,
                0,
                scan_number_end(b, start).map_err(|e| (e, start))?,
            ),
            c if is_ident_start(c) => {
                if b[start..].starts_with(b"math.huge")
                    && !b.get(start + 9).is_some_and(|&x| is_ident_cont(x))
                {
                    (TK::NUMBER, 0, start + 9)
                } else {
                    let mut p = start + 1;
                    while p < n && is_ident_cont(b[p]) {
                        p += 1;
                    }
                    let tk = match &b[start..p] {
                        b"true" | b"false" => TK::BOOL,
                        b"nil" => TK::NULL,
                        _ => TK::IDENT,
                    };
                    (tk, 0, p)
                }
            }
            _ => return Err((EE::SyntaxError, start)),
        };
        self.pos = end;
        Ok(STok {
            tk,
            flags,
            start,
            end,
        })
    }
}

/// Fast-path zero-CST Lua validator (`return { ... }`, `{ ... }`, or top-level assignments).
pub(crate) fn validate_lua_fast_offset(
    src: &[u8],
    opts: LuaOptions,
) -> Option<Result<(), (EE, usize)>> {
    parse_lua_stream_fast(src, opts, &mut ValidateSink).map(|r| r.map(|_| ()))
}

/// Fast-path single-pass zero-CST Lua [`TreeTape`] parser; returns `None` on aliases, mixed
/// tables, or duplicate keys to fall back seamlessly to the CST projector.
pub(crate) fn parse_lua_tape_fast_offset<'a>(
    src: &'a [u8],
    opts: LuaOptions,
) -> Option<Result<TreeTape<'a>, (EE, usize)>> {
    let mut sink = if opts.max_nodes > 0 {
        TapeSink::with_max_nodes(src, opts.max_nodes.saturating_mul(2).max(16))
    } else {
        TapeSink::new(src)
    };
    let res = parse_lua_stream_fast(src, opts, &mut sink)?;
    Some(res.and_then(|rc| {
        sink.finish(rc as u64)
            .map_err(|_| (EE::Limit(CstLimitError::NodeLimitExceeded), src.len()))
    }))
}

fn parse_lua_stream_fast<S: DemandSink>(
    src: &[u8],
    opts: LuaOptions,
    sink: &mut S,
) -> Option<Result<usize, (EE, usize)>> {
    if !crate::kern::utf8::validate_utf8(src) {
        return Some(Err((
            EE::Limit(CstLimitError::InvalidUtf8),
            core::str::from_utf8(src).map_or_else(|e| e.valid_up_to(), |_| 0),
        )));
    }
    let mut regs = sink.init_regs();
    let res = parse_lua_stream_inner(src, opts, sink, &mut regs);
    sink.finish_regs(regs);
    res
}

fn parse_lua_stream_inner<S: DemandSink>(
    src: &[u8],
    opts: LuaOptions,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Option<Result<usize, (EE, usize)>> {
    let mut lex = match LuaStreamLexer::new(src) {
        Ok(l) => l,
        Err(e) => return Some(Err(e)),
    };
    macro_rules! tri {
        ($e:expr) => {
            match $e {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            }
        };
    }
    macro_rules! emit {
        ($pos:expr, $call:expr) => {
            if !S::IS_NOOP {
                let (nr, act) = $call;
                *regs = nr;
                if act == SinkAction::Abort {
                    return Some(Err((EE::Limit(CstLimitError::NodeLimitExceeded), $pos)));
                }
            }
        };
    }
    let (mut used, mut depth) = (0usize, 0usize);
    macro_rules! bump {
        ($pos:expr) => {
            if opts.max_nodes != 0 {
                used += 1;
                if used > opts.max_nodes {
                    return Some(Err((EE::Limit(CstLimitError::NodeLimitExceeded), $pos)));
                }
            }
        };
    }
    if lex.cur.tk == TK::EOF {
        emit!(0, sink.on_open(*regs, 0, NK::Object, NR::Value));
        emit!(0, sink.on_close(*regs, 0, NK::Object));
        return Some(Ok(0));
    }
    if lex.is_p(lex.cur, b';') || (lex.cur.tk == TK::IDENT && lex.word(lex.cur) == b"local") {
        return None;
    }

    enum LFrame {
        TopAssigns {
            kb: usize,
            idx: AdaptiveNameIndex,
        },
        Obj {
            kb: usize,
            idx: AdaptiveNameIndex,
            sep: bool,
        },
        Arr {
            sep: bool,
        },
    }
    let (mut frames, mut keys, mut kbuf, mut want_val) = (
        Vec::<LFrame>::with_capacity(16),
        Vec::<Cow<'_, [u8]>>::new(),
        Vec::new(),
        false,
    );
    if lex.cur.tk == TK::IDENT && lex.word(lex.cur) == b"return" {
        tri!(lex.bump());
        want_val = true;
    } else if lex.is_p(lex.cur, b'{') {
        want_val = true;
    } else if lex.cur.tk == TK::IDENT && !is_lua_keyword(lex.word(lex.cur)) {
        depth = 1;
        if opts.max_depth != 0 && depth > opts.max_depth {
            return Some(Err((
                EE::Limit(CstLimitError::DepthExceeded),
                lex.cur.start,
            )));
        }
        emit!(0, sink.on_open(*regs, 0, NK::Object, NR::Value));
        frames.push(LFrame::TopAssigns {
            kb: 0,
            idx: AdaptiveNameIndex::default(),
        });
    } else {
        return Some(Err((EE::SyntaxError, lex.cur.start)));
    }

    loop {
        if want_val {
            want_val = false;
            let t = lex.cur;
            bump!(t.start);
            if lex.is_p(t, b'{') {
                depth += 1;
                if opts.max_depth != 0 && depth > opts.max_depth {
                    return Some(Err((EE::Limit(CstLimitError::DepthExceeded), t.start)));
                }
                tri!(lex.bump());
                if lex.is_p(lex.cur, b'}') {
                    emit!(
                        t.start,
                        sink.on_open(*regs, t.start as u64, NK::Object, NR::Value)
                    );
                    emit!(
                        lex.cur.start,
                        sink.on_close(*regs, lex.cur.start as u64, NK::Object)
                    );
                    tri!(lex.bump());
                    depth -= 1;
                    continue;
                }
                let keyed = lex.is_p(lex.cur, b'[')
                    || (lex.cur.tk == TK::IDENT && !is_lua_keyword(lex.word(lex.cur)) && {
                        let pk = tri!(lex.peek_tok());
                        lex.is_p(pk, b'=')
                    });
                if keyed {
                    emit!(
                        t.start,
                        sink.on_open(*regs, t.start as u64, NK::Object, NR::Value)
                    );
                    frames.push(LFrame::Obj {
                        kb: keys.len(),
                        idx: AdaptiveNameIndex::default(),
                        sep: false,
                    });
                } else {
                    emit!(
                        t.start,
                        sink.on_open(*regs, t.start as u64, NK::Array, NR::Value)
                    );
                    frames.push(LFrame::Arr { sep: false });
                }
                continue;
            }
            match t.tk {
                TK::NULL => emit!(
                    t.start,
                    sink.on_scalar(*regs, t.start as u64, 0, NK::Null, NR::Value, 0)
                ),
                TK::BOOL => emit!(
                    t.start,
                    sink.on_scalar(
                        *regs,
                        t.start as u64,
                        0,
                        if lex.word(t) == b"true" {
                            NK::True
                        } else {
                            NK::False
                        },
                        NR::Value,
                        0
                    )
                ),
                TK::NUMBER => match tri!(parse_lua_number(lex.word(t)).map_err(|e| (e, t.start))) {
                    LuaNumber::Int(v) => emit!(
                        t.start,
                        sink.on_typed_scalar(*regs, v as u64, 0, NK::Int, NR::Value, 0)
                    ),
                    LuaNumber::Uint(v) => emit!(
                        t.start,
                        sink.on_typed_scalar(*regs, v, 0, NK::Uint, NR::Value, 0)
                    ),
                    LuaNumber::Float(f) => emit!(
                        t.start,
                        sink.on_typed_scalar(*regs, f.to_bits(), 0, NK::Float, NR::Value, 0)
                    ),
                },
                TK::STRING => {
                    if (t.flags & (FLAG_LONG_STR | FLAG_HAS_ESC)) == 0 {
                        let (lo, hi) = (t.start + 1, t.end - 1);
                        if hi - lo > MAX_SCALAR_LEN {
                            return Some(Err((
                                EE::Limit(CstLimitError::NodeLimitExceeded),
                                t.start,
                            )));
                        }
                        if !S::IS_NOOP {
                            let fl = if src[lo..hi].is_ascii() {
                                node_flags::PURE_ASCII
                            } else {
                                0
                            };
                            emit!(
                                t.start,
                                sink.on_scalar(
                                    *regs,
                                    lo as u64,
                                    (hi - lo) as u32,
                                    NK::String,
                                    NR::Value,
                                    fl
                                )
                            );
                        }
                    } else {
                        let dec = tri!(
                            decode_lua_string(lex.word(t), t.flags & !FLAG_HAS_ESC)
                                .map_err(|e| (e, t.start))
                        );
                        if dec.len() > MAX_SCALAR_LEN {
                            return Some(Err((
                                EE::Limit(CstLimitError::NodeLimitExceeded),
                                t.start,
                            )));
                        }
                        if !S::IS_NOOP {
                            let fl = if dec.is_ascii() {
                                node_flags::PURE_ASCII
                            } else {
                                0
                            };
                            emit!(
                                t.start,
                                sink.on_scalar_bytes(*regs, &dec, NK::String, NR::Value, fl)
                            );
                        }
                    }
                }
                TK::IDENT if !is_lua_keyword(lex.word(t)) => return None,
                _ => return Some(Err((EE::SyntaxError, t.start))),
            }
            tri!(lex.bump());
            continue;
        }
        let Some(top) = frames.last_mut() else {
            while lex.is_p(lex.cur, b';') {
                tri!(lex.bump());
            }
            return Some(if lex.cur.tk == TK::EOF {
                Ok(src.len())
            } else {
                Err((EE::SyntaxError, lex.cur.start))
            });
        };
        match top {
            LFrame::TopAssigns { kb, idx } => {
                while lex.is_p(lex.cur, b';') {
                    tri!(lex.bump());
                }
                if lex.cur.tk == TK::EOF {
                    keys.truncate(*kb);
                    frames.pop();
                    emit!(
                        src.len(),
                        sink.on_close(*regs, src.len() as u64, NK::Object)
                    );
                    return Some(Ok(src.len()));
                }
                if lex.cur.tk == TK::IDENT && matches!(lex.word(lex.cur), b"return" | b"local") {
                    return None;
                }
                if lex.cur.tk != TK::IDENT || is_lua_keyword(lex.word(lex.cur)) {
                    return Some(Err((EE::SyntaxError, lex.cur.start)));
                }
                let kt = lex.cur;
                if kt.end - kt.start > MAX_SCALAR_LEN {
                    return Some(Err((EE::Limit(CstLimitError::NodeLimitExceeded), kt.start)));
                }
                bump!(kt.start);
                tri!(lex.bump());
                if !lex.is_p(lex.cur, b'=') {
                    return Some(Err((EE::SyntaxError, lex.cur.start)));
                }
                tri!(lex.bump());
                if !S::IS_NOOP {
                    let kw = lex.word(kt);
                    if idx
                        .find_from(*kb, keys.len(), kw, |i| keys[i].as_ref())
                        .is_some()
                    {
                        return None;
                    }
                    keys.push(Cow::Borrowed(kw));
                    idx.record_from(*kb, keys.len(), |i| keys[i].as_ref());
                    let fl = if kw.is_ascii() {
                        node_flags::PURE_ASCII
                    } else {
                        0
                    };
                    emit!(
                        kt.start,
                        sink.on_scalar(
                            *regs,
                            kt.start as u64,
                            (kt.end - kt.start) as u32,
                            NK::String,
                            NR::Key,
                            fl
                        )
                    );
                }
                want_val = true;
            }
            LFrame::Obj { kb, idx, sep } => {
                if *sep {
                    if lex.is_p(lex.cur, b',') || lex.is_p(lex.cur, b';') {
                        tri!(lex.bump());
                        *sep = false;
                    } else if !lex.is_p(lex.cur, b'}') {
                        return Some(Err((EE::SyntaxError, lex.cur.start)));
                    }
                }
                if lex.is_p(lex.cur, b'}') {
                    let (cp, kbv) = (lex.cur.start, *kb);
                    tri!(lex.bump());
                    keys.truncate(kbv);
                    frames.pop();
                    depth -= 1;
                    emit!(cp, sink.on_close(*regs, cp as u64, NK::Object));
                    continue;
                }
                bump!(lex.cur.start);
                if lex.is_p(lex.cur, b'[') {
                    tri!(lex.bump());
                    let kt = lex.cur;
                    if !matches!(kt.tk, TK::STRING | TK::NUMBER | TK::BOOL) {
                        return Some(Err((EE::SyntaxError, kt.start)));
                    }
                    tri!(lex.bump());
                    if !lex.is_p(lex.cur, b']') {
                        return Some(Err((EE::SyntaxError, lex.cur.start)));
                    }
                    tri!(lex.bump());
                    if !lex.is_p(lex.cur, b'=') {
                        return Some(Err((EE::SyntaxError, lex.cur.start)));
                    }
                    tri!(lex.bump());
                    let kcow: Cow<'_, [u8]> = match kt.tk {
                        TK::BOOL => Cow::Borrowed(lex.word(kt)),
                        TK::STRING if (kt.flags & (FLAG_LONG_STR | FLAG_HAS_ESC)) == 0 => {
                            Cow::Borrowed(&src[kt.start + 1..kt.end - 1])
                        }
                        TK::STRING => tri!(
                            decode_lua_string(lex.word(kt), kt.flags & !FLAG_HAS_ESC)
                                .map_err(|e| (e, kt.start))
                        ),
                        TK::NUMBER => {
                            kbuf.clear();
                            match tri!(parse_lua_number(lex.word(kt)).map_err(|e| (e, kt.start))) {
                                LuaNumber::Int(v) => write_i64_bytes(v, &mut kbuf),
                                LuaNumber::Uint(v) => write_u64_bytes(v, &mut kbuf),
                                LuaNumber::Float(f) if f.is_finite() => {
                                    write_f64_json_bytes(f, &mut kbuf)
                                }
                                _ => return Some(Err((EE::SyntaxError, kt.start))),
                            }
                            Cow::Owned(kbuf.clone())
                        }
                        _ => unreachable!(),
                    };
                    if kcow.len() > MAX_SCALAR_LEN {
                        return Some(Err((EE::Limit(CstLimitError::NodeLimitExceeded), kt.start)));
                    }
                    if !S::IS_NOOP {
                        if idx
                            .find_from(*kb, keys.len(), &kcow, |i| keys[i].as_ref())
                            .is_some()
                        {
                            return None;
                        }
                        let fl = if kcow.is_ascii() {
                            node_flags::PURE_ASCII
                        } else {
                            0
                        };
                        if kt.tk == TK::STRING && (kt.flags & (FLAG_LONG_STR | FLAG_HAS_ESC)) == 0 {
                            emit!(
                                kt.start,
                                sink.on_scalar(
                                    *regs,
                                    (kt.start + 1) as u64,
                                    (kt.end - kt.start - 2) as u32,
                                    NK::String,
                                    NR::Key,
                                    fl
                                )
                            );
                        } else {
                            emit!(
                                kt.start,
                                sink.on_scalar_bytes(*regs, &kcow, NK::String, NR::Key, fl)
                            );
                        }
                        keys.push(kcow);
                        idx.record_from(*kb, keys.len(), |i| keys[i].as_ref());
                    }
                } else if lex.cur.tk == TK::IDENT
                    && !is_lua_keyword(lex.word(lex.cur))
                    && lex.peek_tok().is_ok_and(|pk| lex.is_p(pk, b'='))
                {
                    let kt = lex.cur;
                    if kt.end - kt.start > MAX_SCALAR_LEN {
                        return Some(Err((EE::Limit(CstLimitError::NodeLimitExceeded), kt.start)));
                    }
                    tri!(lex.bump());
                    tri!(lex.bump());
                    if !S::IS_NOOP {
                        let kw = lex.word(kt);
                        if idx
                            .find_from(*kb, keys.len(), kw, |i| keys[i].as_ref())
                            .is_some()
                        {
                            return None;
                        }
                        keys.push(Cow::Borrowed(kw));
                        idx.record_from(*kb, keys.len(), |i| keys[i].as_ref());
                        let fl = if kw.is_ascii() {
                            node_flags::PURE_ASCII
                        } else {
                            0
                        };
                        emit!(
                            kt.start,
                            sink.on_scalar(
                                *regs,
                                kt.start as u64,
                                (kt.end - kt.start) as u32,
                                NK::String,
                                NR::Key,
                                fl
                            )
                        );
                    }
                } else {
                    return None;
                }
                *sep = true;
                want_val = true;
            }
            LFrame::Arr { sep } => {
                if *sep {
                    if lex.is_p(lex.cur, b',') || lex.is_p(lex.cur, b';') {
                        tri!(lex.bump());
                        *sep = false;
                    } else if !lex.is_p(lex.cur, b'}') {
                        return Some(Err((EE::SyntaxError, lex.cur.start)));
                    }
                }
                if lex.is_p(lex.cur, b'}') {
                    let cp = lex.cur.start;
                    tri!(lex.bump());
                    frames.pop();
                    depth -= 1;
                    emit!(cp, sink.on_close(*regs, cp as u64, NK::Array));
                    continue;
                }
                if lex.is_p(lex.cur, b'[')
                    || (lex.cur.tk == TK::IDENT
                        && !is_lua_keyword(lex.word(lex.cur))
                        && lex.peek_tok().is_ok_and(|pk| lex.is_p(pk, b'=')))
                {
                    return None;
                }
                bump!(lex.cur.start);
                *sep = true;
                want_val = true;
            }
        }
    }
}

/// Strictly iterative lossless Lua 5.4 data-table CST parser with depth & node budgets.
pub fn parse_lua_cst_with_options(src: SourceBuf, opts: LuaOptions) -> Result<CstTree, EE> {
    parse_lua_cst_with_options_offset(src, opts).map_err(|(e, _)| e)
}

pub(crate) fn parse_lua_cst_with_options_offset(
    src: SourceBuf,
    opts: LuaOptions,
) -> Result<CstTree, (EE, usize)> {
    let raw = src.as_bytes().to_vec();
    let (b, toks) = (raw.as_slice(), lex_lua(raw.as_slice())?);
    let mut err_ti = 0usize;
    parse_lua_tokens(src, b, &toks, &mut err_ti, opts).map_err(|e| {
        let off = toks.get(err_ti).map_or(b.len(), |t| t.start);
        (e, off)
    })
}

fn parse_lua_tokens(
    src: SourceBuf,
    b: &[u8],
    toks: &[LTok],
    err_ti: &mut usize,
    opts: LuaOptions,
) -> Result<CstTree, EE> {
    let mut builder = CstBuilder::new(FormatId::Lua, src);
    builder.start_node(SK::ROOT, 0, 0)?;
    let (mut ti, mut used, mut depth) = (0usize, 0usize, 0usize);
    let mut body = || -> Result<(), EE> {
        let (mut bound, mut pending_bind): (BTreeSet<&[u8]>, Option<&[u8]>) =
            (BTreeSet::new(), None);
        let is_p = |idx: usize, ch: u8| {
            toks.get(idx)
                .is_some_and(|t| t.tk == TK::PUNCT && b[t.start] == ch)
        };
        macro_rules! fail {
            ($e:expr) => {{
                *err_ti = ti;
                return Err($e);
            }};
        }
        macro_rules! emit {
            ($tk:expr) => {{
                *err_ti = ti;
                push_ltok(&mut builder, &toks[ti], $tk)?;
                ti += 1;
            }};
            () => {{
                let tk = toks[ti].tk;
                emit!(tk);
            }};
        }
        macro_rules! bump {
            () => {{
                if opts.max_nodes != 0 {
                    used += 1;
                    if used > opts.max_nodes {
                        fail!(EE::Limit(CstLimitError::NodeLimitExceeded));
                    }
                }
            }};
        }
        macro_rules! word {
            () => {
                &b[toks[ti].start..toks[ti].end]
            };
        }

        if toks[ti].tk == TK::EOF {
            builder.start_node(SK::OBJECT, 0, 0)?;
            builder.finish_node()?;
            push_ltok(&mut builder, &toks[ti], TK::EOF)?;
            return Ok(());
        }
        let has_return = {
            let mut d = 0usize;
            toks.iter().any(|t| match t.tk {
                TK::PUNCT if b[t.start] == b'{' => {
                    d += 1;
                    false
                }
                TK::PUNCT if b[t.start] == b'}' => {
                    d = d.saturating_sub(1);
                    false
                }
                TK::IDENT if d == 0 && &b[t.start..t.end] == b"return" => true,
                _ => false,
            })
        };
        #[derive(Clone, Copy, PartialEq, Eq)]
        enum FKind {
            Table,
            TopAssigns,
            Preamble,
        }
        let (mut frames, mut want_val): (Vec<(FKind, bool, bool)>, bool) = (Vec::new(), false);
        macro_rules! next_preamble {
            () => {{
                while is_p(ti, b';') {
                    emit!(TK::PUNCT);
                }
                if toks[ti].tk == TK::IDENT && word!() == b"return" {
                    emit!(TK::DIRECTIVE);
                    want_val = true;
                } else {
                    builder.start_node(SK::ENTRY, 0, 0)?;
                    if toks[ti].tk == TK::IDENT && word!() == b"local" {
                        emit!(TK::DIRECTIVE);
                    }
                    if toks[ti].tk != TK::IDENT || is_lua_keyword(word!()) {
                        fail!(EE::SyntaxError);
                    }
                    pending_bind = Some(word!());
                    emit!(TK::IDENT);
                    if !is_p(ti, b'=') {
                        fail!(EE::SyntaxError);
                    }
                    emit!(TK::PUNCT);
                    frames.push((FKind::Preamble, false, true));
                    want_val = true;
                }
            }};
        }
        if has_return {
            next_preamble!();
        } else if is_p(ti, b'{') {
            want_val = true;
        } else if toks[ti].tk == TK::IDENT && !is_lua_keyword(word!()) {
            depth = 1;
            if opts.max_depth != 0 && depth > opts.max_depth {
                fail!(EE::Limit(CstLimitError::DepthExceeded));
            }
            builder.start_node(SK::OBJECT, 0, 0)?;
            frames.push((FKind::TopAssigns, false, false));
        } else {
            fail!(EE::SyntaxError);
        }

        loop {
            if want_val {
                want_val = false;
                bump!();
                if is_p(ti, b'{') {
                    depth += 1;
                    if opts.max_depth != 0 && depth > opts.max_depth {
                        fail!(EE::Limit(CstLimitError::DepthExceeded));
                    }
                    builder.start_node(SK::OBJECT, NF::FLOW, 0)?;
                    emit!(TK::PUNCT);
                    frames.push((FKind::Table, false, false));
                } else if matches!(toks[ti].tk, TK::STRING | TK::NUMBER | TK::BOOL | TK::NULL)
                    || (toks[ti].tk == TK::IDENT
                        && !is_lua_keyword(word!())
                        && bound.contains(word!()))
                {
                    builder.start_node(SK::SCALAR, 0, 0)?;
                    emit!();
                    builder.finish_node()?;
                } else {
                    fail!(EE::SyntaxError);
                }
                continue;
            }
            let Some(&mut (kind, ref mut saw, ref mut in_e)) = frames.last_mut() else {
                while is_p(ti, b';') {
                    emit!(TK::PUNCT);
                }
                if toks[ti].tk != TK::EOF {
                    fail!(EE::SyntaxError);
                }
                break;
            };
            match kind {
                FKind::Preamble => {
                    if is_p(ti, b';') {
                        emit!(TK::PUNCT);
                    }
                    builder.finish_node()?;
                    frames.pop();
                    if let Some(name) = pending_bind.take() {
                        bound.insert(name);
                    }
                    next_preamble!();
                }
                FKind::TopAssigns => {
                    if *in_e {
                        if is_p(ti, b';') {
                            emit!(TK::PUNCT);
                        }
                        builder.finish_node()?;
                        *in_e = false;
                    }
                    while is_p(ti, b';') {
                        emit!(TK::PUNCT);
                    }
                    if toks[ti].tk == TK::EOF {
                        builder.finish_node()?;
                        frames.pop();
                        break;
                    }
                    if toks[ti].tk != TK::IDENT || is_lua_keyword(word!()) {
                        fail!(EE::SyntaxError);
                    }
                    bump!();
                    builder.start_node(SK::MEMBER, 0, 0)?;
                    emit!(TK::IDENT);
                    if !is_p(ti, b'=') {
                        fail!(EE::SyntaxError);
                    }
                    emit!(TK::PUNCT);
                    (*in_e, want_val) = (true, true);
                }
                FKind::Table => {
                    if *in_e {
                        if is_p(ti, b',') || is_p(ti, b';') {
                            emit!(TK::PUNCT);
                            builder.finish_node()?;
                            (*in_e, *saw) = (false, false);
                        } else if is_p(ti, b'}') {
                            builder.finish_node()?;
                            emit!(TK::PUNCT);
                            builder.finish_node()?;
                            frames.pop();
                            depth -= 1;
                            continue;
                        } else {
                            fail!(EE::SyntaxError);
                        }
                    }
                    if is_p(ti, b'}') {
                        emit!(TK::PUNCT);
                        builder.finish_node()?;
                        frames.pop();
                        depth -= 1;
                        continue;
                    }
                    if *saw {
                        fail!(EE::SyntaxError);
                    }
                    bump!();
                    if is_p(ti, b'[') {
                        builder.start_node(SK::MEMBER, NF::FLOW, 0)?;
                        emit!(TK::PUNCT);
                        if !matches!(toks[ti].tk, TK::STRING | TK::NUMBER | TK::BOOL) {
                            fail!(EE::SyntaxError);
                        }
                        emit!();
                        if !is_p(ti, b']') {
                            fail!(EE::SyntaxError);
                        }
                        emit!(TK::PUNCT);
                        if !is_p(ti, b'=') {
                            fail!(EE::SyntaxError);
                        }
                        emit!(TK::PUNCT);
                    } else if toks[ti].tk == TK::IDENT
                        && !is_lua_keyword(word!())
                        && is_p(ti + 1, b'=')
                    {
                        builder.start_node(SK::MEMBER, NF::FLOW, 0)?;
                        emit!(TK::IDENT);
                        emit!(TK::PUNCT);
                    } else {
                        builder.start_node(SK::ITEM, NF::FLOW, 0)?;
                    }
                    (*in_e, *saw, want_val) = (true, true, true);
                }
            }
        }
        push_ltok(&mut builder, &toks[ti], TK::EOF)?;
        Ok(())
    };
    body()?;
    builder.finish_node()?;
    Ok(builder.finish()?)
}

pub(crate) fn decode_member_key_bytes<'a>(
    tree: &'a CstTree,
    mn: NodeId,
) -> Result<Cow<'a, [u8]>, EE> {
    let kt = member_key_token(tree, mn).ok_or(EE::InvalidTarget)?;
    let (tok, raw) = (
        tree.token(kt).ok_or(EE::InvalidTarget)?,
        tree.token_bytes(kt),
    );
    match tok.token_kind() {
        TK::IDENT | TK::BOOL => Ok(Cow::Borrowed(raw)),
        TK::STRING => decode_lua_string(raw, tok.flags),
        TK::NUMBER => {
            let mut buf = Vec::new();
            match parse_lua_number(raw)? {
                LuaNumber::Int(v) => write_i64_bytes(v, &mut buf),
                LuaNumber::Uint(v) => write_u64_bytes(v, &mut buf),
                LuaNumber::Float(f) if f.is_finite() => write_f64_json_bytes(f, &mut buf),
                LuaNumber::Float(_) => return Err(EE::SyntaxError),
            }
            Ok(Cow::Owned(buf))
        }
        _ => Err(EE::InvalidTarget),
    }
}

/// Projects a [`TreeTape`], optional [`TreeFacts`], and provenance map from a Lua [`CstTree`].
pub fn project_lua_tape(
    tree: &CstTree,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_lua_tape_with_options(tree, LuaOptions::default())
}

/// Strictly iterative `TreeTape`/`TreeFacts` projection from a Lua [`CstTree`] under `opts`.
pub fn project_lua_tape_with_options(
    tree: &CstTree,
    opts: LuaOptions,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    let root_val = root_value_node(tree).ok_or(EE::InvalidTarget)?;
    let mut env: Vec<(&[u8], NodeId)> = Vec::new();
    let mut env_map: BTreeMap<&[u8], Vec<usize>> = BTreeMap::new();
    for &c in tree.children_of(tree.root()) {
        if let Some(en) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::ENTRY))
            && let Some(id_tok) = tree
                .children_of(en)
                .iter()
                .find_map(|x| x.as_token().filter(|&t| tree.is_tok_kind(t, TK::IDENT)))
            && let Some(vn) = entry_val_node(tree, en)
        {
            let name = tree.token_bytes(id_tok);
            let idx = env.len();
            env.push((name, vn));
            env_map.entry(name).or_default().push(idx);
        }
    }
    let mut p = CstTapeProjector::new(tree, tree.nodes().len());
    for &c in tree.children_of(tree.root()) {
        if let Some(tid) = c.as_token() {
            if !tree.is_tok_kind(tid, TK::EOF) {
                record_token_comments_to_facts(tree, &mut p.facts, tid, 0);
            }
        } else if let Some(en) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::ENTRY)) {
            for &ec in tree.children_of(en) {
                if let Some(tid) = ec.as_token() {
                    record_token_comments_to_facts(tree, &mut p.facts, tid, 0);
                }
            }
        }
    }
    enum Work<'t> {
        Val(NodeId, NR, Option<TokenId>, usize, usize),
        Keyed(TableEntry<'t>, usize, usize),
        Close(NodeId, NK),
    }
    let tok_off = |t: Option<TokenId>| {
        t.and_then(|t| tree.token(t))
            .map_or(0, |t| u64::from(t.span.offset()))
    };
    let node_cap = if opts.max_nodes != 0 {
        opts.max_nodes.min(MAX_ALIAS_NODES)
    } else {
        MAX_ALIAS_NODES
    };
    let mut alias_bytes: usize = 0;
    let mut alias_ops: usize = 0;
    macro_rules! charge_alias {
        ($bytes:expr) => {{
            if !env.is_empty() {
                alias_ops = alias_ops.saturating_add(1);
                alias_bytes = alias_bytes.saturating_add($bytes);
                let fact_bytes = p
                    .facts
                    .entries()
                    .len()
                    .saturating_mul(core::mem::size_of::<crate::model::facts::FactEntry>());
                if p.prov.len() >= node_cap
                    || alias_ops > node_cap
                    || alias_bytes.saturating_add(fact_bytes) > MAX_ALIAS_BYTES
                {
                    return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                }
            }
        }};
    }
    macro_rules! rec_comments {
        ($tok:expr, $idx:expr) => {{
            let _t = $tok;
            if !env.is_empty() {
                let est = (tree.leading_trivia(_t).len() + tree.trailing_trivia(_t).len())
                    .saturating_mul(core::mem::size_of::<crate::model::facts::FactEntry>());
                let fact_bytes = p
                    .facts
                    .entries()
                    .len()
                    .saturating_mul(core::mem::size_of::<crate::model::facts::FactEntry>());
                if alias_bytes.saturating_add(fact_bytes).saturating_add(est) > MAX_ALIAS_BYTES {
                    return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                }
            }
            record_token_comments_to_facts(tree, &mut p.facts, _t, $idx);
        }};
    }
    let mut stack: Vec<Work<'_>> = vec![Work::Val(root_val, NR::Value, None, 0, env.len())];
    while let Some(item) = stack.pop() {
        match item {
            Work::Close(nid, nk) => p.close(tok_off(tree.last_token(nid)), nk)?,
            Work::Keyed((kb, mn_opt, ktok, vn, delim), depth, scope_limit) => {
                charge_alias!(kb.len().max(16));
                let ki = p.prov.len() as u32;
                if let Some(mn) = mn_opt
                    && let Some(ft) = tree.first_token(mn)
                    && Some(ft) != ktok
                {
                    rec_comments!(ft, ki);
                }
                if let Some(kt) = ktok {
                    rec_comments!(kt, ki);
                }
                let cid = match ktok {
                    Some(kt) => ChildId::token(kt)?,
                    None => ChildId::node(vn)?,
                };
                p.str_val(None, &kb, NR::Key, 0, cid)?;
                stack.push(Work::Val(vn, NR::Value, delim, depth, scope_limit));
            }
            Work::Val(nid, role, delim, depth, scope_limit) => {
                let ti = p.prov.len() as u32;
                match tree.kind_of(nid) {
                    Some(SK::OBJECT) => {
                        if opts.max_depth != 0 && depth >= opts.max_depth {
                            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                        }
                        charge_alias!(16);
                        let is_arr = is_array_table(tree, nid);
                        let nk = if is_arr { NK::Array } else { NK::Object };
                        if tree.node(nid).is_some_and(|n| n.has_flag(NF::FLOW)) {
                            for t in [tree.first_token(nid), tree.last_token(nid)]
                                .into_iter()
                                .flatten()
                            {
                                rec_comments!(t, ti);
                            }
                        }
                        if let Some(dt) = delim {
                            rec_comments!(dt, ti);
                        }
                        p.open(tok_off(tree.first_token(nid)), nk, ChildId::node(nid)?)?;
                        stack.push(Work::Close(nid, nk));
                        if is_arr {
                            for &c in tree.children_of(nid).iter().rev() {
                                if let Some(cn) =
                                    c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::ITEM))
                                    && let Some(vn) = entry_val_node(tree, cn)
                                {
                                    stack.push(Work::Val(
                                        vn,
                                        NR::Value,
                                        entry_delim_token(tree, cn),
                                        depth + 1,
                                        scope_limit,
                                    ));
                                }
                            }
                        } else {
                            let (mut pos_idx, mut entries): (u64, Vec<TableEntry<'_>>) =
                                (0, Vec::new());
                            for &c in tree.children_of(nid) {
                                let Some(cn) = c.as_node() else { continue };
                                let dt = entry_delim_token(tree, cn);
                                if tree.kind_of(cn) == Some(SK::MEMBER) {
                                    let dk = decode_member_key_bytes(tree, cn)?;
                                    charge_alias!(dk.len().max(16));
                                    entries.push((
                                        dk,
                                        Some(cn),
                                        member_key_token(tree, cn),
                                        entry_val_node(tree, cn).ok_or(EE::InvalidTarget)?,
                                        dt,
                                    ));
                                } else if tree.kind_of(cn) == Some(SK::ITEM) {
                                    charge_alias!(16);
                                    pos_idx += 1;
                                    let mut buf = Vec::new();
                                    write_u64_bytes(pos_idx, &mut buf);
                                    entries.push((
                                        Cow::Owned(buf),
                                        None,
                                        None,
                                        entry_val_node(tree, cn).ok_or(EE::InvalidTarget)?,
                                        dt,
                                    ));
                                }
                            }
                            for entry in
                                dedup_entries_by_key(entries, opts.duplicates, |e| e.0.as_ref())?
                                    .into_iter()
                                    .rev()
                            {
                                stack.push(Work::Keyed(entry, depth + 1, scope_limit));
                            }
                        }
                    }
                    Some(SK::SCALAR) => {
                        let tid = tree.first_token(nid).ok_or(EE::InvalidTarget)?;
                        let (tok, raw) = (
                            tree.token(tid).ok_or(EE::InvalidTarget)?,
                            tree.token_bytes(tid),
                        );
                        if tok.token_kind() == TK::IDENT {
                            if opts.max_depth != 0 && depth >= opts.max_depth {
                                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                            }
                            charge_alias!(16);
                            let Some(indices) = env_map.get(raw) else {
                                return Err(EE::SyntaxError);
                            };
                            let idx = match indices.last().copied() {
                                Some(last) if last < scope_limit => last,
                                _ => {
                                    let pos = indices.partition_point(|&i| i < scope_limit);
                                    if pos == 0 {
                                        return Err(EE::SyntaxError);
                                    }
                                    indices[pos - 1]
                                }
                            };
                            let target = env[idx].1;
                            rec_comments!(tid, ti);
                            stack.push(Work::Val(target, role, delim, depth + 1, idx));
                            continue;
                        }
                        charge_alias!(16);
                        rec_comments!(tid, ti);
                        if let Some(dt) = delim {
                            rec_comments!(dt, ti);
                        }
                        let cid = ChildId::node(nid)?;
                        match tok.token_kind() {
                            TK::STRING => {
                                let st = if tok.has_flag(FLAG_LONG_STR) {
                                    FactStyle::Literal
                                } else if tok.has_flag(TF::SINGLE_QUOTED) {
                                    FactStyle::Single
                                } else {
                                    FactStyle::Double
                                };
                                p.facts.push(ti, FactKind::Style(st));
                                let dec = decode_lua_string(raw, tok.flags)?;
                                charge_alias!(dec.len());
                                p.str_val(None, &dec, role, 0, cid)?;
                            }
                            TK::NUMBER => {
                                let body = raw
                                    .strip_prefix(b"-")
                                    .or_else(|| raw.strip_prefix(b"+"))
                                    .unwrap_or(raw);
                                if body.starts_with(b"0x") || body.starts_with(b"0X") {
                                    p.facts.push(ti, FactKind::Style(FactStyle::Hex));
                                }
                                match parse_lua_number(raw)? {
                                    LuaNumber::Int(v) => {
                                        p.emit_typed(v as u64, 0, NK::Int, role, 0, cid)?
                                    }
                                    LuaNumber::Uint(v) => {
                                        p.emit_typed(v, 0, NK::Uint, role, 0, cid)?
                                    }
                                    LuaNumber::Float(f) => {
                                        p.emit_typed(f.to_bits(), 0, NK::Float, role, 0, cid)?
                                    }
                                };
                            }
                            TK::BOOL => {
                                p.emit(
                                    None,
                                    raw,
                                    if raw == b"true" { NK::True } else { NK::False },
                                    role,
                                    0,
                                    cid,
                                )?;
                            }
                            TK::NULL => {
                                p.emit(None, raw, NK::Null, role, 0, cid)?;
                            }
                            _ => return Err(EE::InvalidTarget),
                        }
                    }
                    _ => return Err(EE::InvalidTarget),
                }
            }
        }
    }
    let rc = tree
        .last_token(root_val)
        .and_then(|t| tree.token(t))
        .map_or(0, |t| t.span.end() as u64);
    p.finish(rc)
}
