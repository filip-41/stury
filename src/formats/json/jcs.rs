//! RFC 8785 JSON Canonicalization Scheme (JCS) serializer and validator (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`, zero global state).
//!
//! Implements all normative requirements of [RFC 8785](https://www.rfc-editor.org/rfc/rfc8785):
//!
//! - **UTF-16 code-unit lexicographic key sorting** (§3.2.3) via [`cmp_utf16`].
//! - **ECMAScript ES6/ES2015 `Number::toString()`** (§3.2.2.3) via [`write_jcs_f64`], rejecting
//!   `NaN` and `±Infinity`, mapping `-0.0` to `"0"`, and formatting exact IEEE-754 shortest
//!   round-trip decimal digits with fixed notation for `-6 <= exp <= 20` and exponential
//!   `d[.ddd]e[+-]exp` notation otherwise.
//! - **Minimal string escaping** (§3.2.2.2) via [`write_jcs_str`]: `\"`, `\\`, `\b`, `\f`, `\n`,
//!   `\r`, `\t`, lowercase `\u00xx` for other `0x00..=0x1F`, and raw UTF-8 for all characters
//!   `>= 0x20` (including `/` and `U+007F`).
//! - **Zero insignificant whitespace** (§3.2.1) and **fully iterative traversal** (stack-safe on
//!   100,000+ nesting depth).
//!
//! # Examples
//!
//! ```
//! use stury::formats::json::jcs::{canonicalize_json, validate_jcs};
//!
//! let raw = br#"{ "b": 1.0, "a": "\u0041\/", "c": -0.0 }"#;
//! let canonical = canonicalize_json(raw).unwrap();
//! assert_eq!(canonical, br#"{"a":"A/","b":1,"c":0}"#);
//! validate_jcs(&canonical).unwrap();
//! assert!(validate_jcs(raw).is_err());
//! ```

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::fmt;

use crate::formats::json::{ParseOptions, build_with_options};
use crate::host::ByteWrite;
use crate::model::facts::{FactMask, TreeFacts};
use crate::model::format::FormatId;
use crate::model::write::{
    AsciiSink, FormatWriter, WriteError, WriteReport, encode_base64_std, present_facts_fast,
    write_date32_bytes, write_decimal128_bytes, write_i64_bytes, write_timestamp64_raw_bytes,
    write_u64_bytes,
};
use crate::model::{Node, NodeKind, ParseError, TreeTape, node_flags};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{ScalarValue, VariantRef};
#[cfg(feature = "__columnar")]
use crate::model::value_view::ValueView;
#[cfg(feature = "__columnar")]
use crate::model::write::write_timestamp64_bytes;

/// Largest exact contiguous integer representable in IEEE-754 binary64 (`2^53`).
const MAX_SAFE_INT_U64: u64 = 1u64 << 53; // 9_007_199_254_740_992
const MAX_SAFE_INT_I64: i64 = 1i64 << 53;

/// Policy governing duplicate object property names during JCS canonicalization.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum DuplicateKeyPolicy {
    /// Keep the last occurrence of a duplicate property name (ECMAScript `JSON.parse` semantics).
    #[default]
    LastWins,
    /// Keep the first occurrence of a duplicate property name.
    FirstWins,
    /// Reject any object containing duplicate property names with [`WriteError::UnsupportedValue`].
    Reject,
}

/// Configuration for RFC 8785 JCS canonicalization.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct JcsOptions {
    /// How to handle duplicate object property names (default: [`DuplicateKeyPolicy::LastWins`]).
    pub duplicate_keys: DuplicateKeyPolicy,
}

/// Error returned by RFC 8785 JCS canonicalization ([`canonicalize_json`]) and validation
/// ([`validate_jcs`]).
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum JcsError {
    /// Input was not valid RFC 8259 JSON.
    Parse(ParseError),
    /// A value could not be represented in JCS (e.g. non-finite float, number overflowing `f64`,
    /// or a rejected duplicate key).
    Write(WriteError),
    /// Input was valid RFC 8259 JSON, but diverged from its RFC 8785 canonical byte form.
    NotCanonical {
        /// Zero-based byte offset of the first byte where input differs from canonical JCS.
        offset: usize,
        /// Human-readable description of the divergence.
        message: String,
    },
}

impl JcsError {
    /// Returns the zero-based byte offset associated with this error, if applicable.
    #[inline]
    #[must_use]
    pub const fn offset(&self) -> Option<usize> {
        match self {
            Self::Parse(e) => Some(e.offset as usize),
            Self::NotCanonical { offset, .. } => Some(*offset),
            Self::Write(_) => None,
        }
    }
}

impl fmt::Display for JcsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Parse(e) => write!(f, "invalid JSON: {e}"),
            Self::Write(e) => write!(f, "JCS serialization error: {e}"),
            Self::NotCanonical { offset, message } => {
                write!(f, "non-canonical JCS at byte {offset}: {message}")
            }
        }
    }
}

impl core::error::Error for JcsError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Parse(e) => Some(e),
            Self::Write(e) => Some(e),
            Self::NotCanonical { .. } => None,
        }
    }
}

impl From<ParseError> for JcsError {
    #[inline]
    fn from(err: ParseError) -> Self {
        Self::Parse(err)
    }
}

impl From<WriteError> for JcsError {
    #[inline]
    fn from(err: WriteError) -> Self {
        Self::Write(err)
    }
}

/// Compares two UTF-8 strings by UTF-16 code-unit lexicographic order as required by
/// RFC 8785 §3.2.3.
///
/// Unlike UTF-8 byte order or Unicode scalar-value order, supplementary-plane characters
/// (`U+10000..=U+10FFFF`, encoded as UTF-16 surrogates `0xD800..=0xDFFF`) sort *before* BMP
/// code points in `U+E000..=U+FFFF`.
#[inline]
#[must_use]
pub fn cmp_utf16(a: &str, b: &str) -> Ordering {
    if a.is_ascii() && b.is_ascii() {
        return a.as_bytes().cmp(b.as_bytes());
    }
    a.encode_utf16().cmp(b.encode_utf16())
}

/// Minimal stack-backed [`AsciiSink`] large enough for any single `dtoa::write_f64_json` output
/// (max 24 bytes: `-1.7976931348623157e+308`).
struct FloatStackBuf {
    buf: [u8; 32],
    len: usize,
}

impl FloatStackBuf {
    #[inline(always)]
    const fn new() -> Self {
        Self {
            buf: [0u8; 32],
            len: 0,
        }
    }

    #[inline(always)]
    fn as_slice(&self) -> &[u8] {
        &self.buf[..self.len]
    }
}

impl AsciiSink for FloatStackBuf {
    #[inline(always)]
    fn push_ascii(&mut self, b: u8) {
        self.buf[self.len] = b;
        self.len += 1;
    }

    #[inline(always)]
    fn extend_ascii(&mut self, s: &[u8]) {
        self.buf[self.len..self.len + s.len()].copy_from_slice(s);
        self.len += s.len();
    }

    #[inline(always)]
    fn reserve_extra(&mut self, _additional: usize) {}

    #[inline(always)]
    fn extend_short_32(&mut self, buf: &[u8; 32], len: usize) {
        self.buf[self.len..self.len + len].copy_from_slice(&buf[..len]);
        self.len += len;
    }
}

