//! Zero-DOM JSON `--stream` driver directly over [`crate::formats::json::parse_with_options`] and
//! [`crate::model::stream::StreamSink`], bounded-RAM [`fromstream_json_truncated`], and
//! pull-based [`JsonStreamPull`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::ByteRead;
use crate::kern::{IsaTier, detect_tier};
use crate::model::columnar::ScalarValue;
#[cfg(test)]
use crate::model::stream::FusedFromStream;
use crate::model::stream::{
    FusedStreamSink, JsonStreamConfig, StreamEvent, StreamPathStep, StreamSink,
    decode_scalar_number,
};
use crate::model::{MAX_SCALAR_LEN, NodeKind, ParseErrorKind, unescape_json_string};

use super::{
    ParseOptions, common, cursor_scan_literal, cursor_scan_number, cursor_scan_string,
    parser::parse_with_options_cold,
};

/// Zero-DOM JSON `--stream` driver directly over [`crate::formats::json::parse_with_options`] and
/// [`crate::model::DemandSink`] — allocates zero `TreeTape` nodes.
#[inline]
pub fn stream_json_zero_dom<F>(
    src: &[u8],
    cfg: JsonStreamConfig,
    mut on_event: F,
) -> Result<(), String>
where
    F: FnMut(StreamEvent) -> bool,
{
    stream_json_zero_dom_dyn(src, cfg, &mut on_event)
}

#[inline(never)]
fn stream_json_zero_dom_dyn(
    src: &[u8],
    cfg: JsonStreamConfig,
    on_event: &mut dyn FnMut(StreamEvent) -> bool,
) -> Result<(), String> {
    let mut pos = if src.starts_with(&[0xEF, 0xBB, 0xBF]) {
        3
    } else {
        0
    };
    while pos < src.len() && common::is_ws(src[pos]) {
        pos += 1;
    }

    let parse_opts = ParseOptions {
        max_depth: cfg.max_depth,
        allow_bom: false,
        allow_trailing: true,
    };
    let mut emitted = 0usize;

    while pos < src.len() {
        let slice = &src[pos..];
        let mut sink = StreamSink::new(slice, emitted, cfg.max_nodes, &mut *on_event);

        match parse_with_options_cold(slice, &mut sink, parse_opts) {
            Ok(consumed) => {
                emitted = sink.emitted();
                if sink.stopped_by_cb() {
                    return Ok(());
                }
                let step = (consumed as usize).max(1);
                pos = pos.saturating_add(step).min(src.len());
                while pos < src.len() && common::is_ws(src[pos]) {
                    pos += 1;
                }
            }
            Err(_) if sink.stopped_by_cb() => return Ok(()),
            Err(_) if sink.overflowed() => return Err(String::from("stream event limit exceeded")),
            Err(e) => {
                let err_off = e.offset as usize;
                let abs_off = pos.saturating_add(err_off);
                let msg = alloc::format!("parse error at byte {abs_off}: {:?}", e.kind);
                if cfg.stream_errors {
                    sink.emit_parse_error(err_off, msg);
                    return Ok(());
                }
                return Err(msg);
            }
        }
    }
    Ok(())
}

/// Streams JSON zero-DOM and invokes `on_value` for each reconstructed value under fused
/// `fromstream(truncate_depth | truncate_stream)` without allocating [`StreamEvent`]s.
#[inline]
pub fn stream_json_fused_truncated<F>(
    src: &[u8],
    truncate_depth: usize,
    cfg: JsonStreamConfig,
    mut on_value: F,
) -> Result<(), String>
where
    F: FnMut(ScalarValue) -> bool,
{
    stream_json_fused_truncated_dyn(src, truncate_depth, cfg, &mut on_value)
}

