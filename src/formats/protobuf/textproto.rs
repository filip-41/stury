//! Pure-Rust Protocol Buffers TextFormat (`.textproto`, `.txtpb`, `.pbtxt`) parser and
//! streaming [`FormatWriter`] (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::cst::helpers::AdaptiveNameIndex;
use crate::model::facts::{FactMask, TreeFacts};
use crate::model::format::FormatId;
use crate::model::hex_nibble;
use crate::model::typed_model::TapeBuilder;
use crate::model::write::{
    FormatWriter, WriteError, WriteOptions, WriteReport, emit_comments_with, for_each_obj_pair,
    present_facts, write_f64_json_bytes, write_quoted_escaped_str_sink,
};
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, SinkAction, TapeSink, TreeTape, node_flags,
};

use super::{ProtobufError, ProtobufOptions};

/// Parsed numeric literal shared between [`parse_textproto`] and the lossless CST projector.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum TpNum {
    Int(i64),
    Uint(u64),
    Float(f64),
}

/// Validates `.textproto` UTF-8 bytes strictly.
pub fn validate_textproto(bytes: &[u8]) -> Result<(), ProtobufError> {
    validate_textproto_with_options(bytes, ProtobufOptions::default())
}

/// Validates `.textproto` UTF-8 bytes strictly under `opts` without building a [`TreeTape`].
pub(crate) fn validate_textproto_with_options(
    bytes: &[u8],
    opts: ProtobufOptions,
) -> Result<(), ProtobufError> {
    let _ = parse_tp_entries(bytes, opts)?;
    Ok(())
}

/// Parses `.textproto` bytes into a [`TreeTape<'static>`].
pub fn parse_textproto(bytes: &[u8]) -> Result<TreeTape<'static>, ProtobufError> {
    parse_textproto_with_options(bytes, ProtobufOptions::default())
}

/// Parses `.textproto` bytes under `opts`.
pub fn parse_textproto_with_options(
    bytes: &[u8],
    opts: ProtobufOptions,
) -> Result<TreeTape<'static>, ProtobufError> {
    let (entries, head, len) = parse_tp_entries(bytes, opts)?;
    let mut tb = TapeBuilder::with_capacity(entries.len().saturating_mul(2).saturating_add(2));
    emit_tp_msg_out(&entries, head, len, &mut tb)?;
    Ok(tb.finish()?)
}

/// Parses `.textproto` bytes directly into a zero-copy [`TreeTape<'a>`].
pub(crate) fn parse_textproto_tape_with_options<'a>(
    bytes: &'a [u8],
    opts: ProtobufOptions,
) -> Result<TreeTape<'a>, ProtobufError> {
    let (entries, head, len) = parse_tp_entries(bytes, opts)?;
    let mut sink =
        TapeSink::with_capacity(bytes, entries.len().saturating_mul(2).saturating_add(2));
    let mut regs = sink.init_regs();
    let res = {
        let mut out = DirectTpSink {
            base: bytes.as_ptr() as usize,
            src_len: bytes.len(),
            sink: &mut sink,
            regs: &mut regs,
        };
        emit_tp_msg_out(&entries, head, len, &mut out)
    };
    sink.finish_regs(regs);
    res?;
    Ok(sink.finish(bytes.len() as u64)?)
}

fn parse_tp_entries<'a>(
    bytes: &'a [u8],
    opts: ProtobufOptions,
) -> Result<(Vec<TpEntry<'a>>, u32, u32), ProtobufError> {
    if !crate::kern::utf8::validate_utf8(bytes) {
        let off = core::str::from_utf8(bytes).map_or_else(|e| e.valid_up_to(), |_| 0);
        return Err(ProtobufError::InvalidUtf8(off as u64));
    }
    let mut entry_cap = (bytes.len() / 16).clamp(16, 1 << 20);
    if opts.max_nodes > 0 {
        entry_cap = entry_cap.min(opts.max_nodes);
    }
    let mut p = TpParser {
        b: bytes,
        pos: 0,
        opts,
        nodes: 0,
        entries: Vec::with_capacity(entry_cap),
    };
    let (head, len) = p.parse_message_body(None, 0)?;
    Ok((p.entries, head, len))
}

const TP_NONE: u32 = u32::MAX;

struct TpEntry<'a> {
    key: &'a str,
    next: u32,
    val: TpVal<'a>,
}

enum TpVal<'a> {
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(f64),
    String(Cow<'a, str>),
    Bytes(Vec<u8>),
    List(Vec<TpVal<'a>>),
    Msg { head: u32, len: u32 },
}

struct TpParser<'a> {
    b: &'a [u8],
    pos: usize,
    opts: ProtobufOptions,
    nodes: usize,
    entries: Vec<TpEntry<'a>>,
}

impl<'a> TpParser<'a> {
    fn err(&self, msg: impl Into<String>) -> ProtobufError {
        ProtobufError::TextprotoSyntax(self.pos as u64, msg.into())
    }

    fn bump_node(&mut self) -> Result<(), ProtobufError> {
        self.nodes += 1;
        if self.opts.max_nodes != 0 && self.nodes > self.opts.max_nodes {
            return Err(ProtobufError::LimitExceeded(
                self.pos as u64,
                "node count exceeds max_nodes",
            ));
        }
        Ok(())
    }

    fn skip_ws_and_comments(&mut self) {
        while self.pos < self.b.len() {
            match self.b[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                b'#' => {
                    self.pos = memchr::memchr(b'\n', &self.b[self.pos + 1..])
                        .map_or(self.b.len(), |r| self.pos + 1 + r);
                }
                _ => break,
            }
        }
    }