/// Formats an IEEE-754 `f64` into `out` following ECMAScript ES6/ES2015 `Number::toString()`
/// (RFC 8785 §3.2.2.3).
///
/// - Rejects `NaN` and `±Infinity` with [`WriteError::UnsupportedValue`].
/// - Serializes both `+0.0` and `-0.0` as `"0"`.
/// - Uses fixed-point notation for decimal exponents `-6 <= exp <= 20` and exponential notation
///   `d[.ddd]e[+-]exp` outside that range, using the unique shortest round-trip decimal digits
///   (ties-to-even via `crate::model::dtoa`).
pub fn write_jcs_f64(value: f64, out: &mut Vec<u8>) -> Result<(), WriteError> {
    if !value.is_finite() {
        return Err(WriteError::UnsupportedValue(
            "JCS does not permit NaN or Infinity",
        ));
    }
    if value == 0.0 {
        out.push(b'0');
        return Ok(());
    }

    let mut fb = FloatStackBuf::new();
    crate::model::dtoa::write_f64_json(value, &mut fb);
    let s = fb.as_slice();

    // `dtoa::write_f64_json` uses exact Schubfach shortest-roundtrip (ties-to-even) digits and
    // matches ES6 `Number::toString()` everywhere except `e10 == -5` and `e10 == -6`, where ES6
    // requires fixed-point `"0.0000..."` / `"0.00000..."` instead of `"e-5"` / `"e-6"`.
    if let Some(zeros) = if s.ends_with(b"e-5") {
        Some(4usize)
    } else if s.ends_with(b"e-6") {
        Some(5usize)
    } else {
        None
    } {
        let mut mantissa = &s[..s.len() - 3];
        if let Some(rest) = mantissa.strip_prefix(b"-") {
            out.push(b'-');
            mantissa = rest;
        }
        out.extend_from_slice(b"0.");
        out.extend_from_slice(&[b'0'; 5][..zeros]);
        out.push(mantissa[0]);
        if mantissa.len() > 2 {
            out.extend_from_slice(&mantissa[2..]);
        }
    } else {
        out.extend_from_slice(s);
    }
    Ok(())
}

/// Formats an IEEE-754 `f64` as a newly allocated [`String`] per RFC 8785 §3.2.2.3.
pub fn format_jcs_f64(value: f64) -> Result<String, WriteError> {
    let mut buf = Vec::with_capacity(28);
    write_jcs_f64(value, &mut buf)?;
    // `write_jcs_f64` emits strictly ASCII bytes.
    String::from_utf8(buf).map_err(|_| WriteError::UnsupportedValue("invalid number encoding"))
}

#[inline]
fn write_jcs_i64(v: i64, out: &mut Vec<u8>) -> Result<(), WriteError> {
    if (-MAX_SAFE_INT_I64..=MAX_SAFE_INT_I64).contains(&v) {
        write_i64_bytes(v, out);
        Ok(())
    } else {
        write_jcs_f64(v as f64, out)
    }
}

#[inline]
fn write_jcs_u64(v: u64, out: &mut Vec<u8>) -> Result<(), WriteError> {
    if v <= MAX_SAFE_INT_U64 {
        write_u64_bytes(v, out);
        Ok(())
    } else {
        write_jcs_f64(v as f64, out)
    }
}

/// Canonicalizes an RFC 8259 ASCII decimal number token per RFC 8785 §3.2.2.3.
fn write_jcs_number_raw(raw: &[u8], out: &mut Vec<u8>) -> Result<(), WriteError> {
    if raw == b"0" {
        out.push(b'0');
        return Ok(());
    }
    // Fast path: 1..=15 digit non-zero integers (`|n| < 10^15 < 2^53`) are exact in binary64 and
    // already canonical in RFC 8259 form.
    let (digits, max_len) = match raw.first() {
        Some(b'-') => (&raw[1..], 15usize),
        _ => (raw, 15usize),
    };
    if !digits.is_empty()
        && digits.len() <= max_len
        && (b'1'..=b'9').contains(&digits[0])
        && digits[1..].iter().all(u8::is_ascii_digit)
    {
        out.extend_from_slice(raw);
        return Ok(());
    }

    let s =
        core::str::from_utf8(raw).map_err(|_| WriteError::UnsupportedValue("invalid number"))?;
    let f: f64 = s
        .parse()
        .map_err(|_| WriteError::UnsupportedValue("invalid number"))?;
    write_jcs_f64(f, out)
}

/// Writes a UTF-8 string as a minimal RFC 8785 §3.2.2.2 JSON string into `out`.
///
/// Escapes only `\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`, and other control characters in
/// `U+0000..=U+001F` as lowercase `\u00xx`. Emits all characters `>= U+0020` (including `/`,
/// `U+007F`, and all non-ASCII Unicode characters) as raw UTF-8 bytes.
pub fn write_jcs_str(s: &str, out: &mut Vec<u8>) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let bytes = s.as_bytes();
    out.reserve(bytes.len().saturating_add(2));
    out.push(b'"');
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b < 0x20 || b == b'"' || b == b'\\' {
            if start < i {
                out.extend_from_slice(&bytes[start..i]);
            }
            match b {
                b'"' => out.extend_from_slice(b"\\\""),
                b'\\' => out.extend_from_slice(b"\\\\"),
                0x08 => out.extend_from_slice(b"\\b"),
                0x0C => out.extend_from_slice(b"\\f"),
                b'\n' => out.extend_from_slice(b"\\n"),
                b'\r' => out.extend_from_slice(b"\\r"),
                0x09 => out.extend_from_slice(b"\\t"),
                c => out.extend_from_slice(&[
                    b'\\',
                    b'u',
                    b'0',
                    b'0',
                    HEX[(c >> 4) as usize],
                    HEX[(c & 0x0F) as usize],
                ]),
            }
            start = i + 1;
        }
    }
    if start < bytes.len() {
        out.extend_from_slice(&bytes[start..]);
    }
    out.push(b'"');
}

/// Decodes a tape string node as a borrowed or owned UTF-8 string.
fn decode_tape_str<'a>(tape: &'a TreeTape<'_>, node: Node) -> Result<Cow<'a, str>, WriteError> {
    if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
        let raw = tape
            .raw_bytes(node)
            .ok_or(WriteError::UnsupportedValue("invalid string span"))?;
        let s = core::str::from_utf8(raw)
            .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 string"))?;
        Ok(Cow::Borrowed(s))
    } else {
        let mut buf = Vec::new();
        match tape.decode_string(node, &mut buf) {
            Some(Ok(())) => {
                let s = String::from_utf8(buf)
                    .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 string"))?;
                Ok(Cow::Owned(s))
            }
            _ => Err(WriteError::UnsupportedValue("invalid JSON string escape")),
        }
    }
}

/// Decodes an object key node from a [`TreeTape`] into a UTF-8 string for UTF-16 sorting.
fn decode_tape_key<'a>(tape: &'a TreeTape<'_>, node: Node) -> Result<Cow<'a, str>, WriteError> {
    match node.kind() {
        Some(NodeKind::String) => decode_tape_str(tape, node),
        Some(NodeKind::Null) => Ok(Cow::Borrowed("null")),
        Some(NodeKind::True) => Ok(Cow::Borrowed("true")),
        Some(NodeKind::False) => Ok(Cow::Borrowed("false")),
        Some(NodeKind::Number) => {
            let raw = tape
                .raw_bytes(node)
                .ok_or(WriteError::UnsupportedValue("invalid number key span"))?;
            let mut buf = Vec::new();
            write_jcs_number_raw(raw, &mut buf)?;
            let s = String::from_utf8(buf)
                .map_err(|_| WriteError::UnsupportedValue("invalid number key"))?;
            Ok(Cow::Owned(s))
        }
        Some(NodeKind::Int) => {
            let mut buf = Vec::new();
            write_jcs_i64(node.lo() as i64, &mut buf)?;
            let s = String::from_utf8(buf)
                .map_err(|_| WriteError::UnsupportedValue("invalid integer key"))?;
            Ok(Cow::Owned(s))
        }
        Some(NodeKind::Uint) => {
            let mut buf = Vec::new();
            write_jcs_u64(node.lo(), &mut buf)?;
            let s = String::from_utf8(buf)
                .map_err(|_| WriteError::UnsupportedValue("invalid integer key"))?;
            Ok(Cow::Owned(s))
        }
        Some(NodeKind::Float) => Ok(Cow::Owned(format_jcs_f64(f64::from_bits(node.lo()))?)),
        _ => Err(WriteError::UnsupportedValue(
            "JCS object keys must be strings or JSON scalars",
        )),
    }
}