#[inline(never)]
fn stream_json_fused_truncated_dyn(
    src: &[u8],
    truncate_depth: usize,
    cfg: JsonStreamConfig,
    on_value: &mut dyn FnMut(ScalarValue) -> bool,
) -> Result<(), String> {
    let mut pos = if src.starts_with(&[0xEF, 0xBB, 0xBF]) {
        3
    } else {
        0
    };
    while pos < src.len() && common::is_ws(src[pos]) {
        pos += 1;
    }

    let parse_opts = ParseOptions {
        max_depth: cfg.max_depth,
        allow_bom: false,
        allow_trailing: true,
    };

    while pos < src.len() {
        let slice = &src[pos..];
        let mut sink = FusedStreamSink::new(
            slice,
            truncate_depth,
            cfg.max_depth,
            cfg.max_nodes,
            &mut *on_value,
        );
        match parse_with_options_cold(slice, &mut sink, parse_opts) {
            Ok(consumed) => {
                if let Some(e) = sink.take_error() {
                    return Err(e);
                }
                if sink.stopped_by_cb() {
                    return Ok(());
                }
                let step = (consumed as usize).max(1);
                pos = pos.saturating_add(step).min(src.len());
                while pos < src.len() && common::is_ws(src[pos]) {
                    pos += 1;
                }
            }
            Err(_) if sink.stopped_by_cb() => return Ok(()),
            Err(e) => {
                if let Some(err_msg) = sink.take_error() {
                    return Err(err_msg);
                }
                let abs_off = pos.saturating_add(e.offset as usize);
                return Err(alloc::format!(
                    "parse error at byte {abs_off}: {:?}",
                    e.kind
                ));
            }
        }
    }
    Ok(())
}

/// Convenience helper: streams JSON zero-DOM and reconstructs values via fused
/// `fromstream(truncate_depth | truncate_stream)`.
pub fn fromstream_json_truncated(
    src: &[u8],
    truncate_depth: usize,
    cfg: JsonStreamConfig,
) -> Result<Vec<ScalarValue>, String> {
    let mut out = Vec::new();
    stream_json_fused_truncated(src, truncate_depth, cfg, |v| {
        out.push(v);
        true
    })?;
    Ok(out)
}

// ============================================================================
// Pull-based O(depth)-memory RFC 8259 JSON `--stream` reader
// ============================================================================

const PULL_CHUNK_BYTES: usize = 64 * 1024;
const PULL_COMPACT_POS: usize = 32 * 1024;
const PULL_MAX_KEEP_CAP: usize = 256 * 1024;