    fn parse_message_body(
        &mut self,
        close_delim: Option<u8>,
        depth: usize,
    ) -> Result<(u32, u32), ProtobufError> {
        if depth > self.opts.max_depth {
            return Err(ProtobufError::DepthExceeded(self.pos as u64));
        }
        let mut head = TP_NONE;
        let mut tail = TP_NONE;
        let mut len = 0u32;
        loop {
            self.skip_ws_and_comments();
            if self.pos >= self.b.len() {
                if close_delim.is_some() {
                    return Err(ProtobufError::UnexpectedEof(self.pos as u64));
                }
                break;
            }
            let c = self.b[self.pos];
            if close_delim == Some(c) {
                self.pos += 1;
                break;
            }
            if matches!(c, b'}' | b'>') {
                return Err(self.err(format!("unexpected '{}'", char::from(c))));
            }
            let (ks, ke) = scan_tp_field_key(self.b, self.pos).map_err(|m| self.err(m))?;
            self.pos = ke;
            let key = core::str::from_utf8(&self.b[ks..ke])
                .map_err(|_| ProtobufError::InvalidUtf8(ks as u64))?;
            self.skip_ws_and_comments();
            let val = if self.b.get(self.pos) == Some(&b':') {
                self.pos += 1;
                self.skip_ws_and_comments();
                self.parse_value(depth, false)?
            } else if matches!(self.b.get(self.pos), Some(b'{' | b'<')) {
                let open = self.b[self.pos];
                let close = if open == b'{' { b'}' } else { b'>' };
                self.pos += 1;
                let (sh, sl) = self.parse_message_body(Some(close), depth + 1)?;
                TpVal::Msg { head: sh, len: sl }
            } else {
                return Err(self.err("expected ':', '{', or '<' after field name"));
            };
            self.bump_node()?;
            if self.entries.len() >= TP_NONE as usize {
                return Err(ProtobufError::LimitExceeded(
                    self.pos as u64,
                    "arena overflow",
                ));
            }
            let idx = self.entries.len() as u32;
            self.entries.push(TpEntry {
                key,
                next: TP_NONE,
                val,
            });
            if tail == TP_NONE {
                head = idx;
            } else {
                self.entries[tail as usize].next = idx;
            }
            tail = idx;
            len += 1;
            self.skip_ws_and_comments();
            if matches!(self.b.get(self.pos), Some(b',' | b';')) {
                self.pos += 1;
            }
        }
        Ok((head, len))
    }