/// Deduplicates a slice of `(key, value)` pairs already stably sorted by `cmp_utf16` in place,
/// returning the new length under `policy`.
fn dedup_sorted_entries<K: AsRef<str>, V>(
    entries: &mut [(K, V)],
    policy: DuplicateKeyPolicy,
) -> Result<usize, WriteError> {
    let len = entries.len();
    if len <= 1 {
        return Ok(len);
    }
    let mut write = 0usize;
    let mut read = 1usize;
    while read < len {
        if entries[write].0.as_ref() == entries[read].0.as_ref() {
            match policy {
                DuplicateKeyPolicy::Reject => {
                    return Err(WriteError::UnsupportedValue("duplicate object key"));
                }
                DuplicateKeyPolicy::LastWins => {
                    entries.swap(write, read);
                }
                DuplicateKeyPolicy::FirstWins => {}
            }
        } else {
            write += 1;
            if write != read {
                entries.swap(write, read);
            }
        }
        read += 1;
    }
    Ok(write + 1)
}

/// Iterative container frame for [`write_jcs_tape_with_options`].
enum TapeFrame {
    Array {
        cur: usize,
        end: usize,
        first: bool,
    },
    /// Fast path for 1-key objects (zero entry-pool usage).
    SingleObjClose,
    /// Multi-key object backed by `entries_pool[pool_start..end]`.
    Object {
        pool_start: usize,
        cur: usize,
        end: usize,
    },
}

/// Writes a scalar tape node into `out`. Returns `Ok(true)` if handled as a scalar, or
/// `Ok(false)` if `idx` is an `Array` or `Object` container requiring traversal.
fn write_tape_scalar(
    tape: &TreeTape<'_>,
    idx: usize,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<bool, WriteError> {
    let node = *tape
        .nodes()
        .get(idx)
        .ok_or(WriteError::UnsupportedValue("node index out of bounds"))?;
    match node.kind() {
        Some(NodeKind::Null) => out.extend_from_slice(b"null"),
        Some(NodeKind::False) => out.extend_from_slice(b"false"),
        Some(NodeKind::True) => out.extend_from_slice(b"true"),
        Some(NodeKind::Number) => {
            let raw = tape
                .raw_bytes(node)
                .ok_or(WriteError::UnsupportedValue("invalid number span"))?;
            write_jcs_number_raw(raw, out)?;
        }
        Some(NodeKind::Int) => write_jcs_i64(node.lo() as i64, out)?,
        Some(NodeKind::Uint) => write_jcs_u64(node.lo(), out)?,
        Some(NodeKind::Float) => write_jcs_f64(f64::from_bits(node.lo()), out)?,
        Some(NodeKind::String) => {
            if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
                let raw = tape
                    .raw_bytes(node)
                    .ok_or(WriteError::UnsupportedValue("invalid string span"))?;
                let s = core::str::from_utf8(raw)
                    .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 string"))?;
                write_jcs_str(s, out);
            } else {
                scratch.clear();
                match tape.decode_string(node, scratch) {
                    Some(Ok(())) => {
                        let s = core::str::from_utf8(scratch)
                            .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 string"))?;
                        write_jcs_str(s, out);
                    }
                    _ => return Err(WriteError::UnsupportedValue("invalid JSON string escape")),
                }
            }
        }
        Some(NodeKind::Decimal64) => {
            scratch.clear();
            write_decimal128_bytes(
                i128::from(node.lo() as i64),
                ((node.n() >> 8) & 0xFF) as i8,
                scratch,
            );
            write_jcs_number_raw(scratch, out)?;
        }
        Some(NodeKind::Date32) => {
            scratch.clear();
            write_date32_bytes(node.lo() as i32, scratch);
            let s = core::str::from_utf8(scratch)
                .map_err(|_| WriteError::UnsupportedValue("invalid date encoding"))?;
            write_jcs_str(s, out);
        }
        Some(NodeKind::Timestamp64) => {
            scratch.clear();
            let unit_code = ((node.n() >> 16) & 3) as u8;
            let tz_id = (node.n() & 0xFFFF) as u16;
            write_timestamp64_raw_bytes(node.lo() as i64, unit_code, tz_id, scratch);
            let s = core::str::from_utf8(scratch)
                .map_err(|_| WriteError::UnsupportedValue("invalid timestamp encoding"))?;
            write_jcs_str(s, out);
        }
        Some(NodeKind::Bytes) => {
            let raw = tape.raw_bytes(node).unwrap_or(&[]);
            let mut b64 = String::new();
            encode_base64_std(raw, &mut b64);
            write_jcs_str(&b64, out);
        }
        Some(NodeKind::Text | NodeKind::Attr) => {
            let raw = tape.raw_bytes(node).unwrap_or(&[]);
            let s = core::str::from_utf8(raw)
                .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 text"))?;
            write_jcs_str(s, out);
        }
        Some(NodeKind::Array | NodeKind::Object) => return Ok(false),
        _ => {
            return Err(WriteError::UnsupportedValue(
                "node kind cannot be represented in JCS",
            ));
        }
    }
    Ok(true)
}

/// Serializes a [`TreeTape`] into `out` in RFC 8785 JCS canonical form using default options
/// ([`DuplicateKeyPolicy::LastWins`]).
///
/// Uses a strictly iterative traversal safe for arbitrarily deep nesting (100,000+ levels).
pub fn write_jcs_tape(tape: &TreeTape<'_>, out: &mut Vec<u8>) -> Result<(), WriteError> {
    write_jcs_tape_with_options(tape, JcsOptions::default(), out)
}

