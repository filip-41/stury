//! Apache/Nginx Common Log Format (CLF) and Combined Log Format (ELF) parser.

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use super::LogfmtMode;
use super::parse::{QuotedDialect, QuotedSpan, decode_quoted_common, validate_utf8_ascii};
use crate::kern::ClampedTier;
use crate::kern::logfmt::{BlockCarry, classify_block_64, classify_tail_64};
use crate::kern::write::find_json_escape_utf8;
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction,
    ValidateSink, node_flags,
};

/// Result of one-time quote-masked prefix format sniffing for `LogfmtMode::Auto`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DetectedLogFormat {
    /// Standard `logfmt` (`key=val` / bare keys).
    Logfmt,
    /// Apache/Nginx Common or Combined access log format.
    ApacheClf,
}

/// Checks whether a line has an unquoted `=` using Stage-1 quote masking (zero false positives
/// from `=` inside quoted HTTP query strings, Referer URLs, or User-Agent headers).
fn line_has_unquoted_eq(line: &[u8], tier: ClampedTier) -> bool {
    let mut carry = BlockCarry::default();
    let mut off = 0usize;
    while off + 64 <= line.len() {
        let blk: &[u8; 64] = line[off..off + 64].try_into().unwrap();
        let m = classify_block_64(blk, 64, &mut carry, tier);
        if m.unq_eq != 0 {
            return true;
        }
        off += 64;
    }
    if off < line.len() {
        let m = classify_tail_64(&line[off..], &mut carry, tier);
        if m.unq_eq != 0 {
            return true;
        }
    }
    false
}

/// Performs a one-time quote-masked prefix sniff over up to 4 KiB (up to 64 KiB when leading lines
/// are comments or blanks; up to 8 non-empty content lines) to hoist `LogfmtMode::Auto` detection
/// out of per-line inner loops. Strips a leading UTF-8 BOM only when `strip_bom` is `true`.
#[must_use]
pub(super) fn sniff_log_format_with_bom(
    input: &[u8],
    mode: LogfmtMode,
    allow_comments: bool,
    strip_bom: bool,
) -> DetectedLogFormat {
    match mode {
        LogfmtMode::Logfmt => return DetectedLogFormat::Logfmt,
        LogfmtMode::Clf => return DetectedLogFormat::ApacheClf,
        LogfmtMode::Auto => {}
    }
    const INITIAL_SNIFF_LIMIT: usize = 4096;
    const MAX_COMMENT_SNIFF_LIMIT: usize = 64 * 1024;
    let limit = input.len().min(MAX_COMMENT_SNIFF_LIMIT);
    let prefix = &input[..limit];
    let mut pos = if strip_bom && prefix.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let tier = ClampedTier::detect();
    let mut clf_votes = 0u32;
    let mut logfmt_votes = 0u32;
    let mut sampled = 0u32;

    while pos < prefix.len() && sampled < 8 {
        if sampled > 0 && pos >= INITIAL_SNIFF_LIMIT {
            break;
        }
        let nl = memchr::memchr(b'\n', &prefix[pos..]).map_or(prefix.len(), |r| pos + r);
        let raw_line = &prefix[pos..nl];
        let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
        pos = if nl < prefix.len() {
            nl + 1
        } else {
            prefix.len()
        };
        let start = skip_hws(line, 0);
        if start >= line.len() {
            continue;
        }
        let trimmed = &line[start..];
        if allow_comments && trimmed[0] == b'#' {
            continue;
        }
        sampled += 1;
        if line_has_unquoted_eq(trimmed, tier) {
            logfmt_votes += 1;
        } else if is_clf_line(trimmed) {
            clf_votes += 1;
        }
    }

    if clf_votes > logfmt_votes {
        DetectedLogFormat::ApacheClf
    } else {
        DetectedLogFormat::Logfmt
    }
}

/// Like [`sniff_log_format_with_bom`], stripping a leading UTF-8 BOM.
#[cfg(feature = "__columnar")]
#[must_use]
pub(super) fn sniff_log_format(
    input: &[u8],
    mode: LogfmtMode,
    allow_comments: bool,
) -> DetectedLogFormat {
    sniff_log_format_with_bom(input, mode, allow_comments, true)
}

