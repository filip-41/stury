//! Streaming record-per-line `logfmt` parser (Brandur/Heroku spec) supporting incremental
//! zero-DOM [`DemandSink`] traversal, [`TreeTape`] construction, duplicate-key policies, strict
//! escapes, and typed scalar inference.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use super::clf::{is_clf_line, parse_clf_line_into_sink};
use super::{LogfmtMode, LogfmtOptions};
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::kern::write::{find_json_escape_ascii, find_json_escape_utf8};
use crate::model::format::Duplicates;
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction,
    SourceError, SourceErrorKind, TapeSink, TreeTape, ValidateSink, decode_hex4_bytes, hex_nibble,
    node_flags,
};

/// Single decoded `logfmt` value emitted by [`parse_logfmt_record_pairs`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LogfmtValue {
    /// Explicit `null`.
    Null,
    /// Boolean (`true` / `false` or bare key).
    Bool(bool),
    /// Strict RFC 8259 ASCII decimal number text.
    Number(String),
    /// Decoded UTF-8 string.
    String(String),
}

/// Decoded `(key, value)` pair from a single `logfmt` or CLF record line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogfmtPair {
    /// Decoded UTF-8 key.
    pub key: String,
    /// Decoded value.
    pub value: LogfmtValue,
}

/// Structural summary extracted from a `logfmt`/CLF stream by [`inspect_logfmt`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LogfmtSummary {
    /// Total non-blank, non-comment records scanned.
    pub records: u64,
    /// Number of records parsed as Apache/Nginx CLF/Combined access logs.
    pub clf_records: u64,
    /// Number of records parsed as `logfmt` key/value lines.
    pub logfmt_records: u64,
    /// Number of `#` comment lines skipped.
    pub comments: u64,
    /// Keys discovered in the first 64 sampled records with their coarse inferred type name.
    pub columns: Vec<(String, &'static str)>,
}

#[derive(Clone, Copy)]
pub(crate) enum QuotedDialect {
    Logfmt,
    Clf,
}

#[derive(Clone, Copy)]
pub(crate) enum QuotedSpan {
    Raw {
        lo: usize,
        len: usize,
        flags: u16,
    },
    Decoded {
        start: usize,
        len: usize,
        flags: u16,
    },
}

#[derive(Clone, Copy)]
enum ValRef {
    Bool(bool),
    Null,
    Raw {
        lo: usize,
        len: usize,
        kind: NodeKind,
        flags: u16,
    },
    Decoded {
        start: usize,
        len: usize,
        kind: NodeKind,
        flags: u16,
    },
}

#[derive(Clone, Copy)]
struct PairRef {
    key_lo: usize,
    key_len: usize,
    key_flags: u16,
    val_end: usize,
    val: ValRef,
}

/// Single-pass SIMD ASCII/UTF-8 check returning `node_flags::PURE_ASCII` when pure ASCII.
#[inline]
pub(crate) fn validate_utf8_ascii(raw: &[u8]) -> Result<u16, ParseErrorKind> {
    if is_all_ascii(raw) {
        Ok(node_flags::PURE_ASCII)
    } else if validate_utf8(raw) {
        Ok(0)
    } else {
        Err(ParseErrorKind::InvalidUtf8)
    }
}

/// Returns `true` when `key` is a valid non-empty `logfmt` key (no ASCII control/whitespace,
/// `=`, or `"`).
#[inline]
#[must_use]
pub fn is_valid_logfmt_key(key: &[u8]) -> bool {
    !key.is_empty()
        && key
            .iter()
            .all(|&c| (c > 0x20 && c < 0x7F && c != b'=' && c != b'"') || c >= 0x80)
        && validate_utf8(key)
}

/// Returns `true` when `tok` is a strict RFC 8259 JSON decimal number (no leading zeros like
/// `007`, no `+` sign, no trailing decimal point, no hex/Inf/NaN).
#[inline]
#[must_use]
pub fn is_strict_json_number(tok: &[u8]) -> bool {
    if tok.is_empty() || !matches!(tok[0], b'-' | b'0'..=b'9') {
        return false;
    }
    let s = tok.strip_prefix(b"-").unwrap_or(tok);
    if s.is_empty() {
        return false;
    }
    let (mut i, n) = (0usize, s.len());
    if s[i] == b'0' {
        i += 1;
    } else if s[i].is_ascii_digit() {
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    } else {
        return false;
    }
    if i < n && s[i] == b'.' {
        i += 1;
        if i >= n || !s[i].is_ascii_digit() {
            return false;
        }
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    }
    if i < n && matches!(s[i], b'e' | b'E') {
        i += 1;
        if i < n && matches!(s[i], b'+' | b'-') {
            i += 1;
        }
        if i >= n || !s[i].is_ascii_digit() {
            return false;
        }
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    }
    i == n
}

#[inline]
fn is_hws(b: u8) -> bool {
    matches!(b, b' ' | b'\t')
}

#[inline]
fn is_blank_or_comment(line: &[u8], allow_comments: bool) -> bool {
    let Some(first) = line.iter().copied().find(|&b| !is_hws(b)) else {
        return true;
    };
    allow_comments && first == b'#'
}

/// Checks the `logfmt` trailing-HWS rule after a closing quote.
#[inline]
fn check_logfmt_after_quote(
    line: &[u8],
    base_off: usize,
    next: usize,
    dialect: QuotedDialect,
) -> Result<(), ParseError> {
    if matches!(dialect, QuotedDialect::Logfmt)
        && let Some(&after) = line.get(next)
        && !is_hws(after)
    {
        return Err(ParseError::new(
            base_off + next,
            ParseErrorKind::TrailingBytes,
        ));
    }
    Ok(())
}