/// Serializes a [`TreeTape`] into `out` in RFC 8785 JCS canonical form using `opts`.
///
/// Uses a strictly iterative traversal safe for arbitrarily deep nesting (100,000+ levels).
pub fn write_jcs_tape_with_options(
    tape: &TreeTape<'_>,
    opts: JcsOptions,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    let nodes = tape.nodes();
    if nodes.is_empty() {
        return Err(WriteError::UnsupportedValue("empty tape"));
    }

    let mut stack: Vec<TapeFrame> = Vec::new();
    let mut entries_pool: Vec<(Cow<'_, str>, usize)> = Vec::new();
    let mut scratch: Vec<u8> = Vec::new();
    let mut pending: Option<usize> = Some(0);

    loop {
        if let Some(idx) = pending.take() {
            if write_tape_scalar(tape, idx, out, &mut scratch)? {
                continue;
            }
            let node = nodes[idx];
            let end = idx.saturating_add(node.n() as usize).min(nodes.len());
            match node.kind() {
                Some(NodeKind::Array) => {
                    if idx + 1 >= end {
                        out.extend_from_slice(b"[]");
                    } else {
                        out.push(b'[');
                        stack.push(TapeFrame::Array {
                            cur: idx + 1,
                            end,
                            first: true,
                        });
                    }
                }
                Some(NodeKind::Object) => {
                    let ki0 = idx + 1;
                    if ki0 >= end {
                        out.extend_from_slice(b"{}");
                        continue;
                    }
                    let vi0 = tape.next_sibling(ki0);
                    if vi0 >= end {
                        out.extend_from_slice(b"{}");
                        continue;
                    }
                    let ki1 = tape.next_sibling(vi0);
                    if ki1 >= end {
                        // Fast path: 1-key object (zero entry-pool usage).
                        let key0 = decode_tape_key(tape, nodes[ki0])?;
                        out.push(b'{');
                        write_jcs_str(&key0, out);
                        out.push(b':');
                        stack.push(TapeFrame::SingleObjClose);
                        pending = Some(vi0);
                        continue;
                    }

                    // Multi-key object: gather entries into the LIFO pool, sort by UTF-16 code
                    // units, and deduplicate according to `opts.duplicate_keys`.
                    let pool_start = entries_pool.len();
                    let mut ki = ki0;
                    while ki < end {
                        let vi = tape.next_sibling(ki);
                        if vi >= end {
                            break;
                        }
                        let key = decode_tape_key(tape, nodes[ki])?;
                        entries_pool.push((key, vi));
                        ki = tape.next_sibling(vi);
                    }
                    let slice = &mut entries_pool[pool_start..];
                    slice.sort_by(|a, b| cmp_utf16(&a.0, &b.0));
                    let unique_len = dedup_sorted_entries(slice, opts.duplicate_keys)?;
                    let pool_end = pool_start + unique_len;
                    entries_pool.truncate(pool_end);

                    out.push(b'{');
                    stack.push(TapeFrame::Object {
                        pool_start,
                        cur: pool_start,
                        end: pool_end,
                    });
                }
                _ => {
                    return Err(WriteError::UnsupportedValue(
                        "node kind cannot be represented in JCS",
                    ));
                }
            }
            continue;
        }

        match stack.last_mut() {
            None => return Ok(()),
            Some(TapeFrame::Array { cur, end, first }) => {
                if *cur >= *end {
                    out.push(b']');
                    stack.pop();
                } else {
                    if !*first {
                        out.push(b',');
                    }
                    *first = false;
                    let elem_idx = *cur;
                    *cur = tape.next_sibling(elem_idx);
                    pending = Some(elem_idx);
                }
            }
            Some(TapeFrame::SingleObjClose) => {
                out.push(b'}');
                stack.pop();
            }
            Some(TapeFrame::Object {
                pool_start,
                cur,
                end,
            }) => {
                if *cur >= *end {
                    let start = *pool_start;
                    out.push(b'}');
                    entries_pool.truncate(start);
                    stack.pop();
                } else {
                    if *cur > *pool_start {
                        out.push(b',');
                    }
                    let (key, val_idx) = &entries_pool[*cur];
                    write_jcs_str(key, out);
                    out.push(b':');
                    let next_val = *val_idx;
                    *cur += 1;
                    pending = Some(next_val);
                }
            }
        }
    }
}

/// Canonicalizes an RFC 8259 JSON document into RFC 8785 JCS canonical UTF-8 bytes using default
/// options (`ParseOptions::default()`, [`DuplicateKeyPolicy::LastWins`]).
pub fn canonicalize_json(input: &[u8]) -> Result<Vec<u8>, JcsError> {
    canonicalize_json_with_options(input, ParseOptions::default(), JcsOptions::default())
}

/// Canonicalizes an RFC 8259 JSON document into RFC 8785 JCS canonical UTF-8 bytes using explicit
/// `parse_opts` and `jcs_opts`.
pub fn canonicalize_json_with_options(
    input: &[u8],
    parse_opts: ParseOptions,
    jcs_opts: JcsOptions,
) -> Result<Vec<u8>, JcsError> {
    let tape = build_with_options(input, parse_opts)?;
    let mut out = Vec::with_capacity(input.len());
    write_jcs_tape_with_options(&tape, jcs_opts, &mut out)?;
    Ok(out)
}

fn describe_byte(b: u8) -> String {
    if (0x20..0x7F).contains(&b) {
        format!("'{}' (0x{b:02x})", b as char)
    } else {
        format!("0x{b:02x}")
    }
}

/// Validates that `input` is valid RFC 8259 JSON (without a UTF-8 BOM) AND byte-for-byte
/// identical to its RFC 8785 JCS canonical representation.
///
/// On non-canonical input, returns [`JcsError::NotCanonical`] pointing at the exact zero-based
/// byte offset of the first divergence along with a human-readable diagnostic message.
pub fn validate_jcs(input: &[u8]) -> Result<(), JcsError> {
    validate_jcs_with_options(
        input,
        ParseOptions {
            allow_bom: false,
            ..ParseOptions::default()
        },
    )
}

/// Validates that `input` is valid RFC 8259 JSON under `parse_opts` (with BOM always rejected) AND
/// byte-for-byte identical to its RFC 8785 JCS canonical representation.
pub fn validate_jcs_with_options(
    input: &[u8],
    mut parse_opts: ParseOptions,
) -> Result<(), JcsError> {
    // RFC 8785 §3.1 / RFC 8259 §8.1: JCS documents must not start with a UTF-8 BOM.
    parse_opts.allow_bom = false;
    let tape = build_with_options(input, parse_opts)?;
    let mut canonical = Vec::with_capacity(input.len());
    write_jcs_tape_with_options(&tape, JcsOptions::default(), &mut canonical)?;

    if input == canonical.as_slice() {
        return Ok(());
    }

    let common = input.len().min(canonical.len());
    let offset = input[..common]
        .iter()
        .zip(&canonical[..common])
        .position(|(a, b)| a != b)
        .unwrap_or(common);

    let message = match (input.get(offset), canonical.get(offset)) {
        (Some(&got), Some(&want)) if matches!(got, b' ' | b'\t' | b'\n' | b'\r') => format!(
            "insignificant whitespace {} (expected {})",
            describe_byte(got),
            describe_byte(want)
        ),
        (Some(&got), Some(&want)) => format!(
            "found {} where canonical JCS expects {}",
            describe_byte(got),
            describe_byte(want)
        ),
        (Some(&got), None) => format!(
            "unexpected extra byte {} (canonical JCS ends at byte {offset})",
            describe_byte(got)
        ),
        (None, Some(&want)) => format!(
            "input ended early (canonical JCS expects {})",
            describe_byte(want)
        ),
        (None, None) => String::from("input differs from canonical JCS"),
    };

    Err(JcsError::NotCanonical { offset, message })
}

/// Streaming RFC 8785 JCS (JSON Canonicalization Scheme) writer implementing [`FormatWriter`].
///
/// Emits canonical JCS bytes directly with zero insignificant whitespace and no trailing newline.
#[derive(Debug, Clone, Default)]
pub struct JcsWriter {
    opts: JcsOptions,
    bytes_written: u64,
    buf: Vec<u8>,
}

impl JcsWriter {
    /// Creates a new [`JcsWriter`] configured with `opts`.
    #[inline]
    #[must_use]
    pub const fn new(opts: JcsOptions) -> Self {
        Self {
            opts,
            bytes_written: 0,
            buf: Vec::new(),
        }
    }
}

impl FormatWriter for JcsWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Json
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let dropped = present_facts_fast(tape, facts) - FormatId::Json.caps().native_facts;
        self.buf.clear();
        write_jcs_tape_with_options(tape, self.opts, &mut self.buf)?;
        out.write_all(&self.buf)?;
        let written = self.buf.len() as u64;
        self.bytes_written += written;
        Ok(WriteReport {
            bytes_written: written,
            dropped_facts: dropped,
        })
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        self.buf.clear();
        write_jcs_scalar(value, self.opts, &mut self.buf)?;
        out.write_all(&self.buf)?;
        let written = self.buf.len() as u64;
        self.bytes_written += written;
        Ok(WriteReport {
            bytes_written: written,
            dropped_facts: FactMask::NONE,
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        out.flush()?;
        Ok(WriteReport {
            bytes_written: self.bytes_written,
            dropped_facts: FactMask::NONE,
        })
    }
}

#[cfg(feature = "__columnar")]
enum ScalarFrame<'a> {
    List {
        items: &'a [ScalarValue],
        pos: usize,
    },
    Struct {
        pool_start: usize,
        cur: usize,
        end: usize,
    },
}

