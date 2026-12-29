//! Streaming record-per-line `logfmt` parser (Brandur/Heroku spec) supporting incremental
//! zero-DOM [`DemandSink`] traversal, [`TreeTape`] construction, duplicate-key policies, strict
//! escapes, and typed scalar inference.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use super::clf::{
    DetectedLogFormat, is_clf_line, parse_clf_line_into_sink, sniff_log_format_with_bom,
};
use super::{LogfmtMode, LogfmtOptions};
use crate::kern::logfmt::{
    BlockCarry, FastBlock64, classify_batch_64, classify_tail_64, slice_has_non_crlf_ctrl,
};
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::kern::write::{find_json_escape_ascii, find_json_escape_utf8};
use crate::kern::{ClampedTier, prefix_xor_u64};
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
pub(super) fn is_blank_or_comment(line: &[u8], allow_comments: bool) -> bool {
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
struct SeenKeys {
    inline: Vec<(usize, usize, usize)>,
    map: Option<BTreeMap<Vec<u8>, usize>>,
}

impl SeenKeys {
    fn new() -> Self {
        Self {
            inline: Vec::new(),
            map: None,
        }
    }

    #[inline]
    fn clear(&mut self) {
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
    seen: SeenKeys,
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
pub(super) fn parse_logfmt_line_into_sink<S: DemandSink>(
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

/// Compact 8-byte staged value descriptor packing byte length and token flags.
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub(super) struct RawValSpan {
    /// Byte offset inside the active buffer (or morsel slice).
    pub offset: u32,
    /// bits `[28:0]` = byte len, bit 29 = `QUOTED`, bit 30 = `ESCAPED`, bit 31 = `BARE`.
    pub meta: u32,
}

impl RawValSpan {
    pub const LEN_MASK: u32 = 0x1FFF_FFFF;
    pub const QUOTED: u32 = 1 << 29;
    pub const ESCAPED: u32 = 1 << 30;
    pub const BARE: u32 = 1 << 31;

    #[inline(always)]
    pub const fn new(offset: usize, len: usize, flags: u32) -> Self {
        debug_assert!(offset <= u32::MAX as usize);
        debug_assert!(len <= Self::LEN_MASK as usize);
        debug_assert!((flags & Self::LEN_MASK) == 0);
        Self {
            offset: offset as u32,
            meta: (len as u32) | flags,
        }
    }

    #[inline(always)]
    pub const fn len(self) -> usize {
        (self.meta & Self::LEN_MASK) as usize
    }

    #[inline(always)]
    pub const fn is_quoted(self) -> bool {
        (self.meta & Self::QUOTED) != 0
    }

    #[inline(always)]
    pub const fn has_escape(self) -> bool {
        (self.meta & Self::ESCAPED) != 0
    }

    #[inline(always)]
    pub const fn is_bare(self) -> bool {
        (self.meta & Self::BARE) != 0
    }

    #[inline(always)]
    pub const fn start(self) -> usize {
        self.offset as usize
    }

    #[inline(always)]
    pub const fn end(self) -> usize {
        (self.offset as usize) + self.len()
    }
}

/// Shifted 64-bit view across two adjacent 64-byte [`FastBlock64`] windows (strictly `shift < 64`).
///
/// Lowers to 4 branchless ALU instructions on ARM64 (`lsr` + `lsl #1` + `mvn` + `lsl` + `orr`)
/// and exact zero-branch behavior for every `shift` in `0..=63` (note `(hi << 1) << 63 == 0`).
#[inline(always)]
const fn funnel64(lo: u64, hi: u64, shift: u32) -> u64 {
    let s = shift & 63;
    (lo >> s) | ((hi << 1) << (63 - s))
}

const LEX_BATCH_BLOCKS: usize = 16;

/// Two-block 128-bit funnel lexer cursor backed by an L1-hot 16-block (1 KiB) batched Stage-1
/// ring buffer (`classify_batch_64`).
///
/// Resolves >99% of `key=value` pairs inside a single register window without per-block function
/// calls, while checking control bytes / unterminated quotes / non-ASCII once per 1 KiB batch.
pub(super) struct FunnelLexer128<'a> {
    buf: &'a [u8],
    tier: ClampedTier,
    carry: BlockCarry,
    /// Pre-classified 48-byte full-block masks (`lo` = `ring[ridx]`, `hi` = `ring[ridx + 1]`).
    /// Sized to `LEX_BATCH_BLOCKS + 2` so `ring[ridx]` and `ring[ridx + 1]` are always in-bounds
    /// and zeroed at EOF without wraparound masking.
    ring: [FastBlock64; LEX_BATCH_BLOCKS + 2],
    /// Valid-lane masks for `lo` and `hi` (always `u64::MAX` except final tail / EOF).
    vm_lo: u64,
    vm_hi: u64,
    /// Byte offset of `ring[ridx]` in `buf`.
    block_base: usize,
    /// Index of `lo` inside `ring` (`0..=rlen`).
    ridx: usize,
    /// Number of valid full/tail blocks currently populated in `ring` (excluding sentinels).
    rlen: usize,
    /// Byte offset where the next `classify_batch_64` refill should start.
    refill_off: usize,
    /// Current bit offset inside `lo` (`0..64`).
    lane: u32,
    /// Per-block anomaly bitmask (`bit i` set iff `ring[i]` has a control/quote anomaly).
    anom_mask: u64,
    /// Cached `(anom_mask & (3 << ridx)) != 0`, updated only on block transitions / refill / seek.
    cur_anom: bool,
    /// `true` if any batch scanned since the start of the current line contained a non-ASCII byte.
    line_non_ascii: bool,
    /// `true` if `buf` has reached EOF during refill.
    at_eof_refill: bool,
}

impl<'a> FunnelLexer128<'a> {
    #[inline]
    pub(super) fn new(buf: &'a [u8], start: usize) -> Self {
        let tier = ClampedTier::detect();
        let mut lex = Self {
            buf,
            tier,
            carry: BlockCarry::default(),
            ring: [FastBlock64::default(); LEX_BATCH_BLOCKS + 2],
            vm_lo: 0,
            vm_hi: 0,
            block_base: start,
            ridx: 0,
            rlen: 0,
            refill_off: start,
            lane: 0,
            anom_mask: 0,
            cur_anom: false,
            line_non_ascii: false,
            at_eof_refill: false,
        };
        lex.refill_batch(LEX_BATCH_BLOCKS);
        lex.sync_vms();
        lex
    }

    #[inline(always)]
    fn sync_anom(&mut self) {
        let ri = self.ridx.min(LEX_BATCH_BLOCKS);
        self.cur_anom |= (self.anom_mask & (3u64 << ri)) != 0;
    }

    #[inline(always)]
    fn sync_vms(&mut self) {
        let b0 = self.block_base;
        let len = self.buf.len();
        self.vm_lo = if b0 >= len {
            0
        } else if len - b0 >= 64 {
            u64::MAX
        } else {
            (1u64 << (len - b0)) - 1
        };
        let b1 = b0.saturating_add(64);
        self.vm_hi = if b1 >= len {
            0
        } else if len - b1 >= 64 {
            u64::MAX
        } else {
            (1u64 << (len - b1)) - 1
        };
    }

    #[inline(never)]
    fn refill_batch(&mut self, max_blocks: usize) {
        let len = self.buf.len();
        // Sticky-accumulate the outgoing batch's ASCII status into the current line before
        // resetting `carry.non_ascii_acc` for the incoming batch so lines straddling a refill
        // boundary never drop an earlier non-ASCII byte.
        self.line_non_ascii |= !self.carry.is_all_ascii();
        if self.refill_off >= len {
            self.ring[0] = FastBlock64::default();
            self.ring[1] = FastBlock64::default();
            self.ridx = 0;
            self.rlen = 0;
            self.anom_mask = 0;
            self.carry.non_ascii_acc = 0;
            self.at_eof_refill = true;
            return;
        }
        // Carry over the current `lo` block (`ring[ridx]`) into `ring[0]` so `ring[1]` receives
        // the next block at `self.refill_off`.
        let (dst_off, lo_anom, lo_non_ascii) = if self.rlen > 0 && self.ridx < self.rlen {
            let la = (self.anom_mask >> self.ridx) & 1;
            let lna = if self.carry.is_all_ascii() {
                false
            } else {
                let end = self.block_base.saturating_add(64).min(len);
                self.block_base < end && !is_all_ascii(&self.buf[self.block_base..end])
            };
            self.ring[0] = self.ring[self.ridx];
            (1usize, la, lna)
        } else {
            (0usize, 0u64, false)
        };
        self.carry.non_ascii_acc = if lo_non_ascii { 0x80 } else { 0 };
        let cap = max_blocks.min(LEX_BATCH_BLOCKS);
        let rem = &self.buf[self.refill_off..];
        let (filled, anom) = classify_batch_64(
            rem,
            &mut self.ring[dst_off..cap.max(dst_off)],
            &mut self.carry,
            self.tier,
        );
        self.refill_off += filled * 64;
        let mut total = dst_off + filled;
        let mut tail_bit = 0u64;
        if total < cap && self.refill_off < len {
            let prev_in_q = self.carry.prev_in_quote;
            let tail = &self.buf[self.refill_off..];
            let tm = classify_tail_64(tail, &mut self.carry, self.tier);
            let bad_tail = if tm.bad_quote_nl != 0 {
                true
            } else if tm.has_ctrl {
                let in_q = prefix_xor_u64(tm.unesc_quote) ^ prev_in_q;
                slice_has_non_crlf_ctrl(tail, 0, tail.len(), in_q)
            } else {
                false
            };
            if bad_tail {
                tail_bit = 1u64 << total;
            }
            self.ring[total] = FastBlock64 {
                raw_quote: tm.raw_quote,
                unesc_quote: tm.unesc_quote,
                bs_mask: tm.bs_mask,
                unq_ws: tm.unq_ws,
                unq_nl: tm.unq_nl,
                unq_eq: tm.unq_eq,
            };
            self.refill_off = len;
            total += 1;
            self.at_eof_refill = true;
        } else if self.refill_off >= len {
            self.at_eof_refill = true;
        }
        // Guarantee two zeroed sentinel slots past `total` so `lo = ring[ridx]` and
        // `hi = ring[ridx + 1]` are always safe and zeroed at EOF.
        self.ring[total] = FastBlock64::default();
        self.ring[total + 1] = FastBlock64::default();
        self.ridx = 0;
        self.rlen = total;
        self.anom_mask = lo_anom | (anom << dst_off) | tail_bit;
        self.line_non_ascii |= !self.carry.is_all_ascii();
        self.sync_anom();
    }

    /// Resets per-line non-ASCII tracking to the active batch's ASCII status at a line boundary.
    #[inline(always)]
    pub(super) fn begin_line(&mut self) {
        self.line_non_ascii = !self.carry.is_all_ascii();
    }

    #[inline(always)]
    pub(super) const fn pos(&self) -> usize {
        self.block_base + self.lane as usize
    }

    #[inline(always)]
    pub(super) const fn is_eof(&self) -> bool {
        self.pos() >= self.buf.len()
    }

    #[inline(always)]
    pub(super) const fn is_all_ascii(&self) -> bool {
        !self.line_non_ascii && self.carry.is_all_ascii()
    }

    #[inline(always)]
    pub(super) const fn has_block_anomaly(&self) -> bool {
        self.cur_anom
    }

    #[inline(always)]
    fn lo(&self) -> &FastBlock64 {
        let ri = self.ridx.min(LEX_BATCH_BLOCKS);
        &self.ring[ri]
    }
    #[inline(always)]
    fn hi(&self) -> &FastBlock64 {
        let ri = self.ridx.min(LEX_BATCH_BLOCKS);
        &self.ring[ri + 1]
    }

    #[inline(always)]
    fn win_ws(&self) -> u64 {
        funnel64(self.lo().unq_ws, self.hi().unq_ws, self.lane)
    }
    #[inline(always)]
    pub(super) fn win_nl(&self) -> u64 {
        funnel64(self.lo().unq_nl, self.hi().unq_nl, self.lane)
    }
    #[inline(always)]
    fn win_vm(&self) -> u64 {
        funnel64(self.vm_lo, self.vm_hi, self.lane)
    }

    #[inline(always)]
    pub(super) fn advance(&mut self, step: u32) {
        let nl = self.lane + step;
        if nl < 64 {
            self.lane = nl;
        } else if nl < 128 && self.ridx + 2 < self.rlen && self.vm_hi == u64::MAX {
            self.block_base += 64;
            self.ridx += 1;
            self.lane = nl - 64;
            self.sync_anom();
            if self.block_base + 128 > self.buf.len() {
                self.sync_vms();
            }
        } else {
            self.advance_slow(nl);
        }
    }

    #[inline(never)]
    fn advance_slow(&mut self, mut nl: u32) {
        while nl >= 64 {
            self.block_base += 64;
            nl -= 64;
            self.ridx += 1;
            if self.ridx + 1 >= self.rlen && !self.at_eof_refill {
                self.refill_batch(LEX_BATCH_BLOCKS);
            } else if self.ridx > self.rlen {
                self.ridx = self.rlen;
            }
            self.sync_anom();
            self.sync_vms();
        }
        self.lane = nl;
    }

    /// Resets the cursor directly to an arbitrary byte offset `new_pos` (e.g. after a cold
    /// fallback line). Uses a small 2-block refill to avoid 1 KiB re-scan amplification on
    /// consecutive fallback lines.
    #[inline(never)]
    pub(super) fn seek(&mut self, new_pos: usize) {
        self.carry.prev_odd_bs = 0;
        self.carry.prev_in_quote = 0;
        self.carry.non_ascii_acc = 0;
        self.block_base = new_pos;
        self.refill_off = new_pos;
        self.ridx = 0;
        self.rlen = 0;
        self.lane = 0;
        self.anom_mask = 0;
        self.cur_anom = false;
        self.line_non_ascii = false;
        self.at_eof_refill = false;
        self.refill_batch(2);
        self.sync_vms();
    }

    /// Skips horizontal whitespace (`' '`, `'\t'`, `'\r'`) outside quotes.
    #[inline(always)]
    pub(super) fn skip_ws(&mut self) {
        loop {
            let ws = self.win_ws();
            let vm = self.win_vm();
            let d = ((!ws) & vm).trailing_zeros();
            if d < 64 {
                self.advance(d);
                return;
            }
            if vm != u64::MAX {
                self.advance(vm.count_ones());
                return;
            }
            self.advance(64);
            if self.cur_anom {
                return;
            }
        }
    }

    /// Skips the current record through its terminating `'\n'` (or EOF if unterminated).
    #[inline]
    pub(super) fn skip_to_eol_and_consume(&mut self) {
        loop {
            let nl = self.win_nl();
            if nl != 0 {
                let d = nl.trailing_zeros();
                self.advance(d + 1);
                return;
            }
            let vm = self.win_vm();
            if vm != u64::MAX {
                self.advance(vm.count_ones());
                return;
            }
            self.advance(64);
        }
    }

    /// Reads the next `(key_start, key_len, val_span)` inside a single fused 64-byte funnel window
    /// (5 `funnel64` calls and 1 `advance()` per unquoted pair).
    #[inline(always)]
    pub(super) fn next_pair_fast(&mut self) -> Result<Option<(usize, usize, RawValSpan)>, ()> {
        let mut ri = self.ridx.min(LEX_BATCH_BLOCKS);
        let mut lo = &self.ring[ri];
        let mut hi = &self.ring[ri + 1];
        let mut shift = self.lane;
        let mut vm = funnel64(self.vm_lo, self.vm_hi, shift);
        let mut ws = funnel64(lo.unq_ws, hi.unq_ws, shift);
        if (ws & 1) != 0 {
            let d_ws = ((!ws) & vm).trailing_zeros();
            if d_ws < 64 {
                self.advance(d_ws);
            } else {
                self.skip_ws();
            }
            if self.cur_anom {
                return Err(());
            }
            ri = self.ridx.min(LEX_BATCH_BLOCKS);
            lo = &self.ring[ri];
            hi = &self.ring[ri + 1];
            shift = self.lane;
            vm = funnel64(self.vm_lo, self.vm_hi, shift);
            ws = funnel64(lo.unq_ws, hi.unq_ws, shift);
        }
        let nl = funnel64(lo.unq_nl, hi.unq_nl, shift);
        if (nl & 1) != 0 || (vm & 1) == 0 {
            return Ok(None);
        }
        let eq = funnel64(lo.unq_eq, hi.unq_eq, shift);
        if (eq & 1) != 0 {
            return Err(());
        }
        let rq = funnel64(lo.raw_quote, hi.raw_quote, shift);
        let klen = (eq | ws | nl | !vm).trailing_zeros();
        if klen == 0 || klen >= 63 {
            return Err(());
        }
        if (rq & ((1u64 << klen) - 1)) != 0 {
            return Err(());
        }
        let k_start = self.pos();
        if ((eq >> klen) & 1) == 0 {
            let step = klen + u32::from(((ws >> klen) & 1) != 0);
            self.advance(step);
            if self.cur_anom {
                return Err(());
            }
            return Ok(Some((
                k_start,
                klen as usize,
                RawValSpan::new(k_start, 0, RawValSpan::BARE),
            )));
        }
        let v_off = klen + 1;
        let v_start = k_start + v_off as usize;
        if ((rq >> v_off) & 1) == 0 {
            let vlen = ((ws | nl | !vm) >> v_off).trailing_zeros();
            let end_off = v_off + vlen;
            if end_off >= 64 {
                self.advance(v_off);
                if self.cur_anom {
                    return Err(());
                }
                let vs = self.read_value_fast()?;
                return Ok(Some((k_start, klen as usize, vs)));
            }
            if vlen > 0 && ((rq >> v_off) & ((1u64 << vlen) - 1)) != 0 {
                return Err(());
            }
            let step = end_off + u32::from(((ws >> end_off) & 1) != 0);
            self.advance(step);
            if self.cur_anom {
                return Err(());
            }
            Ok(Some((
                k_start,
                klen as usize,
                RawValSpan::new(v_start, vlen as usize, 0),
            )))
        } else {
            if v_off >= 63 {
                self.advance(v_off);
                if self.cur_anom {
                    return Err(());
                }
                let vs = self.read_value_fast()?;
                return Ok(Some((k_start, klen as usize, vs)));
            }
            let uq = funnel64(lo.unesc_quote, hi.unesc_quote, shift);
            let q_tail = uq >> (v_off + 1);
            let vlen = q_tail.trailing_zeros();
            let end_off = v_off + vlen + 2;
            if end_off >= 64 {
                self.advance(v_off);
                if self.cur_anom {
                    return Err(());
                }
                let vs = self.read_value_fast()?;
                return Ok(Some((k_start, klen as usize, vs)));
            }
            if (((ws | nl | !vm) >> end_off) & 1) == 0 {
                return Err(());
            }
            let bs = funnel64(lo.bs_mask, hi.bs_mask, shift);
            let span_mask = if vlen == 0 {
                0
            } else {
                ((1u64 << vlen) - 1) << (v_off + 1)
            };
            let esc_flag = if (bs & span_mask) != 0 {
                RawValSpan::ESCAPED
            } else {
                0
            };
            let step = end_off + u32::from(((ws >> end_off) & 1) != 0);
            self.advance(step);
            if self.cur_anom {
                return Err(());
            }
            Ok(Some((
                k_start,
                klen as usize,
                RawValSpan::new(v_start + 1, vlen as usize, RawValSpan::QUOTED | esc_flag),
            )))
        }
    }

    /// Scans the next unquoted key inside a 64-byte funnel window.
    #[cfg(feature = "__columnar")]
    #[inline(always)]
    pub(super) fn next_key_fast(&mut self) -> Result<Option<(usize, usize, bool)>, ()> {
        let mut ri = self.ridx.min(LEX_BATCH_BLOCKS);
        let mut lo = &self.ring[ri];
        let mut hi = &self.ring[ri + 1];
        let mut shift = self.lane;
        let mut vm = funnel64(self.vm_lo, self.vm_hi, shift);
        let mut ws = funnel64(lo.unq_ws, hi.unq_ws, shift);
        if (ws & 1) != 0 {
            let d_ws = ((!ws) & vm).trailing_zeros();
            if d_ws < 64 {
                self.advance(d_ws);
            } else {
                self.skip_ws();
            }
            if self.cur_anom {
                return Err(());
            }
            ri = self.ridx.min(LEX_BATCH_BLOCKS);
            lo = &self.ring[ri];
            hi = &self.ring[ri + 1];
            shift = self.lane;
            vm = funnel64(self.vm_lo, self.vm_hi, shift);
            ws = funnel64(lo.unq_ws, hi.unq_ws, shift);
        }
        let nl = funnel64(lo.unq_nl, hi.unq_nl, shift);
        if (nl & 1) != 0 || (vm & 1) == 0 {
            return Ok(None);
        }
        let eq = funnel64(lo.unq_eq, hi.unq_eq, shift);
        if (eq & 1) != 0 {
            return Err(());
        }
        let rq = funnel64(lo.raw_quote, hi.raw_quote, shift);
        let klen = (eq | ws | nl | !vm).trailing_zeros();
        if klen == 0 || klen >= 63 {
            return Err(());
        }
        if (rq & ((1u64 << klen) - 1)) != 0 {
            return Err(());
        }
        let k_start = self.pos();
        let has_eq = ((eq >> klen) & 1) != 0;
        let step = if has_eq {
            klen + 1
        } else {
            klen + u32::from(((ws >> klen) & 1) != 0)
        };
        self.advance(step);
        if self.cur_anom {
            return Err(());
        }
        Ok(Some((k_start, klen as usize, has_eq)))
    }

    /// Skips an unprojected value immediately after `=` in a single `trailing_zeros()` jump,
    /// returning `Err(())` if the value contains backslash escapes or crosses the 64-byte window.
    #[cfg(feature = "__columnar")]
    #[inline(always)]
    pub(super) fn skip_value_fast(&mut self) -> Result<(), ()> {
        let vs = self.read_value_fast()?;
        if vs.has_escape() { Err(()) } else { Ok(()) }
    }

    /// Parses a value immediately after `=` inside the 64-byte window, returning `RawValSpan` and
    /// fusing a single trailing space/tab.
    #[inline(always)]
    pub(super) fn read_value_fast(&mut self) -> Result<RawValSpan, ()> {
        let ri = self.ridx.min(LEX_BATCH_BLOCKS);
        let lo = &self.ring[ri];
        let hi = &self.ring[ri + 1];
        let shift = self.lane;
        let vm = funnel64(self.vm_lo, self.vm_hi, shift);
        let rq = funnel64(lo.raw_quote, hi.raw_quote, shift);
        let ws = funnel64(lo.unq_ws, hi.unq_ws, shift);
        let nl = funnel64(lo.unq_nl, hi.unq_nl, shift);
        let v_start = self.pos();
        if (rq & 1) == 0 {
            let vlen = (ws | nl | !vm).trailing_zeros();
            if vlen >= 64 {
                return Err(());
            }
            if vlen > 0 && (rq & ((1u64 << vlen) - 1)) != 0 {
                return Err(());
            }
            let step = vlen + u32::from(((ws >> vlen) & 1) != 0);
            self.advance(step);
            if self.cur_anom {
                return Err(());
            }
            Ok(RawValSpan::new(v_start, vlen as usize, 0))
        } else {
            let uq = funnel64(lo.unesc_quote, hi.unesc_quote, shift);
            let vlen = (uq >> 1).trailing_zeros();
            let end_off = vlen + 2;
            if end_off >= 64 {
                return Err(());
            }
            if (((ws | nl | !vm) >> end_off) & 1) == 0 {
                return Err(());
            }
            let bs = funnel64(lo.bs_mask, hi.bs_mask, shift);
            let span_mask = if vlen == 0 {
                0
            } else {
                ((1u64 << vlen) - 1) << 1
            };
            let esc_flag = if (bs & span_mask) != 0 {
                RawValSpan::ESCAPED
            } else {
                0
            };
            let step = end_off + u32::from(((ws >> end_off) & 1) != 0);
            self.advance(step);
            if self.cur_anom {
                return Err(());
            }
            Ok(RawValSpan::new(
                v_start + 1,
                vlen as usize,
                RawValSpan::QUOTED | esc_flag,
            ))
        }
    }
}

/// Loads up to 8 bytes at `buf[off..off+len]` as a masked little-endian `u64` (single load when
/// `off + 8 <= buf.len()`).
#[inline(always)]
pub(super) fn load_u64_masked(buf: &[u8], off: usize, len: usize) -> u64 {
    debug_assert!(len <= 8);
    if off + 8 <= buf.len() {
        let w = u64::from_le_bytes([
            buf[off],
            buf[off + 1],
            buf[off + 2],
            buf[off + 3],
            buf[off + 4],
            buf[off + 5],
            buf[off + 6],
            buf[off + 7],
        ]);
        if len == 8 {
            w
        } else {
            w & ((1u64 << (len * 8)) - 1)
        }
    } else {
        let mut raw = [0u8; 8];
        raw[..len].copy_from_slice(&buf[off..off + len]);
        u64::from_le_bytes(raw)
    }
}

/// Fast single-pass classifier for unquoted `logfmt` scalars (`true`, `false`, `null`, or strict
/// RFC 8259 decimal number). Returns `(NodeKind, extra_flags)`.
#[inline(always)]
pub(super) fn classify_unquoted_scalar(raw: &[u8]) -> (NodeKind, u16) {
    let len = raw.len();
    if len == 0 {
        return (NodeKind::String, 0);
    }
    let b0 = raw[0];
    match b0 {
        b'0'..=b'9' | b'-' => {
            // Every RFC 8259 JSON number ends with an ASCII digit (rejects ISO timestamps in 1 op).
            if !raw[len - 1].is_ascii_digit() {
                return (NodeKind::String, 0);
            }
            // Fast inline path for common short positive integers with no leading zero.
            if (b'1'..=b'9').contains(&b0) && len <= 9 {
                let mut ok = true;
                for &b in &raw[1..] {
                    if !b.is_ascii_digit() {
                        ok = false;
                        break;
                    }
                }
                if ok {
                    return (NodeKind::Number, 0);
                }
            }
            if is_strict_json_number(raw) {
                let frac = if raw.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')) {
                    node_flags::HAS_FRAC_OR_EXP
                } else {
                    0
                };
                (NodeKind::Number, frac)
            } else {
                (NodeKind::String, 0)
            }
        }
        b't' if len == 4 && raw == b"true" => (NodeKind::True, 0),
        b'f' if len == 5 && raw == b"false" => (NodeKind::False, 0),
        b'n' if len == 4 && raw == b"null" => (NodeKind::Null, 0),
        _ => (NodeKind::String, 0),
    }
}

/// Streams the entire `input` record-by-record directly into `sink` using [`FunnelLexer128`] for
/// `stream_logfmt_zero_dom` under `Duplicates::Last` (stack-staged up to 32 fields with a 64-bit
/// 2-hash duplicate signature filter — zero heap allocation on normal lines).
fn stream_fast_last<S: DemandSink>(
    input: &[u8],
    start: usize,
    opts: LogfmtOptions,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Result<Option<usize>, ParseError> {
    #[derive(Clone, Copy, Default)]
    struct FastPair {
        k_start: u32,
        k_len: u32,
        val: RawValSpan,
    }

    let mut lex = FunnelLexer128::new(input, start);
    let mut pairs = [FastPair::default(); 32];
    let mut sc: Option<LineScratch> = None;

    while !lex.is_eof() {
        lex.begin_line();
        let line_start = lex.pos();
        let mut fallback = lex.has_block_anomaly();
        let mut content_start = line_start;
        if !fallback {
            // Fast skip leading horizontal whitespace.
            lex.skip_ws();
            fallback = lex.has_block_anomaly();
            if !fallback && lex.is_eof() {
                break;
            }
            if !fallback {
                if (lex.win_nl() & 1) != 0 {
                    lex.advance(1);
                    continue;
                }
                if opts.allow_comments && input[lex.pos()] == b'#' {
                    lex.skip_to_eol_and_consume();
                    continue;
                }
                if opts.max_depth == 0 {
                    return Err(ParseError::new(line_start, ParseErrorKind::DepthExceeded));
                }
                content_start = lex.pos();
            }
        }
        let mut count = 0usize;
        let mut seen_sig = 0u64;

        if !fallback {
            loop {
                match lex.next_pair_fast() {
                    Ok(Some((ks, kl, vs))) => {
                        if vs.has_escape() {
                            fallback = true;
                            break;
                        }
                        let w0 = load_u64_masked(input, ks, kl.min(8));
                        let h = w0.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ (kl as u64);
                        let sig = (1u64 << (h >> 58)) | (1u64 << ((h >> 52) & 63));
                        let mut dup_idx = None;
                        if (seen_sig & sig) == sig {
                            for (i, p) in pairs[..count].iter().enumerate() {
                                if p.k_len as usize == kl
                                    && ((kl <= 8
                                        && load_u64_masked(input, p.k_start as usize, kl) == w0)
                                        || (kl > 8
                                            && input[p.k_start as usize..p.k_start as usize + kl]
                                                == input[ks..ks + kl]))
                                {
                                    dup_idx = Some(i);
                                    break;
                                }
                            }
                        }
                        let entry = FastPair {
                            k_start: ks as u32,
                            k_len: kl as u32,
                            val: vs,
                        };
                        if let Some(i) = dup_idx {
                            pairs[i] = entry;
                        } else if count < 32 {
                            if opts.max_nodes > 0 && 1usize + (count + 1) * 2 > opts.max_nodes {
                                fallback = true;
                                break;
                            }
                            seen_sig |= sig;
                            pairs[count] = entry;
                            count += 1;
                        } else {
                            fallback = true;
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(()) => {
                        fallback = true;
                        break;
                    }
                }
                if lex.has_block_anomaly() {
                    fallback = true;
                    break;
                }
            }
        }

        if fallback {
            let nl =
                memchr::memchr(b'\n', &input[line_start..]).map_or(input.len(), |r| line_start + r);
            let raw_line = &input[line_start..nl];
            let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            if !is_blank_or_comment(line, opts.allow_comments) {
                if opts.max_depth == 0 {
                    return Err(ParseError::new(line_start, ParseErrorKind::DepthExceeded));
                }
                let line_sc = sc.get_or_insert_with(LineScratch::new);
                let stopped = if line_is_clf(line, opts.mode) {
                    parse_clf_line_into_sink(
                        line,
                        line_start,
                        opts.max_nodes,
                        &mut line_sc.bytes,
                        sink,
                        regs,
                    )?
                } else {
                    parse_logfmt_line_into_sink(line, line_start, opts, line_sc, sink, regs)?
                };
                if let Some(off) = stopped {
                    return Ok(Some(off));
                }
            }
            let next_pos = if nl < input.len() {
                nl + 1
            } else {
                input.len()
            };
            lex.seek(next_pos);
            continue;
        }

        // Non-ASCII byte check: if any non-ASCII byte occurred in scanned blocks, verify UTF-8
        // on this line; if invalid, delegate to scalar parser for exact error offset.
        let mut line_end = lex.pos();
        if line_end > content_start && input[line_end - 1] == b'\r' {
            line_end -= 1;
        }
        let ascii_line = lex.is_all_ascii() || is_all_ascii(&input[content_start..line_end]);
        if !ascii_line && !validate_utf8(&input[content_start..line_end]) {
            let nl =
                memchr::memchr(b'\n', &input[line_start..]).map_or(input.len(), |r| line_start + r);
            let line = input[line_start..nl]
                .strip_suffix(b"\r")
                .unwrap_or(&input[line_start..nl]);
            let line_sc = sc.get_or_insert_with(LineScratch::new);
            let stopped = parse_logfmt_line_into_sink(line, line_start, opts, line_sc, sink, regs)?;
            if let Some(off) = stopped {
                return Ok(Some(off));
            }
            lex.seek(if nl < input.len() {
                nl + 1
            } else {
                input.len()
            });
            continue;
        }

        // Emit staged line into `sink` honoring every `SinkAction`.
        let (r, o_act) = sink.on_open(*regs, line_start as u64, NodeKind::Object, NodeRole::Value);
        *regs = r;
        let emit_line = match o_act {
            SinkAction::Continue => true,
            SinkAction::SkipSubtree | SinkAction::SkipRestOfContainer => false,
            SinkAction::Stop => return Ok(Some(line_start)),
            SinkAction::Abort => {
                return Err(ParseError::new(line_start, ParseErrorKind::SinkAborted));
            }
        };
        if emit_line {
            for p in &pairs[..count] {
                let kflags = if ascii_line
                    || is_all_ascii(
                        &input[p.k_start as usize..p.k_start as usize + p.k_len as usize],
                    ) {
                    node_flags::PURE_ASCII
                } else {
                    0
                };
                let (r, k_act) = sink.on_scalar(
                    *regs,
                    u64::from(p.k_start),
                    p.k_len,
                    NodeKind::String,
                    NodeRole::Key,
                    kflags,
                );
                *regs = r;
                match k_act {
                    SinkAction::Continue => {}
                    SinkAction::SkipSubtree => continue,
                    SinkAction::SkipRestOfContainer => break,
                    SinkAction::Stop => return Ok(Some(p.k_start as usize)),
                    SinkAction::Abort => {
                        return Err(ParseError::new(
                            p.k_start as usize,
                            ParseErrorKind::SinkAborted,
                        ));
                    }
                }
                let vs = p.val;
                let (vkind, vflags) = if vs.is_bare() {
                    (NodeKind::True, 0)
                } else if vs.is_quoted() || !opts.typed_scalars {
                    let vf = if ascii_line || is_all_ascii(&input[vs.start()..vs.end()]) {
                        node_flags::PURE_ASCII
                    } else {
                        0
                    };
                    (NodeKind::String, vf)
                } else {
                    let raw = &input[vs.start()..vs.end()];
                    let (k, extra) = classify_unquoted_scalar(raw);
                    let vf = if matches!(k, NodeKind::True | NodeKind::False | NodeKind::Null) {
                        0
                    } else if ascii_line || is_all_ascii(raw) {
                        node_flags::PURE_ASCII | extra
                    } else {
                        extra
                    };
                    (k, vf)
                };
                let (r, v_act) =
                    if matches!(vkind, NodeKind::True | NodeKind::False | NodeKind::Null) {
                        sink.on_scalar(*regs, u64::from(p.k_start), 0, vkind, NodeRole::Value, 0)
                    } else {
                        sink.on_scalar(
                            *regs,
                            u64::from(vs.offset),
                            vs.len() as u32,
                            vkind,
                            NodeRole::Value,
                            vflags,
                        )
                    };
                *regs = r;
                match v_act {
                    SinkAction::Continue => {}
                    SinkAction::SkipSubtree => {
                        debug_assert!(
                            false,
                            "DemandSink returned SkipSubtree from on_scalar(Value)"
                        );
                    }
                    SinkAction::SkipRestOfContainer => break,
                    SinkAction::Stop => {
                        let vend = if vs.is_bare() {
                            p.k_start as usize + p.k_len as usize
                        } else if vs.is_quoted() {
                            vs.end() + 1
                        } else {
                            vs.end()
                        };
                        return Ok(Some(vend));
                    }
                    SinkAction::Abort => {
                        return Err(ParseError::new(
                            p.k_start as usize,
                            ParseErrorKind::SinkAborted,
                        ));
                    }
                }
            }
            let (r, c_act) = sink.on_close(*regs, line_end as u64, NodeKind::Object);
            *regs = r;
            match c_act {
                SinkAction::Continue | SinkAction::SkipRestOfContainer => {}
                SinkAction::SkipSubtree => {
                    debug_assert!(false, "DemandSink returned SkipSubtree from on_close");
                }
                SinkAction::Stop => return Ok(Some(line_end)),
                SinkAction::Abort => {
                    return Err(ParseError::new(line_end, ParseErrorKind::SinkAborted));
                }
            }
        }
        if (lex.win_nl() & 1) != 0 {
            lex.advance(1);
        }
    }
    Ok(None)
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
    let start = if strip_bom && input.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let detected = sniff_log_format_with_bom(input, opts.mode, opts.allow_comments, strip_bom);
    let res = if detected == DetectedLogFormat::Logfmt
        && opts.duplicates == Duplicates::Last
        && input.len() <= u32::MAX as usize
        && start < input.len()
    {
        match stream_fast_last(input, start, opts, sink, &mut regs) {
            Ok(s) => {
                stopped_at = s;
                Ok(())
            }
            Err(e) => Err(e),
        }
    } else {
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
                    let pairs = parse_logfmt_record_pairs_with_bom(line, pos, opts, false)?;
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
    parse_logfmt_record_pairs_with_bom(line, base_off, opts, true)
}

pub(super) fn parse_logfmt_record_pairs_with_bom(
    line: &[u8],
    base_off: usize,
    opts: LogfmtOptions,
    strip_bom: bool,
) -> Result<Vec<LogfmtPair>, SourceError> {
    let (bom_len, line) = if strip_bom {
        line.strip_prefix(b"\xEF\xBB\xBF")
            .map_or((0usize, line), |r| (3usize, r))
    } else {
        (0usize, line)
    };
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
pub(super) fn classify_logfmt_number(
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

#[cfg(test)]
mod tests {
    use super::*;

    struct FlagCollectSink {
        flags: Vec<(NodeRole, u16)>,
    }

    impl DemandSink for FlagCollectSink {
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
            _: u64,
            _: u32,
            _: NodeKind,
            role: NodeRole,
            flags: u16,
        ) -> ((), SinkAction) {
            self.flags.push((role, flags & node_flags::PURE_ASCII));
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            _: &[u8],
            _: NodeKind,
            role: NodeRole,
            flags: u16,
        ) -> ((), SinkAction) {
            self.flags.push((role, flags & node_flags::PURE_ASCII));
            ((), SinkAction::Continue)
        }
    }

    fn scalar_reference_ascii_flags(input: &[u8]) -> Vec<(NodeRole, u16)> {
        let mut sink = FlagCollectSink { flags: Vec::new() };
        let mut sc = LineScratch::new();
        let opts = LogfmtOptions::default();
        let mut pos = 0usize;
        while pos < input.len() {
            let nl = memchr::memchr(b'\n', &input[pos..]).map_or(input.len(), |r| pos + r);
            let raw_line = &input[pos..nl];
            let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            if !is_blank_or_comment(line, opts.allow_comments) {
                parse_logfmt_line_into_sink(line, pos, opts, &mut sc, &mut sink, &mut ()).unwrap();
            }
            pos = if nl < input.len() {
                nl + 1
            } else {
                input.len()
            };
        }
        sink.flags
    }

    #[test]
    fn funnel_lexer_recovers_pure_ascii_after_early_utf8_and_straddling_boundaries() {
        // 1. Early UTF-8 line in batch 0 followed by > 2 KiB of pure ASCII recovers `is_all_ascii`
        //    after the 1 KiB refill boundary.
        let mut buf = Vec::new();
        buf.extend_from_slice("msg=caf\u{e9} id=0\n".as_bytes());
        for i in 1..160usize {
            let line = alloc::format!("msg=pure_ascii_row_{i:03} id={i}\n");
            buf.extend_from_slice(line.as_bytes());
        }
        assert!(buf.len() > 2048);

        let mut lex = FunnelLexer128::new(&buf, 0);
        let mut saw_non_ascii = false;
        let mut saw_recovered_ascii = false;
        while !lex.is_eof() {
            lex.begin_line();
            let line_start = lex.pos();
            while lex.next_pair_fast().unwrap().is_some() {}
            if line_start == 0 {
                assert!(!lex.is_all_ascii(), "batch 0 contains UTF-8");
                saw_non_ascii = true;
            } else if line_start >= 1024 {
                assert!(
                    lex.is_all_ascii(),
                    "pure-ASCII fast path must recover after 1 KiB refill (line_start={line_start})"
                );
                saw_recovered_ascii = true;
            }
            if (lex.win_nl() & 1) != 0 {
                lex.advance(1);
            }
        }
        assert!(saw_non_ascii && saw_recovered_ascii);

        // Verify exact PURE_ASCII flag parity across the entire stream.
        let mut fast_sink = FlagCollectSink { flags: Vec::new() };
        stream_logfmt_zero_dom(&buf, LogfmtOptions::default(), &mut fast_sink).unwrap();
        assert_eq!(fast_sink.flags, scalar_reference_ascii_flags(&buf));

        // 2. Single line straddling the 1 KiB refill boundary via fast-path pairs (< 60 B each):
        //    valid UTF-8 sits in block 14 (bytes ~910) while the remaining pairs extend past byte
        //    1024 in pure ASCII. `lex.is_all_ascii()` MUST stay `false` at EOL of the straddling
        //    line, then recover to `true` on the next pure-ASCII line!
        let mut straddle = Vec::new();
        while straddle.len() < 900 {
            straddle.extend_from_slice(b"pad=aaaaaaaaaaaaaaaaaaaaaaaaaaaa\n");
        }
        let straddle_start = straddle.len();
        straddle.extend_from_slice("k0=caf\u{e9}".as_bytes());
        for j in 1..=12usize {
            straddle.extend_from_slice(alloc::format!(" p{j:02}=ascii_val_{j:02}").as_bytes());
        }
        straddle.push(b'\n');
        let after_straddle_start = straddle.len();
        assert!(straddle_start < 960 && after_straddle_start > 1088);
        for i in 0..40usize {
            straddle.extend_from_slice(alloc::format!("after=row_{i:02} ok=1\n").as_bytes());
        }
        let mut slex = FunnelLexer128::new(&straddle, 0);
        let mut checked_straddle = false;
        let mut checked_after = false;
        while !slex.is_eof() {
            slex.begin_line();
            let ls = slex.pos();
            while slex.next_pair_fast().unwrap().is_some() {}
            if ls == straddle_start {
                assert!(
                    !slex.is_all_ascii(),
                    "straddling line with UTF-8 before 1 KiB refill must NOT report all-ASCII at EOL"
                );
                checked_straddle = true;
            } else if ls == after_straddle_start {
                assert!(
                    slex.is_all_ascii(),
                    "pure-ASCII line immediately after straddling line must recover fast path"
                );
                checked_after = true;
            }
            if (slex.win_nl() & 1) != 0 {
                slex.advance(1);
            }
        }
        assert!(checked_straddle && checked_after);

        let mut fast_s = FlagCollectSink { flags: Vec::new() };
        stream_logfmt_zero_dom(&straddle, LogfmtOptions::default(), &mut fast_s).unwrap();
        assert_eq!(fast_s.flags, scalar_reference_ascii_flags(&straddle));

        // 3. Same fast-path straddling geometry with INVALID UTF-8 (`0xFF`) before the refill
        //    boundary: must NOT skip UTF-8 validation when subsequent refilled blocks are pure ASCII.
        let mut bad_straddle = Vec::new();
        while bad_straddle.len() < 900 {
            bad_straddle.extend_from_slice(b"pad=aaaaaaaaaaaaaaaaaaaaaaaaaaaa\n");
        }
        bad_straddle.extend_from_slice(b"k0=");
        let bad_val_off = bad_straddle.len();
        bad_straddle.extend_from_slice(b"bad");
        bad_straddle.push(0xFF);
        for j in 1..=12usize {
            bad_straddle.extend_from_slice(alloc::format!(" p{j:02}=ascii_val_{j:02}").as_bytes());
        }
        bad_straddle.push(b'\n');
        let mut sink_err = ValidateSink;
        let err = stream_logfmt_zero_dom(&bad_straddle, LogfmtOptions::default(), &mut sink_err)
            .unwrap_err();
        assert_eq!(err.kind, ParseErrorKind::InvalidUtf8);
        assert_eq!(err.offset, bad_val_off as u64);

        // 4. UTF-8 byte inside the carried-over `lo` block (bytes 960..1024) where the new line
        //    starts inside `lo` and the following 1 KiB batch is pure ASCII.
        let mut lo_utf8 = Vec::new();
        while lo_utf8.len() + 33 <= 976 {
            lo_utf8.extend_from_slice(b"pad=bbbbbbbbbbbbbbbbbbbbbbbbbbbb\n");
        }
        while lo_utf8.len() < 980 {
            lo_utf8.push(b' ');
        }
        lo_utf8.extend_from_slice("k=z\u{e9}ro tail=ascii_after_lo_block\n".as_bytes());
        for i in 0..80usize {
            lo_utf8.extend_from_slice(alloc::format!("clean=row_{i:02} n={i}\n").as_bytes());
        }
        let mut fast_lo = FlagCollectSink { flags: Vec::new() };
        stream_logfmt_zero_dom(&lo_utf8, LogfmtOptions::default(), &mut fast_lo).unwrap();
        assert_eq!(fast_lo.flags, scalar_reference_ascii_flags(&lo_utf8));
    }

    #[test]
    fn funnel_lexer_crlf_tail_stays_on_fast_path_and_flags_bad_cr() {
        // 1. Short `< 64`-byte CRLF input stays completely anomaly-free.
        let short_crlf = b"a=1 b=2\r\nc=3 d=\"ok\"\r\n";
        assert!(short_crlf.len() < 64);
        let mut lex = FunnelLexer128::new(short_crlf, 0);
        assert!(
            !lex.has_block_anomaly(),
            "clean CRLF tail must stay on the fast path"
        );
        while !lex.is_eof() {
            lex.begin_line();
            while lex.next_pair_fast().unwrap().is_some() {}
            assert!(!lex.has_block_anomaly());
            if (lex.win_nl() & 1) != 0 {
                lex.advance(1);
            }
        }
        validate_logfmt(short_crlf).unwrap();

        // 2. Multi-block input with `\r\n` straddling byte 63/64 and a clean CRLF `< 64`-byte tail.
        let mut straddle_crlf = Vec::new();
        straddle_crlf.extend_from_slice(b"k=");
        straddle_crlf.extend_from_slice(&[b'a'; 61]);
        assert_eq!(straddle_crlf.len(), 63);
        straddle_crlf.extend_from_slice(b"\r\nnext=val\r\n");
        let mut lex2 = FunnelLexer128::new(&straddle_crlf, 0);
        while !lex2.is_eof() {
            lex2.begin_line();
            assert!(!lex2.has_block_anomaly());
            while lex2.next_pair_fast().unwrap().is_some() {}
            assert!(!lex2.has_block_anomaly());
            if (lex2.win_nl() & 1) != 0 {
                lex2.advance(1);
            }
        }
        validate_logfmt(&straddle_crlf).unwrap();

        // 3. Quoted string spanning block 0 -> tail (`prev_in_quote == u64::MAX` entering tail)
        //    closing before clean `\r\n` in the tail.
        let mut quoted_span = Vec::new();
        quoted_span.extend_from_slice(b"pad=");
        quoted_span.extend_from_slice(&[b'p'; 48]);
        quoted_span.extend_from_slice(b" msg=\"hello_across_block_end\"\r\n");
        // Opening quote is at byte 57 (< 64) and closing quote is at byte 80 (> 64).
        assert_eq!(quoted_span[57], b'"');
        assert_eq!(quoted_span[80], b'"');
        let mut lex3 = FunnelLexer128::new(&quoted_span, 0);
        assert!(!lex3.has_block_anomaly());
        assert!(lex3.next_pair_fast().unwrap().is_some());
        assert!(lex3.next_pair_fast().unwrap().is_some());
        assert!(!lex3.has_block_anomaly());
        validate_logfmt(&quoted_span).unwrap();

        // 4. Bare `\r`, trailing `\r`, quoted `\r`, quoted `\r\n`, and quoted `\t` in `< 64`-byte
        //    tails MUST still flag `has_block_anomaly()`.
        let bad_tails: &[&[u8]] = &[
            b"a=1\rb=2\r\n",
            b"a=1\r",
            b"a=\"x\ry\"\r\n",
            b"a=\"x\r\ny\"\r\n",
            b"a=\"x\ty\"\r\n",
        ];
        for &case in bad_tails {
            assert!(case.len() < 64);
            let bad_lex = FunnelLexer128::new(case, 0);
            assert!(
                bad_lex.has_block_anomaly(),
                "expected anomaly for tail {:?}",
                core::str::from_utf8(case)
            );
        }
    }
}