/// Parsed fields of an Apache/Nginx Common (7-field) or Combined (9-field) access log line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClfRecord {
    /// Client host/IP (`-` maps to `None`).
    pub host: Option<String>,
    /// RFC 1413 client identity (`-` maps to `None`).
    pub ident: Option<String>,
    /// Authenticated user (`-` maps to `None`).
    pub user: Option<String>,
    /// Timestamp inside `[...]` verbatim (e.g. `10/Oct/2000:13:55:36 -0700`).
    pub time: String,
    /// HTTP request method (`None` when request is `-`).
    pub method: Option<String>,
    /// HTTP request target/path.
    pub path: Option<String>,
    /// HTTP protocol version (e.g. `HTTP/1.1`).
    pub protocol: Option<String>,
    /// HTTP status code (`None` when `-`).
    pub status: Option<i64>,
    /// Response byte count (`None` when `-`).
    pub bytes: Option<i64>,
    /// Optional `Referer` header (Combined Log Format only; `-` maps to `None`).
    pub referer: Option<Option<String>>,
    /// Optional `User-Agent` header (Combined Log Format only; `-` maps to `None`).
    pub user_agent: Option<Option<String>>,
}

#[derive(Clone, Copy)]
enum ClfSpan {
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

const MONTH_NAMES: [&[u8; 3]; 12] = [
    b"Jan", b"Feb", b"Mar", b"Apr", b"May", b"Jun", b"Jul", b"Aug", b"Sep", b"Oct", b"Nov", b"Dec",
];

/// Validates the Apache CLF timestamp body `dd/Mon/yyyy:hh:mm:ss ±zzzz`.
#[must_use]
pub fn is_clf_timestamp(s: &[u8]) -> bool {
    if s.len() != 26 {
        return false;
    }
    let digits = |r: core::ops::Range<usize>| s[r].iter().all(u8::is_ascii_digit);
    digits(0..2)
        && s[2] == b'/'
        && MONTH_NAMES.iter().any(|m| &s[3..6] == m.as_slice())
        && s[6] == b'/'
        && digits(7..11)
        && s[11] == b':'
        && digits(12..14)
        && s[14] == b':'
        && digits(15..17)
        && s[17] == b':'
        && digits(18..20)
        && s[20] == b' '
        && matches!(s[21], b'+' | b'-')
        && digits(22..26)
}

#[inline]
fn is_hws(b: u8) -> bool {
    matches!(b, b' ' | b'\t')
}

#[inline]
fn skip_hws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && is_hws(b[i]) {
        i += 1;
    }
    i
}

/// Skips one or more horizontal whitespace bytes; returns `None` if `b[prev_end]` is not HWS.
#[inline]
fn skip_hws_sep(b: &[u8], prev_end: usize) -> Option<usize> {
    if !b.get(prev_end).is_some_and(|&c| is_hws(c)) {
        return None;
    }
    Some(skip_hws(b, prev_end + 1))
}

#[inline]
fn take_token_from(b: &[u8], start: usize) -> Option<(usize, usize)> {
    let mut i = start;
    while i < b.len() && !is_hws(b[i]) {
        i += 1;
    }
    (i > start).then_some((start, i))
}

#[inline]
fn take_token_sep(b: &[u8], prev_end: usize) -> Option<(usize, usize)> {
    let start = skip_hws_sep(b, prev_end)?;
    take_token_from(b, start)
}

/// Scans a CLF quoted field end offset using SIMD `find_json_escape_utf8`.
fn scan_clf_quoted_end(b: &[u8], start: usize) -> Option<usize> {
    if b.get(start) != Some(&b'"') {
        return None;
    }
    let mut i = start + 1;
    while i < b.len() {
        let run = find_json_escape_utf8(&b[i..], b'"');
        i += run;
        if i >= b.len() {
            return None;
        }
        match b[i] {
            b'"' => return Some(i + 1),
            b'\\' => {
                i = i.checked_add(2)?;
                if i > b.len() {
                    return None;
                }
            }
            _ => return None, // raw control char < 0x20 or 0x7F
        }
    }
    None
}

