//! Strict RFC 8259 JSON parsing and parallel NDJSON / RFC 7464 / concatenated stream processing.
//!
//! # Examples
//!
//! Validate or build a zero-copy [`TreeTape`](crate::model::TreeTape):
//!
//! ```
//! use stury::formats::json::{self, ParseOptions};
//!
//! let src = br#"{"ok": true, "n": 42}"#;
//! json::validate(src, ParseOptions::default()).unwrap();
//! let tape = json::build(src, ParseOptions::default()).unwrap();
//! assert_eq!(tape.container_len(0), Some(2));
//! ```
//!
//! Validate or build a large single JSON document in parallel across a caller-owned
//! [`Executor`](crate::host::Executor):
//!
//! ```
//! use stury::formats::json::{ParseOptions, build_parallel, validate_parallel};
//! use stury::host::{InlineExecutor, NeverCancel};
//!
//! let src = br#"{"items": [1, 2, 3], "ok": true}"#;
//! validate_parallel(src, ParseOptions::default(), &InlineExecutor, &NeverCancel).unwrap();
//! let tape = build_parallel(src, ParseOptions::default(), &InlineExecutor, &NeverCancel).unwrap();
//! assert_eq!(tape.container_len(0), Some(2));
//! ```
//!
//! Validate an NDJSON stream:
//!
//! ```
//! use stury::formats::json::{Framing, StreamOptions, validate_stream};
//! use stury::host::{InlineExecutor, NeverCancel};
//!
//! let ndjson = b"{\"a\":1}\n{\"a\":2}\n";
//! let stats = validate_stream(
//!     ndjson,
//!     Framing::Ndjson,
//!     StreamOptions::default(),
//!     &InlineExecutor,
//!     &NeverCancel,
//! ).unwrap();
//! assert_eq!(stats.emitted, 2);
//! ```

mod common;
#[cfg(feature = "cst")]
#[doc(hidden)]
pub mod cst;
pub mod cursor;
mod gaps;
pub mod jcs;
mod ndjson;
mod numblocks;
mod parallel;
mod parser;
pub mod partial;
mod scan;
mod skip;
#[cfg(feature = "__columnar")]
mod source;
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub mod stream;
mod tier;
pub(crate) mod validate_ext;
#[doc(hidden)]
pub mod write;

#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use crate::model::columnar::{ColSpec, Duplicates, ProjectionPlan};
pub use common::ParseOptions;
#[doc(hidden)]
pub use cursor::FlatObject;
pub use cursor::{
    JsonCursor, JsonEncoder, JsonKind, SturyDecode, SturyEncode, from_json_slice, to_json_vec,
};
#[allow(unused_imports)]
pub(crate) use gaps::MemberGaps;
pub use ndjson::{Framing, PrefilterMode, StreamOptions, StreamStats, validate_stream};
#[doc(hidden)]
pub use ndjson::{read_at_delimited_chunk, validate_stream_read_at};
pub use parallel::{build_parallel, validate_parallel};
#[doc(hidden)]
pub use parallel::{
    build_parallel_with_tier_and_chunk, validate_parallel_with_tier_and_chunk,
    validate_parallel_with_tier_chunk_and_wave,
};
#[allow(unused_imports)]
pub(crate) use parser::parse_with_gaps;

#[allow(dead_code)]
pub(crate) fn parse_with_gaps_detected<S: crate::model::DemandSink>(
    input: &[u8],
    lo: usize,
    hi: usize,
    gaps: &mut MemberGaps,
    sink: &mut S,
    opts: ParseOptions,
) -> Result<u64, crate::model::ParseError> {
    parser::parse_with_gaps(input, lo, hi, gaps, sink, crate::kern::detect_tier(), opts)
}
#[cfg(feature = "schema-validate")]
pub(crate) use parser::build_with_options_capped;
pub use parser::{build, parse, validate};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use source::{NdjsonMorsel, NdjsonReadAtMorsel, NdjsonWorkerState};
#[cfg(feature = "__columnar")]
pub use source::{NdjsonReadAtSource, NdjsonScanOptions, NdjsonSource};
#[cfg(feature = "__columnar")]
pub use stream::{fromstream_json_truncated, stream_json_zero_dom};
#[cfg(feature = "__columnar")]
pub use write::JsonBatchWriter;
pub use write::JsonWriter;

macro_rules! cursor_tier_fn {
    ($name:ident ( $($a:ident : $t:ty),* ) -> $ret:ty => $method:ident) => {
        #[inline(always)]
        unsafe fn $name(tier: crate::kern::IsaTier, $($a: $t),*) -> $ret {
            use tier::ParserTier as _;
            tier::dispatch_parser_tier!(tier, $method($($a),*))
        }
    };
}
cursor_tier_fn!(ct_scan_long(s: *const u8, p: *const u8, end: *const u8) -> scan::ScanRes => scan_string_long);
cursor_tier_fn!(ct_scan_escaped(p: *const u8, end: *const u8) -> scan::ScanRes => scan_string_escaped);
cursor_tier_fn!(ct_scan_utf8(p: *const u8, end: *const u8) -> scan::ScanRes => scan_string_utf8);
cursor_tier_fn!(ct_skip_value(p: *const u8, base: *const u8, end: *const u8, dk: usize, max_depth: usize) -> Result<*const u8, crate::model::ParseError> => skip_json_value);

