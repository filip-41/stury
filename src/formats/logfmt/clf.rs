//! Apache/Nginx Common Log Format (CLF) and Combined Log Format (ELF) parser.

#![forbid(unsafe_code)]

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

/// Lightweight byte-offset cursor shared by `is_clf_line` and `parse_clf_inner`.
struct ClfScan<'a> {
    line: &'a [u8],
    pos: usize,
}

impl<'a> ClfScan<'a> {
    #[inline]
    fn new(line: &'a [u8]) -> Self {
        Self {
            line,
            pos: skip_hws(line, 0),
        }
    }

    #[inline]
    fn opt_sep(&mut self) -> Option<usize> {
        let next = skip_hws_sep(self.line, self.pos)?;
        self.pos = next;
        Some(next)
    }

    #[inline]
    fn req_sep(&mut self, base_off: usize) -> Result<usize, ParseError> {
        if self.pos >= self.line.len() {
            return Err(ParseError::new(
                base_off + self.pos,
                ParseErrorKind::UnexpectedEof,
            ));
        }
        self.opt_sep()
            .ok_or_else(|| ParseError::new(base_off + self.pos, ParseErrorKind::UnexpectedByte))
    }

    #[inline]
    fn take_tok(&mut self) -> Option<(usize, usize)> {
        let start = self.pos;
        let mut i = start;
        while i < self.line.len() && !is_hws(self.line[i]) {
            i += 1;
        }
        if i == start {
            return None;
        }
        self.pos = i;
        Some((start, i))
    }

    #[inline]
    fn opt_tok(&mut self, need_sep: bool) -> Option<(usize, usize)> {
        if need_sep {
            self.opt_sep()?;
        }
        self.take_tok()
    }

    #[inline]
    fn req_tok(&mut self, base_off: usize, need_sep: bool) -> Result<(usize, usize), ParseError> {
        if need_sep {
            self.req_sep(base_off)?;
        }
        let start = self.pos;
        self.take_tok()
            .ok_or_else(|| ParseError::new(base_off + start, ParseErrorKind::UnexpectedEof))
    }

    /// Scans a CLF quoted field end offset using SIMD `find_json_escape_utf8`.
    fn opt_quoted(&mut self) -> Option<usize> {
        if self.line.get(self.pos) != Some(&b'"') {
            return None;
        }
        let mut i = self.pos + 1;
        while i < self.line.len() {
            i += find_json_escape_utf8(&self.line[i..], b'"');
            if i >= self.line.len() {
                return None;
            }
            match self.line[i] {
                b'"' => {
                    self.pos = i + 1;
                    return Some(self.pos);
                }
                b'\\' => {
                    i = i.checked_add(2)?;
                    if i > self.line.len() {
                        return None;
                    }
                }
                _ => return None, // raw control char < 0x20 or 0x7F
            }
        }
        None
    }

    fn validate_ts(&mut self, base_off: usize) -> Result<(usize, usize), ParseError> {
        let ts_open = self.pos;
        if self.line.get(ts_open) != Some(&b'[') {
            return Err(ParseError::new(
                base_off + ts_open,
                ParseErrorKind::UnexpectedByte,
            ));
        }
        let ts_start = ts_open + 1;
        let rel_close = memchr::memchr(b']', &self.line[ts_start..])
            .ok_or_else(|| ParseError::new(base_off + ts_open, ParseErrorKind::UnexpectedEof))?;
        let ts_end = ts_start + rel_close;
        let ts_bytes = &self.line[ts_start..ts_end];
        if ts_bytes.len() > MAX_SCALAR_LEN {
            return Err(ParseError::new(
                base_off + ts_start,
                ParseErrorKind::NodeLimitExceeded,
            ));
        }
        if !is_clf_timestamp(ts_bytes) {
            let _ = validate_utf8_ascii(ts_bytes)
                .map_err(|k| ParseError::new(base_off + ts_start, k))?;
            return Err(ParseError::new(
                base_off + ts_start,
                ParseErrorKind::InvalidLiteral,
            ));
        }
        self.pos = ts_end + 1;
        Ok((ts_start, ts_end))
    }
}

/// Returns `true` when `line` (without trailing `\r`/`\n`) matches the Apache/Nginx
/// Common or Combined Log Format structure.
#[must_use]
pub fn is_clf_line(line: &[u8]) -> bool {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    let mut sc = ClfScan::new(line);
    for idx in 0..3 {
        let Some((s, _)) = sc.opt_tok(idx > 0) else {
            return false;
        };
        if matches!(line[s], b'[' | b'"' | b'{' | b'}' | b'#') {
            return false;
        }
    }
    if sc.opt_sep().is_none() || sc.validate_ts(0).is_err() {
        return false;
    }
    if sc.opt_sep().is_none() || sc.opt_quoted().is_none() {
        return false;
    }
    let Some((st_s, st_e)) = sc.opt_tok(true) else {
        return false;
    };
    let st = &line[st_s..st_e];
    if !(st == b"-" || (st.len() == 3 && st.iter().all(u8::is_ascii_digit))) {
        return false;
    }
    let Some((by_s, by_e)) = sc.opt_tok(true) else {
        return false;
    };
    let by = &line[by_s..by_e];
    if !(by == b"-" || (!by.is_empty() && by.iter().all(u8::is_ascii_digit))) {
        return false;
    }
    let tail = skip_hws(line, sc.pos);
    if tail == line.len() {
        return true;
    }
    if tail == sc.pos {
        return false;
    }
    sc.pos = tail;
    sc.opt_quoted().is_some()
        && sc.opt_sep().is_some()
        && sc.opt_quoted().is_some()
        && skip_hws(line, sc.pos) == line.len()
}