    fn parse_value(&mut self, depth: usize, in_list: bool) -> Result<TpVal<'a>, ProtobufError> {
        self.skip_ws_and_comments();
        let Some(&c) = self.b.get(self.pos) else {
            return Err(ProtobufError::UnexpectedEof(self.pos as u64));
        };
        match c {
            b'{' => {
                self.pos += 1;
                let (sh, sl) = self.parse_message_body(Some(b'}'), depth + 1)?;
                Ok(TpVal::Msg { head: sh, len: sl })
            }
            b'<' => {
                self.pos += 1;
                let (sh, sl) = self.parse_message_body(Some(b'>'), depth + 1)?;
                Ok(TpVal::Msg { head: sh, len: sl })
            }
            b'[' => {
                if in_list {
                    return Err(self.err("nested lists are not allowed in textproto"));
                }
                if depth + 1 > self.opts.max_depth {
                    return Err(ProtobufError::DepthExceeded(self.pos as u64));
                }
                self.pos += 1;
                let mut items = Vec::new();
                self.skip_ws_and_comments();
                if self.b.get(self.pos) == Some(&b']') {
                    self.pos += 1;
                    return Ok(TpVal::List(items));
                }
                loop {
                    self.skip_ws_and_comments();
                    // Allow optional trailing comma before ']' consistently with CST.
                    if self.b.get(self.pos) == Some(&b']') {
                        self.pos += 1;
                        break;
                    }
                    items.push(self.parse_value(depth + 1, true)?);
                    self.bump_node()?;
                    self.skip_ws_and_comments();
                    match self.b.get(self.pos) {
                        Some(b',') => {
                            self.pos += 1;
                        }
                        Some(b']') => {
                            self.pos += 1;
                            break;
                        }
                        _ => return Err(self.err("expected ',' or ']' in list")),
                    }
                }
                Ok(TpVal::List(items))
            }
            b'"' | b'\'' => self.parse_concat_strings(),
            b'-' | b'+' | b'0'..=b'9' | b'.' => self.parse_number(),
            b'A'..=b'Z' | b'a'..=b'z' | b'_' => self.parse_ident_value(),
            _ => Err(self.err(format!("unexpected character '{}'", char::from(c)))),
        }
    }

    fn parse_concat_strings(&mut self) -> Result<TpVal<'a>, ProtobufError> {
        let cap = MAX_SCALAR_LEN.min(self.opts.max_bytes);
        let first_q = self.b[self.pos];
        let first_start = self.pos;
        let first_end =
            scan_quoted_textproto_str(self.b, first_start, first_q).map_err(|m| self.err(m))?;
        let first_raw = &self.b[first_start + 1..first_end - 1];
        self.pos = first_end;
        self.skip_ws_and_comments();
        // Zero-copy fast path: single string literal with no backslash escapes!
        if !matches!(self.b.get(self.pos), Some(b'"' | b'\'')) && !first_raw.contains(&b'\\') {
            if first_raw.len() > cap {
                return Err(ProtobufError::LimitExceeded(
                    first_start as u64,
                    "textproto string length exceeds max_bytes",
                ));
            }
            return match core::str::from_utf8(first_raw) {
                Ok(s) => Ok(TpVal::String(Cow::Borrowed(s))),
                Err(_) => Ok(TpVal::Bytes(first_raw.to_vec())),
            };
        }
        let mut buf = Vec::new();
        decode_textproto_str_into_bounded(&self.b[first_start..first_end], first_q, cap, &mut buf)
            .map_err(|m| self.map_str_err(m))?;
        loop {
            self.skip_ws_and_comments();
            let Some(&q @ (b'"' | b'\'')) = self.b.get(self.pos) else {
                break;
            };
            let end = scan_quoted_textproto_str(self.b, self.pos, q).map_err(|m| self.err(m))?;
            let raw_len = end.saturating_sub(self.pos + 2);
            if buf.len().saturating_add(raw_len) > cap.saturating_mul(2) {
                return Err(ProtobufError::LimitExceeded(
                    self.pos as u64,
                    "string exceeds max scalar length",
                ));
            }
            decode_textproto_str_into_bounded(&self.b[self.pos..end], q, cap, &mut buf)
                .map_err(|m| self.map_str_err(m))?;
            self.pos = end;
        }
        match String::from_utf8(buf) {
            Ok(s) => Ok(TpVal::String(Cow::Owned(s))),
            Err(e) => Ok(TpVal::Bytes(e.into_bytes())),
        }
    }

    #[inline]
    fn map_str_err(&self, m: &'static str) -> ProtobufError {
        if m == "string exceeds max scalar length" {
            ProtobufError::LimitExceeded(self.pos as u64, m)
        } else {
            self.err(m)
        }
    }

    fn parse_number(&mut self) -> Result<TpVal<'a>, ProtobufError> {
        let (end, neg, body_start) = scan_tp_number(self.b, self.pos).map_err(|m| self.err(m))?;
        let raw = core::str::from_utf8(&self.b[body_start..end])
            .map_err(|_| ProtobufError::InvalidUtf8(body_start as u64))?;
        self.pos = end;
        match parse_tp_number_str(raw, neg).map_err(|m| self.err(m))? {
            TpNum::Int(i) => Ok(TpVal::Int(i)),
            TpNum::Uint(u) => Ok(TpVal::Uint(u)),
            TpNum::Float(f) => Ok(TpVal::Float(f)),
        }
    }

    fn parse_ident_value(&mut self) -> Result<TpVal<'a>, ProtobufError> {
        let start = self.pos;
        while self
            .b
            .get(self.pos)
            .is_some_and(|&c| c.is_ascii_alphanumeric() || c == b'_')
        {
            self.pos += 1;
        }
        let ident = core::str::from_utf8(&self.b[start..self.pos])
            .map_err(|_| ProtobufError::InvalidUtf8(start as u64))?;
        match ident {
            "true" | "True" | "t" => Ok(TpVal::Bool(true)),
            "false" | "False" | "f" => Ok(TpVal::Bool(false)),
            s if s.eq_ignore_ascii_case("inf") || s.eq_ignore_ascii_case("infinity") => {
                Ok(TpVal::Float(f64::INFINITY))
            }
            s if s.eq_ignore_ascii_case("nan") => Ok(TpVal::Float(f64::NAN)),
            _ => Ok(TpVal::String(Cow::Borrowed(ident))),
        }
    }
}

/// Shared textproto field-key scanner supporting identifiers, numeric field tags (`1: 42`),
/// extensions (`[pkg.ext]`), and spaced Any URLs (`[type.googleapis.com / pkg.Msg]`).
pub(crate) fn scan_tp_field_key(b: &[u8], start: usize) -> Result<(usize, usize), &'static str> {
    let Some(&first) = b.get(start) else {
        return Err("expected field name");
    };
    if first == b'[' {
        let mut p = start + 1;
        while p < b.len() && b[p] != b']' {
            if matches!(b[p], b'\n' | b'\r') {
                return Err("unterminated extension field name");
            }
            p += 1;
        }
        if p >= b.len() {
            return Err("unterminated extension field name");
        }
        p += 1;
        let raw = core::str::from_utf8(&b[start..p]).map_err(|_| "invalid UTF-8 field name")?;
        if !is_valid_tp_field_name(raw) {
            return Err("invalid extension field name");
        }
        return Ok((start, p));
    }
    if first.is_ascii_digit() {
        let mut p = start + 1;
        while b.get(p).is_some_and(u8::is_ascii_digit) {
            p += 1;
        }
        return Ok((start, p));
    }
    if first.is_ascii_alphabetic() || first == b'_' {
        let mut p = start + 1;
        while b
            .get(p)
            .is_some_and(|&c| c.is_ascii_alphanumeric() || c == b'_')
        {
            p += 1;
        }
        return Ok((start, p));
    }
    Err("expected field name")
}

/// Shared textproto signed/unsigned numeric scanner returning `(end, neg, body_start)`.
pub(crate) fn scan_tp_number(b: &[u8], start: usize) -> Result<(usize, bool, usize), &'static str> {
    let mut p = start;
    let mut neg = false;
    if matches!(b.get(p), Some(b'-' | b'+')) {
        neg = b[p] == b'-';
        p += 1;
        while matches!(b.get(p), Some(b' ' | b'\t')) {
            p += 1;
        }
    }
    let body_start = p;
    while let Some(&ch) = b.get(p) {
        if ch.is_ascii_alphanumeric() || matches!(ch, b'.' | b'+' | b'-') {
            if matches!(ch, b'+' | b'-')
                && p > body_start
                && !matches!(b.get(p - 1), Some(b'e' | b'E'))
            {
                break;
            }
            p += 1;
        } else {
            break;
        }
    }
    if p == body_start {
        return Err("expected number");
    }
    Ok((p, neg, body_start))
}