/// Scans a JSON string starting at `start` (first byte after opening `"`), returning
/// `(closing_quote_pos, Some(&str))` when unescaped (already UTF-8 validated) or
/// `(closing_quote_pos, None)` when escapes require decoding.
#[inline]
pub(super) fn cursor_scan_string_flags(
    src: &[u8],
    start: usize,
    tier: crate::kern::IsaTier,
) -> Result<(usize, u16), crate::model::ParseError> {
    use crate::model::{MAX_SCALAR_LEN, ParseError, ParseErrorKind, node_flags};

    let base = src.as_ptr();
    // SAFETY: Caller guarantees `start <= src.len()`.
    let (p0, end) = unsafe { (base.add(start), base.add(src.len())) };
    // 16B SWAR fast path for short keys/strings (never stops on legal ASCII 0x7F).
    // SAFETY: `rem >= 16` guarantees 16 readable bytes at `p0`; all pointers lie in `base..=end`.
    let sr = unsafe {
        if end.offset_from(p0) >= 16 {
            match scan::finish_string_16(
                p0,
                scan::scan_string_16_swar(p0),
                |q| ct_scan_escaped(tier, q, end),
                |q| ct_scan_utf8(tier, q, end),
            ) {
                Ok(k) => return Ok((start + k, node_flags::PURE_ASCII)),
                Err(Some(sr)) => sr,
                Err(None) => ct_scan_long(tier, p0, p0.add(16), end),
            }
        } else {
            scan::scan_string_tail(p0, end)
        }
    };
    if sr.is_err() {
        // SAFETY: `sr.ptr` lies in `base..=end`.
        return Err(unsafe { sr.into_err(base) });
    }
    // SAFETY: `sr.ptr` points at the closing `'"'` inside `start..end`.
    let end_pos = unsafe { sr.ptr.offset_from(base) as usize };
    if end_pos - start > MAX_SCALAR_LEN {
        return Err(ParseError::new(start, ParseErrorKind::NodeLimitExceeded));
    }
    Ok((end_pos, sr.flags()))
}

pub(super) fn cursor_scan_string(
    src: &[u8],
    start: usize,
    tier: crate::kern::IsaTier,
) -> Result<(usize, Option<&str>), crate::model::ParseError> {
    let (end_pos, flags) = cursor_scan_string_flags(src, start, tier)?;
    let unescaped = if (flags & crate::model::node_flags::NEEDS_DECODE) == 0 {
        // SAFETY: `cursor_scan_string_flags` strictly validated RFC 8259 UTF-8 on `start..end_pos`.
        Some(unsafe { core::str::from_utf8_unchecked(&src[start..end_pos]) })
    } else {
        None
    };
    Ok((end_pos, unescaped))
}

/// Unescapes an already-validated RFC 8259 JSON string span without re-running UTF-8 validation.
#[cold]
#[inline(never)]
pub(super) fn cursor_unescape_string(
    raw: &[u8],
    start: usize,
) -> Result<alloc::string::String, crate::model::ParseError> {
    let mut out = alloc::vec::Vec::with_capacity(raw.len());
    crate::model::unescape_json_string_append(raw, &mut out)
        .map_err(|k| crate::model::ParseError::new(start, k))?;
    // SAFETY: `raw` was already strictly UTF-8 & escape validated by `cursor_scan_string`, and
    // `unescape_json_string` only copies valid UTF-8 runs and emits valid UTF-8 escape sequences.
    Ok(unsafe { alloc::string::String::from_utf8_unchecked(out) })
}

/// Initializes a fixed-size array `[T; N]` on the stack without heap allocation, dropping any
/// already-initialized prefix cleanly on error or panic.
pub(super) fn try_init_array<T, E, const N: usize>(
    mut f: impl FnMut(usize) -> Result<T, E>,
) -> Result<[T; N], E> {
    struct Guard<T, const N: usize> {
        buf: [core::mem::MaybeUninit<T>; N],
        init: usize,
    }
    impl<T, const N: usize> Drop for Guard<T, N> {
        fn drop(&mut self) {
            for slot in &mut self.buf[..self.init] {
                // SAFETY: Slots `0..self.init` were initialized by `f`.
                unsafe { slot.assume_init_drop() };
            }
        }
    }
    let mut g = Guard {
        buf: [const { core::mem::MaybeUninit::uninit() }; N],
        init: 0,
    };
    for i in 0..N {
        g.buf[i].write(f(i)?);
        g.init = i + 1;
    }
    let md = core::mem::ManuallyDrop::new(g);
    // SAFETY: All `N` elements are initialized and `Guard::drop` is suppressed.
    Ok(unsafe { core::ptr::read((&raw const md.buf).cast::<[T; N]>()) })
}

#[inline]
pub(super) fn cursor_scan_number(
    src: &[u8],
    pos: usize,
) -> Result<(usize, &str, u16), crate::model::ParseError> {
    use crate::model::{MAX_SCALAR_LEN, ParseError, ParseErrorKind};

    let base = src.as_ptr();
    // SAFETY: Caller guarantees `pos < src.len()` and `src[pos]` is `'-'` or `'0'..='9'`.
    let (p, end) = unsafe { (base.add(pos), base.add(src.len())) };
    // SAFETY: `p < end` in one readable slice.
    let nr = unsafe { scan::scan_number_ptr(p, end) };
    if nr.is_err() {
        // SAFETY: `nr.ptr` lies in `base..=end`.
        return Err(unsafe { nr.into_err(base) });
    }
    // SAFETY: `nr.ptr` lies in `p..=end`.
    let end_pos = unsafe { nr.ptr.offset_from(base) as usize };
    if end_pos - pos > MAX_SCALAR_LEN {
        return Err(ParseError::new(pos, ParseErrorKind::NodeLimitExceeded));
    }
    // SAFETY: `scan_number_ptr` only accepts pure ASCII RFC 8259 number bytes (`0-9`, `-`, `+`, `.`, `e`, `E`).
    let num_str = unsafe { core::str::from_utf8_unchecked(&src[pos..end_pos]) };
    Ok((end_pos, num_str, nr.flags()))
}