/// Shared strict double-quoted string decoder for `logfmt` (`\uXXXX` + surrogate pairs + trailing
/// HWS guard) and Apache CLF (`\xHH`). Uses SIMD `find_json_escape_ascii` / `find_json_escape_utf8`
/// for unescaped bulk spans, enforces `MAX_SCALAR_LEN` incrementally, and rejects raw control
/// bytes `< 0x20` and `0x7F` (DEL).
pub(crate) fn decode_quoted_common(
    line: &[u8],
    base_off: usize,
    start: usize,
    scratch: &mut Vec<u8>,
    dialect: QuotedDialect,
) -> Result<(usize, QuotedSpan), ParseError> {
    let body_start = start + 1;
    let body = &line[body_start..];

    // Fast SIMD pure-ASCII scan: validates ASCII + UTF-8 + no escapes + no control chars in one pass.
    let stop_a = find_json_escape_ascii(body, b'"');
    if stop_a >= body.len() {
        return Err(ParseError::new(
            base_off + start,
            ParseErrorKind::UnexpectedEof,
        ));
    }
    let ch_a = body[stop_a];
    if ch_a == b'"' {
        if stop_a > MAX_SCALAR_LEN {
            return Err(ParseError::new(
                base_off + body_start,
                ParseErrorKind::NodeLimitExceeded,
            ));
        }
        let next = body_start + stop_a + 1;
        check_logfmt_after_quote(line, base_off, next, dialect)?;
        return Ok((
            next,
            QuotedSpan::Raw {
                lo: body_start,
                len: stop_a,
                flags: node_flags::PURE_ASCII,
            },
        ));
    }
    if ch_a < 0x20 || ch_a == 0x7F {
        return Err(ParseError::new(
            base_off + body_start + stop_a,
            ParseErrorKind::InvalidControlChar,
        ));
    }

    // Either non-ASCII UTF-8 or backslash escape was encountered at `stop_a`.
    let mut pure_ascii = ch_a == b'\\';
    let mut scan_pos = stop_a;
    if !pure_ascii {
        let rel = find_json_escape_utf8(&body[scan_pos..], b'"');
        scan_pos += rel;
        if scan_pos >= body.len() {
            return Err(ParseError::new(
                base_off + start,
                ParseErrorKind::UnexpectedEof,
            ));
        }
        let ch_u = body[scan_pos];
        if ch_u == b'"' {
            if scan_pos > MAX_SCALAR_LEN {
                return Err(ParseError::new(
                    base_off + body_start,
                    ParseErrorKind::NodeLimitExceeded,
                ));
            }
            if !validate_utf8(&body[stop_a..scan_pos]) {
                return Err(ParseError::new(
                    base_off + body_start,
                    ParseErrorKind::InvalidUtf8,
                ));
            }
            let next = body_start + scan_pos + 1;
            check_logfmt_after_quote(line, base_off, next, dialect)?;
            return Ok((
                next,
                QuotedSpan::Raw {
                    lo: body_start,
                    len: scan_pos,
                    flags: 0,
                },
            ));
        }
        if ch_u < 0x20 || ch_u == 0x7F {
            return Err(ParseError::new(
                base_off + body_start + scan_pos,
                ParseErrorKind::InvalidControlChar,
            ));
        }
    }

    // Escape-decoding path: seed `scratch` with the already-scanned unescaped prefix.
    let out_start = scratch.len();
    if scan_pos > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + body_start,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    scratch.extend_from_slice(&body[..scan_pos]);
    let mut i = body_start + scan_pos;

    while i < line.len() {
        let cur_len = scratch.len() - out_start;
        if cur_len > MAX_SCALAR_LEN {
            return Err(ParseError::new(
                base_off + body_start,
                ParseErrorKind::NodeLimitExceeded,
            ));
        }
        // Bulk-copy the next unescaped literal span using SIMD.
        let run = find_json_escape_utf8(&line[i..], b'"');
        if run > 0 {
            if cur_len + run > MAX_SCALAR_LEN {
                return Err(ParseError::new(
                    base_off + body_start,
                    ParseErrorKind::NodeLimitExceeded,
                ));
            }
            let chunk = &line[i..i + run];
            if pure_ascii && !is_all_ascii(chunk) {
                pure_ascii = false;
            }
            scratch.extend_from_slice(chunk);
            i += run;
            if i >= line.len() {
                break;
            }
        }
        let cur_len = scratch.len() - out_start;
        match line[i] {
            b'"' => {
                let dec = &scratch[out_start..];
                if !pure_ascii && !validate_utf8(dec) {
                    return Err(ParseError::new(
                        base_off + body_start,
                        ParseErrorKind::InvalidUtf8,
                    ));
                }
                let next = i + 1;
                check_logfmt_after_quote(line, base_off, next, dialect)?;
                let flags = if pure_ascii {
                    node_flags::PURE_ASCII
                } else {
                    0
                };
                return Ok((
                    next,
                    QuotedSpan::Decoded {
                        start: out_start,
                        len: dec.len(),
                        flags,
                    },
                ));
            }
            b'\\' => {
                let esc = *line.get(i + 1).ok_or_else(|| {
                    ParseError::new(base_off + start, ParseErrorKind::UnexpectedEof)
                })?;
                let simple = match esc {
                    b'"' => Some(b'"'),
                    b'\\' => Some(b'\\'),
                    b'/' => Some(b'/'),
                    b'b' => Some(0x08),
                    b'f' => Some(0x0C),
                    b'n' => Some(b'\n'),
                    b'r' => Some(b'\r'),
                    b't' => Some(b'\t'),
                    _ => None,
                };
                if let Some(ch) = simple {
                    if cur_len >= MAX_SCALAR_LEN {
                        return Err(ParseError::new(
                            base_off + body_start,
                            ParseErrorKind::NodeLimitExceeded,
                        ));
                    }
                    scratch.push(ch);
                    i += 2;
                    continue;
                }
                match (dialect, esc) {
                    (QuotedDialect::Clf, b'x') => {
                        let (Some(&h1), Some(&h2)) = (line.get(i + 2), line.get(i + 3)) else {
                            return Err(ParseError::new(
                                base_off + i + 1,
                                ParseErrorKind::InvalidEscape,
                            ));
                        };
                        let (n1, n2) = (hex_nibble(h1), hex_nibble(h2));
                        if (n1 | n2) & 0xF0 != 0 {
                            return Err(ParseError::new(
                                base_off + i + 1,
                                ParseErrorKind::InvalidEscape,
                            ));
                        }
                        if cur_len >= MAX_SCALAR_LEN {
                            return Err(ParseError::new(
                                base_off + body_start,
                                ParseErrorKind::NodeLimitExceeded,
                            ));
                        }
                        let byte = (n1 << 4) | n2;
                        if byte >= 0x80 {
                            pure_ascii = false;
                        }
                        scratch.push(byte);
                        i += 4;
                    }
                    (QuotedDialect::Logfmt, b'u') => {
                        let u_off = i + 2;
                        let Some(&[h0, h1, h2, h3]) = line.get(u_off..u_off + 4) else {
                            return Err(ParseError::new(
                                base_off + u_off,
                                ParseErrorKind::InvalidEscape,
                            ));
                        };
                        let u1 = decode_hex4_bytes(h0, h1, h2, h3).ok_or_else(|| {
                            ParseError::new(base_off + u_off, ParseErrorKind::InvalidEscape)
                        })?;
                        let next_i = i + 6;
                        let (ch, final_i) = if (0xD800..=0xDBFF).contains(&u1) {
                            if line.get(next_i) != Some(&b'\\')
                                || line.get(next_i + 1) != Some(&b'u')
                            {
                                return Err(ParseError::new(
                                    base_off + next_i,
                                    ParseErrorKind::InvalidUnicodeEscape,
                                ));
                            }
                            let l_off = next_i + 2;
                            let Some(&[l0, l1, l2, l3]) = line.get(l_off..l_off + 4) else {
                                return Err(ParseError::new(
                                    base_off + l_off,
                                    ParseErrorKind::InvalidUnicodeEscape,
                                ));
                            };
                            let u2 = decode_hex4_bytes(l0, l1, l2, l3).ok_or_else(|| {
                                ParseError::new(
                                    base_off + l_off,
                                    ParseErrorKind::InvalidUnicodeEscape,
                                )
                            })?;
                            if !(0xDC00..=0xDFFF).contains(&u2) {
                                return Err(ParseError::new(
                                    base_off + next_i,
                                    ParseErrorKind::InvalidUnicodeEscape,
                                ));
                            }
                            let cp =
                                0x10000 + ((u32::from(u1 - 0xD800)) << 10) + u32::from(u2 - 0xDC00);
                            let ch = char::from_u32(cp).ok_or_else(|| {
                                ParseError::new(
                                    base_off + next_i,
                                    ParseErrorKind::InvalidUnicodeEscape,
                                )
                            })?;
                            (ch, next_i + 6)
                        } else {
                            // Report lone low surrogate at its own escape offset (`i`).
                            let ch = char::from_u32(u32::from(u1)).ok_or_else(|| {
                                ParseError::new(base_off + i, ParseErrorKind::InvalidUnicodeEscape)
                            })?;
                            (ch, next_i)
                        };
                        if !ch.is_ascii() {
                            pure_ascii = false;
                        }
                        let mut enc = [0u8; 4];
                        let s = ch.encode_utf8(&mut enc).as_bytes();
                        if cur_len + s.len() > MAX_SCALAR_LEN {
                            return Err(ParseError::new(
                                base_off + body_start,
                                ParseErrorKind::NodeLimitExceeded,
                            ));
                        }
                        scratch.extend_from_slice(s);
                        i = final_i;
                    }
                    _ => {
                        return Err(ParseError::new(
                            base_off + i + 1,
                            ParseErrorKind::InvalidEscape,
                        ));
                    }
                }
            }
            c if c < 0x20 || c == 0x7F => {
                return Err(ParseError::new(
                    base_off + i,
                    ParseErrorKind::InvalidControlChar,
                ));
            }
            _ => {
                unreachable!("find_json_escape_utf8 stops only on quote, backslash, <0x20, or 0x7F")
            }
        }
    }
    Err(ParseError::new(
        base_off + start,
        ParseErrorKind::UnexpectedEof,
    ))
}