/// Returns `true` when `line` (without trailing `\r`/`\n`) matches the Apache/Nginx
/// Common or Combined Log Format structure.
#[must_use]
pub fn is_clf_line(line: &[u8]) -> bool {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    let mut i = skip_hws(line, 0);
    for idx in 0..3 {
        let next = if idx == 0 {
            take_token_from(line, i)
        } else {
            take_token_sep(line, i)
        };
        let Some((s, e)) = next else {
            return false;
        };
        if matches!(line[s], b'[' | b'"' | b'{' | b'}' | b'#') {
            return false;
        }
        i = e;
    }
    let Some(ts_open) = skip_hws_sep(line, i) else {
        return false;
    };
    if line.get(ts_open) != Some(&b'[') {
        return false;
    }
    let Some(rel_close) = memchr::memchr(b']', &line[ts_open + 1..]) else {
        return false;
    };
    if !is_clf_timestamp(&line[ts_open + 1..ts_open + 1 + rel_close]) {
        return false;
    }
    let Some(req_start) = skip_hws_sep(line, ts_open + 1 + rel_close + 1) else {
        return false;
    };
    let Some(req_end) = scan_clf_quoted_end(line, req_start) else {
        return false;
    };
    let Some((st_s, st_e)) = take_token_sep(line, req_end) else {
        return false;
    };
    let st = &line[st_s..st_e];
    if !(st == b"-" || (st.len() == 3 && st.iter().all(u8::is_ascii_digit))) {
        return false;
    }
    let Some((by_s, by_e)) = take_token_sep(line, st_e) else {
        return false;
    };
    let by = &line[by_s..by_e];
    if !(by == b"-" || (!by.is_empty() && by.iter().all(u8::is_ascii_digit))) {
        return false;
    }
    let tail = skip_hws(line, by_e);
    if tail == line.len() {
        return true;
    }
    if tail == by_e {
        return false;
    }
    let Some(ref_end) = scan_clf_quoted_end(line, tail) else {
        return false;
    };
    let Some(ua_start) = skip_hws_sep(line, ref_end) else {
        return false;
    };
    let Some(ua_end) = scan_clf_quoted_end(line, ua_start) else {
        return false;
    };
    skip_hws(line, ua_end) == line.len()
}

fn token_or_null(line: &[u8], base_off: usize, s: usize, e: usize) -> Result<ClfSpan, ParseError> {
    let tok = &line[s..e];
    if tok == b"-" {
        return Ok(ClfSpan::Null);
    }
    if tok.len() > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + s,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    let flags = validate_utf8_ascii(tok).map_err(|k| ParseError::new(base_off + s, k))?;
    Ok(ClfSpan::Raw {
        lo: s,
        len: tok.len(),
        kind: NodeKind::String,
        flags,
    })
}

fn uint_or_null(line: &[u8], base_off: usize, s: usize, e: usize) -> Result<ClfSpan, ParseError> {
    let tok = &line[s..e];
    if tok == b"-" {
        return Ok(ClfSpan::Null);
    }
    if tok.len() > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + s,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    if tok.is_empty() || !tok.iter().all(u8::is_ascii_digit) {
        return Err(ParseError::new(base_off + s, ParseErrorKind::InvalidNumber));
    }
    // RFC 8259 forbids leading zeros like "007".
    let kind = if tok.len() > 1 && tok[0] == b'0' {
        NodeKind::String
    } else {
        NodeKind::Number
    };
    Ok(ClfSpan::Raw {
        lo: s,
        len: tok.len(),
        kind,
        flags: node_flags::PURE_ASCII,
    })
}

type RequestParts<'a> = (Option<&'a [u8]>, Option<&'a [u8]>, Option<&'a [u8]>);

fn split_request(req: &[u8]) -> RequestParts<'_> {
    if req.is_empty() || req == b"-" {
        return (None, None, None);
    }
    let Some(sp1) = memchr::memchr(b' ', req) else {
        return (Some(req), None, None);
    };
    let method = &req[..sp1];
    let rest = &req[sp1 + 1..];
    if let Some(sp2) = memchr::memrchr(b' ', rest) {
        (Some(method), Some(&rest[..sp2]), Some(&rest[sp2 + 1..]))
    } else {
        (Some(method), Some(rest), None)
    }
}