#[inline]
pub(super) fn cursor_scan_literal(
    src: &[u8],
    pos: usize,
) -> Result<(usize, crate::model::NodeKind), crate::model::ParseError> {
    let base = src.as_ptr();
    // SAFETY: Caller guarantees `pos < src.len()`.
    let (p, end) = unsafe { (base.add(pos), base.add(src.len())) };
    // SAFETY: `p < end` in one readable slice.
    match unsafe { common::scan_literal_ptr(p, end) } {
        Ok((np, kind)) => {
            // SAFETY: `np` lies in `p..=end`.
            Ok((unsafe { np.offset_from(base) as usize }, kind))
        }
        Err((ep, kind)) => {
            // SAFETY: `ep` lies in `base..=end`.
            Err(crate::model::ParseError::new(
                unsafe { ep.offset_from(base) as usize },
                kind,
            ))
        }
    }
}

#[inline]
pub(super) fn cursor_skip_value(
    src: &[u8],
    pos: usize,
    depth: usize,
    max_depth: usize,
    tier: crate::kern::IsaTier,
) -> Result<usize, crate::model::ParseError> {
    let base = src.as_ptr();
    // SAFETY: `pos <= src.len()`, so `p` and `end` bound `src`.
    let np = unsafe {
        ct_skip_value(
            tier,
            base.add(pos.min(src.len())),
            base,
            base.add(src.len()),
            common::pack_dk(depth, false),
            max_depth,
        )?
    };
    // SAFETY: `np` lies in `base..=end`.
    Ok(unsafe { np.offset_from(base) as usize })
}