fn parse_clf_token(
    line: &[u8],
    base_off: usize,
    s: usize,
    e: usize,
    as_uint: bool,
) -> Result<ClfSpan, ParseError> {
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
    let (kind, flags) = if as_uint {
        if tok.is_empty() || !tok.iter().all(u8::is_ascii_digit) {
            return Err(ParseError::new(base_off + s, ParseErrorKind::InvalidNumber));
        }
        // RFC 8259 forbids leading zeros like "007".
        let k = if tok.len() > 1 && tok[0] == b'0' {
            NodeKind::String
        } else {
            NodeKind::Number
        };
        (k, node_flags::PURE_ASCII)
    } else {
        (
            NodeKind::String,
            validate_utf8_ascii(tok).map_err(|k| ParseError::new(base_off + s, k))?,
        )
    };
    Ok(ClfSpan::Raw {
        lo: s,
        len: tok.len(),
        kind,
        flags,
    })
}

fn split_request_spans(line: &[u8], scratch: &[u8], req_span: ClfSpan) -> [ClfSpan; 3] {
    let (buf, base, len, is_raw) = match req_span {
        ClfSpan::Raw { lo, len, .. } => (line, lo, len, true),
        ClfSpan::Decoded { start, len, .. } => (scratch, start, len, false),
        ClfSpan::Null => return [ClfSpan::Null; 3],
    };
    let req = &buf[base..base + len];
    let (m_opt, p_opt, pr_opt) = if req.is_empty() || req == b"-" {
        (None, None, None)
    } else if let Some(sp1) = memchr::memchr(b' ', req) {
        let rest = &req[sp1 + 1..];
        if let Some(sp2) = memchr::memrchr(b' ', rest) {
            (
                Some(&req[..sp1]),
                Some(&rest[..sp2]),
                Some(&rest[sp2 + 1..]),
            )
        } else {
            (Some(&req[..sp1]), Some(rest), None)
        }
    } else {
        (Some(req), None, None)
    };
    let mk = |sub: Option<&[u8]>, off: usize| match sub {
        Some(s) => {
            let flags = u16::from(crate::kern::utf8::is_all_ascii(s)) * node_flags::PURE_ASCII;
            if is_raw {
                ClfSpan::Raw {
                    lo: off,
                    len: s.len(),
                    kind: NodeKind::String,
                    flags,
                }
            } else {
                ClfSpan::Decoded {
                    start: off,
                    len: s.len(),
                    kind: NodeKind::String,
                    flags,
                }
            }
        }
        None => ClfSpan::Null,
    };
    let p_off = base + m_opt.map_or(0, |m| m.len() + 1);
    let pr_off = pr_opt.map_or(base, |pr| base + len - pr.len());
    [mk(m_opt, base), mk(p_opt, p_off), mk(pr_opt, pr_off)]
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
fn decode_optional_quoted(
    line: &[u8],
    base_off: usize,
    start: usize,
    scratch: &mut Vec<u8>,
) -> Result<(ClfSpan, usize), ParseError> {
    scratch.clear();
    let (end, sp) = decode_clf_quoted(line, base_off, start, scratch)?;
    let is_dash = match sp {
        ClfSpan::Raw { lo, len: 1, .. } => line[lo] == b'-',
        ClfSpan::Decoded { start, len: 1, .. } => scratch[start] == b'-',
        _ => false,
    };
    Ok((if is_dash { ClfSpan::Null } else { sp }, end))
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
    let mut sc = ClfScan::new(line);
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

    // 1-3. host, ident, user
    for (idx, key) in [b"host".as_slice(), b"ident", b"user"]
        .into_iter()
        .enumerate()
    {
        let (s, e) = sc.req_tok(base_off, idx > 0)?;
        sc.pos = step_field!(
            key,
            s,
            parse_clf_token(line, base_off, s, e, false).map(|v| (v, e))
        );
    }

    // 4. [timestamp]
    let ts_open = sc.req_sep(base_off)?;
    sc.pos = step_field!(
        b"time",
        ts_open,
        sc.validate_ts(base_off).map(|(s, e)| {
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
    let req_pos = sc.req_sep(base_off)?;
    scratch.clear();
    let (req_end, req_span) = decode_clf_quoted(line, base_off, req_pos, scratch)?;
    for (key, span) in [b"method".as_slice(), b"path", b"protocol"]
        .into_iter()
        .zip(split_request_spans(line, scratch, req_span))
    {
        let _ = step_field!(key, req_pos, Ok::<_, ParseError>((span, req_end)));
    }
    sc.pos = req_end;

    // 8-9. status, bytes
    for key in [b"status".as_slice(), b"bytes"] {
        let (s, e) = sc.req_tok(base_off, true)?;
        sc.pos = step_field!(
            key,
            s,
            parse_clf_token(line, base_off, s, e, true).map(|v| (v, e))
        );
    }

    // 10-11. Optional Combined Log Format: "referer" "user_agent"
    let tail = skip_hws(line, sc.pos);
    if tail < line.len() {
        if tail == sc.pos {
            return Err(ParseError::new(
                base_off + sc.pos,
                ParseErrorKind::UnexpectedByte,
            ));
        }
        sc.pos = step_field!(
            b"referer",
            tail,
            decode_optional_quoted(line, base_off, tail, scratch)
        );
        let ua_start = sc.req_sep(base_off)?;
        let ua_after = step_field!(
            b"user_agent",
            ua_start,
            decode_optional_quoted(line, base_off, ua_start, scratch)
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