#[cfg(feature = "__columnar")]
enum VariantJcsFrame<'a> {
    Array {
        arr: crate::model::columnar::VariantArrayRef<'a>,
        idx: usize,
    },
    Object {
        pool_start: usize,
        cur: usize,
        end: usize,
    },
}

#[cfg(feature = "__columnar")]
fn write_jcs_value_view_scalar(
    view: ValueView<'_>,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<bool, WriteError> {
    match view {
        ValueView::Null | ValueView::Absent => out.extend_from_slice(b"null"),
        ValueView::Bool(false) => out.extend_from_slice(b"false"),
        ValueView::Bool(true) => out.extend_from_slice(b"true"),
        ValueView::Int32(v) => write_i64_bytes(i64::from(v), out),
        ValueView::Int64(v) => write_jcs_i64(v, out)?,
        ValueView::UInt64(v) => write_jcs_u64(v, out)?,
        ValueView::Int128(v) => {
            let n = v.get();
            if (-i128::from(MAX_SAFE_INT_I64)..=i128::from(MAX_SAFE_INT_I64)).contains(&n) {
                write_i64_bytes(n as i64, out);
            } else {
                write_jcs_f64(n as f64, out)?;
            }
        }
        ValueView::Decimal128 { value, scale, .. } => {
            scratch.clear();
            write_decimal128_bytes(value.get(), scale, scratch);
            write_jcs_number_raw(scratch, out)?;
        }
        ValueView::Date32(d) => {
            scratch.clear();
            write_date32_bytes(d, scratch);
            let s = core::str::from_utf8(scratch)
                .map_err(|_| WriteError::UnsupportedValue("invalid date encoding"))?;
            write_jcs_str(s, out);
        }
        ValueView::Timestamp64 { ticks, unit, tz_id } => {
            scratch.clear();
            write_timestamp64_bytes(ticks, unit, tz_id, scratch);
            let s = core::str::from_utf8(scratch)
                .map_err(|_| WriteError::UnsupportedValue("invalid timestamp encoding"))?;
            write_jcs_str(s, out);
        }
        ValueView::Float64(f) => write_jcs_f64(f, out)?,
        ValueView::Utf8(b) => {
            let s = core::str::from_utf8(b)
                .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8 string"))?;
            write_jcs_str(s, out);
        }
        ValueView::Binary(b) => {
            let mut b64 = String::new();
            encode_base64_std(b, &mut b64);
            write_jcs_str(&b64, out);
        }
        ValueView::BigInt { .. }
        | ValueView::Variant(_)
        | ValueView::List(_)
        | ValueView::Struct(_) => return Ok(false),
    }
    Ok(true)
}