#[cfg(feature = "__columnar")]
crate::model::columnar::impl_format_morsel_source!(
    NdjsonSource<'src>, 'src, NdjsonMorsel, NdjsonWorkerState,
    |s, m, st, o, c| NdjsonSource::next_batch(s, m, st, o, c).map_err(Into::into);
    lt = 'src
);
#[cfg(feature = "__columnar")]
crate::model::columnar::impl_format_morsel_source!(
    NdjsonReadAtSource, 'static, NdjsonReadAtMorsel, NdjsonWorkerState,
    |s, m, st, o, c| NdjsonReadAtSource::next_batch(s, m, st, o, c)
);

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kern::IsaTier;
    use crate::model::{
        DemandSink, INLINE_DEPTH, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction,
        node_flags, unescape_json_string_append,
    };

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    struct TestSpan {
        lo: u64,
        end: u64,
        kind: NodeKind,
    }

    struct TestFindFirstKey<'a> {
        src: &'a [u8],
        key: &'a [u8],
        depth: usize,
        matched_key: bool,
        capturing: Option<(u64, NodeKind)>,
        found: Option<TestSpan>,
        buf: alloc::vec::Vec<u8>,
    }

    impl DemandSink for TestFindFirstKey<'_> {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, _: ()) {}
        fn on_scalar(
            &mut self,
            _: (),
            lo: u64,
            len: u32,
            kind: NodeKind,
            role: NodeRole,
            flags: u16,
        ) -> ((), SinkAction) {
            if self.depth == 0 {
                return ((), SinkAction::Stop);
            }
            if self.depth == 1 {
                if role == NodeRole::Key {
                    let raw = &self.src[lo as usize..lo as usize + len as usize];
                    self.matched_key = if (flags & node_flags::NEEDS_DECODE) == 0 {
                        raw == self.key
                    } else {
                        self.buf.clear();
                        unescape_json_string_append(raw, &mut self.buf).is_ok()
                            && self.buf.as_slice() == self.key
                    };
                    if !self.matched_key {
                        return ((), SinkAction::SkipSubtree);
                    }
                } else if self.matched_key {
                    self.found = Some(TestSpan {
                        lo,
                        end: lo + u64::from(len),
                        kind,
                    });
                    return ((), SinkAction::Stop);
                }
            }
            ((), SinkAction::Continue)
        }
        fn on_open(&mut self, _: (), lo: u64, kind: NodeKind, _: NodeRole) -> ((), SinkAction) {
            if self.depth == 0 && kind != NodeKind::Object {
                return ((), SinkAction::Stop);
            }
            if self.depth == 1 && self.matched_key {
                self.capturing = Some((lo, kind));
                self.matched_key = false;
            }
            self.depth += 1;
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, _: (), close_off: u64, _: NodeKind) -> ((), SinkAction) {
            self.depth -= 1;
            if self.depth == 1
                && let Some((lo, kind)) = self.capturing.take()
            {
                self.found = Some(TestSpan {
                    lo,
                    end: close_off + 1,
                    kind,
                });
                return ((), SinkAction::Stop);
            }
            ((), SinkAction::Continue)
        }
    }

    fn supported_tiers() -> impl Iterator<Item = IsaTier> {
        IsaTier::ALL.into_iter().filter(|t| t.is_supported())
    }

    fn test_find_first_key(
        src: &[u8],
        key: &[u8],
        tier: IsaTier,
    ) -> Result<Option<TestSpan>, ParseError> {
        let mut sink = TestFindFirstKey {
            src,
            key,
            depth: 0,
            matched_key: false,
            capturing: None,
            found: None,
            buf: alloc::vec::Vec::new(),
        };
        let _ = parse(src, &mut sink, (ParseOptions::default()).with_tier(tier))?;
        Ok(sink.found)
    }

    #[test]
    fn simd_and_portable_agree_on_basic_documents() {
        let cases: &[&[u8]] = &[
            br#"null"#,
            br#"true"#,
            br#"false"#,
            br#"0"#,
            br#"-123.45e+6"#,
            br#""hello""#,
            br#""escaped \" \\ \n \u0041 \uD83D\uDE00""#,
            br#"[]"#,
            br#"{}"#,
            br#"[1, 2, 3, -4.5, true, false, null, "x"]"#,
            r#"{"a": [1, {"b": "café 🦀"}], "c": 42}"#.as_bytes(),
        ];
        let def = ParseOptions::default();
        for &src in cases {
            let t_port = build(src, (def).with_tier(IsaTier::Portable)).expect("portable build");
            for tier in supported_tiers() {
                assert!(validate(src, (def).with_tier(tier)).is_ok(), "{tier:?}");
                let t1 = build(src, (def).with_tier(tier)).expect("tier build");
                assert_eq!(
                    (t1.nodes(), t1.root_close()),
                    (t_port.nodes(), t_port.root_close()),
                    "{tier:?} on {src:?}"
                );
            }
        }
    }

    #[test]
    fn stop_early_stops_before_later_errors() {
        let src = br#"{"first": 123, "second": "bad \x", "third": 456}"#;
        let f1 =
            test_find_first_key(src, b"first", crate::kern::detect_tier()).expect("stop_early");
        let f2 = test_find_first_key(src, b"first", IsaTier::Portable).expect("portable");
        assert_eq!(f1, f2);
        let span = f1.expect("found");
        assert_eq!(span.kind, NodeKind::Number);
        assert_eq!(&src[span.lo as usize..span.end as usize], b"123");

        let tier = crate::kern::detect_tier();
        // Root scalar returns Ok(None) consistently across all scalar kinds.
        for scalar in [b"123".as_slice(), b"true", b"null", b"\"abc\"", b"[1]"] {
            assert_eq!(test_find_first_key(scalar, b"k", tier), Ok(None));
        }

        // Root `SinkAction::Stop` on trailing bytes reports `TrailingBytes` across all value types.
        for (bad, off) in [
            (b"123x".as_slice(), 3u64),
            (b"\"a\"x", 3),
            (b"true,", 4),
            (b"{}x", 2),
        ] {
            let err = test_find_first_key(bad, b"k", tier).unwrap_err();
            assert_eq!(err.kind, ParseErrorKind::TrailingBytes, "on {bad:?}");
            assert_eq!(err.offset, off, "on {bad:?}");
        }
        // Container `SinkAction::Stop` on invalid follow byte matches `validate` (`UnexpectedByte`).
        for (bad, off) in [
            (br#"{"a":123]}"#.as_slice(), 8u64),
            (br#"{"a":true]}"#, 9),
            (br#"{"a":123abc}"#, 8),
        ] {
            let err = test_find_first_key(bad, b"a", tier).unwrap_err();
            assert_eq!(err.kind, ParseErrorKind::UnexpectedByte, "on {bad:?}");
            assert_eq!(err.offset, off, "on {bad:?}");
        }
    }

    #[test]
    fn unescape_string_and_tape_decode_handle_inputs_safely() {
        let mut out = alloc::vec::Vec::new();
        for (bad, want) in [
            (b"abc\\".as_slice(), ParseErrorKind::UnexpectedEof),
            (b"\\u12", ParseErrorKind::UnexpectedEof),
            (b"\\uD800", ParseErrorKind::UnexpectedEof),
            (b"\\uD800\\u0041", ParseErrorKind::InvalidUnicodeEscape),
            (b"\\uD800\\x", ParseErrorKind::InvalidUnicodeEscape),
            (b"\\uDC00", ParseErrorKind::InvalidUnicodeEscape),
            (b"\\q", ParseErrorKind::InvalidEscape),
        ] {
            out.clear();
            assert_eq!(
                unescape_json_string_append(bad, &mut out),
                Err(want),
                "{bad:?}"
            );
        }
        out.clear();
        unescape_json_string_append(br#"hi \" \u0041 \uD83D\uDE00"#, &mut out).unwrap();
        assert_eq!(out, "hi \" A 😀".as_bytes());
        unescape_json_string_append(br#"!"#, &mut out).unwrap();
        assert_eq!(out, "hi \" A 😀!".as_bytes());

        let tape = build(br#"["plain","hi \" \u0041"]"#, ParseOptions::default()).unwrap();
        tape.decode_string(tape.nodes()[1], &mut out)
            .unwrap()
            .unwrap();
        assert_eq!(out, b"plain");
        tape.decode_string(tape.nodes()[2], &mut out)
            .unwrap()
            .unwrap();
        assert_eq!(out, b"hi \" A");
    }

    #[test]
    fn trailing_comma_and_exact_error_classification() {
        let def = ParseOptions::default();
        let assert_all_tiers = |src: &[u8], kind: ParseErrorKind, off: u64| {
            for tier in supported_tiers() {
                let err = validate(src, (def).with_tier(tier)).unwrap_err();
                assert_eq!((err.kind, err.offset), (kind, off), "{tier:?} on {src:?}");
            }
        };

        // Reproducers for trailing-comma OOB edge cases + truncated escapes/UTF-8/numbers/literals.
        for &src in &[
            br#"{"a":0,"b":1234567890123456,"#.as_slice(),
            br#"{"a":0,"key_123456789":1,"#,
            br#""\"#,
            br#""\u"#,
            br#""\u00"#,
            br#""\uD800"#,
            br#""\uD800\"#,
            br#""\uD800\u"#,
            br#""\uD800\uDC"#,
            b"\"\xC3",
            b"\"\xE0\xA0",
            b"\"\xED\x9F",
            b"\"\xF0\x9F\x98",
            b"-",
            b"1.",
            b"1e",
            b"1e+",
            b"1e-",
            b"t",
            b"tr",
            b"tru",
            b"f",
            b"fa",
            b"fal",
            b"fals",
            b"n",
            b"nu",
            b"nul",
        ] {
            assert_all_tiers(src, ParseErrorKind::UnexpectedEof, src.len() as u64);
        }

        for &(src, kind, off) in &[
            (b"\"\xE0\x80".as_slice(), ParseErrorKind::InvalidUtf8, 1u64),
            (b"\"\xED\xA0", ParseErrorKind::InvalidUtf8, 1),
            (b"\"\xF0\x80", ParseErrorKind::InvalidUtf8, 1),
            (b"\"\xF4\x90", ParseErrorKind::InvalidUtf8, 1),
            (br#""\uD800\u0"#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (br#""\uD800\u00"#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (br#""\uD800\uD8"#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (br#""\uD800\uDB0"#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (
                br#""\uD800\uDCG0""#,
                ParseErrorKind::InvalidUnicodeEscape,
                1,
            ),
            (br#""\uD800\uDC0""#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (b"123,", ParseErrorKind::TrailingBytes, 3),
            (b"true,", ParseErrorKind::TrailingBytes, 4),
            (b"true123", ParseErrorKind::TrailingBytes, 4),
            (b"false,", ParseErrorKind::TrailingBytes, 5),
            (b"null,", ParseErrorKind::TrailingBytes, 4),
            (b"[true}", ParseErrorKind::UnexpectedByte, 5),
            (br#"{"a":true]"#, ParseErrorKind::UnexpectedByte, 9),
            (b"[nul]", ParseErrorKind::InvalidLiteral, 4),
            (b"truX", ParseErrorKind::InvalidLiteral, 3),
            (b"falsX", ParseErrorKind::InvalidLiteral, 4),
            (b"-x", ParseErrorKind::InvalidNumber, 1),
            (b"1.x", ParseErrorKind::InvalidNumber, 2),
            (b"1e+x", ParseErrorKind::InvalidNumber, 3),
            (
                br#""\uD800\u0041""#,
                ParseErrorKind::InvalidUnicodeEscape,
                1,
            ),
            (br#""\uD800a""#, ParseErrorKind::InvalidUnicodeEscape, 1),
            (br#""\u00G0""#, ParseErrorKind::InvalidUnicodeEscape, 5),
            (br#""\q""#, ParseErrorKind::InvalidEscape, 2),
        ] {
            assert_all_tiers(src, kind, off);
        }

        // Exact offending byte offset on invalid UTF-8 inside long strings.
        let mut utf8_long = alloc::vec::Vec::new();
        utf8_long.push(b'"');
        utf8_long.extend_from_slice(&[b'a'; 20]);
        utf8_long.extend_from_slice("é".as_bytes());
        utf8_long.extend_from_slice(&[b'b'; 20]);
        let bad_off = utf8_long.len() as u64;
        utf8_long.push(0xFF);
        utf8_long.extend_from_slice(&[b'c'; 20]);
        utf8_long.push(b'"');
        assert_all_tiers(&utf8_long, ParseErrorKind::InvalidUtf8, bad_off);
    }

    #[test]
    fn boundary_truncated_unicode_escapes_rejected_across_tiers() {
        let def = ParseOptions::default();
        for &pref in &[b"\\u".as_slice(), b"\\u0", b"\\u00", b"\\u000"] {
            for &suff in &[b"\\u0041".as_slice(), b"\\uD83D\\uDE00"] {
                for cut in 50usize..=63 {
                    let pad = cut.saturating_sub(2 + pref.len());
                    let mut src = alloc::vec::Vec::with_capacity(80);
                    src.extend_from_slice(b"\"\\n");
                    src.resize(3 + pad, b'a');
                    src.extend_from_slice(pref);
                    src.extend_from_slice(suff);
                    src.extend_from_slice(b"tail\"");
                    let want = validate(&src, (def).with_tier(IsaTier::Portable)).unwrap_err();
                    assert_eq!(want.kind, ParseErrorKind::InvalidUnicodeEscape);
                    for tier in supported_tiers() {
                        assert_eq!(validate(&src, (def).with_tier(tier)).unwrap_err(), want);
                        assert_eq!(build(&src, (def).with_tier(tier)).unwrap_err(), want);
                    }
                }
            }
        }
    }

    #[test]
    fn deep_nesting_spills_past_inline_depth() {
        let depth = INLINE_DEPTH + 40;
        let mut arr = alloc::vec::Vec::with_capacity(depth * 2 + 1);
        arr.resize(depth, b'[');
        arr.push(b'1');
        arr.resize(depth * 2 + 1, b']');
        validate(&arr, ParseOptions::default()).expect("deep array validate");
        let tape = build(&arr, ParseOptions::default()).expect("deep array build");
        assert_eq!(tape.nodes().len(), depth + 1);

        // Mixed object + array nesting past `INLINE_DEPTH` exercises both `stack_ovf` and `m_stack_ovf`.
        let mut mixed = alloc::vec::Vec::new();
        for i in 0..depth {
            if i % 2 == 0 {
                mixed.extend_from_slice(b"{\"a\":");
            } else {
                mixed.push(b'[');
            }
        }
        mixed.push(b'0');
        for i in (0..depth).rev() {
            mixed.push(if i % 2 == 0 { b'}' } else { b']' });
        }
        validate(&mixed, ParseOptions::default()).expect("deep mixed validate");
        let tape_m = build(&mixed, ParseOptions::default()).expect("deep mixed build");
        assert_eq!(tape_m.root_close() as usize, mixed.len());

        // `SkipSubtree` across `INLINE_DEPTH` spill via `test_find_first_key`.
        let mut wrapped = alloc::vec::Vec::new();
        wrapped.extend_from_slice(b"{\"skip\":");
        wrapped.extend_from_slice(&mixed);
        wrapped.extend_from_slice(b",\"hit\":99}");
        let span = test_find_first_key(&wrapped, b"hit", crate::kern::detect_tier())
            .expect("deep skip")
            .expect("found");
        assert_eq!(&wrapped[span.lo as usize..span.end as usize], b"99");
    }

    #[test]
    fn miri_covers_number_blocks_skip_and_stop() {
        let def = ParseOptions::default();
        let coords = br#"{"coords":[[1.25,-2.5],[3.75,-4.5],[5.125,-6.25],[7.5,-8.75],[9.0,-10.0],[11.5,-12.5],[13.25,-14.75]]}"#;
        let t_port = build(coords, (def).with_tier(IsaTier::Portable)).unwrap();
        for tier in supported_tiers() {
            assert_eq!(
                build(coords, (def).with_tier(tier)).unwrap().nodes(),
                t_port.nodes(),
                "{tier:?}"
            );
        }

        // Unified probe sink covering Stop (open/close), SkipSubtree, SkipRestOfContainer, Abort.
        #[derive(Default)]
        struct ProbeSink {
            opens: usize,
            closes: usize,
            scalars: usize,
            finished: bool,
            mode: u8, // 0=skip2ndOpen, 1=skipRestOnVal, 2=abortOnScalar, 3=stop5thOpen, 4=stop7thClose
        }
        impl DemandSink for ProbeSink {
            const CAN_SKIP: bool = true;
            type Regs = ();
            fn init_regs(&mut self) {}
            fn finish_regs(&mut self, _: ()) {
                self.finished = true;
            }
            fn on_scalar(
                &mut self,
                _: (),
                _: u64,
                _: u32,
                _: NodeKind,
                role: NodeRole,
                _: u16,
            ) -> ((), SinkAction) {
                self.scalars += 1;
                let act = match self.mode {
                    1 if role == NodeRole::Value => SinkAction::SkipRestOfContainer,
                    2 => SinkAction::Abort,
                    _ => SinkAction::Continue,
                };
                ((), act)
            }
            fn on_open(&mut self, _: (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
                self.opens += 1;
                let act = match self.mode {
                    0 if self.opens == 2 => SinkAction::SkipSubtree,
                    3 if self.opens == 5 => SinkAction::Stop,
                    _ => SinkAction::Continue,
                };
                ((), act)
            }
            fn on_close(&mut self, _: (), _: u64, _: NodeKind) -> ((), SinkAction) {
                self.closes += 1;
                let act = if self.mode == 4 && self.closes == 7 {
                    SinkAction::Stop
                } else {
                    SinkAction::Continue
                };
                ((), act)
            }
        }

        for tier in supported_tiers() {
            for mode in [3u8, 4] {
                let mut s = ProbeSink {
                    mode,
                    ..Default::default()
                };
                parse(coords, &mut s, (def).with_tier(tier)).unwrap();
            }
            let mut sm0 = ProbeSink {
                mode: 0,
                ..Default::default()
            };
            parse(br#"[[1, 2, {"a": 3}], 4]"#, &mut sm0, (def).with_tier(tier)).unwrap();
            assert_eq!(
                (sm0.opens, sm0.closes, sm0.scalars, sm0.finished),
                (2, 1, 1, true),
                "{tier:?}"
            );

            let mut sm1 = ProbeSink {
                mode: 1,
                ..Default::default()
            };
            parse(
                br#"{"a": 1, "b": [2, 3], "c": 4}"#,
                &mut sm1,
                (def).with_tier(tier),
            )
            .unwrap();
            assert_eq!(
                (sm1.opens, sm1.closes, sm1.scalars, sm1.finished),
                (1, 1, 2, true),
                "{tier:?}"
            );

            let mut sm2 = ProbeSink {
                mode: 2,
                ..Default::default()
            };
            let err = parse(br#"{"a": 123BAD}"#, &mut sm2, (def).with_tier(tier)).unwrap_err();
            assert_eq!(
                (err.kind, sm2.finished),
                (ParseErrorKind::SinkAborted, true),
                "{tier:?}"
            );
        }
    }

    #[test]
    fn miri_covers_ndjson_rfc7464_concat_prefilter_and_cancel() {
        use crate::host::{AtomicCancelToken, InlineExecutor, NeverCancel};

        let exec = InlineExecutor;
        let run = |src: &[u8], framing: Framing, opts: StreamOptions<'_>| {
            validate_stream(
                src,
                framing,
                crate::formats::json::StreamOptions {
                    parse: (opts).parse.with_tier(IsaTier::Portable),
                    ..(opts)
                },
                &exec,
                &NeverCancel,
            )
        };

        let mut nd = alloc::vec![0xEF, 0xBB, 0xBF];
        nd.extend_from_slice(b"{\"a\":1}\r\n  \n{\"b\":\"ok\"}\n[1,2,3]");
        for chunk_size in [1usize, 3, 7, 16, 64] {
            let st = run(
                &nd,
                Framing::Ndjson,
                StreamOptions {
                    chunk_size,
                    ..Default::default()
                },
            )
            .unwrap();
            assert_eq!(st.emitted, 3);
        }

        let err = run(
            b"{\"a\":1}\n\xEF\xBB\xBF{\"b\":2}\n",
            Framing::Ndjson,
            StreamOptions {
                chunk_size: 4,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(err.offset, 8);

        for &(src, framing, chunk_size, emitted) in &[
            (b"  \r\n\t ".as_slice(), Framing::Rfc7464, 0usize, 0u64),
            (
                b" \n\x1E{\n  \"k\": 1\n}\n\x1E\x1E123\n\x1E\"hi\"",
                Framing::Rfc7464,
                5,
                3,
            ),
            (
                b"{\"a\":1}{\"b\":2} 123 true\"x\"[1]",
                Framing::Concatenated,
                0,
                6,
            ),
        ] {
            let mut opts = StreamOptions::default();
            if chunk_size > 0 {
                opts.chunk_size = chunk_size;
            }
            assert_eq!(run(src, framing, opts).unwrap().emitted, emitted);
        }

        for &(src, framing, limit, kind, off) in &[
            (
                b"\x1E123\x1E456\n".as_slice(),
                Framing::Rfc7464,
                None,
                ParseErrorKind::InvalidNumber,
                Some(4u64),
            ),
            (
                b"  123\n\x1E456\n",
                Framing::Rfc7464,
                None,
                ParseErrorKind::UnexpectedByte,
                Some(2),
            ),
            (
                b"1\x1E2",
                Framing::Concatenated,
                Some(1),
                ParseErrorKind::InvalidNumber,
                None,
            ),
        ] {
            let err = run(
                src,
                framing,
                StreamOptions {
                    limit,
                    ..Default::default()
                },
            )
            .unwrap_err();
            assert_eq!(err.kind, kind);
            if let Some(want_off) = off {
                assert_eq!(err.offset, want_off);
            }
        }

        let pre = b"{\"k\":\"miss\"}\n{\"k\":\"\\u0068it\"}\n{\"k\":\"hit\"}\n";
        let st = run(
            pre,
            Framing::Ndjson,
            StreamOptions {
                prefilter: PrefilterMode::RelaxedSkip { needles: &[b"hit"] },
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!((st.emitted, st.skipped_prefilter), (2, 1));

        let cancel = AtomicCancelToken::new();
        cancel.cancel();
        let err = validate_stream(
            &nd,
            Framing::Ndjson,
            crate::formats::json::StreamOptions {
                parse: (StreamOptions::default())
                    .parse
                    .with_tier(IsaTier::Portable),
                ..(StreamOptions::default())
            },
            &exec,
            &cancel,
        )
        .unwrap_err();
        assert_eq!(err.kind, ParseErrorKind::Cancelled);
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn miri_covers_parallel_ndjson_with_member_gaps() {
        use crate::host::{NeverCancel, ThreadPoolExecutor};

        // Repeating objects across multiple waves and chunks activate `MemberGaps`,
        // `PrefixTracker`, and `SyncLock` under Miri Stacked/Tree Borrows and ASan.
        let mut nd = alloc::vec::Vec::new();
        for i in 0..30 {
            nd.extend_from_slice(
                alloc::format!(
                    "{{\"id\":{i},\"name\":\"user_{i}\",\"active\":true,\"score\":{i}.5}}\r\n"
                )
                .as_bytes(),
            );
        }
        let exec = ThreadPoolExecutor::new(2);
        let st = validate_stream(
            &nd,
            Framing::Ndjson,
            crate::formats::json::StreamOptions {
                parse: (StreamOptions {
                    chunk_size: 160,
                    ..StreamOptions::default()
                })
                .parse
                .with_tier(IsaTier::Portable),
                ..(StreamOptions {
                    chunk_size: 160,
                    ..StreamOptions::default()
                })
            },
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(st.emitted, 30);

        // Multi-chunk prefix limit (spans chunk 0 + chunk 1 + wave cutoff).
        let st_lim = validate_stream(
            &nd,
            Framing::Ndjson,
            crate::formats::json::StreamOptions {
                parse: (StreamOptions {
                    chunk_size: 160,
                    limit: Some(11),
                    ..StreamOptions::default()
                })
                .parse
                .with_tier(IsaTier::Portable),
                ..(StreamOptions {
                    chunk_size: 160,
                    limit: Some(11),
                    ..StreamOptions::default()
                })
            },
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(st_lim.emitted, 11);
    }

    #[test]
    fn miri_covers_parallel_single_doc_validate_build_and_errors() {
        use crate::host::{AtomicCancelToken, InlineExecutor, NeverCancel};

        let opts = ParseOptions::default();
        let exec = InlineExecutor;

        // Multi-chunk doc with nested arrays (`[[[[...]]]]`), objects, escapes, UTF-8, numbers,
        // and literals so `DisjointBuf`, `ParallelTapeBuf`, `LocalStack` SWAR runs, and Phase 2B
        // cross-chunk reconciliation all run under Miri (both `std` and `no_std + fmt-json`).
        let mut doc = alloc::vec::Vec::new();
        doc.extend_from_slice(
            r#"{"arr":[[[[[[[[[[[1,2,3,4,5,6,7,8,9,10]]]]]]]]]]],"s":"caf\u00e9 \uD83D\uDE00 \"hi\"","u":"zażółć gęślą jaźń","m":{"a":true,"b":false,"c":null,"d":-12.5e+2},"big":"#
                .as_bytes(),
        );
        doc.extend(core::iter::repeat_n(b'9', 80));
        doc.push(b'}');

        let ref_tape = build(&doc, ParseOptions::default()).unwrap();
        for cs in [64usize, 128] {
            for tier in [IsaTier::Portable, crate::kern::detect_tier()] {
                validate_parallel_with_tier_and_chunk(&doc, opts, &exec, &NeverCancel, tier, cs)
                    .unwrap();
                validate_parallel_with_tier_chunk_and_wave(
                    &doc,
                    opts,
                    &exec,
                    &NeverCancel,
                    tier,
                    cs,
                    cs,
                )
                .unwrap();
                let par_tape =
                    build_parallel_with_tier_and_chunk(&doc, opts, &exec, &NeverCancel, tier, cs)
                        .unwrap();
                assert_eq!(par_tape.nodes(), ref_tape.nodes());
                assert_eq!(par_tape.root_close(), ref_tape.root_close());
            }
        }

        // First-error precedence invariants + depth limit + cancellation.
        let bad = br#"[1 "bad\x"]"#;
        let ref_err = validate(bad, ParseOptions::default()).unwrap_err();
        let par_err = validate_parallel_with_tier_and_chunk(
            bad,
            opts,
            &exec,
            &NeverCancel,
            IsaTier::Portable,
            64,
        )
        .unwrap_err();
        assert_eq!(par_err, ref_err);

        let cancel = AtomicCancelToken::new();
        cancel.cancel();
        let c_err = validate_parallel(&doc, opts, &exec, &cancel).unwrap_err();
        assert_eq!(c_err.kind, ParseErrorKind::Cancelled);
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn miri_covers_parallel_single_doc_multithreaded() {
        use crate::host::{NeverCancel, ThreadPoolExecutor};

        let mut doc = alloc::vec::Vec::from(&b"["[..]);
        for i in 0..40 {
            if i > 0 {
                doc.push(b',');
            }
            doc.extend_from_slice(
                alloc::format!(
                    "{{\"id\":{i},\"nested\":[[[[[[[[[{i}]]]]]]]]],\"s\":\"v\\n{i} é\"}}"
                )
                .as_bytes(),
            );
        }
        doc.push(b']');
        let ref_tape = build(&doc, ParseOptions::default()).unwrap();
        let pool = ThreadPoolExecutor::new(2);
        let par_tape = build_parallel_with_tier_and_chunk(
            &doc,
            ParseOptions::default(),
            &pool,
            &NeverCancel,
            IsaTier::Portable,
            64,
        )
        .unwrap();
        assert_eq!(par_tape.nodes(), ref_tape.nodes());
        assert_eq!(par_tape.root_close(), ref_tape.root_close());
    }

    #[test]
    fn parallel_giant_number_leading_zero_after_minus_rejected() {
        use crate::host::{InlineExecutor, NeverCancel};

        let opts = ParseOptions::default();
        let exec = InlineExecutor;
        // Place `-` at byte 63 (the final byte of chunk 0 for chunk_size = 64) so chunk 1 is
        // an all-scalar, all-digits chunk starting with `0` (e.g. `05...` or `050...`).
        for &(tail, expect_ok) in &[
            (&b"05"[..], false),
            (&b"050"[..], false),
            (&b"0"[..], true),
            (&b"0.5"[..], true),
        ] {
            let mut doc = alloc::vec![b' '; 63];
            doc.push(b'-');
            doc.extend_from_slice(tail);
            // Make chunk 1 full-length when testing the all_scalar && all_digits fast path.
            if !expect_ok {
                doc.resize(64 + 64, b'5');
            }
            let serial_ok = validate(&doc, ParseOptions::default()).is_ok();
            assert_eq!(serial_ok, expect_ok, "serial check for tail={tail:?}");
            for tier in supported_tiers() {
                let par_res = validate_parallel_with_tier_and_chunk(
                    &doc,
                    opts,
                    &exec,
                    &NeverCancel,
                    tier,
                    64,
                );
                assert_eq!(par_res.is_ok(), serial_ok, "tier={tier:?} tail={tail:?}");
                if !expect_ok {
                    assert_eq!(par_res.unwrap_err().kind, ParseErrorKind::InvalidNumber);
                }
            }
        }
    }
}