/// Shared strict numeric literal parser for `.textproto` and CST projection.
pub(crate) fn parse_tp_number_str(raw: &str, neg: bool) -> Result<TpNum, &'static str> {
    if raw.eq_ignore_ascii_case("inf") || raw.eq_ignore_ascii_case("infinity") {
        return Ok(TpNum::Float(if neg {
            f64::NEG_INFINITY
        } else {
            f64::INFINITY
        }));
    }
    if raw.eq_ignore_ascii_case("nan") {
        return Ok(TpNum::Float(f64::NAN));
    }
    let is_hex = raw.starts_with("0x") || raw.starts_with("0X");
    let has_f_suffix = !is_hex && raw.ends_with(['f', 'F']);
    let trimmed = if has_f_suffix {
        &raw[..raw.len() - 1]
    } else {
        raw
    };
    let is_float =
        has_f_suffix || trimmed.contains('.') || (!is_hex && trimmed.contains(['e', 'E']));
    if is_float {
        let v = trimmed
            .parse::<f64>()
            .map_err(|_| "invalid float literal")?;
        return Ok(TpNum::Float(if neg { -v } else { v }));
    }
    let mag = if let Some(h) = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
    {
        u64::from_str_radix(h, 16).map_err(|_| "invalid hex integer literal")?
    } else if trimmed.len() > 1 && trimmed.starts_with('0') {
        if !trimmed.bytes().all(|b| (b'0'..=b'7').contains(&b)) {
            return Err("invalid octal integer literal");
        }
        u64::from_str_radix(&trimmed[1..], 8).map_err(|_| "invalid octal integer literal")?
    } else {
        trimmed
            .parse::<u64>()
            .map_err(|_| "invalid integer literal")?
    };
    if neg {
        if mag == (i64::MAX as u64) + 1 {
            Ok(TpNum::Int(i64::MIN))
        } else {
            let i = i64::try_from(mag).map_err(|_| "integer underflow")?;
            Ok(TpNum::Int(-i))
        }
    } else if let Ok(i) = i64::try_from(mag) {
        Ok(TpNum::Int(i))
    } else {
        Ok(TpNum::Uint(mag))
    }
}

/// Scans a single or double quoted textproto string starting at `start` (pointing to quote byte),
/// returning the byte offset immediately after the closing quote.
pub(crate) fn scan_quoted_textproto_str(
    b: &[u8],
    start: usize,
    q: u8,
) -> Result<usize, &'static str> {
    let mut i = start + 1;
    while i < b.len() {
        let Some(rel) = memchr::memchr3(q, b'\\', b'\n', &b[i..]) else {
            return Err("unterminated string literal");
        };
        if memchr::memchr(b'\r', &b[i..i + rel]).is_some() {
            return Err("unterminated string literal");
        }
        i += rel;
        let c = b[i];
        if c == q {
            return Ok(i + 1);
        }
        if c == b'\n' {
            return Err("unterminated string literal");
        }
        if i + 1 >= b.len() {
            return Err("unterminated escape sequence");
        }
        i += 2;
    }
    Err("unterminated string literal")
}

/// Decodes a quoted textproto string token (including opening/closing `q`) into `out` with an
/// explicit total byte cap checked before pushing bytes.
pub(crate) fn decode_textproto_str_into_bounded(
    token: &[u8],
    q: u8,
    max_len: usize,
    out: &mut Vec<u8>,
) -> Result<(), &'static str> {
    if token.len() < 2 || token[0] != q || token[token.len() - 1] != q {
        return Err("malformed quoted string");
    }
    let body = &token[1..token.len() - 1];
    let mut i = 0usize;
    let mut pending_hi: Option<u16> = None;
    while i < body.len() {
        if out.len() >= max_len {
            return Err("string exceeds max scalar length");
        }
        let c = body[i];
        if c != b'\\' {
            if pending_hi.is_some() {
                return Err("unpaired UTF-16 high surrogate");
            }
            out.push(c);
            i += 1;
            continue;
        }
        i += 1;
        let Some(&esc) = body.get(i) else {
            return Err("trailing backslash escape");
        };
        i += 1;
        match esc {
            b'a' => push_checked(&mut pending_hi, 0x07, out)?,
            b'b' => push_checked(&mut pending_hi, 0x08, out)?,
            b'f' => push_checked(&mut pending_hi, 0x0C, out)?,
            b'n' => push_checked(&mut pending_hi, b'\n', out)?,
            b'r' => push_checked(&mut pending_hi, b'\r', out)?,
            b't' => push_checked(&mut pending_hi, b'\t', out)?,
            b'v' => push_checked(&mut pending_hi, 0x0B, out)?,
            b'\\' => push_checked(&mut pending_hi, b'\\', out)?,
            b'"' => push_checked(&mut pending_hi, b'"', out)?,
            b'\'' => push_checked(&mut pending_hi, b'\'', out)?,
            b'?' => push_checked(&mut pending_hi, b'?', out)?,
            b'x' | b'X' => {
                let (val, used) = parse_hex_n(&body[i..], 2, false)?;
                i += used;
                push_checked(&mut pending_hi, val as u8, out)?;
            }
            b'0'..=b'7' => {
                let mut val = u32::from(esc - b'0');
                for _ in 0..2 {
                    if let Some(&d @ b'0'..=b'7') = body.get(i) {
                        val = val * 8 + u32::from(d - b'0');
                        i += 1;
                    } else {
                        break;
                    }
                }
                if val > 255 {
                    return Err("octal escape out of byte range");
                }
                push_checked(&mut pending_hi, val as u8, out)?;
            }
            b'u' => {
                let (cp, used) = parse_hex_n(&body[i..], 4, true)?;
                i += used;
                if (0xD800..=0xDBFF).contains(&cp) {
                    if pending_hi.is_some() {
                        return Err("consecutive UTF-16 high surrogates");
                    }
                    pending_hi = Some(cp as u16);
                } else if (0xDC00..=0xDFFF).contains(&cp) {
                    let Some(hi) = pending_hi.take() else {
                        return Err("unpaired UTF-16 low surrogate");
                    };
                    let full = 0x10000 + ((u32::from(hi - 0xD800)) << 10) + (cp - 0xDC00);
                    let ch = char::from_u32(full).ok_or("invalid Unicode surrogate pair")?;
                    push_char_bounded(ch, max_len, out)?;
                } else {
                    if pending_hi.is_some() {
                        return Err("unpaired UTF-16 high surrogate");
                    }
                    let ch = char::from_u32(cp).ok_or("invalid Unicode escape")?;
                    push_char_bounded(ch, max_len, out)?;
                }
            }
            b'U' => {
                if pending_hi.is_some() {
                    return Err("unpaired UTF-16 high surrogate");
                }
                let (cp, used) = parse_hex_n(&body[i..], 8, true)?;
                i += used;
                let ch = char::from_u32(cp).ok_or("invalid \\U escape")?;
                push_char_bounded(ch, max_len, out)?;
            }
            _ => return Err("unknown escape sequence"),
        }
    }
    if pending_hi.is_some() {
        return Err("unpaired UTF-16 high surrogate");
    }
    Ok(())
}

