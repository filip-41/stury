//! Incremental streaming partial RFC 8259 JSON parser (`no_std + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Feeds arbitrary byte chunks in O(N) time while strictly validating RFC 8259 syntax and
//! producing valid RFC 8259 JSON or owned [`TreeTape<'static>`] snapshots at any byte boundary.

#![forbid(unsafe_code)]

use alloc::vec::Vec;
use core::fmt;

use super::{ParseOptions, common::is_ws, parse_with_options};
use crate::model::{
    DEFAULT_MAX_DEPTH, DemandSink, NodeKind, NodeRole, ParseErrorKind as PEK, SinkAction, TapeSink,
    TreeTape, hex_nibble, node_flags, unescape_json_string,
};

/// Default maximum buffered input bytes (`64 MiB`) for [`PartialJsonParser`].
pub const DEFAULT_MAX_BYTES: usize = 64 * 1024 * 1024;

/// Error returned by [`PartialJsonParser`] methods, carrying the zero-based stream byte offset.
#[non_exhaustive]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartialError {
    /// No valid JSON value prefix has been received yet.
    Incomplete(usize),
    /// Input violated strict RFC 8259 JSON syntax.
    Syntax(usize, PEK),
    /// Buffered input exceeded `max_bytes`.
    MaxBytesExceeded(usize),
    /// Container nesting exceeded `max_depth`.
    DepthExceeded(usize),
    /// Heap allocation failed while buffering or snapshotting.
    OutOfMemory(usize),
}

impl fmt::Display for PartialError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "partial JSON error: {self:?}")
    }
}
impl core::error::Error for PartialError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StrSub {
    Norm,
    Esc,
    EscU(u16, u8),
    Low(u8),
    Utf8(u8, u8, u8),
}

// Number sub-states stored in `State::Num(_, u8)`:
// 0: AfterMinus, 1: AfterZero, 2: Int, 3: AfterDot, 4: Frac, 5: AfterExp, 6: ExpSign, 7: ExpDig.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Val(bool),
    Key(bool),
    Colon,
    Str(bool, usize, StrSub),
    Num(Option<usize>, u8),
    Lit(&'static [u8], u8),
    After,
    Done,
}

/// Incremental strict RFC 8259 partial JSON streaming parser.
#[derive(Debug, Clone)]
pub struct PartialJsonParser {
    buf: Vec<u8>,
    stack: Vec<u8>,
    state: State,
    commit_end: Option<usize>,
    bom: u8,
    fed: usize,
    max_bytes: usize,
    max_depth: usize,
    failed: Option<PartialError>,
}

impl Default for PartialJsonParser {
    fn default() -> Self {
        Self::new()
    }
}

impl PartialJsonParser {
    /// Creates a new parser with default limits (`64 MiB` max bytes, [`DEFAULT_MAX_DEPTH`]).
    #[must_use]
    pub fn new() -> Self {
        Self::with_limits(DEFAULT_MAX_BYTES, DEFAULT_MAX_DEPTH)
    }
    /// Creates a new parser with a custom maximum buffered byte limit and default max depth.
    #[must_use]
    pub fn with_max_bytes(max_bytes: usize) -> Self {
        Self::with_limits(max_bytes, DEFAULT_MAX_DEPTH)
    }
    /// Creates a new parser with explicit `max_bytes` and `max_depth` limits.
    #[must_use]
    pub fn with_limits(max_bytes: usize, max_depth: usize) -> Self {
        Self {
            buf: Vec::new(),
            stack: Vec::new(),
            state: State::Val(false),
            commit_end: None,
            bom: 0,
            fed: 0,
            max_bytes,
            max_depth,
            failed: None,
        }
    }
    /// Total number of raw stream bytes accepted so far (including any stripped leading UTF-8 BOM).
    #[must_use]
    pub const fn consumed_bytes(&self) -> usize {
        self.fed
    }
    /// Returns `true` if a complete root JSON value has finished cleanly (a standalone root number
    /// completes on trailing whitespace or [`finish`](Self::finish)).
    #[must_use]
    pub const fn is_complete(&self) -> bool {
        self.failed.is_none() && matches!(self.state, State::Done)
    }