#[inline]
fn decode_logfmt_quoted(
    line: &[u8],
    base_off: usize,
    start: usize,
    scratch: &mut Vec<u8>,
) -> Result<(usize, ValRef), ParseError> {
    let (next, span) = decode_quoted_common(line, base_off, start, scratch, QuotedDialect::Logfmt)?;
    Ok((
        next,
        match span {
            QuotedSpan::Raw { lo, len, flags } => ValRef::Raw {
                lo,
                len,
                kind: NodeKind::String,
                flags,
            },
            QuotedSpan::Decoded { start, len, flags } => ValRef::Decoded {
                start,
                len,
                kind: NodeKind::String,
                flags,
            },
        },
    ))
}

#[inline]
fn scan_unquoted_value(
    line: &[u8],
    base_off: usize,
    start: usize,
    typed_scalars: bool,
) -> Result<(usize, ValRef), ParseError> {
    let mut i = start;
    let mut or_acc = 0u8;
    while i < line.len() && !is_hws(line[i]) {
        let c = line[i];
        if c == b'"' {
            return Err(ParseError::new(
                base_off + i,
                ParseErrorKind::UnexpectedByte,
            ));
        }
        if c < 0x20 || c == 0x7F {
            return Err(ParseError::new(
                base_off + i,
                ParseErrorKind::InvalidControlChar,
            ));
        }
        or_acc |= c;
        i += 1;
    }
    let raw = &line[start..i];
    if raw.len() > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + start,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    let flags = if or_acc < 0x80 {
        node_flags::PURE_ASCII
    } else if validate_utf8(raw) {
        0
    } else {
        return Err(ParseError::new(
            base_off + start,
            ParseErrorKind::InvalidUtf8,
        ));
    };
    if typed_scalars && flags != 0 {
        match raw {
            b"true" => return Ok((i, ValRef::Bool(true))),
            b"false" => return Ok((i, ValRef::Bool(false))),
            b"null" => return Ok((i, ValRef::Null)),
            _ if is_strict_json_number(raw) => {
                let nflags = node_flags::PURE_ASCII
                    | if raw.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')) {
                        node_flags::HAS_FRAC_OR_EXP
                    } else {
                        0
                    };
                return Ok((
                    i,
                    ValRef::Raw {
                        lo: start,
                        len: raw.len(),
                        kind: NodeKind::Number,
                        flags: nflags,
                    },
                ));
            }
            _ => {}
        }
    }
    Ok((
        i,
        ValRef::Raw {
            lo: start,
            len: raw.len(),
            kind: NodeKind::String,
            flags,
        },
    ))
}

