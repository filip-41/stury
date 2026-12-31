//! Zero-allocation streaming validators for JSONC (comments + trailing commas) and JSON5.
//!
//! Avoids cloning into [`SourceBuf`](crate::model::cst::source::SourceBuf) or building a
//! lossless [`CstTree`](crate::model::cst::tree::CstTree) when only syntax validation is needed.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use super::{cursor_scan_number, cursor_scan_string_flags};
use crate::kern::IsaTier;
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction,
    TapeSink, TreeTape, ValidateSink, hex_nibble, node_flags,
};

const INLINE_STACK: usize = 64;
const FRAME_OBJ: u8 = 1;
const FRAME_ARR: u8 = 2;

#[inline(always)]
fn err(pos: usize, kind: ParseErrorKind) -> ParseError {
    ParseError::new(pos, kind)
}

/// Skips JSONC / JSON5 whitespace and `//` / `/* ... */` comments.
/// When `JSON5` is `true`, returns `Ok(None)` if a non-ASCII byte is encountered in whitespace
/// or a `//` comment so the caller falls back to the full Unicode-aware JSON5 CST parser.
#[inline]
fn skip_ws<const JSON5: bool>(src: &[u8], mut p: usize) -> Result<Option<usize>, ParseError> {
    let len = src.len();
    while p < len {
        match src[p] {
            b' ' | b'\t' | b'\n' | b'\r' => p += 1,
            0x0B | 0x0C if JSON5 => p += 1,
            b'/' => {
                let next = *src
                    .get(p + 1)
                    .ok_or_else(|| err(p, ParseErrorKind::UnexpectedByte))?;
                if next == b'/' {
                    if JSON5 {
                        let mut q = p + 2;
                        while q < len {
                            let b = src[q];
                            if b == b'\n' || b == b'\r' {
                                q += 1;
                                break;
                            }
                            if b >= 0x80 {
                                // U+2028 / U+2029 line terminators in JSON5: defer to full parser.
                                return Ok(None);
                            }
                            q += 1;
                        }
                        p = q;
                    } else {
                        p = match memchr::memchr2(b'\n', b'\r', &src[p + 2..]) {
                            Some(rel) => p + 2 + rel + 1,
                            None => len,
                        };
                    }
                } else if next == b'*' {
                    let mut q = p + 2;
                    loop {
                        let Some(rel) = memchr::memchr(b'*', &src[q..]) else {
                            return Err(err(p, ParseErrorKind::UnexpectedEof));
                        };
                        q += rel + 1;
                        if src.get(q) == Some(&b'/') {
                            p = q + 1;
                            break;
                        }
                    }
                } else {
                    return Err(err(p, ParseErrorKind::UnexpectedByte));
                }
            }
            b if JSON5 && b >= 0x80 => return Ok(None),
            _ => break,
        }
    }
    Ok(Some(p))
}