    /// Feeds the next chunk of raw JSON bytes into the incremental parser.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<(), PartialError> {
        self.failed.map_or(Ok(()), Err)?;
        if chunk.is_empty() {
            return Ok(());
        }
        if chunk.len() > self.max_bytes.saturating_sub(self.fed) {
            return self.fail(PartialError::MaxBytesExceeded(self.fed));
        }
        if self.buf.try_reserve(chunk.len()).is_err() {
            return self.fail(PartialError::OutOfMemory(self.fed));
        }
        for &b in chunk {
            let off = self.fed;
            if self.bom < 3 {
                if b == [0xEF, 0xBB, 0xBF][self.bom as usize] {
                    self.bom += 1;
                    self.fed += 1;
                    continue;
                }
                if self.bom != 0 {
                    return self.fail(PartialError::Syntax(off, PEK::UnexpectedByte));
                }
                self.bom = 3;
            }
            let bp = self.buf.len();
            self.buf.push(b);
            self.fed += 1;
            if let Err(err) = self.step_byte(b, bp, off) {
                return self.fail(err);
            }
        }
        Ok(())
    }

    /// Validates that the fed bytes form a complete RFC 8259 JSON document.
    pub fn finish(&mut self) -> Result<(), PartialError> {
        self.failed.map_or(Ok(()), Err)?;
        match (self.bom, self.state) {
            (1 | 2, _) => Err(PartialError::Incomplete(self.fed)),
            (_, State::Done) => Ok(()),
            (_, State::Num(Some(e), 1 | 2 | 4 | 7)) if self.stack.is_empty() => {
                self.commit_end = Some(e);
                self.state = State::Done;
                Ok(())
            }
            _ => Err(PartialError::Incomplete(self.fed)),
        }
    }

    /// Materializes a valid RFC 8259 JSON snapshot representing the valid prefix fed so far.
    pub fn snapshot_json(&self) -> Result<Vec<u8>, PartialError> {
        self.failed.map_or(Ok(()), Err)?;
        let inc = PartialError::Incomplete(self.fed);
        let (end, close_q) = match self.state {
            State::Str(false, se, _) => (se, true),
            State::Num(Some(e), _) => (e, false),
            _ => (self.commit_end.ok_or(inc)?, false),
        };
        let mut out = Vec::new();
        out.try_reserve_exact(end + usize::from(close_q) + self.stack.len())
            .map_err(|_| PartialError::OutOfMemory(self.fed))?;
        out.extend_from_slice(&self.buf[..end]);
        if close_q {
            out.push(b'"');
        }
        out.extend(self.stack.iter().rev().copied());
        Ok(out)
    }

    /// Materializes both the valid RFC 8259 JSON snapshot and an owned [`TreeTape<'static>`].
    pub fn snapshot_tape(&self) -> Result<(Vec<u8>, TreeTape<'static>), PartialError> {
        let json = self.snapshot_json()?;
        let mut sink = OwnedTapeSink {
            src: &json,
            inner: TapeSink::with_capacity(b"", json.len() >> 4),
            scratch: Vec::new(),
        };
        let opts = ParseOptions {
            max_depth: self.max_depth,
            allow_bom: false,
            allow_trailing: false,
        };
        let map = |off: u64, k: PEK| match k {
            PEK::OutOfMemory => PartialError::OutOfMemory(off as usize),
            PEK::DepthExceeded => PartialError::DepthExceeded(off as usize),
            other => PartialError::Syntax(off as usize, other),
        };
        let rc = parse_with_options(&json, &mut sink, opts)
            .map_err(|e| map(e.offset, sink.inner.failure_kind().unwrap_or(e.kind)))?;
        let tape = sink.inner.finish(rc).map_err(|e| map(e.offset, e.kind))?;
        Ok((json, tape))
    }
    #[cold]
    fn fail(&mut self, err: PartialError) -> Result<(), PartialError> {
        self.failed = Some(err);
        Err(err)
    }
    fn done_val(&mut self, end: usize, pop: bool) -> State {
        if pop {
            self.stack.pop();
        }
        self.commit_end = Some(end);
        if self.stack.is_empty() {
            State::Done
        } else {
            State::After
        }
    }

    fn step_byte(&mut self, b: u8, bp: usize, off: usize) -> Result<(), PartialError> {
        use PartialError::{DepthExceeded, OutOfMemory, Syntax};
        use State::*;
        if let Num(ve, sub) = self.state {
            if let Some(next) = step_num(b, bp, ve, sub).map_err(|k| Syntax(off, k))? {
                self.state = next;
                return Ok(());
            }
            self.state = self.done_val(bp, false);
        }
        if is_ws(b) && matches!(self.state, Val(_) | Key(_) | Colon | After | Done) {
            return Ok(());
        }
        self.state = match self.state {
            Str(k, se, sub) => step_str(b, bp, k, se, sub)
                .map_err(|e| Syntax(off, e))?
                .unwrap_or_else(|| self.done_val(bp + 1, false)),
            Lit(w, m) if b != w[usize::from(m)] => return Err(Syntax(off, PEK::InvalidLiteral)),
            Lit(w, m) if usize::from(m + 1) == w.len() => self.done_val(bp + 1, false),
            Lit(w, m) => Lit(w, m + 1),
            Val(ac) => match b {
                b']' if ac => self.done_val(bp + 1, true),
                b'[' | b'{' => {
                    if self.stack.len() >= self.max_depth {
                        return Err(DepthExceeded(off));
                    }
                    self.stack.try_reserve(1).map_err(|_| OutOfMemory(off))?;
                    self.stack.push(if b == b'[' { b']' } else { b'}' });
                    self.commit_end = Some(bp + 1);
                    if b == b'[' { Val(true) } else { Key(true) }
                }
                b'"' => Str(false, bp + 1, StrSub::Norm),
                b'-' => Num(None, 0),
                b'0' => Num(Some(bp + 1), 1),
                b'1'..=b'9' => Num(Some(bp + 1), 2),
                b't' => Lit(b"true", 1),
                b'f' => Lit(b"false", 1),
                b'n' => Lit(b"null", 1),
                _ => return Err(Syntax(off, PEK::UnexpectedByte)),
            },
            Key(true) if b == b'}' => self.done_val(bp + 1, true),
            Key(_) if b == b'"' => Str(true, bp + 1, StrSub::Norm),
            Colon if b == b':' => Val(false),
            After => match (b, self.stack.last().copied()) {
                (b',', Some(b']')) => Val(false),
                (b',', Some(b'}')) => Key(false),
                (b, Some(cl)) if b == cl => self.done_val(bp + 1, true),
                _ => return Err(Syntax(off, PEK::UnexpectedByte)),
            },
            Done => return Err(Syntax(off, PEK::TrailingBytes)),
            Key(_) | Colon | Num(..) => return Err(Syntax(off, PEK::UnexpectedByte)),
        };
        Ok(())
    }
}