/// Scans the next key token from `line` starting at `pos`.
/// Returns `Ok(Some((key_start, key_len, key_flags, after_key_pos)))` or `Ok(None)` at EOL.
#[inline]
fn scan_key(
    line: &[u8],
    base_off: usize,
    mut i: usize,
) -> Result<Option<(usize, usize, u16, usize)>, ParseError> {
    let n = line.len();
    while i < n && is_hws(line[i]) {
        i += 1;
    }
    if i >= n {
        return Ok(None);
    }
    let key_start = i;
    let mut or_acc = 0u8;
    while i < n && !is_hws(line[i]) && line[i] != b'=' {
        let c = line[i];
        if c == b'"' || c < 0x20 || c == 0x7F {
            return Err(ParseError::new(
                base_off + i,
                ParseErrorKind::UnexpectedByte,
            ));
        }
        or_acc |= c;
        i += 1;
    }
    let key = &line[key_start..i];
    if key.is_empty() {
        return Err(ParseError::new(
            base_off + key_start,
            ParseErrorKind::UnexpectedByte,
        ));
    }
    if key.len() > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + key_start,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    let key_flags = if or_acc < 0x80 {
        node_flags::PURE_ASCII
    } else if validate_utf8(key) {
        0
    } else {
        return Err(ParseError::new(
            base_off + key_start,
            ParseErrorKind::InvalidUtf8,
        ));
    };
    Ok(Some((key_start, key.len(), key_flags, i)))
}

#[inline]
fn scan_value(
    line: &[u8],
    base_off: usize,
    mut i: usize,
    typed_scalars: bool,
    scratch: &mut Vec<u8>,
) -> Result<(usize, ValRef), ParseError> {
    let n = line.len();
    if i < n && line[i] == b'=' {
        i += 1;
        if i >= n || is_hws(line[i]) {
            Ok((
                i,
                ValRef::Raw {
                    lo: i,
                    len: 0,
                    kind: NodeKind::String,
                    flags: node_flags::PURE_ASCII,
                },
            ))
        } else if line[i] == b'"' {
            decode_logfmt_quoted(line, base_off, i, scratch)
        } else {
            scan_unquoted_value(line, base_off, i, typed_scalars)
        }
    } else {
        Ok((i, ValRef::Bool(true)))
    }
}

#[inline]
fn emit_key_cb<S: DemandSink>(
    base_off: usize,
    key_lo: usize,
    key_len: usize,
    key_flags: u16,
    sink: &mut S,
    regs: &mut S::Regs,
) -> (usize, SinkAction) {
    let key_off = base_off + key_lo;
    let (r, act) = sink.on_scalar(
        *regs,
        key_off as u64,
        key_len as u32,
        NodeKind::String,
        NodeRole::Key,
        key_flags,
    );
    *regs = r;
    (key_off, act)
}

#[inline]
fn emit_val_cb<S: DemandSink>(
    base_off: usize,
    key_off: usize,
    val_end: usize,
    val: ValRef,
    scratch: &[u8],
    sink: &mut S,
    regs: &mut S::Regs,
) -> Result<EmitFlow, ParseError> {
    let (r, v_act) = match val {
        ValRef::Bool(true) => {
            sink.on_scalar(*regs, key_off as u64, 0, NodeKind::True, NodeRole::Value, 0)
        }
        ValRef::Bool(false) => sink.on_scalar(
            *regs,
            key_off as u64,
            0,
            NodeKind::False,
            NodeRole::Value,
            0,
        ),
        ValRef::Null => {
            sink.on_scalar(*regs, key_off as u64, 0, NodeKind::Null, NodeRole::Value, 0)
        }
        ValRef::Raw {
            lo,
            len,
            kind,
            flags,
        } => sink.on_scalar(
            *regs,
            (base_off + lo) as u64,
            len as u32,
            kind,
            NodeRole::Value,
            flags,
        ),
        ValRef::Decoded {
            start,
            len,
            kind,
            flags,
        } => sink.on_scalar_bytes(
            *regs,
            &scratch[start..start + len],
            kind,
            NodeRole::Value,
            flags,
        ),
    };
    *regs = r;
    match v_act {
        SinkAction::Continue => Ok(EmitFlow::Continue),
        SinkAction::SkipSubtree => {
            debug_assert!(
                false,
                "DemandSink returned SkipSubtree from on_scalar(Value)"
            );
            Ok(EmitFlow::Continue)
        }
        SinkAction::SkipRestOfContainer => Ok(EmitFlow::SkipRest),
        SinkAction::Stop => Ok(EmitFlow::Stop(base_off + val_end)),
        SinkAction::Abort => Err(ParseError::new(key_off, ParseErrorKind::SinkAborted)),
    }
}

enum EmitFlow {
    Continue,
    SkipRest,
    Stop(usize),
}