#[inline]
fn push_checked(
    pending_hi: &mut Option<u16>,
    b: u8,
    out: &mut Vec<u8>,
) -> Result<(), &'static str> {
    if pending_hi.is_some() {
        return Err("unpaired UTF-16 high surrogate");
    }
    out.push(b);
    Ok(())
}

#[inline]
fn push_char_bounded(ch: char, max_len: usize, out: &mut Vec<u8>) -> Result<(), &'static str> {
    let mut tmp = [0u8; 4];
    let s = ch.encode_utf8(&mut tmp).as_bytes();
    if out.len().saturating_add(s.len()) > max_len {
        return Err("string exceeds max scalar length");
    }
    out.extend_from_slice(s);
    Ok(())
}

fn parse_hex_n(b: &[u8], max: usize, exact: bool) -> Result<(u32, usize), &'static str> {
    let mut val = 0u32;
    let mut used = 0usize;
    while used < max {
        let Some(&c) = b.get(used) else { break };
        let d = hex_nibble(c);
        if d == 0xFF {
            break;
        }
        val = (val << 4) | u32::from(d);
        used += 1;
    }
    if used == 0 || (exact && used != max) {
        return Err("invalid hex escape length");
    }
    Ok((val, used))
}

trait TpTapeOut {
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError>;
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError>;
    fn key(&mut self, k: &str) -> Result<(), ProtobufError>;
    fn bool(&mut self, v: bool) -> Result<(), ProtobufError>;
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError>;
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError>;
    fn f64(&mut self, v: f64) -> Result<(), ProtobufError>;
    fn str(&mut self, s: &str) -> Result<(), ProtobufError>;
    fn bytes(&mut self, b: &[u8]) -> Result<(), ProtobufError>;
}

impl TpTapeOut for TapeBuilder {
    #[inline]
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        if k == NodeKind::Object {
            self.begin_object();
        } else {
            self.begin_array();
        }
        Ok(())
    }
    #[inline]
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        if k == NodeKind::Object {
            self.end_object();
        } else {
            self.end_array();
        }
        Ok(())
    }
    #[inline]
    fn key(&mut self, k: &str) -> Result<(), ProtobufError> {
        self.key(k);
        Ok(())
    }
    #[inline]
    fn bool(&mut self, v: bool) -> Result<(), ProtobufError> {
        self.bool(v);
        Ok(())
    }
    #[inline]
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError> {
        self.i64(v);
        Ok(())
    }
    #[inline]
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError> {
        self.u64(v);
        Ok(())
    }
    #[inline]
    fn f64(&mut self, v: f64) -> Result<(), ProtobufError> {
        self.f64(v);
        Ok(())
    }
    #[inline]
    fn str(&mut self, s: &str) -> Result<(), ProtobufError> {
        self.str(s);
        Ok(())
    }
    #[inline]
    fn bytes(&mut self, b: &[u8]) -> Result<(), ProtobufError> {
        self.bytes(b);
        Ok(())
    }
}

struct DirectTpSink<'a, 'src> {
    base: usize,
    src_len: usize,
    sink: &'a mut TapeSink<'src>,
    regs: &'a mut <TapeSink<'src> as DemandSink>::Regs,
}