fn step_num(b: u8, bp: usize, ve: Option<usize>, sub: u8) -> Result<Option<State>, PEK> {
    let (nve, nsub) = match (sub, b) {
        (0, b'0') => (Some(bp + 1), 1),
        (0 | 2, b'1'..=b'9') | (2, b'0') => (Some(bp + 1), 2),
        (1, b'0'..=b'9') => return Err(PEK::InvalidNumber),
        (1 | 2, b'.') => (ve, 3),
        (3 | 4, b'0'..=b'9') => (Some(bp + 1), 4),
        (1 | 2 | 4, b'e' | b'E') => (ve, 5),
        (5, b'+' | b'-') => (ve, 6),
        (5..=7, b'0'..=b'9') => (Some(bp + 1), 7),
        (1 | 2 | 4 | 7, _) => return Ok(None),
        _ => return Err(PEK::InvalidNumber),
    };
    Ok(Some(State::Num(nve, nsub)))
}

fn step_str(b: u8, bp: usize, is_key: bool, se: usize, sub: StrSub) -> Result<Option<State>, PEK> {
    use StrSub::*;
    let (adv, nsub) = match sub {
        Norm => match b {
            b'"' => return Ok(is_key.then_some(State::Colon)),
            b'\\' => (false, Esc),
            0x00..=0x1F => return Err(PEK::InvalidControlChar),
            0x20..=0x7F => (true, Norm),
            0xC2..=0xDF => (false, Utf8(1, 0x80, 0xBF)),
            0xE0 => (false, Utf8(2, 0xA0, 0xBF)),
            0xE1..=0xEC | 0xEE..=0xEF => (false, Utf8(2, 0x80, 0xBF)),
            0xED => (false, Utf8(2, 0x80, 0x9F)),
            0xF0 => (false, Utf8(3, 0x90, 0xBF)),
            0xF1..=0xF3 => (false, Utf8(3, 0x80, 0xBF)),
            0xF4 => (false, Utf8(3, 0x80, 0x8F)),
            _ => return Err(PEK::InvalidUtf8),
        },
        Esc => match b {
            b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => (true, Norm),
            b'u' => (false, EscU(0, 4)),
            _ => return Err(PEK::InvalidEscape),
        },
        EscU(val, rem) => {
            let d = hex_nibble(b);
            match (d, rem, (val << 4) | u16::from(d)) {
                (16.., _, _) | (_, 1, 0xDC00..=0xDFFF) => return Err(PEK::InvalidUnicodeEscape),
                (_, 2.., nv) => (false, EscU(nv, rem - 1)),
                (_, _, 0xD800..=0xDBFF) => (false, Low(0)),
                _ => (true, Norm),
            }
        }
        Low(s) => {
            let ok = matches!(
                (s, b, hex_nibble(b)),
                (0, b'\\', _) | (1, b'u', _) | (2, _, 0xD) | (3, _, 0xC..=0xF) | (4 | 5, _, 0..=15)
            );
            if !ok {
                return Err(PEK::InvalidUnicodeEscape);
            }
            (s == 5, if s < 5 { Low(s + 1) } else { Norm })
        }
        Utf8(r, lo, hi) => {
            if b < lo || b > hi {
                return Err(PEK::InvalidUtf8);
            }
            (r == 1, if r > 1 { Utf8(r - 1, 0x80, 0xBF) } else { Norm })
        }
    };
    let nse = if adv { bp + 1 } else { se };
    Ok(Some(State::Str(is_key, nse, nsub)))
}