#[inline]
fn close_obj<S: DemandSink>(
    sink: &mut S,
    regs: &mut S::Regs,
    line_end: usize,
) -> Result<Option<usize>, ParseError> {
    let (r, c_act) = sink.on_close(*regs, line_end as u64, NodeKind::Object);
    *regs = r;
    match c_act {
        SinkAction::Continue | SinkAction::SkipRestOfContainer => Ok(None),
        SinkAction::SkipSubtree => {
            debug_assert!(false, "DemandSink returned SkipSubtree from on_close");
            Ok(None)
        }
        SinkAction::Stop => Ok(Some(line_end)),
        SinkAction::Abort => Err(ParseError::new(line_end, ParseErrorKind::SinkAborted)),
    }
}

/// Reusable lifetime-free duplicate-key lookup storing `(lo, len)` offsets into the active line:
/// linear scan up to 32 keys, then a `BTreeMap` fallback (rebuilt per line via `clear()`).
pub(crate) struct SeenKeys {
    inline: Vec<(usize, usize, usize)>,
    map: Option<BTreeMap<Vec<u8>, usize>>,
}

impl SeenKeys {
    pub(crate) fn new() -> Self {
        Self {
            inline: Vec::new(),
            map: None,
        }
    }

    #[inline]
    pub(crate) fn clear(&mut self) {
        self.inline.clear();
        if let Some(m) = &mut self.map {
            m.clear();
        }
    }

    #[inline]
    fn get(&self, line: &[u8], key: &[u8]) -> Option<usize> {
        if let Some(m) = &self.map {
            m.get(key).copied()
        } else {
            self.inline
                .iter()
                .find(|&&(lo, len, _)| &line[lo..lo + len] == key)
                .map(|&(_, _, idx)| idx)
        }
    }

    #[inline]
    fn insert(&mut self, line: &[u8], lo: usize, len: usize, idx: usize) {
        if let Some(m) = &mut self.map {
            m.insert(line[lo..lo + len].to_vec(), idx);
        } else if self.inline.len() < 32 {
            self.inline.push((lo, len, idx));
        } else {
            let mut m = BTreeMap::new();
            for &(olo, olen, oidx) in &self.inline {
                m.insert(line[olo..olo + olen].to_vec(), oidx);
            }
            m.insert(line[lo..lo + len].to_vec(), idx);
            self.inline.clear();
            self.map = Some(m);
        }
    }
}

pub(crate) struct LineScratch {
    pub(crate) bytes: Vec<u8>,
    pairs: Vec<PairRef>,
    pub(crate) seen: SeenKeys,
}

impl LineScratch {
    pub(crate) fn new() -> Self {
        Self {
            bytes: Vec::new(),
            pairs: Vec::new(),
            seen: SeenKeys::new(),
        }
    }
}