#[inline]
fn decode_clf_quoted(
    line: &[u8],
    base_off: usize,
    start: usize,
    scratch: &mut Vec<u8>,
) -> Result<(usize, ClfSpan), ParseError> {
    if line.get(start) != Some(&b'"') {
        return Err(ParseError::new(
            base_off + start,
            ParseErrorKind::UnexpectedByte,
        ));
    }
    let (next, span) = decode_quoted_common(line, base_off, start, scratch, QuotedDialect::Clf)?;
    Ok((
        next,
        match span {
            QuotedSpan::Raw { lo, len, flags } => ClfSpan::Raw {
                lo,
                len,
                kind: NodeKind::String,
                flags,
            },
            QuotedSpan::Decoded { start, len, flags } => ClfSpan::Decoded {
                start,
                len,
                kind: NodeKind::String,
                flags,
            },
        },
    ))
}

#[inline]
fn is_dash(line: &[u8], scratch: &[u8], sp: ClfSpan) -> bool {
    match sp {
        ClfSpan::Raw { lo, len: 1, .. } => line[lo] == b'-',
        ClfSpan::Decoded { start, len: 1, .. } => scratch[start] == b'-',
        _ => false,
    }
}

#[inline]
fn emit_key<S: DemandSink>(
    sink: &mut S,
    regs: &mut S::Regs,
    base_off: usize,
    field_start: usize,
    key: &[u8],
) -> (usize, SinkAction) {
    let key_off = base_off + field_start;
    let (r, act) = sink.on_scalar_bytes(
        *regs,
        key,
        NodeKind::String,
        NodeRole::Key,
        node_flags::PURE_ASCII,
    );
    *regs = r;
    (key_off, act)
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn emit_val<S: DemandSink>(
    sink: &mut S,
    regs: &mut S::Regs,
    scratch: &[u8],
    base_off: usize,
    key_off: usize,
    field_end: usize,
    val: ClfSpan,
) -> Result<EmitFlow, ParseError> {
    let val_end_off = base_off + field_end;
    let (r, v_act) = match val {
        ClfSpan::Null => {
            sink.on_scalar(*regs, key_off as u64, 0, NodeKind::Null, NodeRole::Value, 0)
        }
        ClfSpan::Raw {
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
        ClfSpan::Decoded {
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
        SinkAction::Stop => Ok(EmitFlow::Stop(val_end_off)),
        SinkAction::Abort => Err(ParseError::new(key_off, ParseErrorKind::SinkAborted)),
    }
}

enum EmitFlow {
    Continue,
    SkipRest,
    Stop(usize),
}

fn close_clf<S: DemandSink>(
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

#[inline]
fn require_sep(line: &[u8], base_off: usize, prev_end: usize) -> Result<usize, ParseError> {
    if prev_end >= line.len() {
        return Err(ParseError::new(
            base_off + prev_end,
            ParseErrorKind::UnexpectedEof,
        ));
    }
    skip_hws_sep(line, prev_end)
        .ok_or_else(|| ParseError::new(base_off + prev_end, ParseErrorKind::UnexpectedByte))
}

#[inline]
fn require_token_sep(
    line: &[u8],
    base_off: usize,
    prev_end: usize,
) -> Result<(usize, usize), ParseError> {
    let start = require_sep(line, base_off, prev_end)?;
    take_token_from(line, start)
        .ok_or_else(|| ParseError::new(base_off + start, ParseErrorKind::UnexpectedEof))
}

#[inline]
fn validate_ts(line: &[u8], base_off: usize, ts_open: usize) -> Result<(usize, usize), ParseError> {
    if line.get(ts_open) != Some(&b'[') {
        return Err(ParseError::new(
            base_off + ts_open,
            ParseErrorKind::UnexpectedByte,
        ));
    }
    let ts_start = ts_open + 1;
    let rel_close = memchr::memchr(b']', &line[ts_start..])
        .ok_or_else(|| ParseError::new(base_off + ts_open, ParseErrorKind::UnexpectedEof))?;
    let ts_end = ts_start + rel_close;
    let ts_bytes = &line[ts_start..ts_end];
    if ts_bytes.len() > MAX_SCALAR_LEN {
        return Err(ParseError::new(
            base_off + ts_start,
            ParseErrorKind::NodeLimitExceeded,
        ));
    }
    if !is_clf_timestamp(ts_bytes) {
        let _ =
            validate_utf8_ascii(ts_bytes).map_err(|k| ParseError::new(base_off + ts_start, k))?;
        return Err(ParseError::new(
            base_off + ts_start,
            ParseErrorKind::InvalidLiteral,
        ));
    }
    Ok((ts_start, ts_end))
}

/// Core CLF parser shared by both streaming emission and `SkipSubtree` validation (passing
/// `ValidateSink` when skipping so validation rules can never diverge).
fn parse_clf_inner<S: DemandSink>(
    line: &[u8],
    base_off: usize,
    max_nodes: usize,
    scratch: &mut Vec<u8>,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Result<Option<usize>, ParseError> {
    let line_end = base_off + line.len();
    let mut node_budget = 1usize;
    let mut skip_rest = false;

    macro_rules! check_limit {
        ($off:expr) => {
            node_budget = node_budget.saturating_add(2);
            if max_nodes > 0 && node_budget > max_nodes {
                return Err(ParseError::new($off, ParseErrorKind::NodeLimitExceeded));
            }
        };
    }

    macro_rules! step_field {
        ($key:expr, $start:expr, $parse_val:expr) => {
            if !skip_rest {
                let (key_off, k_act) = emit_key(sink, regs, base_off, $start, $key);
                match k_act {
                    SinkAction::Abort => {
                        return Err(ParseError::new(key_off, ParseErrorKind::SinkAborted));
                    }
                    SinkAction::Stop => return Ok(Some(key_off)),
                    SinkAction::Continue => {
                        let (val, field_end) = $parse_val?;
                        check_limit!(base_off + $start);
                        match emit_val(sink, regs, scratch, base_off, key_off, field_end, val)? {
                            EmitFlow::Continue => {}
                            EmitFlow::SkipRest => skip_rest = true,
                            EmitFlow::Stop(off) => return Ok(Some(off)),
                        }
                        field_end
                    }
                    SinkAction::SkipSubtree => {
                        let (_, field_end) = $parse_val?;
                        check_limit!(base_off + $start);
                        field_end
                    }
                    SinkAction::SkipRestOfContainer => {
                        let (_, field_end) = $parse_val?;
                        check_limit!(base_off + $start);
                        skip_rest = true;
                        field_end
                    }
                }
            } else {
                let (_, field_end) = $parse_val?;
                check_limit!(base_off + $start);
                field_end
            }
        };
    }

    // 1. host
    let h_start = skip_hws(line, 0);
    let (h_s, h_e) = take_token_from(line, h_start)
        .ok_or_else(|| ParseError::new(base_off + h_start, ParseErrorKind::UnexpectedEof))?;
    let host_end = step_field!(
        b"host",
        h_s,
        token_or_null(line, base_off, h_s, h_e).map(|v| (v, h_e))
    );

    // 2. ident
    let (id_s, id_e) = require_token_sep(line, base_off, host_end)?;
    let ident_end = step_field!(
        b"ident",
        id_s,
        token_or_null(line, base_off, id_s, id_e).map(|v| (v, id_e))
    );

    // 3. user
    let (u_s, u_e) = require_token_sep(line, base_off, ident_end)?;
    let user_end = step_field!(
        b"user",
        u_s,
        token_or_null(line, base_off, u_s, u_e).map(|v| (v, u_e))
    );

    // 4. [timestamp]
    let ts_open = require_sep(line, base_off, user_end)?;
    let ts_after = step_field!(
        b"time",
        ts_open,
        validate_ts(line, base_off, ts_open).map(|(s, e)| {
            (
                ClfSpan::Raw {
                    lo: s,
                    len: e - s,
                    kind: NodeKind::String,
                    flags: node_flags::PURE_ASCII,
                },
                e + 1,
            )
        })
    );

    // 5-7. "method path protocol"
    let req_pos = require_sep(line, base_off, ts_after)?;
    scratch.clear();
    let (req_end, req_span) = decode_clf_quoted(line, base_off, req_pos, scratch)?;
    let (method, path, protocol) = match req_span {
        ClfSpan::Null => (ClfSpan::Null, ClfSpan::Null, ClfSpan::Null),
        ClfSpan::Raw { lo, len, .. } => {
            let (m_opt, p_opt, pr_opt) = split_request(&line[lo..lo + len]);
            let mk = |sub: Option<&[u8]>, off: usize| match sub {
                Some(s) => ClfSpan::Raw {
                    lo: off,
                    len: s.len(),
                    kind: NodeKind::String,
                    flags: if crate::kern::utf8::is_all_ascii(s) {
                        node_flags::PURE_ASCII
                    } else {
                        0
                    },
                },
                None => ClfSpan::Null,
            };
            let p_off = lo + m_opt.map_or(0, |m| m.len() + 1);
            let pr_off = pr_opt.map_or(lo, |pr| lo + len - pr.len());
            (mk(m_opt, lo), mk(p_opt, p_off), mk(pr_opt, pr_off))
        }
        ClfSpan::Decoded { start, len, .. } => {
            let (m_opt, p_opt, pr_opt) = split_request(&scratch[start..start + len]);
            let mk = |sub: Option<&[u8]>, off: usize| match sub {
                Some(s) => ClfSpan::Decoded {
                    start: off,
                    len: s.len(),
                    kind: NodeKind::String,
                    flags: if crate::kern::utf8::is_all_ascii(s) {
                        node_flags::PURE_ASCII
                    } else {
                        0
                    },
                },
                None => ClfSpan::Null,
            };
            let p_off = start + m_opt.map_or(0, |m| m.len() + 1);
            let pr_off = pr_opt.map_or(start, |pr| start + len - pr.len());
            (mk(m_opt, start), mk(p_opt, p_off), mk(pr_opt, pr_off))
        }
    };
    let _ = step_field!(b"method", req_pos, Ok::<_, ParseError>((method, req_end)));
    let _ = step_field!(b"path", req_pos, Ok::<_, ParseError>((path, req_end)));
    let _ = step_field!(
        b"protocol",
        req_pos,
        Ok::<_, ParseError>((protocol, req_end))
    );

    // 8. status
    let (st_s, st_e) = require_token_sep(line, base_off, req_end)?;
    let st_after = step_field!(
        b"status",
        st_s,
        uint_or_null(line, base_off, st_s, st_e).map(|v| (v, st_e))
    );

    // 9. bytes
    let (by_s, by_e) = require_token_sep(line, base_off, st_after)?;
    let by_after = step_field!(
        b"bytes",
        by_s,
        uint_or_null(line, base_off, by_s, by_e).map(|v| (v, by_e))
    );

    // 10-11. Optional Combined Log Format: "referer" "user_agent"
    let tail = skip_hws(line, by_after);
    if tail < line.len() {
        if tail == by_after {
            return Err(ParseError::new(
                base_off + by_after,
                ParseErrorKind::UnexpectedByte,
            ));
        }
        scratch.clear();
        let ref_after = step_field!(
            b"referer",
            tail,
            decode_clf_quoted(line, base_off, tail, scratch).map(|(end, sp)| {
                let v = if is_dash(line, scratch, sp) {
                    ClfSpan::Null
                } else {
                    sp
                };
                (v, end)
            })
        );
        let ua_start = require_sep(line, base_off, ref_after)?;
        scratch.clear();
        let ua_after = step_field!(
            b"user_agent",
            ua_start,
            decode_clf_quoted(line, base_off, ua_start, scratch).map(|(end, sp)| {
                let v = if is_dash(line, scratch, sp) {
                    ClfSpan::Null
                } else {
                    sp
                };
                (v, end)
            })
        );
        let after = skip_hws(line, ua_after);
        if after < line.len() {
            return Err(ParseError::new(
                base_off + after,
                ParseErrorKind::TrailingBytes,
            ));
        }
    }
    let _ = skip_rest;

    close_clf(sink, regs, line_end)
}

/// Parses a single Apache/Nginx CLF or Combined log line incrementally into a [`DemandSink`].
pub(crate) fn parse_clf_line_into_sink<S: DemandSink>(
    line: &[u8],
    base_off: usize,
    max_nodes: usize,
    scratch: &mut Vec<u8>,
    sink: &mut S,
    regs: &mut S::Regs,
) -> Result<Option<usize>, ParseError> {
    scratch.clear();
    let (r, act) = sink.on_open(*regs, base_off as u64, NodeKind::Object, NodeRole::Value);
    *regs = r;
    match act {
        SinkAction::Continue => parse_clf_inner(line, base_off, max_nodes, scratch, sink, regs),
        SinkAction::SkipSubtree | SinkAction::SkipRestOfContainer => {
            let mut vs = ValidateSink;
            vs.init_regs();
            let res = parse_clf_inner(line, base_off, max_nodes, scratch, &mut vs, &mut ());
            vs.finish_regs(());
            res.map(|_| None)
        }
        SinkAction::Stop => Ok(Some(base_off)),
        SinkAction::Abort => Err(ParseError::new(base_off, ParseErrorKind::SinkAborted)),
    }
}

enum ClfField {
    Raw { lo: usize, len: usize },
    Owned(Vec<u8>),
}

/// Parses a single Apache/Nginx CLF or Combined access log line into a [`ClfRecord`].
/// Zero full-line clone and zero per-field double-clone!
pub fn parse_clf_line(line: &[u8]) -> Result<ClfRecord, ParseError> {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    struct ClfBuilder {
        vals: [Option<ClfField>; 11],
        count: usize,
    }
    impl DemandSink for ClfBuilder {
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
            if role == NodeRole::Value && self.count < 11 {
                self.vals[self.count] = (kind != NodeKind::Null).then_some(ClfField::Raw {
                    lo: lo as usize,
                    len: len as usize,
                });
                self.count += 1;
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
            if role == NodeRole::Value && self.count < 11 {
                self.vals[self.count] =
                    (kind != NodeKind::Null).then(|| ClfField::Owned(bytes.to_vec()));
                self.count += 1;
            }
            ((), SinkAction::Continue)
        }
    }

    let mut scratch = Vec::new();
    let mut builder = ClfBuilder {
        vals: core::array::from_fn(|_| None),
        count: 0,
    };
    builder.init_regs();
    let res = parse_clf_line_into_sink(line, 0, 0, &mut scratch, &mut builder, &mut ());
    builder.finish_regs(());
    res?;

    let take_str = |slot: &mut Option<ClfField>| -> Option<String> {
        match slot.take()? {
            ClfField::Raw { lo, len } => core::str::from_utf8(line.get(lo..lo + len)?)
                .ok()
                .map(String::from),
            ClfField::Owned(bytes) => String::from_utf8(bytes).ok(),
        }
    };
    let take_i64 = |slot: &mut Option<ClfField>, off: usize| -> Result<Option<i64>, ParseError> {
        let Some(field) = slot.take() else {
            return Ok(None);
        };
        let bytes = match &field {
            ClfField::Raw { lo, len } => line.get(*lo..*lo + *len).unwrap_or(&[]),
            ClfField::Owned(b) => b.as_slice(),
        };
        let s = core::str::from_utf8(bytes)
            .map_err(|_| ParseError::new(off, ParseErrorKind::InvalidUtf8))?;
        let v = s
            .parse::<i64>()
            .map_err(|_| ParseError::new(off, ParseErrorKind::InvalidNumber))?;
        Ok(Some(v))
    };

    let has_combined = builder.count >= 11;
    let host = take_str(&mut builder.vals[0]);
    let ident = take_str(&mut builder.vals[1]);
    let user = take_str(&mut builder.vals[2]);
    let time = take_str(&mut builder.vals[3]).unwrap_or_default();
    let method = take_str(&mut builder.vals[4]);
    let path = take_str(&mut builder.vals[5]);
    let protocol = take_str(&mut builder.vals[6]);
    let status = take_i64(&mut builder.vals[7], 0)?;
    let bytes = take_i64(&mut builder.vals[8], 0)?;
    let referer = has_combined.then(|| take_str(&mut builder.vals[9]));
    let user_agent = has_combined.then(|| take_str(&mut builder.vals[10]));
    Ok(ClfRecord {
        host,
        ident,
        user,
        time,
        method,
        path,
        protocol,
        status,
        bytes,
        referer,
        user_agent,
    })
}