impl<'src> DirectTpSink<'_, 'src> {
    #[inline(always)]
    fn chk(
        &mut self,
        (nr, act): (<TapeSink<'src> as DemandSink>::Regs, SinkAction),
    ) -> Result<(), ProtobufError> {
        *self.regs = nr;
        (act == SinkAction::Continue)
            .then_some(())
            .ok_or(ProtobufError::LimitExceeded(0, "tape node limit exceeded"))
    }
    #[inline]
    fn emit_str(&mut self, s: &str, role: NodeRole) -> Result<(), ProtobufError> {
        let b = s.as_bytes();
        let fl = if b.is_ascii() {
            node_flags::PURE_ASCII
        } else {
            0
        };
        let p = b.as_ptr() as usize;
        let r = if !b.is_empty()
            && p >= self.base
            && p.saturating_add(b.len()) <= self.base.saturating_add(self.src_len)
            && b.len() <= MAX_SCALAR_LEN
        {
            self.sink.on_scalar(
                *self.regs,
                (p - self.base) as u64,
                b.len() as u32,
                NodeKind::String,
                role,
                fl,
            )
        } else {
            self.sink
                .on_scalar_bytes(*self.regs, b, NodeKind::String, role, fl)
        };
        self.chk(r)
    }
}

impl TpTapeOut for DirectTpSink<'_, '_> {
    #[inline]
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        let r = self.sink.on_open(*self.regs, 0, k, NodeRole::Value);
        self.chk(r)
    }
    #[inline]
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        let r = self.sink.on_close(*self.regs, 0, k);
        self.chk(r)
    }
    #[inline]
    fn key(&mut self, k: &str) -> Result<(), ProtobufError> {
        self.emit_str(k, NodeRole::Key)
    }
    #[inline]
    fn bool(&mut self, v: bool) -> Result<(), ProtobufError> {
        let r = self.sink.on_scalar(
            *self.regs,
            0,
            0,
            if v { NodeKind::True } else { NodeKind::False },
            NodeRole::Value,
            0,
        );
        self.chk(r)
    }
    #[inline]
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError> {
        let r =
            self.sink
                .on_typed_scalar(*self.regs, v as u64, 0, NodeKind::Int, NodeRole::Value, 0);
        self.chk(r)
    }
    #[inline]
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError> {
        let r = self
            .sink
            .on_typed_scalar(*self.regs, v, 0, NodeKind::Uint, NodeRole::Value, 0);
        self.chk(r)
    }
    #[inline]
    fn f64(&mut self, v: f64) -> Result<(), ProtobufError> {
        let r = self.sink.on_typed_scalar(
            *self.regs,
            v.to_bits(),
            0,
            NodeKind::Float,
            NodeRole::Value,
            0,
        );
        self.chk(r)
    }
    #[inline]
    fn str(&mut self, s: &str) -> Result<(), ProtobufError> {
        self.emit_str(s, NodeRole::Value)
    }
    #[inline]
    fn bytes(&mut self, b: &[u8]) -> Result<(), ProtobufError> {
        let r = self
            .sink
            .on_scalar_bytes(*self.regs, b, NodeKind::Bytes, NodeRole::Value, 0);
        self.chk(r)
    }
}

fn emit_tp_val_out<O: TpTapeOut>(
    entries: &[TpEntry<'_>],
    v: &TpVal<'_>,
    out: &mut O,
) -> Result<(), ProtobufError> {
    match v {
        TpVal::Bool(b) => out.bool(*b),
        TpVal::Int(i) => out.i64(*i),
        TpVal::Uint(u) => out.u64(*u),
        TpVal::Float(f) => out.f64(*f),
        TpVal::String(s) => out.str(s),
        TpVal::Bytes(b) => out.bytes(b),
        TpVal::List(items) => {
            out.open(NodeKind::Array)?;
            for it in items {
                emit_tp_val_out(entries, it, out)?;
            }
            out.close(NodeKind::Array)
        }
        TpVal::Msg { head, len } => emit_tp_msg_out(entries, *head, *len, out),
    }
}

fn emit_tp_msg_out<O: TpTapeOut>(
    entries: &[TpEntry<'_>],
    head: u32,
    len: u32,
    out: &mut O,
) -> Result<(), ProtobufError> {
    out.open(NodeKind::Object)?;
    let n = len as usize;
    if n == 0 {
        return out.close(NodeKind::Object);
    }
    if n <= 16 {
        let mut idxs = [0u32; 16];
        let mut cur = head;
        for slot in idxs.iter_mut().take(n) {
            *slot = cur;
            cur = entries[cur as usize].next;
        }
        let mut has_dup = false;
        'chk: for i in 0..n {
            let ki = entries[idxs[i] as usize].key;
            for &j in &idxs[(i + 1)..n] {
                if ki == entries[j as usize].key {
                    has_dup = true;
                    break 'chk;
                }
            }
        }
        if !has_dup {
            for &idx in &idxs[..n] {
                let e = &entries[idx as usize];
                out.key(e.key)?;
                emit_tp_val_out(entries, &e.val, out)?;
            }
            return out.close(NodeKind::Object);
        }
    }
    // Flat insertion-ordered grouping using AdaptiveNameIndex (avoids BTreeMap<str, Vec> churn).
    let mut keys: Vec<(&str, u32, u32, bool)> = Vec::new();
    let mut next_in_grp: Vec<u32> = Vec::with_capacity(n);
    let mut flat_idxs: Vec<u32> = Vec::with_capacity(n);
    let mut index = AdaptiveNameIndex::new();
    let mut cur = head;
    while cur != TP_NONE {
        let e = &entries[cur as usize];
        let fi = flat_idxs.len() as u32;
        flat_idxs.push(cur);
        next_in_grp.push(TP_NONE);
        if let Some(gi) = index.find(keys.len(), e.key.as_bytes(), |i| keys[i].0.as_bytes()) {
            let tail = keys[gi].2;
            next_in_grp[tail as usize] = fi;
            keys[gi].2 = fi;
            keys[gi].3 = true;
        } else {
            keys.push((e.key, fi, fi, false));
            index.record(keys.len(), |i| keys[i].0.as_bytes());
        }
        cur = e.next;
    }
    for (k, ghead, _, multi) in keys {
        out.key(k)?;
        if !multi {
            emit_tp_val_out(
                entries,
                &entries[flat_idxs[ghead as usize] as usize].val,
                out,
            )?;
        } else {
            out.open(NodeKind::Array)?;
            let mut g = ghead;
            while g != TP_NONE {
                emit_tp_val_out(entries, &entries[flat_idxs[g as usize] as usize].val, out)?;
                g = next_in_grp[g as usize];
            }
            out.close(NodeKind::Array)?;
        }
    }
    out.close(NodeKind::Object)
}

/// Checks whether `name` is a valid textproto field identifier, numeric field key (`1`),
/// `[extension.name]`, or spaced Any URL (`[type.googleapis.com / pkg.Msg]`).
pub(crate) fn is_valid_tp_field_name(name: &str) -> bool {
    if let Some(inner) = name.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        let trimmed = inner.trim();
        if trimmed.is_empty() {
            return false;
        }
        if let Some((lhs, rhs)) = trimmed.split_once('/') {
            let l = lhs.trim();
            let r = rhs.trim();
            return !l.is_empty()
                && !r.is_empty()
                && !r.contains('/')
                && l.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
                && r.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'));
        }
        return !trimmed.contains(char::is_whitespace)
            && trimmed
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'));
    }
    let b = name.as_bytes();
    if b.is_empty() {
        return false;
    }
    if b.iter().all(u8::is_ascii_digit) {
        return true;
    }
    (b[0].is_ascii_alphabetic() || b[0] == b'_')
        && b.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'_')
}