/// Parses a single `logfmt` line into `sink`:
/// - `All`, `First`, and `Refuse` stream incrementally and invoke `on_scalar(Key)` BEFORE
///   scanning/validating the associated value so `Abort`/`Stop` halts immediately and
///   `SkipSubtree` skips value callbacks while still strictly validating the value.
/// - `Last` buffers one record line with reusable `SeenKeys`/`PairRef` vectors, enforces
///   `max_nodes` on unique keys, and then emits surviving pairs honoring all [`SinkAction`]s.
fn parse_logfmt_line_into_sink<S: DemandSink>(
    line: &[u8],
    base_off: usize,
    opts: LogfmtOptions,
    sc: &mut LineScratch,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Result<Option<usize>, ParseError> {
    sc.bytes.clear();
    let line_end = base_off + line.len();
    let (r, o_act) = sink.on_open(*regs, base_off as u64, NodeKind::Object, NodeRole::Value);
    *regs = r;
    match o_act {
        SinkAction::Continue => {}
        SinkAction::SkipSubtree | SinkAction::SkipRestOfContainer => {
            let mut pos = 0usize;
            let mut unique_pairs = 0usize;
            let dedup = !matches!(opts.duplicates, Duplicates::All);
            if dedup {
                sc.seen.clear();
            }
            while let Some((klo, klen, _, after_k)) = scan_key(line, base_off, pos)? {
                let mut count_it = true;
                if dedup {
                    let key = &line[klo..klo + klen];
                    if sc.seen.get(line, key).is_some() {
                        if opts.duplicates == Duplicates::Refuse {
                            return Err(ParseError::new(
                                base_off + klo,
                                ParseErrorKind::DuplicateKey,
                            ));
                        }
                        count_it = false;
                    } else {
                        sc.seen.insert(line, klo, klen, unique_pairs);
                    }
                }
                if count_it {
                    unique_pairs += 1;
                    let nodes = 1usize.saturating_add(unique_pairs.saturating_mul(2));
                    if opts.max_nodes > 0 && nodes > opts.max_nodes {
                        return Err(ParseError::new(
                            base_off + klo,
                            ParseErrorKind::NodeLimitExceeded,
                        ));
                    }
                }
                sc.bytes.clear();
                let (next_pos, _) = scan_value(line, base_off, after_k, false, &mut sc.bytes)?;
                pos = next_pos;
            }
            return Ok(None);
        }
        SinkAction::Stop => return Ok(Some(base_off)),
        SinkAction::Abort => return Err(ParseError::new(base_off, ParseErrorKind::SinkAborted)),
    }

    if opts.duplicates == Duplicates::Last {
        sc.pairs.clear();
        sc.seen.clear();
        let mut pos = 0usize;
        while let Some((klo, klen, kflags, after_k)) = scan_key(line, base_off, pos)? {
            let (next_pos, val) =
                scan_value(line, base_off, after_k, opts.typed_scalars, &mut sc.bytes)?;
            pos = next_pos;
            let entry = PairRef {
                key_lo: klo,
                key_len: klen,
                key_flags: kflags,
                val_end: next_pos,
                val,
            };
            let key = &line[klo..klo + klen];
            if let Some(idx) = sc.seen.get(line, key) {
                sc.pairs[idx] = entry;
            } else {
                let nodes = 1usize.saturating_add((sc.pairs.len() + 1).saturating_mul(2));
                if opts.max_nodes > 0 && nodes > opts.max_nodes {
                    return Err(ParseError::new(
                        base_off + klo,
                        ParseErrorKind::NodeLimitExceeded,
                    ));
                }
                sc.seen.insert(line, klo, klen, sc.pairs.len());
                sc.pairs.push(entry);
            }
        }
        for &p in sc.pairs.iter() {
            let (key_off, k_act) =
                emit_key_cb(base_off, p.key_lo, p.key_len, p.key_flags, sink, regs);
            match k_act {
                SinkAction::Continue => {}
                SinkAction::SkipSubtree => continue,
                SinkAction::SkipRestOfContainer => break,
                SinkAction::Stop => return Ok(Some(key_off)),
                SinkAction::Abort => {
                    return Err(ParseError::new(key_off, ParseErrorKind::SinkAborted));
                }
            }
            match emit_val_cb(base_off, key_off, p.val_end, p.val, &sc.bytes, sink, regs)? {
                EmitFlow::Continue => {}
                EmitFlow::SkipRest => break,
                EmitFlow::Stop(off) => return Ok(Some(off)),
            }
        }
        return close_obj(sink, regs, line_end);
    }

    // Incremental single-pass streaming for `All`, `First`, and `Refuse` (clearing `sc.bytes` per
    // pair so working RAM stays O(largest single scalar), and calling `on_scalar(Key)` BEFORE
    // scanning/validating the associated value).
    let dedup = !matches!(opts.duplicates, Duplicates::All);
    if dedup {
        sc.seen.clear();
    }
    let mut pos = 0usize;
    let mut emitted_pairs = 0usize;
    let mut skip_rest = false;
    while let Some((klo, klen, kflags, after_k)) = scan_key(line, base_off, pos)? {
        if dedup {
            let key = &line[klo..klo + klen];
            match opts.duplicates {
                Duplicates::Refuse => {
                    if sc.seen.get(line, key).is_some() {
                        return Err(ParseError::new(
                            base_off + klo,
                            ParseErrorKind::DuplicateKey,
                        ));
                    }
                    sc.seen.insert(line, klo, klen, emitted_pairs);
                }
                Duplicates::First => {
                    if sc.seen.get(line, key).is_some() {
                        sc.bytes.clear();
                        let (next_pos, _) =
                            scan_value(line, base_off, after_k, false, &mut sc.bytes)?;
                        pos = next_pos;
                        continue;
                    }
                    sc.seen.insert(line, klo, klen, emitted_pairs);
                }
                Duplicates::All | Duplicates::Last => unreachable!(),
            }
        }
        emitted_pairs += 1;
        if opts.max_nodes > 0
            && 1usize.saturating_add(emitted_pairs.saturating_mul(2)) > opts.max_nodes
        {
            return Err(ParseError::new(
                base_off + klo,
                ParseErrorKind::NodeLimitExceeded,
            ));
        }
        sc.bytes.clear();
        if skip_rest {
            let (next_pos, _) = scan_value(line, base_off, after_k, false, &mut sc.bytes)?;
            pos = next_pos;
            continue;
        }
        let (key_off, k_act) = emit_key_cb(base_off, klo, klen, kflags, sink, regs);
        match k_act {
            SinkAction::Continue => {
                let (next_pos, val) =
                    scan_value(line, base_off, after_k, opts.typed_scalars, &mut sc.bytes)?;
                pos = next_pos;
                match emit_val_cb(base_off, key_off, next_pos, val, &sc.bytes, sink, regs)? {
                    EmitFlow::Continue => {}
                    EmitFlow::SkipRest => skip_rest = true,
                    EmitFlow::Stop(off) => return Ok(Some(off)),
                }
            }
            SinkAction::SkipSubtree => {
                let (next_pos, _) = scan_value(line, base_off, after_k, false, &mut sc.bytes)?;
                pos = next_pos;
            }
            SinkAction::SkipRestOfContainer => {
                let (next_pos, _) = scan_value(line, base_off, after_k, false, &mut sc.bytes)?;
                pos = next_pos;
                skip_rest = true;
            }
            SinkAction::Stop => return Ok(Some(key_off)),
            SinkAction::Abort => {
                return Err(ParseError::new(key_off, ParseErrorKind::SinkAborted));
            }
        }
    }
    close_obj(sink, regs, line_end)
}

#[inline]
fn line_is_clf(line: &[u8], mode: LogfmtMode) -> bool {
    match mode {
        LogfmtMode::Logfmt => false,
        LogfmtMode::Clf => true,
        LogfmtMode::Auto => is_clf_line(line),
    }
}

/// Shared CRLF-normalizing line iterator skipping blank and optional `#` comment lines, stripping
/// a leading UTF-8 BOM only when `strip_bom` is `true`, and enforcing `opts.max_depth > 0`.
fn for_each_content_line<'a, E: From<ParseError>>(
    input: &'a [u8],
    opts: LogfmtOptions,
    strip_bom: bool,
    mut on_line: impl FnMut(usize, &'a [u8]) -> Result<bool, E>,
) -> Result<(), E> {
    let mut pos = if strip_bom && input.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    while pos < input.len() {
        let nl = memchr::memchr(b'\n', &input[pos..]).map_or(input.len(), |r| pos + r);
        let raw_line = &input[pos..nl];
        let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
        if !is_blank_or_comment(line, opts.allow_comments) {
            if opts.max_depth == 0 {
                return Err(ParseError::new(pos, ParseErrorKind::DepthExceeded).into());
            }
            if !on_line(pos, line)? {
                return Ok(());
            }
        }
        pos = if nl < input.len() {
            nl + 1
        } else {
            input.len()
        };
    }
    Ok(())
}

/// Streams every non-blank, non-comment record in `input` directly into `sink` without building a
/// DOM or [`TreeTape`]. Strips a leading UTF-8 BOM.
pub fn stream_logfmt_zero_dom<S: DemandSink>(
    input: &[u8],
    opts: LogfmtOptions,
    sink: &mut S,
) -> Result<usize, ParseError> {
    stream_logfmt_zero_dom_with_bom(input, opts, true, sink)
}

/// Like [`stream_logfmt_zero_dom`], but strips a leading UTF-8 BOM only when `strip_bom` is `true`
/// (use `false` for stream chunks after offset `0`).
pub fn stream_logfmt_zero_dom_with_bom<S: DemandSink>(
    input: &[u8],
    opts: LogfmtOptions,
    strip_bom: bool,
    sink: &mut S,
) -> Result<usize, ParseError> {
    let mut regs = sink.init_regs();
    let mut stopped_at = None;
    let res = {
        let mut sc = LineScratch::new();
        for_each_content_line(input, opts, strip_bom, |pos, line| {
            let stopped = if line_is_clf(line, opts.mode) {
                parse_clf_line_into_sink(line, pos, opts.max_nodes, &mut sc.bytes, sink, &mut regs)?
            } else {
                parse_logfmt_line_into_sink(line, pos, opts, &mut sc, sink, &mut regs)?
            };
            if let Some(off) = stopped {
                stopped_at = Some(off);
                return Ok(false);
            }
            Ok(true)
        })
    };
    sink.finish_regs(regs);
    res?;
    Ok(stopped_at.unwrap_or(input.len()))
}

fn parse_err_to_source(e: ParseError) -> SourceError {
    let mut s = SourceError::from(e);
    s.format = "logfmt";
    s
}

/// Parses a single `logfmt` or CLF record into a [`TreeTape`], rejecting multiple records.
pub fn parse_logfmt_tape(input: &[u8], opts: LogfmtOptions) -> Result<TreeTape<'_>, SourceError> {
    let mut first_record: Option<(usize, &[u8])> = None;
    let mut second_off: Option<usize> = None;
    for_each_content_line::<ParseError>(input, opts, true, |pos, line| {
        if first_record.is_some() {
            second_off = Some(pos);
            return Ok(false);
        }
        first_record = Some((pos, line));
        Ok(true)
    })
    .map_err(parse_err_to_source)?;

    let Some((off, line)) = first_record else {
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Corrupt,
            "empty logfmt document",
        ));
    };
    let mut sc = LineScratch::new();
    let mut sink = TapeSink::new(input);
    let mut regs = sink.init_regs();
    let res = if line_is_clf(line, opts.mode) {
        parse_clf_line_into_sink(
            line,
            off,
            opts.max_nodes,
            &mut sc.bytes,
            &mut sink,
            &mut regs,
        )
    } else {
        parse_logfmt_line_into_sink(line, off, opts, &mut sc, &mut sink, &mut regs)
    };
    sink.finish_regs(regs);
    res.map_err(parse_err_to_source)?;
    if let Some(next_off) = second_off {
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Corrupt,
            "multiple records in single-document logfmt read",
        )
        .with_offset(next_off as u64));
    }
    sink.finish((off + line.len()) as u64)
        .map_err(parse_err_to_source)
}