/// Validates a JSON5 string delimited by `quote` (`"` or `'`).
/// Returns `Ok(Some((end_after_quote, has_escape)))`, or `Ok(None)` if an exotic escape or
/// non-ASCII byte needs full CST parsing.
fn scan_json5_string(
    src: &[u8],
    start: usize,
    quote: u8,
) -> Result<Option<(usize, bool)>, ParseError> {
    let mut p = start;
    let len = src.len();
    let mut has_esc = false;
    while p < len {
        let Some(rel) = memchr::memchr2(quote, b'\\', &src[p..]) else {
            return Err(err(start.saturating_sub(1), ParseErrorKind::UnexpectedEof));
        };
        // Reject raw unescaped CR/LF (and defer non-ASCII U+2028/U+2029 checks to full parser).
        for &ch in &src[p..p + rel] {
            if ch == b'\n' || ch == b'\r' {
                return Err(err(p, ParseErrorKind::UnexpectedByte));
            }
            if ch >= 0x80 {
                return Ok(None);
            }
        }
        p += rel;
        if src[p] == quote {
            if p - start > MAX_SCALAR_LEN {
                return Err(err(start, ParseErrorKind::NodeLimitExceeded));
            }
            return Ok(Some((p + 1, has_esc)));
        }
        has_esc = true;
        // Backslash escape
        p += 1;
        let Some(&esc) = src.get(p) else {
            return Err(err(p, ParseErrorKind::UnexpectedEof));
        };
        match esc {
            b'\n' => p += 1,
            b'\r' => {
                p += 1;
                if src.get(p) == Some(&b'\n') {
                    p += 1;
                }
            }
            b'x' => {
                if p + 2 >= len || (hex_nibble(src[p + 1]) | hex_nibble(src[p + 2])) >= 16 {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                p += 3;
            }
            b'u' => {
                if p + 4 >= len {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                let (d0, d1, d2, d3) = (
                    hex_nibble(src[p + 1]),
                    hex_nibble(src[p + 2]),
                    hex_nibble(src[p + 3]),
                    hex_nibble(src[p + 4]),
                );
                if (d0 | d1 | d2 | d3) >= 16 {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                // Defer surrogate validation (0xD800..=0xDFFF) to full parser.
                if d0 == 0xD && d1 >= 8 {
                    return Ok(None);
                }
                p += 5;
            }
            b'0' => {
                if src.get(p + 1).is_some_and(u8::is_ascii_digit) {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                p += 1;
            }
            b'1'..=b'9' => return Err(err(p, ParseErrorKind::InvalidEscape)),
            b if b < 0x80 => p += 1,
            _ => return Ok(None),
        }
    }
    Err(err(start.saturating_sub(1), ParseErrorKind::UnexpectedEof))
}

/// Decodes an already-validated ASCII JSON5 string body (no surrogates or non-ASCII bytes) into `out`.
fn decode_json5_str_into(inner: &[u8], out: &mut Vec<u8>) -> u16 {
    out.clear();
    let (mut i, mut pure_ascii, mut cbuf) = (0usize, true, [0u8; 4]);
    while i < inner.len() {
        let Some(rel) = memchr::memchr(b'\\', &inner[i..]) else {
            out.extend_from_slice(&inner[i..]);
            break;
        };
        out.extend_from_slice(&inner[i..i + rel]);
        i += rel + 1;
        match inner[i] {
            b'\n' => i += 1,
            b'\r' => i += 1 + usize::from(inner.get(i + 1) == Some(&b'\n')),
            b'x' => {
                let cp = (u32::from(hex_nibble(inner[i + 1])) << 4)
                    | u32::from(hex_nibble(inner[i + 2]));
                pure_ascii &= cp < 0x80;
                if let Some(ch) = char::from_u32(cp) {
                    out.extend_from_slice(ch.encode_utf8(&mut cbuf).as_bytes());
                }
                i += 3;
            }
            b'u' => {
                let cp = (u32::from(hex_nibble(inner[i + 1])) << 12)
                    | (u32::from(hex_nibble(inner[i + 2])) << 8)
                    | (u32::from(hex_nibble(inner[i + 3])) << 4)
                    | u32::from(hex_nibble(inner[i + 4]));
                pure_ascii &= cp < 0x80;
                if let Some(ch) = char::from_u32(cp) {
                    out.extend_from_slice(ch.encode_utf8(&mut cbuf).as_bytes());
                }
                i += 5;
            }
            b => {
                out.push(match b {
                    b'b' => 8,
                    b'f' => 12,
                    b'n' => b'\n',
                    b'r' => b'\r',
                    b't' => b'\t',
                    b'v' => 11,
                    b'0' => 0,
                    o => o,
                });
                i += 1;
            }
        }
    }
    if pure_ascii {
        node_flags::PURE_ASCII
    } else {
        0
    }
}

#[derive(Clone, Copy)]
enum Json5NumKind {
    Json(u16),
    Norm,
    Float(f64),
}

/// Validates a JSON5 number (hex `0x...`, `+`/`.`/`Infinity`/`NaN`, or standard decimal).
fn scan_json5_number(src: &[u8], start: usize) -> Result<(usize, Json5NumKind), ParseError> {
    let (lead, len) = (src[start], src.len());
    let mut p = start + usize::from(matches!(lead, b'+' | b'-'));
    if p >= len {
        return Err(err(start, ParseErrorKind::InvalidNumber));
    }
    if src[p..].starts_with(b"Infinity") {
        return Ok((
            p + 8,
            Json5NumKind::Float(if lead == b'-' {
                f64::NEG_INFINITY
            } else {
                f64::INFINITY
            }),
        ));
    }
    if src[p..].starts_with(b"NaN") {
        return Ok((p + 3, Json5NumKind::Float(f64::NAN)));
    }
    if src[p] == b'0' && matches!(src.get(p + 1), Some(b'x' | b'X')) {
        p += 2;
        let d0 = p;
        while p < len && src[p].is_ascii_hexdigit() {
            p += 1;
        }
        let mut nz = d0;
        while nz < p && src[nz] == b'0' {
            nz += 1;
        }
        if p == d0 || p - nz > crate::model::diag::MAX_RADIX_DIGITS {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
        if p - start > MAX_SCALAR_LEN {
            return Err(err(start, ParseErrorKind::NodeLimitExceeded));
        }
        return Ok((p, Json5NumKind::Norm));
    }
    let (int_start, mut has_int, mut has_frac, mut has_dot) = (p, false, false, false);
    if src[p] == b'0' {
        has_int = true;
        p += 1;
        if src.get(p).is_some_and(u8::is_ascii_digit) {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
    } else if src[p].is_ascii_digit() {
        has_int = true;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
    }
    let int_digits = p - int_start;
    if p < len && src[p] == b'.' {
        has_dot = true;
        p += 1;
        let f0 = p;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
        has_frac = p > f0;
    }
    if !has_int && !has_frac {
        return Err(err(start, ParseErrorKind::InvalidNumber));
    }
    let mut has_exp = false;
    if p < len && matches!(src[p], b'e' | b'E') {
        has_exp = true;
        p += 1 + usize::from(matches!(src.get(p + 1), Some(b'+' | b'-')));
        let e0 = p;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
        if p == e0 {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
    }
    if p - start > MAX_SCALAR_LEN {
        return Err(err(start, ParseErrorKind::NodeLimitExceeded));
    }
    let kind = if lead == b'+' || !has_int || (has_dot && !has_frac) {
        Json5NumKind::Norm
    } else if has_dot || has_exp {
        Json5NumKind::Json(node_flags::HAS_FRAC_OR_EXP)
    } else if int_digits <= 18 {
        Json5NumKind::Json(node_flags::INT_FAST)
    } else {
        Json5NumKind::Json(0)
    };
    Ok((p, kind))
}

/// Normalizes a validated non-canonical JSON5 number (`0x...`, `+...`, `.5`, `5.`) into canonical RFC 8259 decimal bytes.
fn normalize_json5_num_into(raw: &[u8], out: &mut Vec<u8>) -> u16 {
    out.clear();
    let (neg, body) = match raw[0] {
        b'-' => (true, &raw[1..]),
        b'+' => (false, &raw[1..]),
        _ => (false, raw),
    };
    if let Some(hex) = body
        .strip_prefix(b"0x")
        .or_else(|| body.strip_prefix(b"0X"))
    {
        if neg {
            out.push(b'-');
        }
        let nz = hex.iter().position(|&b| b != b'0').unwrap_or(hex.len());
        let mut digits = alloc::vec![0u8];
        for &b in &hex[nz..] {
            let mut carry = u32::from(hex_nibble(b));
            for d in &mut digits {
                let v = u32::from(*d) * 16 + carry;
                *d = (v % 10) as u8;
                carry = v / 10;
            }
            while carry > 0 {
                digits.push((carry % 10) as u8);
                carry /= 10;
            }
        }
        let s0 = out.len();
        out.extend(digits.iter().rev().map(|&d| b'0' + d));
        return if out.len() - s0 <= 18 {
            node_flags::INT_FAST
        } else {
            0
        };
    }
    let e_pos = body.iter().position(|&b| matches!(b, b'e' | b'E'));
    let mant = e_pos.map_or(body, |i| &body[..i]);
    if neg {
        out.push(b'-');
    }
    if mant.starts_with(b".") {
        out.push(b'0');
    }
    out.extend_from_slice(mant);
    if mant.ends_with(b".") {
        out.push(b'0');
    }
    if let Some(i) = e_pos {
        out.extend_from_slice(&body[i..]);
    }
    if out.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')) {
        node_flags::HAS_FRAC_OR_EXP
    } else if out.strip_prefix(b"-").unwrap_or(out).len() <= 18 {
        node_flags::INT_FAST
    } else {
        0
    }
}

#[inline(always)]
fn is_ident_start_ascii(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_' || b == b'$'
}

#[inline(always)]
fn is_ident_cont_ascii(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'$'
}

struct DepthStack {
    inline: [u8; INLINE_STACK],
    ovf: Vec<u8>,
    depth: usize,
    max_depth: usize,
}

impl DepthStack {
    #[inline]
    fn new(max_depth: usize) -> Self {
        Self {
            inline: [0; INLINE_STACK],
            ovf: Vec::new(),
            depth: 0,
            max_depth,
        }
    }
    #[inline(always)]
    fn push(&mut self, frame: u8, pos: usize) -> Result<(), ParseError> {
        if self.depth >= self.max_depth {
            return Err(err(pos, ParseErrorKind::DepthExceeded));
        }
        if self.depth < INLINE_STACK {
            self.inline[self.depth] = frame;
        } else {
            self.ovf.push(frame);
        }
        self.depth += 1;
        Ok(())
    }
    #[inline(always)]
    fn top(&self) -> Option<u8> {
        if self.depth == 0 {
            None
        } else if self.depth <= INLINE_STACK {
            Some(self.inline[self.depth - 1])
        } else {
            self.ovf.last().copied()
        }
    }
    #[inline(always)]
    fn pop(&mut self) {
        if self.depth > INLINE_STACK {
            self.ovf.pop();
        }
        self.depth -= 1;
    }
}

#[inline]
#[allow(clippy::too_many_arguments)]
fn emit_json5_str<S: DemandSink>(
    src: &[u8],
    lo: usize,
    hi: usize,
    has_esc: bool,
    role: NodeRole,
    sink: &mut S,
    regs: &mut S::Regs,
    scratch: &mut Vec<u8>,
) -> SinkAction {
    if S::IS_NOOP {
        return SinkAction::Continue;
    }
    let (nr, act) = if !has_esc {
        sink.on_scalar(
            *regs,
            lo as u64,
            (hi - lo) as u32,
            NodeKind::String,
            role,
            node_flags::PURE_ASCII,
        )
    } else {
        let fl = decode_json5_str_into(&src[lo..hi], scratch);
        sink.on_scalar_bytes(*regs, scratch, NodeKind::String, role, fl)
    };
    *regs = nr;
    act
}

#[inline]
fn scan_and_emit_obj_key<const JSON5: bool, S: DemandSink>(
    src: &[u8],
    p: usize,
    tier: IsaTier,
    sink: &mut S,
    regs: &mut S::Regs,
    scratch: &mut Vec<u8>,
) -> Option<Result<usize, ParseError>> {
    if !JSON5 {
        if src[p] != b'"' {
            return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
        }
        let (end, flags) = match cursor_scan_string_flags(src, p + 1, tier) {
            Ok(v) => v,
            Err(e) => return Some(Err(e)),
        };
        if !S::IS_NOOP {
            let (nr, act) = sink.on_scalar(
                *regs,
                (p + 1) as u64,
                (end - (p + 1)) as u32,
                NodeKind::String,
                NodeRole::Key,
                flags,
            );
            *regs = nr;
            if act == SinkAction::Abort {
                return Some(Err(err(p, ParseErrorKind::SinkAborted)));
            }
        }
        return Some(Ok(end + 1));
    }
    match src[p] {
        q @ (b'"' | b'\'') => {
            let (end_after, has_esc) = match scan_json5_string(src, p + 1, q).transpose()? {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            if emit_json5_str(
                src,
                p + 1,
                end_after - 1,
                has_esc,
                NodeRole::Key,
                sink,
                regs,
                scratch,
            ) == SinkAction::Abort
            {
                return Some(Err(err(p, ParseErrorKind::SinkAborted)));
            }
            Some(Ok(end_after))
        }
        b if is_ident_start_ascii(b) => {
            let mut q = p + 1;
            while q < src.len() && is_ident_cont_ascii(src[q]) {
                q += 1;
            }
            if matches!(src.get(q), Some(&c) if c == b'\\' || c >= 0x80) {
                return None;
            }
            if q - p > MAX_SCALAR_LEN {
                return Some(Err(err(p, ParseErrorKind::NodeLimitExceeded)));
            }
            if emit_json5_str(src, p, q, false, NodeRole::Key, sink, regs, scratch)
                == SinkAction::Abort
            {
                return Some(Err(err(p, ParseErrorKind::SinkAborted)));
            }
            Some(Ok(q))
        }
        b'\\' | 0x80..=0xFF => None,
        _ => Some(Err(err(p, ParseErrorKind::UnexpectedByte))),
    }
}

fn parse_json_ext<const JSON5: bool, S: DemandSink>(
    src: &[u8],
    max_depth: usize,
    sink: &mut S,
) -> Option<Result<usize, ParseError>> {
    let mut regs = sink.init_regs();
    let res = parse_json_ext_inner::<JSON5, S>(src, max_depth, sink, &mut regs);
    sink.finish_regs(regs);
    res
}

fn parse_json_ext_inner<const JSON5: bool, S: DemandSink>(
    src: &[u8],
    max_depth: usize,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Option<Result<usize, ParseError>> {
    if !crate::kern::utf8::validate_utf8(src) {
        return Some(Err(err(0, ParseErrorKind::InvalidUtf8)));
    }
    let tier = crate::kern::detect_tier();
    let mut p = usize::from(src.starts_with(&[0xEF, 0xBB, 0xBF])) * 3;
    let mut st = DepthStack::new(max_depth);
    let mut scratch = Vec::new();

    macro_rules! emit {
        ($pos:expr, $call:expr) => {
            if !S::IS_NOOP {
                let (nr, act) = $call;
                *regs = nr;
                if act == SinkAction::Abort {
                    return Some(Err(err($pos, ParseErrorKind::SinkAborted)));
                }
            }
        };
    }
    macro_rules! ws {
        ($pos:expr) => {
            match skip_ws::<JSON5>(src, $pos) {
                Ok(Some(np)) => np,
                Ok(None) => return None,
                Err(e) => return Some(Err(e)),
            }
        };
    }
    macro_rules! key_colon_val {
        () => {
            p = match scan_and_emit_obj_key::<JSON5, S>(src, p, tier, sink, regs, &mut scratch)? {
                Ok(np) => np,
                Err(e) => return Some(Err(e)),
            };
            p = ws!(p);
            if src.get(p) != Some(&b':') {
                return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
            }
            p = ws!(p + 1);
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
        };
    }

    p = ws!(p);
    if p >= src.len() {
        return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
    }

    'val: loop {
        let mut root_close;
        match src[p] {
            b'{' => {
                if let Err(e) = st.push(FRAME_OBJ, p) {
                    return Some(Err(e));
                }
                emit!(
                    p,
                    sink.on_open(*regs, p as u64, NodeKind::Object, NodeRole::Value)
                );
                p = ws!(p + 1);
                if p >= src.len() {
                    return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
                }
                if src[p] == b'}' {
                    emit!(p, sink.on_close(*regs, p as u64, NodeKind::Object));
                    st.pop();
                    root_close = p;
                    p += 1;
                } else {
                    key_colon_val!();
                    continue 'val;
                }
            }
            b'[' => {
                if let Err(e) = st.push(FRAME_ARR, p) {
                    return Some(Err(e));
                }
                emit!(
                    p,
                    sink.on_open(*regs, p as u64, NodeKind::Array, NodeRole::Value)
                );
                p = ws!(p + 1);
                if p >= src.len() {
                    return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
                }
                if src[p] == b']' {
                    emit!(p, sink.on_close(*regs, p as u64, NodeKind::Array));
                    st.pop();
                    root_close = p;
                    p += 1;
                } else {
                    continue 'val;
                }
            }
            b'"' if !JSON5 => match cursor_scan_string_flags(src, p + 1, tier) {
                Ok((end, flags)) => {
                    emit!(
                        p,
                        sink.on_scalar(
                            *regs,
                            (p + 1) as u64,
                            (end - (p + 1)) as u32,
                            NodeKind::String,
                            NodeRole::Value,
                            flags
                        )
                    );
                    p = end + 1;
                    root_close = p;
                }
                Err(e) => return Some(Err(e)),
            },
            q @ (b'"' | b'\'') if JSON5 => match scan_json5_string(src, p + 1, q) {
                Ok(Some((end_after, has_esc))) => {
                    if emit_json5_str(
                        src,
                        p + 1,
                        end_after - 1,
                        has_esc,
                        NodeRole::Value,
                        sink,
                        regs,
                        &mut scratch,
                    ) == SinkAction::Abort
                    {
                        return Some(Err(err(p, ParseErrorKind::SinkAborted)));
                    }
                    p = end_after;
                    root_close = p;
                }
                Ok(None) => return None,
                Err(e) => return Some(Err(e)),
            },
            b'-' | b'0'..=b'9' if !JSON5 => match cursor_scan_number(src, p) {
                Ok((end, _, flags)) => {
                    emit!(
                        p,
                        sink.on_scalar(
                            *regs,
                            p as u64,
                            (end - p) as u32,
                            NodeKind::Number,
                            NodeRole::Value,
                            flags
                        )
                    );
                    p = end;
                    root_close = p;
                }
                Err(e) => return Some(Err(e)),
            },
            b'-' | b'+' | b'.' | b'0'..=b'9' | b'I' | b'N' if JSON5 => {
                match scan_json5_number(src, p) {
                    Ok((end, nkind)) => {
                        emit!(
                            p,
                            match nkind {
                                Json5NumKind::Json(flags) => sink.on_scalar(
                                    *regs,
                                    p as u64,
                                    (end - p) as u32,
                                    NodeKind::Number,
                                    NodeRole::Value,
                                    flags
                                ),
                                Json5NumKind::Norm => {
                                    let fl = normalize_json5_num_into(&src[p..end], &mut scratch);
                                    sink.on_scalar_bytes(
                                        *regs,
                                        &scratch,
                                        NodeKind::Number,
                                        NodeRole::Value,
                                        fl,
                                    )
                                }
                                Json5NumKind::Float(f) => sink.on_typed_scalar(
                                    *regs,
                                    f.to_bits(),
                                    0,
                                    NodeKind::Float,
                                    NodeRole::Value,
                                    0
                                ),
                            }
                        );
                        p = end;
                        root_close = p;
                    }
                    Err(e) => return Some(Err(e)),
                }
            }
            b't' if src[p..].starts_with(b"true") => {
                emit!(
                    p,
                    sink.on_scalar(*regs, p as u64, 4, NodeKind::True, NodeRole::Value, 0)
                );
                p += 4;
                root_close = p;
            }
            b'f' if src[p..].starts_with(b"false") => {
                emit!(
                    p,
                    sink.on_scalar(*regs, p as u64, 5, NodeKind::False, NodeRole::Value, 0)
                );
                p += 5;
                root_close = p;
            }
            b'n' if src[p..].starts_with(b"null") => {
                emit!(
                    p,
                    sink.on_scalar(*regs, p as u64, 4, NodeKind::Null, NodeRole::Value, 0)
                );
                p += 4;
                root_close = p;
            }
            _ => return Some(Err(err(p, ParseErrorKind::UnexpectedByte))),
        }
        loop {
            p = ws!(p);
            let Some(frame) = st.top() else {
                return Some(if p == src.len() {
                    Ok(root_close)
                } else {
                    Err(err(p, ParseErrorKind::TrailingBytes))
                });
            };
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
            let (close, ckind) = if frame == FRAME_OBJ {
                (b'}', NodeKind::Object)
            } else {
                (b']', NodeKind::Array)
            };
            if src[p] == close {
                emit!(p, sink.on_close(*regs, p as u64, ckind));
                st.pop();
                root_close = p;
                p += 1;
                continue;
            }
            if src[p] != b',' {
                return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
            }
            p = ws!(p + 1);
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
            if src[p] == close {
                emit!(p, sink.on_close(*regs, p as u64, ckind));
                st.pop();
                root_close = p;
                p += 1;
                continue;
            }
            if frame == FRAME_OBJ {
                key_colon_val!();
            }
            continue 'val;
        }
    }
}

/// Strictly validates UTF-8 JSONC (RFC 8259 + `//`/`/* */` comments + trailing commas) without
/// building a CST or tape.
pub(crate) fn validate_jsonc(src: &[u8], max_depth: usize) -> Result<(), ParseError> {
    parse_json_ext::<false, _>(src, max_depth, &mut ValidateSink)
        .unwrap_or(Ok(0))
        .map(|_| ())
}

/// Fast-path zero-CST validator for ASCII-identifier JSON5 documents.
///
/// Returns `None` if the input uses non-ASCII Unicode identifiers, Unicode whitespace/line
/// terminators, or surrogate escapes so the caller falls back to the full JSON5 CST parser.
pub(crate) fn validate_json5_fast(src: &[u8], max_depth: usize) -> Option<Result<(), ParseError>> {
    parse_json_ext::<true, _>(src, max_depth, &mut ValidateSink).map(|r| r.map(|_| ()))
}

fn finish_tape_ext<'src>(
    sink: TapeSink<'src>,
    res: Result<usize, ParseError>,
) -> Result<TreeTape<'src>, ParseError> {
    match res {
        Ok(rc) => sink.finish(rc as u64),
        Err(e) => {
            if let Some(fk) = sink.failure_kind() {
                Err(ParseError::new(e.offset as usize, fk))
            } else {
                Err(e)
            }
        }
    }
}

/// Parses UTF-8 JSONC directly into a zero-copy [`TreeTape`] without constructing a CST.
pub(crate) fn parse_jsonc_tape<'src>(
    src: &'src [u8],
    max_depth: usize,
    max_nodes: usize,
) -> Result<TreeTape<'src>, ParseError> {
    let mut sink = if max_nodes > 0 {
        TapeSink::with_max_nodes(src, max_nodes)
    } else {
        TapeSink::new(src)
    };
    let res = parse_json_ext::<false, _>(src, max_depth, &mut sink).unwrap_or(Ok(0));
    finish_tape_ext(sink, res)
}

/// Fast-path zero-CST [`TreeTape`] parser for ASCII-identifier JSON5 documents.
/// Returns `None` on non-ASCII identifiers, Unicode line separators, or surrogates.
pub(crate) fn parse_json5_tape_fast<'src>(
    src: &'src [u8],
    max_depth: usize,
    max_nodes: usize,
) -> Option<Result<TreeTape<'src>, ParseError>> {
    let mut sink = if max_nodes > 0 {
        TapeSink::with_max_nodes(src, max_nodes)
    } else {
        TapeSink::new(src)
    };
    let res = parse_json_ext::<true, _>(src, max_depth, &mut sink)?;
    Some(finish_tape_ext(sink, res))
}

#[cfg(test)]
mod tests {
    use super::{validate_json5_fast, validate_jsonc};

    #[test]
    fn jsonc_valid_and_invalid_edge_cases() {
        assert!(
            validate_jsonc(
                b"// lead\n{\"a\": 1, /* mid */ \"b\": [true, false, null,],}\n",
                64
            )
            .is_ok()
        );
        assert!(validate_jsonc(b"\xEF\xBB\xBF{}", 64).is_ok());
        assert!(validate_jsonc(b"/* unclosed", 64).is_err());
        assert!(validate_jsonc(b"{\"a\": 01}", 64).is_err());
        assert!(validate_jsonc(b"{\"a\": 1} extra", 64).is_err());
        assert!(validate_jsonc(b"{a: 1}", 64).is_err());
        assert!(validate_jsonc(b"[[[1]]]", 2).is_err());
    }

    #[test]
    fn json5_valid_invalid_and_unicode_fallback() {
        assert_eq!(
            validate_json5_fast(
                b"// head\n{ $k: 'hi\\x20there', _n: +0x2a, f: .5, g: 5., inf: -Infinity, nan: +NaN, arr: [1,], }\n",
                64
            )
            .map(|r| r.is_ok()),
            Some(true)
        );
        assert_eq!(
            validate_json5_fast(b"{ a: 'unterminated }", 64).map(|r| r.is_err()),
            Some(true)
        );
        assert_eq!(
            validate_json5_fast(b"{ a: 01 }", 64).map(|r| r.is_err()),
            Some(true)
        );
        // Non-ASCII identifier key defers to full Unicode JSON5 CST parser.
        assert!(validate_json5_fast("{\u{00E9}: 1}".as_bytes(), 64).is_none());

        // CR-only `//` comment terminates at `\r` in JSONC just like CST parser.
        assert!(validate_jsonc(b"// note\r{\"a\": 1}", 64).is_ok());

        // JSON5 hex digits exceeding MAX_RADIX_DIGITS (256) rejected by fast validator.
        let mut big_hex = alloc::vec::Vec::from(&b"0x"[..]);
        big_hex.resize(2 + crate::model::diag::MAX_RADIX_DIGITS + 1, b'f');
        assert_eq!(
            validate_json5_fast(&big_hex, 64).map(|r| r.is_err()),
            Some(true)
        );

        #[cfg(feature = "cst")]
        {
            use super::super::cst::{JsonDialect, parse_json_cst};
            use crate::model::cst::source::SourceBuf;
            let bom_jsonc = b"\xEF\xBB\xBF// lead\r{\"a\": 1}\n";
            let tree = parse_json_cst(
                SourceBuf::from_utf8(bom_jsonc.to_vec()).unwrap(),
                JsonDialect::Jsonc,
            )
            .expect("JSONC CST must accept leading UTF-8 BOM matching validate_jsonc");
            assert_eq!(tree.render(), bom_jsonc);
        }
    }
}