#[inline]
const fn is_num_byte(b: u8) -> bool {
    matches!(b, b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E')
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PullExpect {
    ValueOrEndArr,
    Value,
    CommaOrEndArr,
    KeyOrEndObj,
    Key,
    Colon,
    CommaOrEndObj,
}

struct PullFrame {
    is_array: bool,
    next_idx: u64,
    had_child: bool,
    last_step: Option<StreamPathStep>,
    expect: PullExpect,
}

/// Incremental, pull-based, zero-recursion RFC 8259 JSON `--stream` event reader over any
/// [`ByteRead`] source. Reuses the SIMD/SWAR `cursor_scan_*` leaf scanners on unsplit buffer
/// slices, spilling into a bounded scratch buffer only across chunk boundaries.
pub struct JsonStreamPull<R> {
    reader: R,
    cfg: JsonStreamConfig,
    tier: IsaTier,
    buf: Box<[u8]>,
    pos: usize,
    filled: usize,
    base_off: u64,
    eof: bool,
    bom_checked: bool,
    done: bool,
    line: i64,
    emitted: usize,
    stack: Vec<PullFrame>,
    path: Vec<StreamPathStep>,
    tok_buf: Vec<u8>,
    unesc_buf: Vec<u8>,
}

impl<R: ByteRead> JsonStreamPull<R> {
    /// Creates a new pull-based JSON `--stream` reader over `reader`.
    pub fn new(reader: R, cfg: JsonStreamConfig) -> Self {
        Self {
            reader,
            cfg,
            tier: detect_tier(),
            buf: vec![0u8; PULL_CHUNK_BYTES].into_boxed_slice(),
            pos: 0,
            filled: 0,
            base_off: 0,
            eof: false,
            bom_checked: false,
            done: false,
            line: 1,
            emitted: 0,
            stack: Vec::new(),
            path: Vec::new(),
            tok_buf: Vec::new(),
            unesc_buf: Vec::new(),
        }
    }

    /// Returns the 1-based line number of the reader's current cursor position.
    #[inline]
    pub const fn line_number(&self) -> i64 {
        self.line
    }

    #[inline]
    fn abs_offset(&self) -> u64 {
        self.base_off.saturating_add(self.pos as u64)
    }

    #[inline]
    fn shrink_scratch(&mut self) {
        if self.tok_buf.capacity() > PULL_MAX_KEEP_CAP {
            self.tok_buf.clear();
            self.tok_buf.shrink_to(0);
        }
        if self.unesc_buf.capacity() > PULL_MAX_KEEP_CAP {
            self.unesc_buf.clear();
            self.unesc_buf.shrink_to(0);
        }
    }

    fn refill(&mut self) -> Result<bool, String> {
        if self.eof {
            return Ok(false);
        }
        if self.pos > 0 {
            self.buf.copy_within(self.pos..self.filled, 0);
            self.filled -= self.pos;
            self.base_off = self.base_off.saturating_add(self.pos as u64);
            self.pos = 0;
        }
        if self.filled >= self.buf.len() {
            return Ok(false);
        }
        match self.reader.read(&mut self.buf[self.filled..]) {
            Ok(0) => {
                self.eof = true;
                Ok(false)
            }
            Ok(n) => {
                self.filled += n;
                Ok(true)
            }
            Err(e) => {
                self.done = true;
                Err(alloc::format!("I/O error: {e}"))
            }
        }
    }

    #[inline]
    fn maybe_compact(&mut self) {
        if self.pos >= PULL_COMPACT_POS || self.pos >= self.filled {
            self.buf.copy_within(self.pos..self.filled, 0);
            self.filled -= self.pos;
            self.base_off = self.base_off.saturating_add(self.pos as u64);
            self.pos = 0;
        }
    }

    #[inline]
    fn peek_byte(&mut self) -> Result<Option<u8>, String> {
        if self.pos < self.filled {
            return Ok(Some(self.buf[self.pos]));
        }
        if self.refill()? && self.pos < self.filled {
            Ok(Some(self.buf[self.pos]))
        } else {
            Ok(None)
        }
    }

    fn skip_ws(&mut self) -> Result<(), String> {
        if !self.bom_checked {
            self.bom_checked = true;
            while self.filled - self.pos < 3 && !self.eof {
                if !self.refill()? {
                    break;
                }
            }
            if self.buf[self.pos..self.filled].starts_with(&[0xEF, 0xBB, 0xBF]) {
                self.pos += 3;
            }
        }
        loop {
            while self.pos < self.filled {
                match self.buf[self.pos] {
                    b' ' | b'\t' | b'\r' => self.pos += 1,
                    b'\n' => {
                        self.line += 1;
                        self.pos += 1;
                    }
                    _ => return Ok(()),
                }
            }
            self.maybe_compact();
            if !self.refill()? {
                return Ok(());
            }
        }
    }

    fn err_event_or_fail(&mut self, msg: String) -> Result<Option<StreamEvent>, String> {
        self.done = true;
        if self.cfg.stream_errors {
            let mut path = core::mem::take(&mut self.path);
            if let Some(top) = self.stack.last()
                && top.is_array
                && matches!(top.expect, PullExpect::Value | PullExpect::ValueOrEndArr)
            {
                path.push(StreamPathStep::Index(top.next_idx));
            }
            Ok(Some(StreamEvent::Error { message: msg, path }))
        } else {
            Err(msg)
        }
    }

    fn check_emit_limit(&mut self) -> Result<(), String> {
        if self.cfg.max_nodes > 0 && self.emitted >= self.cfg.max_nodes {
            self.done = true;
            return Err(String::from("stream event limit exceeded"));
        }
        self.emitted += 1;
        Ok(())
    }

    fn emit_leaf(&mut self, value: ScalarValue) -> Result<Option<StreamEvent>, String> {
        self.check_emit_limit()?;
        let path = self.path.clone();
        if let Some(parent) = self.stack.last_mut() {
            parent.last_step = self.path.pop();
        }
        Ok(Some(StreamEvent::Leaf { path, value }))
    }

    fn emit_close(&mut self, frame: PullFrame) -> Result<Option<StreamEvent>, String> {
        if !frame.had_child {
            let empty = if frame.is_array {
                ScalarValue::List(Vec::new())
            } else {
                ScalarValue::Struct(Vec::new())
            };
            self.emit_leaf(empty)
        } else if let Some(last) = frame.last_step {
            self.check_emit_limit()?;
            self.path.push(last);
            let path = self.path.clone();
            self.path.pop();
            if let Some(parent) = self.stack.last_mut() {
                parent.last_step = self.path.pop();
            }
            Ok(Some(StreamEvent::Close { path }))
        } else {
            if let Some(parent) = self.stack.last_mut() {
                parent.last_step = self.path.pop();
            }
            Ok(None)
        }
    }

    fn fmt_parse_err(&self, base: u64, off: usize, kind: ParseErrorKind) -> String {
        alloc::format!(
            "parse error at byte {}: {kind:?}",
            base.saturating_add(off as u64)
        )
    }

    fn read_string_spilled(&mut self, start: u64) -> Result<Result<String, String>, String> {
        self.tok_buf.clear();
        let slice = &self.buf[self.pos..self.filled];
        // Allow opening quote + MAX_SCALAR_LEN bytes + closing quote.
        let max_tok = MAX_SCALAR_LEN.saturating_add(2);
        if slice.len() > max_tok {
            return Ok(Err(self.fmt_parse_err(
                start,
                0,
                ParseErrorKind::NodeLimitExceeded,
            )));
        }
        self.tok_buf.extend_from_slice(slice);
        self.pos = self.filled;
        let mut scan_from = 1usize;
        let mut esc = false;
        'fill: loop {
            while scan_from < self.tok_buf.len() {
                let b = self.tok_buf[scan_from];
                scan_from += 1;
                if esc {
                    esc = false;
                } else if b == b'\\' {
                    esc = true;
                } else if b == b'"' || b < 0x20 {
                    break 'fill;
                }
            }
            if !self.refill()? {
                break;
            }
            let avail = &self.buf[self.pos..self.filled];
            let mut take = avail.len();
            let mut found = false;
            for (i, &b) in avail.iter().enumerate() {
                if esc {
                    esc = false;
                } else if b == b'\\' {
                    esc = true;
                } else if b == b'"' || b < 0x20 {
                    take = i + 1;
                    found = true;
                    break;
                }
            }
            if self.tok_buf.len().saturating_add(take) > max_tok {
                self.shrink_scratch();
                return Ok(Err(self.fmt_parse_err(
                    start,
                    0,
                    ParseErrorKind::NodeLimitExceeded,
                )));
            }
            self.tok_buf.extend_from_slice(&avail[..take]);
            self.pos += take;
            scan_from = self.tok_buf.len();
            if found {
                break;
            }
        }
        let res = match cursor_scan_string(&self.tok_buf, 1, self.tier) {
            Ok((_, Some(s))) => Ok(String::from(s)),
            Ok((end_pos, None)) => {
                match unescape_json_string(&self.tok_buf[1..end_pos], &mut self.unesc_buf) {
                    Ok(()) => Ok(String::from(
                        core::str::from_utf8(&self.unesc_buf).unwrap_or(""),
                    )),
                    Err(k) => Err(self.fmt_parse_err(start, 1, k)),
                }
            }
            Err(e) => Err(self.fmt_parse_err(start, e.offset as usize, e.kind)),
        };
        self.shrink_scratch();
        Ok(res)
    }

    fn read_json_string(&mut self) -> Result<Result<String, String>, String> {
        let start = self.abs_offset();
        if self.filled - self.pos < 2 && !self.eof {
            self.refill()?;
        }
        let slice = &self.buf[self.pos..self.filled];
        if slice.len() >= 2 {
            match cursor_scan_string(slice, 1, self.tier) {
                Ok((end_pos, Some(s))) => {
                    let out = String::from(s);
                    self.pos += end_pos + 1;
                    return Ok(Ok(out));
                }
                Ok((end_pos, None)) => {
                    let raw = &slice[1..end_pos];
                    let res = match unescape_json_string(raw, &mut self.unesc_buf) {
                        Ok(()) => Ok(String::from(
                            core::str::from_utf8(&self.unesc_buf).unwrap_or(""),
                        )),
                        Err(k) => Err(self.fmt_parse_err(start, 1, k)),
                    };
                    self.pos += end_pos + 1;
                    self.shrink_scratch();
                    return Ok(res);
                }
                Err(e) => {
                    let off = e.offset as usize;
                    let maybe_split = !self.eof
                        && (e.kind == ParseErrorKind::UnexpectedEof
                            || (matches!(
                                e.kind,
                                ParseErrorKind::InvalidUtf8
                                    | ParseErrorKind::InvalidEscape
                                    | ParseErrorKind::InvalidUnicodeEscape
                            ) && off.saturating_add(6) >= slice.len()));
                    if !maybe_split {
                        return Ok(Err(self.fmt_parse_err(start, off, e.kind)));
                    }
                }
            }
        }
        self.read_string_spilled(start)
    }

    fn read_number_spilled(&mut self, start: u64) -> Result<Result<ScalarValue, String>, String> {
        self.tok_buf.clear();
        let slice = &self.buf[self.pos..self.filled];
        if slice.len() > MAX_SCALAR_LEN {
            return Ok(Err(self.fmt_parse_err(
                start,
                0,
                ParseErrorKind::NodeLimitExceeded,
            )));
        }
        self.tok_buf.extend_from_slice(slice);
        self.pos = self.filled;
        while self.refill()? {
            let avail = &self.buf[self.pos..self.filled];
            let take = avail
                .iter()
                .position(|&b| !is_num_byte(b))
                .unwrap_or(avail.len());
            if self.tok_buf.len().saturating_add(take) > MAX_SCALAR_LEN {
                self.shrink_scratch();
                return Ok(Err(self.fmt_parse_err(
                    start,
                    0,
                    ParseErrorKind::NodeLimitExceeded,
                )));
            }
            self.tok_buf.extend_from_slice(&avail[..take]);
            self.pos += take;
            if take < avail.len() {
                break;
            }
        }
        let res = match cursor_scan_number(&self.tok_buf, 0) {
            Ok((end_pos, num_str, flags)) if end_pos == self.tok_buf.len() => {
                Ok(decode_scalar_number(num_str.as_bytes(), flags))
            }
            Ok((end_pos, _, _)) => {
                Err(self.fmt_parse_err(start, end_pos, ParseErrorKind::InvalidNumber))
            }
            Err(e) => Err(self.fmt_parse_err(start, e.offset as usize, e.kind)),
        };
        self.shrink_scratch();
        Ok(res)
    }

    fn read_json_number(&mut self) -> Result<Result<ScalarValue, String>, String> {
        let start = self.abs_offset();
        let slice = &self.buf[self.pos..self.filled];
        match cursor_scan_number(slice, 0) {
            Ok((end_pos, num_str, flags)) => {
                if end_pos == slice.len() && !self.eof {
                    return self.read_number_spilled(start);
                }
                let val = decode_scalar_number(num_str.as_bytes(), flags);
                self.pos += end_pos;
                Ok(Ok(val))
            }
            Err(e) => {
                let maybe_split = !self.eof
                    && slice.iter().all(|&b| is_num_byte(b))
                    && matches!(
                        e.kind,
                        ParseErrorKind::UnexpectedEof | ParseErrorKind::InvalidNumber
                    );
                if maybe_split {
                    return self.read_number_spilled(start);
                }
                Ok(Err(self.fmt_parse_err(start, e.offset as usize, e.kind)))
            }
        }
    }

    fn read_json_literal(&mut self) -> Result<Result<ScalarValue, String>, String> {
        let start = self.abs_offset();
        while self.filled - self.pos < 5 && !self.eof {
            if !self.refill()? {
                break;
            }
        }
        let slice = &self.buf[self.pos..self.filled];
        match cursor_scan_literal(slice, 0) {
            Ok((end_pos, kind)) => {
                self.pos += end_pos;
                Ok(Ok(match kind {
                    NodeKind::True => ScalarValue::Bool(true),
                    NodeKind::False => ScalarValue::Bool(false),
                    _ => ScalarValue::Null,
                }))
            }
            Err(e) => Ok(Err(self.fmt_parse_err(start, e.offset as usize, e.kind))),
        }
    }

    fn check_root_follow(&mut self) -> Result<Option<String>, String> {
        if !self.stack.is_empty() {
            return Ok(None);
        }
        if let Some(nb) = self.peek_byte()?
            && !common::is_valid_value_follow(nb, 0, true, false)
        {
            return Ok(Some(self.fmt_parse_err(
                self.abs_offset(),
                0,
                ParseErrorKind::TrailingBytes,
            )));
        }
        Ok(None)
    }

    fn begin_child(&mut self) {
        if let Some(parent) = self.stack.last_mut() {
            parent.had_child = true;
            if parent.is_array {
                let step = StreamPathStep::Index(parent.next_idx);
                parent.next_idx += 1;
                self.path.push(step);
                parent.expect = PullExpect::CommaOrEndArr;
            } else {
                parent.expect = PullExpect::CommaOrEndObj;
            }
        }
    }

    /// Pulls the next [`StreamEvent`] from the input stream, or `Ok(None)` at clean EOF.
    pub fn next_event(&mut self) -> Result<Option<StreamEvent>, String> {
        loop {
            if self.done {
                return Ok(None);
            }
            self.skip_ws()?;
            let Some(b) = self.peek_byte()? else {
                return if self.stack.is_empty() {
                    Ok(None)
                } else {
                    let off = self.abs_offset();
                    self.err_event_or_fail(self.fmt_parse_err(
                        off,
                        0,
                        ParseErrorKind::UnexpectedEof,
                    ))
                };
            };
            if let Some(expect) = self.stack.last().map(|f| f.expect) {
                match expect {
                    PullExpect::CommaOrEndArr => {
                        if b == b',' {
                            self.pos += 1;
                            self.stack.last_mut().unwrap().expect = PullExpect::Value;
                            continue;
                        }
                        if b == b']' {
                            self.pos += 1;
                            let frame = self.stack.pop().unwrap();
                            if let Some(ev) = self.emit_close(frame)? {
                                return Ok(Some(ev));
                            }
                            continue;
                        }
                        let off = self.abs_offset();
                        return self.err_event_or_fail(self.fmt_parse_err(
                            off,
                            0,
                            ParseErrorKind::UnexpectedByte,
                        ));
                    }
                    PullExpect::CommaOrEndObj => {
                        if b == b',' {
                            self.pos += 1;
                            self.stack.last_mut().unwrap().expect = PullExpect::Key;
                            continue;
                        }
                        if b == b'}' {
                            self.pos += 1;
                            let frame = self.stack.pop().unwrap();
                            if let Some(ev) = self.emit_close(frame)? {
                                return Ok(Some(ev));
                            }
                            continue;
                        }
                        let off = self.abs_offset();
                        return self.err_event_or_fail(self.fmt_parse_err(
                            off,
                            0,
                            ParseErrorKind::UnexpectedByte,
                        ));
                    }
                    PullExpect::KeyOrEndObj if b == b'}' => {
                        self.pos += 1;
                        let frame = self.stack.pop().unwrap();
                        if let Some(ev) = self.emit_close(frame)? {
                            return Ok(Some(ev));
                        }
                        continue;
                    }
                    PullExpect::KeyOrEndObj | PullExpect::Key => {
                        if b != b'"' {
                            let off = self.abs_offset();
                            return self.err_event_or_fail(self.fmt_parse_err(
                                off,
                                0,
                                ParseErrorKind::UnexpectedByte,
                            ));
                        }
                        match self.read_json_string()? {
                            Ok(key) => {
                                self.path.push(StreamPathStep::Key(key));
                                self.stack.last_mut().unwrap().expect = PullExpect::Colon;
                                continue;
                            }
                            Err(msg) => return self.err_event_or_fail(msg),
                        }
                    }
                    PullExpect::Colon => {
                        if b != b':' {
                            let off = self.abs_offset();
                            return self.err_event_or_fail(self.fmt_parse_err(
                                off,
                                0,
                                ParseErrorKind::UnexpectedByte,
                            ));
                        }
                        self.pos += 1;
                        self.stack.last_mut().unwrap().expect = PullExpect::Value;
                        continue;
                    }
                    PullExpect::ValueOrEndArr if b == b']' => {
                        self.pos += 1;
                        let frame = self.stack.pop().unwrap();
                        if let Some(ev) = self.emit_close(frame)? {
                            return Ok(Some(ev));
                        }
                        continue;
                    }
                    PullExpect::ValueOrEndArr | PullExpect::Value => {}
                }
            }

            // Parse a JSON value at `b`.
            match b {
                b'{' | b'[' => {
                    if self.stack.len() >= self.cfg.max_depth {
                        let off = self.abs_offset();
                        return self.err_event_or_fail(self.fmt_parse_err(
                            off,
                            0,
                            ParseErrorKind::DepthExceeded,
                        ));
                    }
                    self.pos += 1;
                    self.begin_child();
                    let is_array = b == b'[';
                    self.stack.push(PullFrame {
                        is_array,
                        next_idx: 0,
                        had_child: false,
                        last_step: None,
                        expect: if is_array {
                            PullExpect::ValueOrEndArr
                        } else {
                            PullExpect::KeyOrEndObj
                        },
                    });
                }
                b'"' => {
                    let s = match self.read_json_string()? {
                        Ok(s) => s,
                        Err(msg) => return self.err_event_or_fail(msg),
                    };
                    self.begin_child();
                    self.maybe_compact();
                    return self.emit_leaf(ScalarValue::Utf8(s));
                }
                b't' | b'f' | b'n' => {
                    let val = match self.read_json_literal()? {
                        Ok(v) => v,
                        Err(msg) => return self.err_event_or_fail(msg),
                    };
                    if let Some(err) = self.check_root_follow()? {
                        return self.err_event_or_fail(err);
                    }
                    self.begin_child();
                    return self.emit_leaf(val);
                }
                b'-' | b'0'..=b'9' => {
                    let val = match self.read_json_number()? {
                        Ok(v) => v,
                        Err(msg) => return self.err_event_or_fail(msg),
                    };
                    if let Some(err) = self.check_root_follow()? {
                        return self.err_event_or_fail(err);
                    }
                    self.begin_child();
                    self.maybe_compact();
                    return self.emit_leaf(val);
                }
                _ => {
                    let off = self.abs_offset();
                    return self.err_event_or_fail(self.fmt_parse_err(
                        off,
                        0,
                        ParseErrorKind::UnexpectedByte,
                    ));
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reference_fromstream(
        src: &[u8],
        truncate_depth: usize,
        cfg: JsonStreamConfig,
    ) -> Result<Vec<ScalarValue>, String> {
        let mut recon = FusedFromStream::new(truncate_depth, cfg.max_depth, cfg.max_nodes);
        let mut out = Vec::new();
        let mut err_slot = None;
        stream_json_zero_dom(src, cfg, |ev| match recon.push_event(&ev) {
            Ok(Some(v)) => {
                out.push(v);
                true
            }
            Ok(None) => true,
            Err(e) => {
                err_slot = Some(e);
                false
            }
        })?;
        if let Some(e) = err_slot {
            return Err(e);
        }
        Ok(out)
    }

    #[test]
    fn fused_stream_sink_matches_event_reconstructor_exact_parity() {
        let docs: &[&[u8]] = &[
            br#"42"#,
            br#"[]"#,
            br#"{}"#,
            br#"[1, {}, [], {"a": 1, "a": 2, "b": {"c": [], "d": "x\ny"}}]"#,
            br#"[{"k": [1, 2]}, {"k": []}, {"k": {"p": true, "q": null, "r": -3.5}}]"#,
            br#"{"a":1} {"b":[2,3]}"#,
        ];
        let cfg = JsonStreamConfig::default();
        for &doc in docs {
            for depth in 0..=2 {
                let got = fromstream_json_truncated(doc, depth, cfg);
                let want = reference_fromstream(doc, depth, cfg);
                assert_eq!(
                    got,
                    want,
                    "depth={depth} doc={}",
                    core::str::from_utf8(doc).unwrap()
                );
            }
        }
        let mut prefix = Vec::new();
        stream_json_fused_truncated(br#"[{"a":1},{"a":2},{"a":3}]"#, 1, cfg, |v| {
            prefix.push(v);
            prefix.len() < 2
        })
        .unwrap();
        assert_eq!(prefix.len(), 2);
    }

    struct ChunkedSliceReader<'a> {
        data: &'a [u8],
        pos: usize,
        chunk: usize,
    }

    impl ByteRead for ChunkedSliceReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> Result<usize, crate::host::IoError> {
            let rem = &self.data[self.pos..];
            let n = rem.len().min(buf.len()).min(self.chunk);
            buf[..n].copy_from_slice(&rem[..n]);
            self.pos += n;
            Ok(n)
        }
    }

    fn drain_pull(
        doc: &[u8],
        chunk: usize,
        cfg: JsonStreamConfig,
    ) -> (Vec<StreamEvent>, Result<(), String>) {
        let mut pull = JsonStreamPull::new(
            ChunkedSliceReader {
                data: doc,
                pos: 0,
                chunk,
            },
            cfg,
        );
        let mut evs = Vec::new();
        loop {
            match pull.next_event() {
                Ok(Some(ev)) => evs.push(ev),
                Ok(None) => return (evs, Ok(())),
                Err(e) => return (evs, Err(e)),
            }
        }
    }

    #[test]
    fn json_stream_pull_matches_zero_dom_across_chunk_boundaries() {
        let cases: &[&[u8]] = &[
            br#""#,
            br#"  "#,
            b"\xEF\xBB\xBF",
            b"\xEF\xBB",
            b"\xEF\xBB\xBF{\"a\":1}\n{\"b\":[true,false,null,-3.25e2]}\n",
            br#"[] {} [1, {}, [], {"x": "hi\n\"\\/\u0041\uD83D\uDE00"}]"#,
            br#"1 2 3 "str" null"#,
            br#"1true"#,
            br#"truefalse"#,
            br#"null1"#,
            b"1\x1e2",
            br#"123,456"#,
            br#"123bad"#,
            br#"[1, bad]"#,
            br#"[bad]"#,
            br#"{"a": [1, 2"#,
            br#""\uD83D""#,
            br#""\uDE00""#,
            br#""\uD83Dx""#,
            b"\"a\x01b\"",
            b"\"a\nb\"",
            br#"[1,]"#,
            br#"{"a":1,}"#,
            br#"01"#,
            br#"-01"#,
            br#"1."#,
            br#"1e+"#,
            br#"-"#,
            br#"1.2.3"#,
            b"\"\xc3\x28\"",
            b"\"\xe2\x82\"",
            br#"[[[[1]]]]"#,
        ];
        for &stream_errors in &[false, true] {
            let cfg = JsonStreamConfig {
                stream_errors,
                max_depth: 3,
                max_nodes: 0,
            };
            for &doc in cases {
                let mut ref_evs = Vec::new();
                let ref_res = stream_json_zero_dom(doc, cfg, |ev| {
                    ref_evs.push(ev);
                    true
                });
                for &chunk in &[1usize, 2, 3, 7, 1024] {
                    let (got_evs, got_res) = drain_pull(doc, chunk, cfg);
                    assert_eq!(
                        got_res.is_ok(),
                        ref_res.is_ok(),
                        "stream_errors={stream_errors} chunk={chunk} doc={doc:?} got={got_res:?} ref={ref_res:?}"
                    );
                    if ref_res.is_err() && !stream_errors {
                        continue;
                    }
                    assert_eq!(
                        got_evs.len(),
                        ref_evs.len(),
                        "stream_errors={stream_errors} chunk={chunk} doc={doc:?} got={got_evs:?} ref={ref_evs:?}"
                    );
                    for (g, r) in got_evs.iter().zip(ref_evs.iter()) {
                        match (g, r) {
                            (
                                StreamEvent::Error { path: gp, .. },
                                StreamEvent::Error { path: rp, .. },
                            ) => assert_eq!(gp, rp, "error path mismatch on doc={doc:?}"),
                            _ => assert_eq!(g, r, "event mismatch on doc={doc:?}"),
                        }
                    }
                }
            }
        }

        // `max_nodes` must error even when `stream_errors: true` (matching `stream_json_zero_dom`).
        let lim_cfg = JsonStreamConfig {
            stream_errors: true,
            max_depth: 16,
            max_nodes: 2,
        };
        let (_, lim_res) = drain_pull(br#"[1, 2, 3]"#, 2, lim_cfg);
        assert!(lim_res.is_err());
        assert!(lim_res.unwrap_err().contains("stream event limit"));

        // Token spanning across the 64 KiB internal buffer boundary shrinks scratch after finish.
        let long_str = "x".repeat(70_000);
        let doc = alloc::format!("[{{\"big\":\"{long_str}\"}},{{\"n\":99}}]");
        let mut pull = JsonStreamPull::new(
            ChunkedSliceReader {
                data: doc.as_bytes(),
                pos: 0,
                chunk: 4096,
            },
            JsonStreamConfig::default(),
        );
        let mut evs = Vec::new();
        while let Some(ev) = pull.next_event().unwrap() {
            evs.push(ev);
        }
        assert!(pull.tok_buf.capacity() <= PULL_MAX_KEEP_CAP);
        assert!(pull.unesc_buf.capacity() <= PULL_MAX_KEEP_CAP);
        assert!(matches!(
            &evs[0],
            StreamEvent::Leaf { value: ScalarValue::Utf8(s), .. } if s.len() == 70_000
        ));
        assert!(matches!(
            &evs[2],
            StreamEvent::Leaf {
                value: ScalarValue::Int64(99),
                ..
            }
        ));
    }
}