/// Streams every non-blank, non-comment record in `input` as a zero-copy [`TreeTape`].
pub fn for_each_logfmt_tape<E: From<SourceError>>(
    input: &[u8],
    opts: LogfmtOptions,
    f: impl FnMut(&TreeTape<'_>) -> Result<(), E>,
) -> Result<(), E> {
    for_each_logfmt_tape_with_bom(input, opts, true, f)
}

/// Like [`for_each_logfmt_tape`], stripping a leading UTF-8 BOM only when `strip_bom` is `true`.
pub fn for_each_logfmt_tape_with_bom<E: From<SourceError>>(
    input: &[u8],
    opts: LogfmtOptions,
    strip_bom: bool,
    mut f: impl FnMut(&TreeTape<'_>) -> Result<(), E>,
) -> Result<(), E> {
    enum Step<E> {
        Parse(ParseError),
        User(E),
    }
    impl<E> From<ParseError> for Step<E> {
        fn from(e: ParseError) -> Self {
            Self::Parse(e)
        }
    }
    let mut sc = LineScratch::new();
    let res = for_each_content_line::<Step<E>>(input, opts, strip_bom, |pos, line| {
        let mut sink = TapeSink::new(input);
        let mut regs = sink.init_regs();
        let r = if line_is_clf(line, opts.mode) {
            parse_clf_line_into_sink(
                line,
                pos,
                opts.max_nodes,
                &mut sc.bytes,
                &mut sink,
                &mut regs,
            )
        } else {
            parse_logfmt_line_into_sink(line, pos, opts, &mut sc, &mut sink, &mut regs)
        };
        sink.finish_regs(regs);
        r.map_err(Step::Parse)?;
        let tape = sink
            .finish((pos + line.len()) as u64)
            .map_err(Step::Parse)?;
        f(&tape).map_err(Step::User)?;
        Ok(true)
    });
    match res {
        Ok(()) => Ok(()),
        Err(Step::Parse(e)) => Err(parse_err_to_source(e).into()),
        Err(Step::User(e)) => Err(e),
    }
}

/// Validates `input` as `logfmt` (with default [`LogfmtOptions`]).
pub fn validate_logfmt(input: &[u8]) -> Result<(), SourceError> {
    validate_logfmt_with_options(input, LogfmtOptions::default())
}

/// Validates `input` as `logfmt` or CLF using zero-allocation [`ValidateSink`].
pub fn validate_logfmt_with_options(input: &[u8], opts: LogfmtOptions) -> Result<(), SourceError> {
    validate_logfmt_with_bom(input, opts, true)
}

/// Like [`validate_logfmt_with_options`], stripping a leading UTF-8 BOM only when `strip_bom` is `true`.
pub fn validate_logfmt_with_bom(
    input: &[u8],
    opts: LogfmtOptions,
    strip_bom: bool,
) -> Result<(), SourceError> {
    let mut sink = ValidateSink;
    stream_logfmt_zero_dom_with_bom(input, opts, strip_bom, &mut sink)
        .map(|_| ())
        .map_err(parse_err_to_source)
}

/// Summarizes a `logfmt`/CLF stream (record counts, dialect split, comment count, and sampled
/// column names with coarse inferred types).
pub fn inspect_logfmt(input: &[u8], opts: LogfmtOptions) -> Result<LogfmtSummary, SourceError> {
    let mut sum = LogfmtSummary::default();
    let mut col_idx: BTreeMap<String, usize> = BTreeMap::new();
    let mut pos = if input.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    while pos < input.len() {
        let nl = memchr::memchr(b'\n', &input[pos..]).map_or(input.len(), |r| pos + r);
        let raw_line = &input[pos..nl];
        let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
        if let Some(first) = line.iter().copied().find(|&b| !is_hws(b)) {
            if opts.allow_comments && first == b'#' {
                sum.comments += 1;
            } else {
                sum.records += 1;
                if line_is_clf(line, opts.mode) {
                    sum.clf_records += 1;
                } else {
                    sum.logfmt_records += 1;
                }
                if sum.records <= 64 {
                    let pairs = parse_logfmt_record_pairs(line, pos, opts)?;
                    for p in pairs {
                        let ty = match p.value {
                            LogfmtValue::Null => "null",
                            LogfmtValue::Bool(_) => "bool",
                            LogfmtValue::Number(_) => "number",
                            LogfmtValue::String(_) => "string",
                        };
                        if let Some(&idx) = col_idx.get(&p.key) {
                            let cur = sum.columns[idx].1;
                            if cur == "null" {
                                sum.columns[idx].1 = ty;
                            } else if ty != "null" && cur != ty {
                                sum.columns[idx].1 = "mixed";
                            }
                        } else {
                            let idx = sum.columns.len();
                            col_idx.insert(p.key.clone(), idx);
                            sum.columns.push((p.key, ty));
                        }
                    }
                }
            }
        }
        pos = if nl < input.len() {
            nl + 1
        } else {
            input.len()
        };
    }
    Ok(sum)
}

/// Parses a single `logfmt` or CLF record line directly into owned [`LogfmtPair`]s via a
/// lightweight [`DemandSink`] (no [`TreeTape`] allocation, BOM-safe, exact `base_off` error
/// offsets).
pub fn parse_logfmt_record_pairs(
    line: &[u8],
    base_off: usize,
    opts: LogfmtOptions,
) -> Result<Vec<LogfmtPair>, SourceError> {
    let (bom_len, line) = line
        .strip_prefix(b"\xEF\xBB\xBF")
        .map_or((0usize, line), |r| (3usize, r));
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    if is_blank_or_comment(line, opts.allow_comments) {
        return Ok(Vec::new());
    }
    if opts.max_depth == 0 {
        return Err(parse_err_to_source(ParseError::new(
            base_off + bom_len,
            ParseErrorKind::DepthExceeded,
        )));
    }
    struct PairSink<'a> {
        line: &'a [u8],
        out: Vec<LogfmtPair>,
        pending_key: Option<String>,
    }
    impl PairSink<'_> {
        fn push_val(&mut self, kind: NodeKind, raw: &[u8]) {
            let Some(key) = self.pending_key.take() else {
                return;
            };
            let value = match kind {
                NodeKind::Null => LogfmtValue::Null,
                NodeKind::True => LogfmtValue::Bool(true),
                NodeKind::False => LogfmtValue::Bool(false),
                NodeKind::Number => LogfmtValue::Number(String::from_utf8_lossy(raw).into_owned()),
                _ => LogfmtValue::String(String::from_utf8_lossy(raw).into_owned()),
            };
            self.out.push(LogfmtPair { key, value });
        }
    }
    impl DemandSink for PairSink<'_> {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            lo: u64,
            len: u32,
            kind: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            let s = lo as usize;
            let raw = self.line.get(s..s + len as usize).unwrap_or(&[]);
            if role == NodeRole::Key {
                self.pending_key = Some(String::from_utf8_lossy(raw).into_owned());
            } else {
                self.push_val(kind, raw);
            }
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            kind: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            if role == NodeRole::Key {
                self.pending_key = Some(String::from_utf8_lossy(bytes).into_owned());
            } else {
                self.push_val(kind, bytes);
            }
            ((), SinkAction::Continue)
        }
    }
    let mut sc = LineScratch::new();
    let mut sink = PairSink {
        line,
        out: Vec::new(),
        pending_key: None,
    };
    sink.init_regs();
    let res = if line_is_clf(line, opts.mode) {
        parse_clf_line_into_sink(line, 0, opts.max_nodes, &mut sc.bytes, &mut sink, &mut ())
    } else {
        parse_logfmt_line_into_sink(line, 0, opts, &mut sc, &mut sink, &mut ())
    };
    sink.finish_regs(());
    res.map_err(|mut e| {
        e.offset = e.offset.saturating_add((base_off + bom_len) as u64);
        parse_err_to_source(e)
    })?;
    Ok(sink.out)
}

/// Shared conversion from a raw `logfmt` / `TreeTape` number token to a typed [`LogicalType`] +
/// [`ScalarValue`], requiring `f64::is_finite()` before selecting `LogicalType::Float64` so
/// overflowing exponents (e.g. `1e999`) stay exact strings instead of silently becoming `inf`.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn classify_logfmt_number(
    raw: &str,
    has_frac_or_exp: bool,
) -> (
    crate::model::columnar::LogicalType,
    crate::model::columnar::ScalarValue,
) {
    use crate::model::columnar::{LogicalType as LT, ScalarValue as SV};
    if !has_frac_or_exp {
        if let Ok(v) = raw.parse::<i64>() {
            return (LT::Int64, SV::Int64(v));
        }
        if let Ok(v) = raw.parse::<u64>() {
            return (LT::UInt64, SV::UInt64(v));
        }
    }
    if let Ok(v) = raw.parse::<f64>()
        && v.is_finite()
    {
        return (LT::Float64, SV::Float64(v));
    }
    (LT::Utf8, SV::Utf8(String::from(raw)))
}