type TapeR = <TapeSink<'static> as DemandSink>::Regs;
struct OwnedTapeSink<'a> {
    src: &'a [u8],
    inner: TapeSink<'static>,
    scratch: Vec<u8>,
}

impl DemandSink for OwnedTapeSink<'_> {
    const CAN_SKIP: bool = false;
    type Regs = TapeR;
    fn init_regs(&mut self) -> TapeR {
        self.inner.init_regs()
    }
    fn finish_regs(&mut self, r: TapeR) {
        self.inner.finish_regs(r);
    }
    fn on_open(&mut self, r: TapeR, lo: u64, k: NodeKind, role: NodeRole) -> (TapeR, SinkAction) {
        self.inner.on_open(r, lo, k, role)
    }
    fn on_close(&mut self, r: TapeR, off: u64, k: NodeKind) -> (TapeR, SinkAction) {
        self.inner.on_close(r, off, k)
    }
    fn on_scalar(
        &mut self,
        r: TapeR,
        lo: u64,
        n: u32,
        k: NodeKind,
        role: NodeRole,
        mut fl: u16,
    ) -> (TapeR, SinkAction) {
        let mut raw = &self.src[lo as usize..lo as usize + n as usize];
        if k == NodeKind::String && (fl & node_flags::NEEDS_DECODE) != 0 {
            if unescape_json_string(raw, &mut self.scratch).is_err() {
                return (r, SinkAction::Abort);
            }
            raw = &self.scratch;
            fl &= !node_flags::NEEDS_DECODE;
        }
        self.inner.on_scalar_bytes(r, raw, k, role, fl)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::json::validate;

    fn snapshot_str(p: &PartialJsonParser) -> alloc::string::String {
        alloc::string::String::from_utf8(p.snapshot_json().expect("valid snapshot")).unwrap()
    }

    #[test]
    fn byte_by_byte_complex_nested_document_is_always_valid_json() {
        let doc = concat!(
            r#"{"user":{"name":"Ada \"Lovelace\"","emoji":"café 🦀 \uD83D\uDE00\n\t\\","#,
            r#""scores":[0,-12,3.14159,1e+10,-2.5E-3,true,false,null,[],{}],"#,
            r#""nested":[{"k1":"v1","k2":[1,2,3]},{"empty":""}]}}"#,
        )
        .as_bytes();

        let mut p = PartialJsonParser::new();
        for (i, &b) in doc.iter().enumerate() {
            p.feed(&[b])
                .unwrap_or_else(|e| panic!("failed at byte {i}: {e}"));
            let snap = p
                .snapshot_json()
                .unwrap_or_else(|e| panic!("snap failed at {i}: {e}"));
            validate(&snap).unwrap_or_else(|e| {
                panic!(
                    "invalid snapshot JSON at byte {i} ({:?}): {e:?}",
                    core::str::from_utf8(&snap)
                )
            });
            let (tape_json, tape) = p.snapshot_tape().expect("snapshot_tape");
            assert_eq!(tape_json, snap);
            assert!(!tape.nodes().is_empty());
        }
        p.finish().expect("complete");
        assert!(p.is_complete());
        assert_eq!(p.consumed_bytes(), doc.len());
        assert_eq!(p.snapshot_json().unwrap(), doc);
    }

    #[test]
    fn empty_whitespace_and_incomplete_root_tokens() {
        let mut p = PartialJsonParser::new();
        assert!(matches!(
            p.snapshot_json(),
            Err(PartialError::Incomplete(0))
        ));
        p.feed(b"   \n\t\r  ").unwrap();
        assert!(matches!(
            p.snapshot_json(),
            Err(PartialError::Incomplete(8))
        ));
        assert!(matches!(p.finish(), Err(PartialError::Incomplete(8))));

        for prefix in [
            b"t".as_slice(),
            b"tr",
            b"tru",
            b"f",
            b"fa",
            b"fal",
            b"fals",
            b"n",
            b"nu",
            b"nul",
            b"-",
        ] {
            let mut q = PartialJsonParser::new();
            q.feed(prefix).unwrap();
            assert_eq!(
                q.snapshot_json().unwrap_err(),
                PartialError::Incomplete(prefix.len()),
                "prefix {prefix:?}"
            );
            assert_eq!(
                q.finish().unwrap_err(),
                PartialError::Incomplete(prefix.len())
            );
        }
    }

    #[test]
    fn truncated_strings_escapes_surrogates_and_utf8() {
        let cases: &[(&[u8], &str)] = &[
            (br#"""#, r#""""#),
            (br#""hello"#, r#""hello""#),
            (br#""hi \"there"#, r#""hi \"there""#),
            (br#""hi\"#, r#""hi""#),
            (br#""hi\\"#, r#""hi\\""#),
            (br#""hi\\\"#, r#""hi\\""#),
            (br#""hi\u"#, r#""hi""#),
            (br#""hi\u0"#, r#""hi""#),
            (br#""hi\u00"#, r#""hi""#),
            (br#""hi\u004"#, r#""hi""#),
            (br#""hi\u0041"#, r#""hi\u0041""#),
            (br#""hi\uD83D"#, r#""hi""#),
            (br#""hi\uD83D\"#, r#""hi""#),
            (br#""hi\uD83D\u"#, r#""hi""#),
            (br#""hi\uD83D\uDE"#, r#""hi""#),
            (br#""hi\uD83D\uDE0"#, r#""hi""#),
            (br#""hi\uD83D\uDE00"#, r#""hi\uD83D\uDE00""#),
            (b"\"caf\xC3", r#""caf""#),
            (" \"café".as_bytes(), " \"café\""),
            (b"\"x\xE2", r#""x""#),
            (b"\"x\xE2\x82", r#""x""#),
            (b"\"x\xF0", r#""x""#),
            (b"\"x\xF0\x9F", r#""x""#),
            (b"\"x\xF0\x9F\xA6", r#""x""#),
            (b"\"x\xF0\x9F\xA6\x80", "\"x🦀\""),
        ];
        for &(input, want) in cases {
            let mut p = PartialJsonParser::new();
            p.feed(input)
                .unwrap_or_else(|e| panic!("feed {input:?}: {e}"));
            let got = snapshot_str(&p);
            assert_eq!(got, want, "on {input:?}");
            validate(got.as_bytes()).unwrap();
            let (_, tape) = p.snapshot_tape().unwrap();
            assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::String));
        }
    }

    #[test]
    fn truncated_numbers_keywords_and_dangling_delimiters() {
        let cases: &[(&[u8], &str)] = &[
            (b"0", "0"),
            (b"-0.", "-0"),
            (b"123.", "123"),
            (b"123.45e", "123.45"),
            (b"123.45E+", "123.45"),
            (b"123.45e-", "123.45"),
            (b"123.45e-2", "123.45e-2"),
            (b"[", "[]"),
            (b"{", "{}"),
            (b"[1,", "[1]"),
            (b"[1, ", "[1]"),
            (b"[1, -", "[1]"),
            (b"[-", "[]"),
            (b"[t", "[]"),
            (b"[1, tru", "[1]"),
            (b"[1, true", "[1, true]"),
            (b"[1, 2.", "[1, 2]"),
            (b"[1, 2e+", "[1, 2]"),
            (br#"{"a"#, "{}"),
            (br#"{"a""#, "{}"),
            (br#"{"a":"#, "{}"),
            (br#"{"a": "#, "{}"),
            (br#"{"a": -"#, "{}"),
            (br#"{"a": fa"#, "{}"),
            (br#"{"a": 1,"#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b"#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b""#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b":"#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b": nul"#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b": -"#, r#"{"a": 1}"#),
            (br#"{"a": 1, "b": 42."#, r#"{"a": 1, "b": 42}"#),
            (br#"{"a": 1, "b": ""#, r#"{"a": 1, "b": ""}"#),
            (br#"{"a": 1, "b": ["x"#, r#"{"a": 1, "b": ["x"]}"#),
            (br#"{"a": [1, {"b": "hi\"#, r#"{"a": [1, {"b": "hi"}]}"#),
        ];
        for &(input, want) in cases {
            let mut p = PartialJsonParser::new();
            p.feed(input)
                .unwrap_or_else(|e| panic!("feed {input:?}: {e}"));
            let got = snapshot_str(&p);
            assert_eq!(got, want, "on {input:?}");
            validate(got.as_bytes()).unwrap();
        }
    }

    #[test]
    fn root_number_finish_and_bom_handling() {
        let mut p = PartialJsonParser::new();
        p.feed(b"\xEF").unwrap();
        assert_eq!(p.snapshot_json().unwrap_err(), PartialError::Incomplete(1));
        p.feed(b"\xBB\xBF").unwrap();
        p.feed(b"12").unwrap();
        assert!(!p.is_complete());
        assert_eq!(snapshot_str(&p), "12");
        p.feed(b"3").unwrap();
        assert_eq!(snapshot_str(&p), "123");
        p.finish().unwrap();
        assert!(p.is_complete());
        assert_eq!(snapshot_str(&p), "123");
        assert_eq!(p.consumed_bytes(), 6);
    }

    #[test]
    fn invalid_syntax_rejected_deterministically() {
        let bad_cases: &[&[u8]] = &[
            b"truX",
            b"falsX",
            b"nulX",
            b"01",
            b"-01",
            b"+1",
            b".5",
            b"-x",
            b"1.x",
            b"1e+",
            b"123abc",
            b"[1,]",
            br#"{"a":1,}"#,
            b"[1}",
            br#"{"a":1]"#,
            br#"{,}"#,
            b"[,]",
            br#""\q""#,
            b"\"\x01\"",
            br#""\u00G0""#,
            br#""\uDC00""#,
            br#""\uD800""#,
            br#""\uD800\u0041""#,
            b"\"\xFF\"",
            b"\"\xE0\x80\x80\"",
            b"\"\xED\xA0\x80\"",
            b"\"\xF0\x80\x80\x80\"",
            b"\"\xF4\x90\x80\x80\"",
            br#"{"a":1} trailing"#,
            b"truefalse",
            b"\xEF\x00",
        ];
        for &bad in bad_cases {
            let mut p = PartialJsonParser::new();
            let res = p.feed(bad).and_then(|()| p.finish());
            assert!(res.is_err(), "expected error on {bad:?}");
            if let Err(err) = p.feed(b"") {
                assert_eq!(p.snapshot_json().unwrap_err(), err);
            }
        }
    }

    #[test]
    fn enforces_max_bytes_and_max_depth_limits() {
        let mut p = PartialJsonParser::with_max_bytes(4);
        p.feed(b"[1").unwrap();
        p.feed(b",2").unwrap();
        let err = p.feed(b"]").unwrap_err();
        assert_eq!(err, PartialError::MaxBytesExceeded(4));
        assert_eq!(p.snapshot_json().unwrap_err(), err);

        let mut d = PartialJsonParser::with_limits(1024, 2);
        d.feed(b"[[1]]").unwrap();
        d.finish().unwrap();
        assert_eq!(snapshot_str(&d), "[[1]]");

        let mut d2 = PartialJsonParser::with_limits(1024, 2);
        let err = d2.feed(b"[[[1]]]").unwrap_err();
        assert_eq!(err, PartialError::DepthExceeded(2));
        assert_eq!(d2.snapshot_tape().unwrap_err(), err);
    }

    #[test]
    fn snapshot_tape_decodes_escaped_strings_and_numbers() {
        let mut p = PartialJsonParser::new();
        p.feed(br#"{"msg":"hi \"world\" \u0041\uD83D\uDE00","n":42."#)
            .unwrap();
        let (json, tape) = p.snapshot_tape().unwrap();
        assert_eq!(json, br#"{"msg":"hi \"world\" \u0041\uD83D\uDE00","n":42}"#);
        assert_eq!(tape.container_len(0), Some(2));
        let mut out = Vec::new();
        tape.decode_string(tape.nodes()[2], &mut out)
            .unwrap()
            .unwrap();
        assert_eq!(out, "hi \"world\" A😀".as_bytes());
        assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"42".as_slice()));
    }
}