/// Formats a floating-point value using textproto spelling (`inf`, `-inf`, `nan`).
pub(crate) fn fmt_tp_f64(f: f64, out: &mut Vec<u8>) {
    if f.is_nan() {
        out.extend_from_slice(b"nan");
    } else if f == f64::INFINITY {
        out.extend_from_slice(b"inf");
    } else if f == f64::NEG_INFINITY {
        out.extend_from_slice(b"-inf");
    } else {
        write_f64_json_bytes(f, out);
    }
}

/// Streaming [`FormatWriter`] emitting canonical `.textproto` output.
pub struct TextprotoWriter {
    opts: WriteOptions,
}

impl TextprotoWriter {
    /// Creates a new [`TextprotoWriter`].
    #[must_use]
    pub fn new(opts: WriteOptions) -> Self {
        Self { opts }
    }

    fn emit_fields(
        &self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        obj_idx: usize,
        depth: usize,
        out: &mut Vec<u8>,
        sc: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        let nodes = tape.nodes();
        let tab = self.opts.tab;
        let indent_w = usize::from(self.opts.indent);
        let mut entries: Vec<(String, usize, usize)> = Vec::new();
        for_each_obj_pair(tape, obj_idx, |ki, vi| -> Result<(), WriteError> {
            let kn = nodes[ki];
            let k = if (kn.flags() & node_flags::NEEDS_DECODE) == 0 {
                core::str::from_utf8(tape.raw_bytes(kn).unwrap_or(&[]))
                    .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 key"))?
                    .to_string()
            } else {
                sc.clear();
                tape.decode_string(kn, sc)
                    .ok_or(WriteError::UnsupportedValue("missing key"))?
                    .map_err(|_| WriteError::UnsupportedValue("bad escaped key"))?;
                core::str::from_utf8(sc.as_slice())
                    .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 key"))?
                    .to_string()
            };
            if !is_valid_tp_field_name(&k) {
                return Err(WriteError::UnsupportedValue("invalid textproto field name"));
            }
            entries.push((k, ki, vi));
            Ok(())
        })?;
        if self.opts.sort_keys {
            crate::model::sort_by_cold(&mut entries, &mut |a, b| a.0.cmp(&b.0));
        }
        let compact = self.opts.compact;
        let sep = if compact { b' ' } else { b'\n' };
        let emit_ind = |buf: &mut Vec<u8>, d: usize| {
            if !compact {
                for _ in 0..d {
                    if tab {
                        buf.push(b'\t');
                    } else {
                        buf.resize(buf.len() + indent_w, b' ');
                    }
                }
            }
        };
        let mut first = true;
        for (k, ki, vi) in entries {
            let vn = nodes[vi];
            if vn.kind() == Some(NodeKind::Null) {
                continue;
            }
            if vn.kind() == Some(NodeKind::Array) {
                let end = vi.saturating_add(vn.n() as usize).min(nodes.len());
                let mut ei = vi + 1;
                while ei < end {
                    if nodes[ei].kind() == Some(NodeKind::Null) {
                        return Err(WriteError::UnsupportedValue(
                            "textproto cannot represent null inside repeated field",
                        ));
                    }
                    if nodes[ei].kind() == Some(NodeKind::Array) {
                        return Err(WriteError::UnsupportedValue(
                            "textproto does not support nested arrays",
                        ));
                    }
                    if !first {
                        out.push(sep);
                    }
                    first = false;
                    self.emit_single_field(tape, facts, &k, ki, ei, depth, &emit_ind, out, sc)?;
                    ei = tape.next_sibling(ei);
                }
            } else {
                if !first {
                    out.push(sep);
                }
                first = false;
                self.emit_single_field(tape, facts, &k, ki, vi, depth, &emit_ind, out, sc)?;
            }
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn emit_single_field(
        &self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        key: &str,
        ki: usize,
        vi: usize,
        depth: usize,
        emit_ind: &dyn Fn(&mut Vec<u8>, usize),
        out: &mut Vec<u8>,
        sc: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        if !is_valid_tp_field_name(key) {
            return Err(WriteError::UnsupportedValue("invalid textproto field name"));
        }
        let ind_fn = |o: &mut Vec<u8>| emit_ind(o, depth);
        if !self.opts.compact {
            emit_comments_with(tape, facts, ki, b"# ", &[b"#"], false, ind_fn, out);
        }
        emit_ind(out, depth);
        out.extend_from_slice(key.as_bytes());
        let vn = tape.nodes()[vi];
        if vn.kind() == Some(NodeKind::Object) {
            if self.opts.compact {
                out.extend_from_slice(b" { ");
                self.emit_fields(tape, facts, vi, depth + 1, out, sc)?;
                out.extend_from_slice(b" }");
            } else {
                out.extend_from_slice(b" {\n");
                self.emit_fields(tape, facts, vi, depth + 1, out, sc)?;
                if !out.ends_with(b"\n") && !out.ends_with(b"{\n") {
                    out.push(b'\n');
                }
                emit_ind(out, depth);
                out.push(b'}');
            }
        } else {
            out.extend_from_slice(b": ");
            emit_tp_scalar_node(tape, vi, self.opts.ascii, out, sc)?;
        }
        if !self.opts.compact {
            emit_comments_with(tape, facts, vi, b"# ", &[b"#"], true, ind_fn, out);
        }
        Ok(())
    }
}

fn emit_tp_scalar_node(
    tape: &TreeTape<'_>,
    vi: usize,
    ascii: bool,
    out: &mut Vec<u8>,
    sc: &mut Vec<u8>,
) -> Result<(), WriteError> {
    let n = tape.nodes()[vi];
    match n.kind() {
        Some(NodeKind::True) => out.extend_from_slice(b"true"),
        Some(NodeKind::False) => out.extend_from_slice(b"false"),
        Some(NodeKind::Int) => {
            crate::model::write::write_i64_bytes(n.lo() as i64, out);
        }
        Some(NodeKind::Uint) => {
            crate::model::write::write_u64_bytes(n.lo(), out);
        }
        Some(NodeKind::Float) => fmt_tp_f64(f64::from_bits(n.lo()), out),
        Some(NodeKind::Number) => {
            out.extend_from_slice(tape.raw_bytes(n).unwrap_or(b"0"));
        }
        Some(NodeKind::String) => {
            let bytes = if (n.flags() & node_flags::NEEDS_DECODE) == 0 {
                tape.raw_bytes(n).unwrap_or(&[])
            } else {
                sc.clear();
                tape.decode_string(n, sc)
                    .ok_or(WriteError::UnsupportedValue("missing string"))?
                    .map_err(|_| WriteError::UnsupportedValue("bad escaped string"))?;
                sc.as_slice()
            };
            write_quoted_escaped_str_sink(bytes, b'"', ascii, out);
        }
        Some(NodeKind::Bytes) => {
            let raw = tape.raw_bytes(n).unwrap_or(&[]);
            out.push(b'"');
            for &b in raw {
                if (0x20..=0x7E).contains(&b) && !matches!(b, b'"' | b'\\') {
                    out.push(b);
                } else {
                    // Canonical 3-digit octal escaping matching `protoc --decode`.
                    let esc = [
                        b'\\',
                        b'0' + (b >> 6),
                        b'0' + ((b >> 3) & 0x07),
                        b'0' + (b & 0x07),
                    ];
                    out.extend_from_slice(&esc);
                }
            }
            out.push(b'"');
        }
        Some(NodeKind::Array) => {
            out.push(b'[');
            let nodes = tape.nodes();
            let end = vi.saturating_add(n.n() as usize).min(nodes.len());
            let mut ei = vi + 1;
            let mut first = true;
            while ei < end {
                if !first {
                    out.extend_from_slice(b", ");
                }
                first = false;
                emit_tp_scalar_node(tape, ei, ascii, out, sc)?;
                ei = tape.next_sibling(ei);
            }
            out.push(b']');
        }
        Some(NodeKind::Null) => {
            return Err(WriteError::UnsupportedValue(
                "textproto cannot represent null scalar value",
            ));
        }
        _ => return Err(WriteError::UnsupportedValue("unsupported textproto value")),
    }
    Ok(())
}

impl FormatWriter for TextprotoWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Textproto
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let nodes = tape.nodes();
        if nodes.first().and_then(|n| n.kind()) != Some(NodeKind::Object) {
            return Err(WriteError::UnsupportedValue(
                "textproto root must be an object",
            ));
        }
        let dropped = present_facts(tape, facts) - FactMask::COMMENT.union(FactMask::STYLE);
        let mut buf = Vec::new();
        let mut sc = Vec::new();
        self.emit_fields(tape, facts, 0, 0, &mut buf, &mut sc)?;
        if !buf.is_empty() && !self.opts.compact {
            buf.push(b'\n');
        }
        out.write_all(&buf)?;
        Ok(WriteReport {
            bytes_written: buf.len() as u64,
            dropped_facts: dropped,
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        out.flush()?;
        Ok(WriteReport::default())
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &crate::model::columnar::ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = crate::model::write::scalar_to_tape(value, false)?;
        self.write_tree(&tape, None, out)
    }
}