#[cfg(feature = "__columnar")]
fn write_jcs_variant_ref(
    root: VariantRef<'_>,
    opts: JcsOptions,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    let mut stack: Vec<VariantJcsFrame<'_>> = Vec::new();
    let mut pool: Vec<(&str, VariantRef<'_>)> = Vec::new();
    let mut pending: Option<VariantRef<'_>> = Some(root);

    loop {
        if let Some(vref) = pending.take() {
            if let Some(view) = vref.as_value_view()
                && write_jcs_value_view_scalar(view, out, scratch)?
            {
                continue;
            }
            match vref {
                VariantRef::Array(arr) => {
                    if arr.is_empty() {
                        out.extend_from_slice(b"[]");
                    } else {
                        out.push(b'[');
                        stack.push(VariantJcsFrame::Array { arr, idx: 0 });
                    }
                }
                VariantRef::Object(obj) => {
                    if obj.is_empty() {
                        out.extend_from_slice(b"{}");
                        continue;
                    }
                    let pool_start = pool.len();
                    for i in 0..obj.len() {
                        if let Some((kb, val)) = obj.get_at(i) {
                            let k = core::str::from_utf8(kb).map_err(|_| {
                                WriteError::UnsupportedValue("invalid UTF-8 variant key")
                            })?;
                            pool.push((k, val));
                        }
                    }
                    let slice = &mut pool[pool_start..];
                    slice.sort_by(|a, b| cmp_utf16(a.0, b.0));
                    let unique_len = dedup_sorted_entries(slice, opts.duplicate_keys)?;
                    let pool_end = pool_start + unique_len;
                    pool.truncate(pool_end);
                    if pool_start == pool_end {
                        out.extend_from_slice(b"{}");
                    } else {
                        out.push(b'{');
                        stack.push(VariantJcsFrame::Object {
                            pool_start,
                            cur: pool_start,
                            end: pool_end,
                        });
                    }
                }
                _ => {
                    return Err(WriteError::UnsupportedValue(
                        "variant value cannot be represented in JCS",
                    ));
                }
            }
            continue;
        }

        match stack.last_mut() {
            None => return Ok(()),
            Some(VariantJcsFrame::Array { arr, idx }) => {
                if *idx >= arr.len() {
                    out.push(b']');
                    stack.pop();
                } else {
                    if *idx > 0 {
                        out.push(b',');
                    }
                    let i = *idx;
                    *idx += 1;
                    match arr.get(i) {
                        Some(elem) => pending = Some(elem),
                        None => out.extend_from_slice(b"null"),
                    }
                }
            }
            Some(VariantJcsFrame::Object {
                pool_start,
                cur,
                end,
            }) => {
                if *cur >= *end {
                    let start = *pool_start;
                    out.push(b'}');
                    pool.truncate(start);
                    stack.pop();
                } else {
                    if *cur > *pool_start {
                        out.push(b',');
                    }
                    let (k, val) = pool[*cur];
                    write_jcs_str(k, out);
                    out.push(b':');
                    *cur += 1;
                    pending = Some(val);
                }
            }
        }
    }
}

#[cfg(feature = "__columnar")]
fn write_jcs_scalar(
    root: &ScalarValue,
    opts: JcsOptions,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    let mut stack: Vec<ScalarFrame<'_>> = Vec::new();
    let mut pool: Vec<(&str, &ScalarValue)> = Vec::new();
    let mut scratch: Vec<u8> = Vec::new();
    let mut pending: Option<&ScalarValue> = Some(root);

    loop {
        if let Some(val) = pending.take() {
            match val {
                ScalarValue::Null | ScalarValue::Absent => out.extend_from_slice(b"null"),
                ScalarValue::Bool(false) => out.extend_from_slice(b"false"),
                ScalarValue::Bool(true) => out.extend_from_slice(b"true"),
                ScalarValue::Int32(v) => write_i64_bytes(i64::from(*v), out),
                ScalarValue::Int64(v) => write_jcs_i64(*v, out)?,
                ScalarValue::UInt64(v) => write_jcs_u64(*v, out)?,
                ScalarValue::Int128(v) => {
                    if (-i128::from(MAX_SAFE_INT_I64)..=i128::from(MAX_SAFE_INT_I64)).contains(v) {
                        write_i64_bytes(*v as i64, out);
                    } else {
                        write_jcs_f64(*v as f64, out)?;
                    }
                }
                ScalarValue::Decimal128 { value, scale, .. } => {
                    scratch.clear();
                    write_decimal128_bytes(*value, *scale, &mut scratch);
                    write_jcs_number_raw(&scratch, out)?;
                }
                ScalarValue::Date32(d) => {
                    scratch.clear();
                    write_date32_bytes(*d, &mut scratch);
                    let s = core::str::from_utf8(&scratch)
                        .map_err(|_| WriteError::UnsupportedValue("invalid date encoding"))?;
                    write_jcs_str(s, out);
                }
                ScalarValue::Timestamp64 { ticks, tz_id, unit } => {
                    scratch.clear();
                    write_timestamp64_bytes(*ticks, *unit, *tz_id, &mut scratch);
                    let s = core::str::from_utf8(&scratch)
                        .map_err(|_| WriteError::UnsupportedValue("invalid timestamp encoding"))?;
                    write_jcs_str(s, out);
                }
                ScalarValue::Float64(f) => write_jcs_f64(*f, out)?,
                ScalarValue::Utf8(s) => write_jcs_str(s, out),
                ScalarValue::Binary(b) => {
                    let mut b64 = String::new();
                    encode_base64_std(b, &mut b64);
                    write_jcs_str(&b64, out);
                }
                ScalarValue::Variant(_) => {
                    let Some((meta, vbytes)) = val.variant_parts() else {
                        return Err(WriteError::UnsupportedValue("invalid framed variant"));
                    };
                    let vref = VariantRef::decode(meta, vbytes)
                        .ok_or(WriteError::UnsupportedValue("malformed variant payload"))?;
                    write_jcs_variant_ref(vref, opts, out, &mut scratch)?;
                }
                ScalarValue::List(items) => {
                    if items.is_empty() {
                        out.extend_from_slice(b"[]");
                    } else {
                        out.push(b'[');
                        stack.push(ScalarFrame::List { items, pos: 0 });
                    }
                }
                ScalarValue::Struct(fields) => {
                    if fields.is_empty() {
                        out.extend_from_slice(b"{}");
                    } else {
                        let pool_start = pool.len();
                        for (k, v) in fields {
                            pool.push((k.as_ref(), v));
                        }
                        let slice = &mut pool[pool_start..];
                        slice.sort_by(|a, b| cmp_utf16(a.0, b.0));
                        let unique_len = dedup_sorted_entries(slice, opts.duplicate_keys)?;
                        let pool_end = pool_start + unique_len;
                        pool.truncate(pool_end);
                        out.push(b'{');
                        stack.push(ScalarFrame::Struct {
                            pool_start,
                            cur: pool_start,
                            end: pool_end,
                        });
                    }
                }
            }
            continue;
        }

        match stack.last_mut() {
            None => return Ok(()),
            Some(ScalarFrame::List { items, pos }) => {
                if *pos >= items.len() {
                    out.push(b']');
                    stack.pop();
                } else {
                    if *pos > 0 {
                        out.push(b',');
                    }
                    let elem = &items[*pos];
                    *pos += 1;
                    pending = Some(elem);
                }
            }
            Some(ScalarFrame::Struct {
                pool_start,
                cur,
                end,
            }) => {
                if *cur >= *end {
                    let start = *pool_start;
                    out.push(b'}');
                    pool.truncate(start);
                    stack.pop();
                } else {
                    if *cur > *pool_start {
                        out.push(b',');
                    }
                    let (k, v) = pool[*cur];
                    write_jcs_str(k, out);
                    out.push(b':');
                    *cur += 1;
                    pending = Some(v);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{NodeRole, ParseErrorKind};
    use alloc::vec;

    fn canon_str(input: &str) -> String {
        let bytes = canonicalize_json(input.as_bytes()).expect("canonicalize_json");
        String::from_utf8(bytes).expect("valid UTF-8")
    }

    #[test]
    fn rfc8785_number_vectors_and_ieee754_boundaries() {
        let cases: &[(&str, &str)] = &[
            // RFC 8785 §3.2.2.3 & Appendix B
            ("0", "0"),
            ("-0", "0"),
            ("0.0", "0"),
            ("-0.0", "0"),
            ("0e0", "0"),
            ("-0e0", "0"),
            ("1e20", "100000000000000000000"),
            ("1e21", "1e+21"),
            ("1e+21", "1e+21"),
            ("-1e20", "-100000000000000000000"),
            ("-1e21", "-1e+21"),
            ("1e-6", "0.000001"),
            ("1e-7", "1e-7"),
            ("-1e-6", "-0.000001"),
            ("-1e-7", "-1e-7"),
            ("1e-5", "0.00001"),
            ("1.23e-5", "0.0000123"),
            ("1.23e-6", "0.00000123"),
            ("-1.23e-5", "-0.0000123"),
            ("-1.23e-6", "-0.00000123"),
            ("333333333.33333329", "333333333.3333333"),
            ("1E30", "1e+30"),
            ("4.50", "4.5"),
            ("2e-3", "0.002"),
            ("0.000000000000000000000000001", "1e-27"),
            ("5e-324", "5e-324"),
            ("1.7976931348623157e+308", "1.7976931348623157e+308"),
            ("9007199254740992", "9007199254740992"),
            ("9007199254740993", "9007199254740992"),
            ("9007199254740994", "9007199254740994"),
            ("9007199254740995", "9007199254740996"),
            ("-9007199254740992", "-9007199254740992"),
            ("-9007199254740993", "-9007199254740992"),
            ("1e-400", "0"),
            ("-1e-400", "0"),
            ("0.00009999999999999999", "0.00009999999999999999"),
            ("0.0000009999999999999999", "0.000001"),
            ("2.2250738585072014e-308", "2.2250738585072014e-308"),
            ("2.225073858507201e-308", "2.225073858507201e-308"),
        ];
        for &(input, want) in cases {
            assert_eq!(canon_str(input), want, "input={input}");
            validate_jcs(want.as_bytes()).unwrap_or_else(|e| panic!("validate {want}: {e}"));
        }

        // RFC 8785 Appendix B exact IEEE-754 bit-pattern table.
        let hex_cases: &[(u64, &str)] = &[
            (0x0000_0000_0000_0000, "0"),
            (0x8000_0000_0000_0000, "0"),
            (0x0000_0000_0000_0001, "5e-324"),
            (0x000f_ffff_ffff_ffff, "2.225073858507201e-308"),
            (0x0010_0000_0000_0000, "2.2250738585072014e-308"),
            (0x3cb0_0000_0000_0000, "2.220446049250313e-16"),
            (0x3e7a_d7f2_9abc_af48, "1e-7"),
            (0x3eb0_c6f7_a0b5_ed8c, "9.999999999999997e-7"),
            (0x3eb0_c6f7_a0b5_ed8d, "0.000001"),
            (0x3eb0_c6f7_a0b5_ed8e, "0.0000010000000000000002"),
            (0x3f1a_36e2_eb1c_432c, "0.00009999999999999999"),
            (0x3f1a_36e2_eb1c_432d, "0.0001"),
            (0x4340_0000_0000_0000, "9007199254740992"),
            (0x4340_0000_0000_0001, "9007199254740994"),
            (0x4341_c379_37e0_8000, "10000000000000000"),
            (0x4415_af1d_78b5_8c3f, "99999999999999980000"),
            (0x4415_af1d_78b5_8c40, "100000000000000000000"),
            (0x4415_af1d_78b5_8c41, "100000000000000020000"),
            (0x444b_1ae4_d6e2_ef4f, "999999999999999900000"),
            (0x444b_1ae4_d6e2_ef50, "1e+21"),
            (0x444b_1ae4_d6e2_ef51, "1.0000000000000001e+21"),
            (0x7fef_ffff_ffff_ffff, "1.7976931348623157e+308"),
        ];
        for &(bits, want) in hex_cases {
            let f = f64::from_bits(bits);
            assert_eq!(format_jcs_f64(f).unwrap(), want, "bits={bits:#018x}");
        }

        // Non-finite values and f64 overflow must be explicitly rejected.
        for bad in [f64::NAN, -f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert!(matches!(
                format_jcs_f64(bad),
                Err(WriteError::UnsupportedValue(_))
            ));
        }
        assert!(matches!(
            canonicalize_json(b"1e309"),
            Err(JcsError::Write(WriteError::UnsupportedValue(_)))
        ));
        assert!(matches!(
            canonicalize_json(b"-1e400"),
            Err(JcsError::Write(WriteError::UnsupportedValue(_)))
        ));
        assert!(matches!(
            validate_jcs(b"1e309"),
            Err(JcsError::Write(WriteError::UnsupportedValue(_)))
        ));
    }

    #[test]
    fn rfc8785_utf16_key_sorting_and_surrogate_order() {
        // Direct UTF-16 comparison: U+1F600 (0xD83D 0xDE00) < U+E000 (0xE000) < U+FB33 (0xFB33).
        assert_eq!(cmp_utf16("\u{1F600}", "\u{E000}"), Ordering::Less);
        assert_eq!(cmp_utf16("\u{E000}", "\u{1F600}"), Ordering::Greater);
        assert_eq!(cmp_utf16("\u{1F600}", "\u{FB33}"), Ordering::Less);
        assert_eq!(cmp_utf16("\u{E000}", "\u{FB33}"), Ordering::Less);
        assert_eq!(cmp_utf16("\r", "1"), Ordering::Less);
        assert_eq!(cmp_utf16("a", "ab"), Ordering::Less);
        assert_eq!(cmp_utf16("😀", "😀"), Ordering::Equal);

        // Official RFC 8785 §3.2.3 sorting example.
        let input = r#"{
            "\u20ac": "Euro Sign",
            "\r": "Carriage Return",
            "1": "One",
            "\u0080": "Control",
            "\ufb33": "Hebrew Letter Dalet With Dagesh",
            "\ud83d\ude00": "Emoji: Grinning Face",
            "\u00f6": "Latin Small Letter O With Diaeresis"
        }"#;
        let expected = concat!(
            r#"{"\r":"Carriage Return","1":"One","#,
            "\"\u{0080}\":\"Control\",",
            "\"\u{00f6}\":\"Latin Small Letter O With Diaeresis\",",
            "\"\u{20ac}\":\"Euro Sign\",",
            "\"\u{1F600}\":\"Emoji: Grinning Face\",",
            "\"\u{FB33}\":\"Hebrew Letter Dalet With Dagesh\"}"
        );
        let got = canon_str(input);
        assert_eq!(got, expected);
        validate_jcs(got.as_bytes()).unwrap();

        // Explicit U+E000 vs U+1F600 test.
        let surr_input = "{\"\\uE000\":1,\"\\uD83D\\uDE00\":2}";
        let surr_expected = "{\"\u{1F600}\":2,\"\u{E000}\":1}";
        assert_eq!(canon_str(surr_input), surr_expected);
        validate_jcs(surr_expected.as_bytes()).unwrap();
    }

    #[test]
    fn rfc8785_string_escaping_and_appendix_b_documents() {
        // Minimal string escaping: controls 0x00..=0x1F, quotes, backslash, raw >= 0x20 (incl. `/` and 0x7F).
        let mut all_ctrl = String::new();
        for c in 0u8..=0x1F {
            all_ctrl.push(c as char);
        }
        all_ctrl.push_str(" /\"\\\x7f€😀");
        let mut out = Vec::new();
        write_jcs_str(&all_ctrl, &mut out);
        let escaped = String::from_utf8(out).unwrap();
        let want = concat!(
            r#""\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007"#,
            r#"\b\t\n\u000b\f\r\u000e\u000f"#,
            r#"\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017"#,
            r#"\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f"#,
            " /\\\"\\\\\x7f€😀\""
        );
        assert_eq!(escaped, want);
        validate_jcs(escaped.as_bytes()).unwrap();

        // Official RFC 8785 §3.2.2.3 combined document example.
        let doc = r#"{
            "numbers": [333333333.33333329, 1E30, 4.50, 2e-3, 0.000000000000000000000000001],
            "string": "\u20ac$\u000F\nA'B\"\\\/",
            "literals": [null, true, false]
        }"#;
        let doc_want = r#"{"literals":[null,true,false],"numbers":[333333333.3333333,1e+30,4.5,0.002,1e-27],"string":"€$\u000f\nA'B\"\\/"}"#;
        assert_eq!(canon_str(doc), doc_want);
        validate_jcs(doc_want.as_bytes()).unwrap();

        // Official RFC 8785 structures example (nested objects, arrays preserve order).
        let structs_in = r#"{
            "1": {"f": {"f": "hi", "F": 5}, "\n": 56.0},
            "10": {},
            "": "empty",
            "a": {},
            "111": [{"e": "yes", "E": "no"}],
            "A": {}
        }"#;
        let structs_want = r#"{"":"empty","1":{"\n":56,"f":{"F":5,"f":"hi"}},"10":{},"111":[{"E":"no","e":"yes"}],"A":{},"a":{}}"#;
        assert_eq!(canon_str(structs_in), structs_want);
        validate_jcs(structs_want.as_bytes()).unwrap();
    }

    #[test]
    fn duplicate_key_policies() {
        let src = br#"{"b":1,"a":2,"\u0061":3,"b":4}"#;

        let last = canonicalize_json_with_options(
            src,
            ParseOptions::default(),
            JcsOptions {
                duplicate_keys: DuplicateKeyPolicy::LastWins,
            },
        )
        .unwrap();
        assert_eq!(last, br#"{"a":3,"b":4}"#);

        let first = canonicalize_json_with_options(
            src,
            ParseOptions::default(),
            JcsOptions {
                duplicate_keys: DuplicateKeyPolicy::FirstWins,
            },
        )
        .unwrap();
        assert_eq!(first, br#"{"a":2,"b":1}"#);

        let rej = canonicalize_json_with_options(
            src,
            ParseOptions::default(),
            JcsOptions {
                duplicate_keys: DuplicateKeyPolicy::Reject,
            },
        );
        assert!(matches!(
            rej,
            Err(JcsError::Write(WriteError::UnsupportedValue(_)))
        ));
    }

    #[test]
    fn validate_jcs_accepts_canonical_and_rejects_divergences_with_exact_offset() {
        // Canonical inputs accepted.
        for ok in [
            b"null".as_slice(),
            b"true",
            b"false",
            b"0",
            b"1",
            b"-42",
            b"0.000001",
            b"1e-7",
            b"100000000000000000000",
            b"1e+21",
            b"[]",
            b"{}",
            br#"{"a":1,"b":[true,false,null,"x/y\u001f"]}"#,
            "{\"\u{1F600}\":1,\"\u{E000}\":2}".as_bytes(),
            b"\"\x7f\"",
        ] {
            validate_jcs(ok).unwrap_or_else(|e| panic!("expected canonical for {ok:?}: {e}"));
        }

        // Non-canonical inputs rejected with exact first diverging byte offset.
        let bad_cases: &[(&[u8], usize)] = &[
            // Leading / internal / trailing whitespace
            (b" {}", 0),
            (b"{} ", 2),
            (b"{}\n", 2),
            (br#"{"a": 1}"#, 5),
            (br#"[1, 2]"#, 3),
            // Unsorted keys
            (br#"{"b":1,"a":2}"#, 2),
            // Wrong UTF-8 vs UTF-16 surrogate sort order (U+E000 before U+1F600)
            ("{\"\u{E000}\":1,\"\u{1F600}\":2}".as_bytes(), 2),
            // Non-canonical numbers
            (b"1.0", 1),
            (b"-0", 0),
            (b"1e20", 1),
            (b"1e-6", 0),
            (b"0.0000001", 0),
            (b"1000000000000000000000", 1),
            (b"4.50", 3),
            (b"9007199254740993", 15),
            // Non-canonical string escapes
            (br#""a\/b""#, 2),
            (br#""\u001F""#, 6),
            (br#""\u0041""#, 1),
            (br#""\u007f""#, 1),
            (br#""\u20ac""#, 1),
            // Duplicate keys
            (br#"{"a":1,"a":2}"#, 5),
            (br#"{"a":1,"a":1}"#, 6),
        ];
        for &(input, want_offset) in bad_cases {
            let err = validate_jcs(input).expect_err("must reject non-canonical JCS");
            match err {
                JcsError::NotCanonical {
                    offset,
                    ref message,
                } => {
                    assert_eq!(offset, want_offset, "wrong offset for {input:?}: {message}");
                    assert!(!message.is_empty());
                }
                other => panic!("expected NotCanonical for {input:?}, got {other:?}"),
            }
        }

        // UTF-8 BOM and invalid RFC 8259 JSON rejected as parse errors.
        let bom_err = validate_jcs(b"\xEF\xBB\xBF{}").unwrap_err();
        assert!(matches!(bom_err, JcsError::Parse(e) if e.offset == 0));

        let bad_json = validate_jcs(b"{\"a\":}").unwrap_err();
        assert!(matches!(
            bad_json,
            JcsError::Parse(e) if e.kind == ParseErrorKind::UnexpectedByte
        ));
    }

    #[test]
    fn deep_nesting_iterative_without_stack_overflow() {
        // 6,000 levels of nested arrays and objects (plus 50,000 levels under non-Miri).
        let depth = if cfg!(miri) { 256 } else { 6_000 };
        let parse_opts = ParseOptions {
            max_depth: depth + 16,
            ..ParseOptions::default()
        };

        // Deep arrays: [[[...0...]]]
        let mut arr = Vec::with_capacity(depth * 2 + 1);
        arr.resize(depth, b'[');
        arr.push(b'0');
        arr.resize(depth * 2 + 1, b']');
        let got_arr =
            canonicalize_json_with_options(&arr, parse_opts, JcsOptions::default()).unwrap();
        assert_eq!(got_arr, arr);
        validate_jcs_with_options(&got_arr, parse_opts).unwrap();

        // Deep single-key objects: {"a":{"a":...1...}}
        let mut obj1 = Vec::with_capacity(depth * 6 + 1);
        for _ in 0..depth {
            obj1.extend_from_slice(br#"{"a":"#);
        }
        obj1.push(b'1');
        obj1.resize(obj1.len() + depth, b'}');
        let got_obj1 =
            canonicalize_json_with_options(&obj1, parse_opts, JcsOptions::default()).unwrap();
        assert_eq!(got_obj1, obj1);
        validate_jcs_with_options(&got_obj1, parse_opts).unwrap();

        // Deep multi-key unsorted objects exercising the LIFO entries pool at every depth!
        let mut obj2 = Vec::with_capacity(depth * 14 + 1);
        let mut obj2_want = Vec::with_capacity(depth * 14 + 1);
        for _ in 0..depth {
            obj2.extend_from_slice(br#"{"z":0,"a":"#);
            obj2_want.extend_from_slice(br#"{"a":"#);
        }
        obj2.push(b'1');
        obj2_want.push(b'1');
        obj2.resize(obj2.len() + depth, b'}');
        for _ in 0..depth {
            obj2_want.extend_from_slice(br#","z":0}"#);
        }
        let got_obj2 =
            canonicalize_json_with_options(&obj2, parse_opts, JcsOptions::default()).unwrap();
        assert_eq!(got_obj2, obj2_want);
        validate_jcs_with_options(&got_obj2, parse_opts).unwrap();

        // 100,000-level nesting smoke check (stack-safe iterative traversal).
        #[cfg(not(miri))]
        {
            let deep = 100_000usize;
            let deep_opts = ParseOptions {
                max_depth: deep + 16,
                ..ParseOptions::default()
            };
            let mut deep_arr = Vec::with_capacity(deep * 2 + 1);
            deep_arr.resize(deep, b'[');
            deep_arr.push(b'0');
            deep_arr.resize(deep * 2 + 1, b']');
            let got = canonicalize_json_with_options(&deep_arr, deep_opts, JcsOptions::default())
                .unwrap();
            assert_eq!(got, deep_arr);
        }
    }

    #[test]
    fn jcs_writer_and_inline_typed_tape_nodes() {
        // Inline Int, Uint, Float, and Object with UTF-16 sorting via JcsWriter.
        let tape = TreeTape::from_parallel_parts(
            b"\xEE\x80\x80\xF0\x9F\x98\x80x",
            vec![
                Node::new_raw(0, 7, NodeKind::Object, NodeRole::Value, 3),
                // key 0: U+E000 (bytes 0..3) -> Int(9007199254740993) rounds to 9007199254740992
                Node::new_raw(0, 3, NodeKind::String, NodeRole::Key, 0),
                Node::new_raw(
                    9_007_199_254_740_993u64,
                    0,
                    NodeKind::Int,
                    NodeRole::Value,
                    0,
                ),
                // key 1: U+1F600 (bytes 3..7) -> Float(-0.0) becomes 0
                Node::new_raw(3, 4, NodeKind::String, NodeRole::Key, 0),
                Node::new_raw((-0.0f64).to_bits(), 0, NodeKind::Float, NodeRole::Value, 0),
                // key 2: "x" (bytes 7..8) -> Uint(42)
                Node::new_raw(7, 1, NodeKind::String, NodeRole::Key, 0),
                Node::new_raw(42, 0, NodeKind::Uint, NodeRole::Value, 0),
            ],
            Vec::new(),
            Vec::new(),
            0,
        );
        let mut out = Vec::new();
        let mut writer = JcsWriter::new(JcsOptions::default());
        let rep = writer.write_tree(&tape, None, &mut out).unwrap();
        let fin = writer.finish(&mut out).unwrap();
        assert_eq!(rep.bytes_written, fin.bytes_written);
        assert_eq!(
            String::from_utf8(out).unwrap(),
            "{\"x\":42,\"\u{1F600}\":0,\"\u{E000}\":9007199254740992}"
        );

        // Non-finite inline Float on tape must error.
        let nan_tape = TreeTape::from_parallel_parts(
            b"",
            vec![Node::new_raw(
                f64::NAN.to_bits(),
                0,
                NodeKind::Float,
                NodeRole::Value,
                0,
            )],
            Vec::new(),
            Vec::new(),
            0,
        );
        let mut err_out = Vec::new();
        assert!(matches!(
            write_jcs_tape(&nan_tape, &mut err_out),
            Err(WriteError::UnsupportedValue(_))
        ));
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn jcs_writer_scalar_support() {
        use alloc::boxed::Box;

        let val = ScalarValue::Struct(vec![
            (Box::from("\u{E000}"), ScalarValue::Float64(1e-6)),
            (Box::from("\u{1F600}"), ScalarValue::Float64(-0.0)),
            (
                Box::from("arr"),
                ScalarValue::List(vec![
                    ScalarValue::Int64(9_007_199_254_740_993),
                    ScalarValue::Utf8(String::from("a/b\x7f\x0b")),
                ]),
            ),
        ]);
        let mut out = Vec::new();
        let mut w = JcsWriter::new(JcsOptions::default());
        w.write_scalar(&val, &mut out).unwrap();
        assert_eq!(
            String::from_utf8(out).unwrap(),
            "{\"arr\":[9007199254740992,\"a/b\x7f\\u000b\"],\"\u{1F600}\":0,\"\u{E000}\":0.000001}"
        );
    }
}
