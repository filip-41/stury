//! Layer-3 streaming writer contracts ([`FormatWriter`], `FormatBatchWriter`), options,
//! error classification, shared JSON formatting primitives, and fact-presence inspection
//! (`no_std + alloc`, zero engine dependency).

#![forbid(unsafe_code)]

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteWrite, IoError};
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
use crate::model::DocElemRoots;
#[cfg(any(
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-binary"
))]
use crate::model::NodeRole;
use crate::model::datetime::civil_from_days_i64;
#[cfg(feature = "fmt-config")]
use crate::model::facts::FactStyle;
#[cfg(any(feature = "fmt-xml", feature = "fmt-html"))]
use crate::model::facts::PrefixId;
use crate::model::facts::{FactMask, TreeFacts};
use crate::model::format::{FormatId, RecordFraming};
use crate::model::node_flags;
use crate::model::{Node, NodeKind, TreeTape};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{
    ColumnVector, LogicalType, ScalarValue, TimeUnit, VariantArrayRef, VariantObjectRef,
    VariantRef, VectorBatch, decode_variant_framed,
};
#[cfg(feature = "__columnar")]
use crate::model::value_view::ValueView;

/// Default maximum row-group byte budget for columnar streaming writers (`64 MiB`).
#[allow(dead_code)]
pub(crate) const DEFAULT_MAX_ROW_GROUP_BYTES: usize = 64 * 1024 * 1024;

/// Error returned by a streaming format writer.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum WriteError {
    /// Underlying host [`ByteWrite`] failure (including [`IoError::BrokenPipe`]).
    Io(IoError),
    /// A value cannot be represented in the target format (e.g., NUL byte under `--raw-output0`
    /// or non-finite float in strict JSON).
    UnsupportedValue(&'static str),
    /// Caller requested a formatting option unsupported by the target format.
    BadOption(&'static str),
    /// Allocation failed while formatting output.
    OutOfMemory,
}

impl fmt::Display for WriteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "write I/O error: {e}"),
            Self::UnsupportedValue(msg) => write!(f, "unsupported output value: {msg}"),
            Self::BadOption(msg) => write!(f, "invalid output option: {msg}"),
            Self::OutOfMemory => f.write_str("writer out of memory"),
        }
    }
}

impl core::error::Error for WriteError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for WriteError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

/// Summary returned after writing a document or finishing a streaming writer.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct WriteReport {
    /// Total bytes emitted to the destination [`ByteWrite`].
    pub bytes_written: u64,
    /// Semantic fact kinds dropped because the target format cannot spell them.
    pub dropped_facts: FactMask,
}

/// Policy governing non-native semantic facts encountered when serializing a [`TreeTape`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum FactsPolicy {
    /// Drop facts the target format cannot represent and report them in [`WriteReport::dropped_facts`].
    #[default]
    Drop,
    /// Refuse serialization with [`WriteError::UnsupportedValue`] when any fact would be dropped.
    Refuse,
}

/// Encoding used when rendering binary byte payloads (`NodeKind::Bytes` / `ScalarValue::Binary`)
/// into text formats such as JSON.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum BinaryFormat {
    /// Standard RFC 4648 Base64 encoding (default).
    #[default]
    Base64,
    /// Lowercase hexadecimal encoding (`0123456789abcdef`).
    Hex,
}

/// Format-agnostic serialization options shared across tree and columnar streaming writers.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct WriteOptions {
    /// Spaces per indentation level for pretty-printed formats (`0..=7`; `0` = newlines without
    /// indentation; default `2`). Ignored when `compact` is `true` or `tab` is `true`.
    pub indent: u8,
    /// Indent using horizontal tab characters (`\t`) instead of spaces.
    pub tab: bool,
    /// Emit compact single-line output (equivalent to `-c` / `--compact-output`).
    pub compact: bool,
    /// Recursively sort object keys lexicographically by UTF-8 byte order (`-S`).
    pub sort_keys: bool,
    /// Escape all non-ASCII code points as `\uXXXX` / surrogate pairs (`-a`).
    pub ascii: bool,
    /// Emit top-level strings unescaped without surrounding quotes (`-r`).
    pub raw_output: bool,
    /// Suppress trailing newline after each top-level output value (`-j`, implies `raw_output`).
    pub join_output: bool,
    /// Terminate each top-level output with NUL (`\0`) and refuse strings containing NUL
    /// (`--raw-output0`, implies `raw_output`).
    pub nul_terminated: bool,
    /// Emit ANSI color escape sequences (`-C` / TTY auto).
    pub color: bool,
    /// Optional `$JQ_COLORS` colon-separated SGR override string.
    pub jq_colors: Option<String>,
    /// Permit `NaN` / `Infinity` in formats supporting non-finite floats (otherwise strict JSON
    /// maps or rejects them according to writer semantics).
    pub allow_non_finite: bool,
    /// Optional record framing override (`Newline` for NDJSON, `RecordSeparator` for RFC 7464).
    pub framing: Option<RecordFraming>,
    /// Explicit field delimiter override for delimited writers (`None` uses format default).
    pub delimiter: Option<u8>,
    /// Emit a header row for tabular delimited formats (default `true`).
    pub write_header: bool,
    /// Maximum buffered row-group byte budget for columnar binary writers (`64 MiB` default).
    pub max_row_group_bytes: usize,
    /// Policy governing semantic facts that the target format cannot natively represent.
    pub facts_policy: FactsPolicy,
    /// Encoding for binary byte payloads in text formats (default: [`BinaryFormat::Base64`]).
    pub binary_format: BinaryFormat,
    /// Surface format tags (`CborTag`, `YamlTag`, `MsgPackExt`) as JSON wrapper objects when
    /// serializing tagged documents (default: `false`).
    pub show_tags: bool,
}

impl Default for WriteOptions {
    #[inline]
    fn default() -> Self {
        Self {
            indent: 2,
            tab: false,
            compact: false,
            sort_keys: false,
            ascii: false,
            raw_output: false,
            join_output: false,
            nul_terminated: false,
            color: false,
            jq_colors: None,
            allow_non_finite: false,
            framing: None,
            delimiter: None,
            write_header: true,
            max_row_group_bytes: DEFAULT_MAX_ROW_GROUP_BYTES,
            facts_policy: FactsPolicy::Drop,
            binary_format: BinaryFormat::Base64,
            show_tags: false,
        }
    }
}

const DIGIT_PAIRS: &[u8; 200] = b"\
    0001020304050607080910111213141516171819\
    2021222324252627282930313233343536373839\
    4041424344454647484950515253545556575859\
    6061626364656667686970717273747576777879\
    8081828384858687888990919293949596979899";

#[inline(always)]
pub(super) fn put_pair(n: usize, dst: &mut [u8], pos: usize) {
    let idx = n * 2;
    dst[pos] = DIGIT_PAIRS[idx];
    dst[pos + 1] = DIGIT_PAIRS[idx + 1];
}

/// Writes `x` (`0..100_000_000`) as 8 zero-padded ASCII decimal digits using 4 fixed-point
/// multiplies (jeaiii algorithm, zero hardware divisions).
#[inline(always)]
fn put_8digits_jeaiii(x: u32, dst: &mut [u8], pos: usize) {
    const MASK48: u64 = (1u64 << 48) - 1;
    // ceil(2^48 / 10^6) = 281_474_977; max accumulated error across 4 pairs is 0.103 < 1.0.
    let mut t = u64::from(x) * 281_474_977;
    put_pair((t >> 48) as usize, dst, pos);
    t = (t & MASK48) * 100;
    put_pair((t >> 48) as usize, dst, pos + 2);
    t = (t & MASK48) * 100;
    put_pair((t >> 48) as usize, dst, pos + 4);
    t = (t & MASK48) * 100;
    put_pair((t >> 48) as usize, dst, pos + 6);
}

#[inline(always)]
fn put_u16_leading(x: u32, buf: &mut [u8], end: usize) -> usize {
    if x < 10 {
        buf[end - 1] = b'0' + (x as u8);
        end - 1
    } else if x < 100 {
        put_pair(x as usize, buf, end - 2);
        end - 2
    } else {
        // Exact for 0..=9999: 5243 / 2^19 = 0.01000022888.
        let hi = (x * 5243) >> 19;
        let lo = x - hi * 100;
        put_pair(lo as usize, buf, end - 2);
        if hi < 10 {
            buf[end - 3] = b'0' + (hi as u8);
            end - 3
        } else {
            put_pair(hi as usize, buf, end - 4);
            end - 4
        }
    }
}

#[inline(always)]
fn put_8digits_leading(x: u32, buf: &mut [u8], end: usize) -> usize {
    if x < 10_000 {
        return put_u16_leading(x, buf, end);
    }
    put_8digits_jeaiii(x, buf, end - 8);
    let mut s = end - 8;
    while buf[s] == b'0' {
        s += 1;
    }
    s
}

#[inline]
fn put_16digits(x: u64, buf: &mut [u8], pos: usize) {
    let hi = (x / 100_000_000) as u32;
    put_8digits_jeaiii(hi, buf, pos);
    put_8digits_jeaiii((x - u64::from(hi) * 100_000_000) as u32, buf, pos + 8);
}

#[inline(never)]
fn format_u64_buf(n: u64, buf: &mut [u8; 20]) -> &[u8] {
    let start = if n < 100_000_000 {
        put_8digits_leading(n as u32, buf, 20)
    } else if n < 10_000_000_000_000_000 {
        let hi = (n / 100_000_000) as u32;
        put_8digits_jeaiii((n - u64::from(hi) * 100_000_000) as u32, buf, 12);
        put_8digits_leading(hi, buf, 12)
    } else {
        let q2 = (n / 10_000_000_000_000_000) as u32;
        put_16digits(n - u64::from(q2) * 10_000_000_000_000_000, buf, 4);
        put_u16_leading(q2, buf, 4)
    };
    &buf[start..]
}

#[inline(never)]
fn format_u128_buf(n: u128, buf: &mut [u8; 40]) -> &[u8] {
    const P16: u128 = 10_000_000_000_000_000;
    if n <= u64::MAX as u128 {
        let mut b20 = [0u8; 20];
        let s = format_u64_buf(n as u64, &mut b20);
        let start = 40 - s.len();
        buf[start..].copy_from_slice(s);
        return &buf[start..];
    }
    let q1 = n / P16;
    put_16digits((n - q1 * P16) as u64, buf, 24);
    let start = if q1 < P16 {
        let mut b20 = [0u8; 20];
        let s = format_u64_buf(q1 as u64, &mut b20);
        let start = 24 - s.len();
        buf[start..24].copy_from_slice(s);
        start
    } else {
        let q2 = (q1 / P16) as u32;
        put_16digits((q1 - u128::from(q2) * P16) as u64, buf, 8);
        put_8digits_leading(q2, buf, 8)
    };
    &buf[start..]
}

pub(crate) trait AsciiSink {
    fn push_ascii(&mut self, b: u8);
    fn extend_ascii(&mut self, s: &[u8]);
    fn reserve_extra(&mut self, additional: usize);
    /// Appends `buf[..len]` (`len <= 32`) using a fixed-size copy when supported so LLVM emits
    /// inline SIMD stores instead of an external `memcpy` call.
    #[inline(always)]
    fn extend_short_32(&mut self, buf: &[u8; 32], len: usize) {
        self.extend_ascii(&buf[..len]);
    }
}

impl AsciiSink for Vec<u8> {
    #[inline(always)]
    fn push_ascii(&mut self, b: u8) {
        self.push(b);
    }
    #[inline(always)]
    fn extend_ascii(&mut self, s: &[u8]) {
        self.extend_from_slice(s);
    }
    #[inline(always)]
    fn reserve_extra(&mut self, additional: usize) {
        self.reserve(additional);
    }
    #[inline(always)]
    fn extend_short_32(&mut self, buf: &[u8; 32], len: usize) {
        let old = self.len();
        self.extend_from_slice(buf);
        self.truncate(old + len);
    }
}

impl AsciiSink for String {
    #[inline(always)]
    fn push_ascii(&mut self, b: u8) {
        self.push(b as char);
    }
    #[inline(always)]
    fn extend_ascii(&mut self, s: &[u8]) {
        if let Ok(st) = core::str::from_utf8(s) {
            self.push_str(st);
        }
    }
    #[inline(always)]
    fn reserve_extra(&mut self, additional: usize) {
        self.reserve(additional);
    }
}

/// Appends decimal ASCII representation of `n` without allocation or hardware divisions.
#[inline]
pub(crate) fn write_u64_bytes<S: AsciiSink>(n: u64, out: &mut S) {
    let mut buf = [0u8; 20];
    out.extend_ascii(format_u64_buf(n, &mut buf));
}

/// Appends decimal ASCII representation of `v` without allocation or hardware divisions.
#[inline]
pub(crate) fn write_i64_bytes<S: AsciiSink>(v: i64, out: &mut S) {
    if v < 0 {
        out.push_ascii(b'-');
    }
    write_u64_bytes(v.unsigned_abs(), out);
}

/// Appends decimal ASCII representation of `v` without allocation.
#[inline]
pub(crate) fn write_i128_bytes<S: AsciiSink>(v: i128, out: &mut S) {
    if v < 0 {
        out.push_ascii(b'-');
    }
    let mut buf = [0u8; 40];
    out.extend_ascii(format_u128_buf(v.unsigned_abs(), &mut buf));
}

struct StackFmtBuf<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> StackFmtBuf<N> {
    #[inline(always)]
    const fn new() -> Self {
        Self {
            buf: [0u8; N],
            len: 0,
        }
    }
    #[inline(always)]
    fn push(&mut self, b: u8) {
        self.buf[self.len] = b;
        self.len += 1;
    }
    #[inline(always)]
    fn ext(&mut self, s: &[u8]) {
        self.buf[self.len..self.len + s.len()].copy_from_slice(s);
        self.len += s.len();
    }
    #[inline(always)]
    fn zeros(&mut self, n: usize) {
        self.buf[self.len..self.len + n].fill(b'0');
        self.len += n;
    }
    #[inline(always)]
    fn as_slice(&self) -> &[u8] {
        &self.buf[..self.len]
    }
}

#[inline]
fn put_ymd_buf<const N: usize>(y: i64, m: u32, d: u32, out: &mut StackFmtBuf<N>) {
    if y < 0 {
        out.push(b'-');
    }
    let ya = y.unsigned_abs();
    if ya < 10_000 {
        let y32 = ya as u32;
        let hi = (y32 * 5243) >> 19;
        let p = out.len;
        put_pair(hi as usize, &mut out.buf, p);
        put_pair((y32 - hi * 100) as usize, &mut out.buf, p + 2);
        out.len += 4;
    } else {
        let mut b20 = [0u8; 20];
        out.ext(format_u64_buf(ya, &mut b20));
    }
    let mut md = [b'-', 0, 0, b'-', 0, 0];
    put_pair(m as usize, &mut md, 1);
    put_pair(d as usize, &mut md, 4);
    out.ext(&md);
}

#[inline(never)]
fn format_date32_buf(days: i32, out: &mut StackFmtBuf<32>) {
    let (y, m, d) = civil_from_days_i64(i64::from(days));
    put_ymd_buf(y, m, d, out);
}

/// Appends ISO-8601 `YYYY-MM-DD` for `Date32`.
#[inline]
pub(crate) fn write_date32_bytes<S: AsciiSink>(days: i32, out: &mut S) {
    let mut sb = StackFmtBuf::<32>::new();
    format_date32_buf(days, &mut sb);
    out.extend_ascii(sb.as_slice());
}

/// Formats a `Date32` day offset since `1970-01-01` as ISO-8601 `YYYY-MM-DD`.
#[allow(dead_code)]
pub(crate) fn format_date32(days: i32, out: &mut String) {
    write_date32_bytes(days, out);
}

/// Appends ISO-8601 `YYYY-MM-DD<sep>HH:MM:SS[.frac]` for UTC microseconds, stripping trailing zeros.
pub(crate) fn format_timestamp_us_sep(us: i64, sep: u8, out: &mut String) {
    let (days, rem_us) = (us.div_euclid(86_400_000_000), us.rem_euclid(86_400_000_000));
    let (secs, sub_us) = (rem_us / 1_000_000, rem_us % 1_000_000);
    let mut sb = StackFmtBuf::<48>::new();
    let (y, mo, d) = civil_from_days_i64(days);
    put_ymd_buf(y, mo, d, &mut sb);
    let mut hms = [sep, 0, 0, b':', 0, 0, b':', 0, 0];
    put_pair((secs / 3600) as usize, &mut hms, 1);
    put_pair(((secs % 3600) / 60) as usize, &mut hms, 4);
    put_pair((secs % 60) as usize, &mut hms, 7);
    sb.ext(&hms);
    if sub_us > 0 {
        sb.push(b'.');
        let mut d8 = [0u8; 8];
        put_8digits_jeaiii(sub_us as u32, &mut d8, 0);
        let mut end = 8usize;
        while end > 3 && d8[end - 1] == b'0' {
            end -= 1;
        }
        sb.ext(&d8[2..end]);
    }
    out.extend_ascii(sb.as_slice());
}

/// Appends ISO-8601 `YYYY-MM-DDTHH:MM:SS[.sub_ns:09]` for nanosecond epoch timestamps (zero `Z`).
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn format_timestamp_ns_fixed(ns: i128, out: &mut String) {
    let secs = ns.div_euclid(1_000_000_000);
    let sub_ns = ns.rem_euclid(1_000_000_000) as u32;
    let days_wide = secs.div_euclid(86_400);
    let days = i64::try_from(days_wide).unwrap_or(if days_wide < 0 { i64::MIN } else { i64::MAX });
    let sod = secs.rem_euclid(86_400) as u32;
    let mut sb = StackFmtBuf::<48>::new();
    let (y, mo, d) = civil_from_days_i64(days);
    put_ymd_buf(y, mo, d, &mut sb);
    let mut hms = [b'T', 0, 0, b':', 0, 0, b':', 0, 0];
    put_pair((sod / 3600) as usize, &mut hms, 1);
    put_pair(((sod % 3600) / 60) as usize, &mut hms, 4);
    put_pair((sod % 60) as usize, &mut hms, 7);
    sb.ext(&hms);
    if sub_ns > 0 {
        sb.push(b'.');
        let hi = sub_ns / 100_000_000;
        let mut d8 = [0u8; 8];
        put_8digits_jeaiii(sub_ns - hi * 100_000_000, &mut d8, 0);
        sb.push(b'0' + hi as u8);
        sb.ext(&d8);
    }
    out.extend_ascii(sb.as_slice());
}

#[inline(never)]
fn format_timestamp64_buf(ticks: i64, unit_code: u8, tz_id: u16, out: &mut StackFmtBuf<48>) {
    let (tps, width): (i128, usize) = match unit_code {
        0 => (1, 0),
        1 => (1_000, 3),
        2 => (1_000_000, 6),
        _ => (1_000_000_000, 9),
    };
    let t = i128::from(ticks);
    let (secs, frac) = (t.div_euclid(tps), t.rem_euclid(tps) as u32);
    let (days, sod) = (
        secs.div_euclid(86_400) as i64,
        secs.rem_euclid(86_400) as u32,
    );
    let (y, mo, d) = civil_from_days_i64(days);
    put_ymd_buf(y, mo, d, out);
    let mut hms = [b'T', 0, 0, b':', 0, 0, b':', 0, 0];
    put_pair((sod / 3600) as usize, &mut hms, 1);
    put_pair(((sod % 3600) / 60) as usize, &mut hms, 4);
    put_pair((sod % 60) as usize, &mut hms, 7);
    out.ext(&hms);
    if frac > 0 && width > 0 {
        out.push(b'.');
        let hi = frac / 100_000_000;
        let mut d8 = [0u8; 8];
        put_8digits_jeaiii(frac - hi * 100_000_000, &mut d8, 0);
        if width == 9 {
            out.push(b'0' + hi as u8);
            out.ext(&d8);
        } else {
            out.ext(&d8[8 - width..8]);
        }
    }
    if tz_id != 0 {
        out.push(b'Z');
    }
}

/// Appends ISO-8601 `YYYY-MM-DDTHH:MM:SS[.frac][Z]` for `Timestamp64` using unit code
/// (`0 = s, 1 = ms, 2 = us, 3 = ns`) without requiring columnar feature flags.
#[allow(dead_code)]
#[inline]
pub(crate) fn write_timestamp64_raw_bytes<S: AsciiSink>(
    ticks: i64,
    unit_code: u8,
    tz_id: u16,
    out: &mut S,
) {
    let mut sb = StackFmtBuf::<48>::new();
    format_timestamp64_buf(ticks, unit_code, tz_id, &mut sb);
    out.extend_ascii(sb.as_slice());
}

/// Appends ISO-8601 `YYYY-MM-DDTHH:MM:SS[.frac][Z]` for `Timestamp64`.
#[cfg(feature = "__columnar")]
#[inline]
pub(crate) fn write_timestamp64_bytes<S: AsciiSink>(
    ticks: i64,
    unit: TimeUnit,
    tz_id: u16,
    out: &mut S,
) {
    let code = match unit {
        TimeUnit::Second => 0,
        TimeUnit::Millisecond => 1,
        TimeUnit::Microsecond => 2,
        TimeUnit::Nanosecond => 3,
    };
    write_timestamp64_raw_bytes(ticks, code, tz_id, out);
}

/// Formats a `Timestamp64` tick count as ISO-8601 `YYYY-MM-DDTHH:MM:SS[.frac][Z]`.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn format_timestamp64(ticks: i64, unit: TimeUnit, tz_id: u16, out: &mut String) {
    write_timestamp64_bytes(ticks, unit, tz_id, out);
}

#[inline(never)]
fn format_decimal128_buf(value: i128, scale: i8, out: &mut StackFmtBuf<176>) {
    if value < 0 {
        out.push(b'-');
    }
    let mut d40 = [0u8; 40];
    let digits = format_u128_buf(value.unsigned_abs(), &mut d40);
    if scale == 0 || (value == 0 && scale < 0) {
        out.ext(digits);
    } else if scale > 0 {
        let sc = scale as usize;
        if digits.len() <= sc {
            out.ext(b"0.");
            out.zeros(sc - digits.len());
            out.ext(digits);
        } else {
            let (int_p, frac_p) = digits.split_at(digits.len() - sc);
            out.ext(int_p);
            out.push(b'.');
            out.ext(frac_p);
        }
    } else {
        out.ext(digits);
        out.zeros(usize::from(scale.unsigned_abs()));
    }
}

/// Appends a scaled `i128` decimal value without heap allocation.
#[inline]
pub(crate) fn write_decimal128_bytes<S: AsciiSink>(value: i128, scale: i8, out: &mut S) {
    let mut sb = StackFmtBuf::<176>::new();
    format_decimal128_buf(value, scale, &mut sb);
    out.extend_ascii(sb.as_slice());
}

/// Formats a scaled `i128` decimal value without floating-point precision loss.
#[doc(hidden)]
pub fn format_decimal128(value: i128, scale: i8, out: &mut String) {
    write_decimal128_bytes(value, scale, out);
}

/// Appends an IEEE-754 `f64` in canonical JSON/jq notation (zero heap alloc).
#[inline(always)]
pub(crate) fn write_f64_json_bytes<S: AsciiSink>(f: f64, out: &mut S) {
    super::dtoa::write_f64_json(f, out);
}

/// Appends a finite `f64` matching Rust's `Display` (`{f}`) directly into `out` (zero heap alloc).
#[inline]
pub(crate) fn write_f64_display_bytes(f: f64, out: &mut Vec<u8>) {
    super::dtoa::write_f64_display(f, out);
}

/// Appends an IEEE-754 `f32` in canonical JSON/jq notation, shortest for `f32` (zero heap alloc).
#[cfg_attr(not(feature = "fmt-json"), allow(dead_code))]
#[inline]
pub(crate) fn write_f32_json_bytes<S: AsciiSink>(f: f32, out: &mut S) {
    super::dtoa::write_f32_json(f, out);
}

/// Formats an IEEE-754 `f64` in canonical JSON/jq notation (`null` for non-finite values).
#[cfg(test)]
fn format_f64_json(f: f64, out: &mut String) {
    write_f64_json_bytes(f, out);
}

/// Encodes `input` bytes using lowercase hexadecimal into `out`.
#[allow(dead_code)]
pub(crate) fn encode_hex_lower_sink<S: AsciiSink>(input: &[u8], out: &mut S) {
    const H: &[u8; 16] = b"0123456789abcdef";
    out.reserve_extra(input.len().saturating_mul(2));
    for &b in input {
        out.push_ascii(H[(b >> 4) as usize]);
        out.push_ascii(H[(b & 0xF) as usize]);
    }
}

/// Encodes `input` bytes using lowercase hexadecimal into `out`.
#[allow(dead_code)]
pub(crate) fn encode_hex_lower(input: &[u8], out: &mut String) {
    encode_hex_lower_sink(input, out);
}

/// Encodes `input` bytes using standard RFC 4648 Base64 into any [`AsciiSink`].
#[allow(dead_code)]
pub(crate) fn encode_base64_std_sink<S: AsciiSink>(input: &[u8], out: &mut S) {
    const TBL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    out.reserve_extra(input.len().div_ceil(3).saturating_mul(4));
    let (chunks, rem) = input.as_chunks::<3>();
    for c in chunks {
        let n = (u32::from(c[0]) << 16) | (u32::from(c[1]) << 8) | u32::from(c[2]);
        for s in [18, 12, 6, 0] {
            out.push_ascii(TBL[((n >> s) & 63) as usize]);
        }
    }
    if !rem.is_empty() {
        let n = (u32::from(rem[0]) << 16) | (u32::from(*rem.get(1).unwrap_or(&0)) << 8);
        out.push_ascii(TBL[((n >> 18) & 63) as usize]);
        out.push_ascii(TBL[((n >> 12) & 63) as usize]);
        out.push_ascii(if rem.len() == 2 {
            TBL[((n >> 6) & 63) as usize]
        } else {
            b'='
        });
        out.push_ascii(b'=');
    }
}

/// Encodes `input` bytes using standard RFC 4648 Base64 into `out`.
#[allow(dead_code)]
pub(crate) fn encode_base64_std(input: &[u8], out: &mut String) {
    encode_base64_std_sink(input, out);
}

/// Shared HTML escaper (`&`, optionally `"` / `<`/`>` and U+00A0 -> `&nbsp;`).
#[allow(dead_code)]
pub(crate) fn escape_html(
    out: &mut impl ByteWrite,
    bytes: &[u8],
    escape_quote: bool,
    escape_angle: bool,
    escape_nbsp: bool,
) -> Result<(), IoError> {
    let mut i = 0;
    while i < bytes.len() {
        let stop = match (escape_quote, escape_angle) {
            (true, false) => memchr::memchr2(b'&', b'"', &bytes[i..]),
            (false, true) => memchr::memchr3(b'&', b'<', b'>', &bytes[i..]),
            (true, true) => {
                let a = memchr::memchr3(b'&', b'<', b'>', &bytes[i..]);
                let q = memchr::memchr(b'"', &bytes[i..i + a.unwrap_or(bytes.len() - i)]);
                q.or(a)
            }
            (false, false) => memchr::memchr(b'&', &bytes[i..]),
        }
        .map_or(bytes.len(), |o| i + o);
        let mut j = i;
        while escape_nbsp && j < stop {
            let Some(off) = memchr::memchr(0xC2, &bytes[j..stop]) else {
                break;
            };
            let pos = j + off;
            let is_nbsp = bytes.get(pos + 1) == Some(&0xA0);
            out.write_all(&bytes[j..pos + usize::from(!is_nbsp)])?;
            if is_nbsp {
                out.write_all(b"&nbsp;")?;
            }
            j = pos + 1 + usize::from(is_nbsp);
        }
        if j < stop {
            out.write_all(&bytes[j..stop])?;
        }
        i = stop;
        if i >= bytes.len() {
            break;
        }
        out.write_all(match bytes[i] {
            b'&' => b"&amp;",
            b'<' => b"&lt;",
            b'>' => b"&gt;",
            b'"' => b"&quot;",
            _ => unreachable!(),
        })?;
        i += 1;
    }
    Ok(())
}

/// Writes UTF-8 bytes `s` as a quoted string delimited by `quote` (`b'"'` or `b'\''`),
/// escaping control characters (`< 0x20`, `0x7F`), backslashes, and optionally non-ASCII
/// code points as `\uXXXX` / UTF-16 surrogate pairs when `ascii` is `true`.
#[allow(dead_code)]
pub(crate) fn write_quoted_escaped_str(s: &[u8], quote: u8, ascii: bool, out: &mut Vec<u8>) {
    write_quoted_escaped_str_sink(s, quote, ascii, out);
}

pub(crate) fn write_quoted_escaped_str_sink<S: AsciiSink>(
    s: &[u8],
    quote: u8,
    ascii: bool,
    out: &mut S,
) {
    out.push_ascii(quote);
    let mut i = crate::kern::write::find_json_escape_ascii(s, quote);
    if i == s.len() {
        out.extend_ascii(s);
        out.push_ascii(quote);
        return;
    }
    out.reserve_extra(s.len().saturating_add(4));
    let mut start = 0usize;
    while i < s.len() {
        let c = s[i];
        if c < 0x80 {
            if start < i {
                out.extend_ascii(&s[start..i]);
            }
            write_ctrl_escape(c, quote, out);
            i += 1;
            start = i;
            i += crate::kern::write::find_json_escape_ascii(&s[i..], quote);
        } else {
            if start < i {
                out.extend_ascii(&s[start..i]);
            }
            write_escaped_non_ascii_tail(&s[i..], quote, ascii, out);
            out.push_ascii(quote);
            return;
        }
    }
    if start < s.len() {
        out.extend_ascii(&s[start..]);
    }
    out.push_ascii(quote);
}

#[inline(never)]
fn write_escaped_non_ascii_tail<S: AsciiSink>(tail: &[u8], quote: u8, ascii: bool, out: &mut S) {
    let valid_utf8 = !ascii && crate::kern::utf8::validate_utf8(tail);
    let ascii_str = if ascii {
        core::str::from_utf8(tail).ok()
    } else {
        None
    };
    let find = |sl: &[u8]| {
        if valid_utf8 {
            crate::kern::write::find_json_escape_utf8(sl, quote)
        } else {
            crate::kern::write::find_json_escape_ascii(sl, quote)
        }
    };
    let (mut start, mut i) = (0usize, find(tail));
    while i < tail.len() {
        if start < i {
            out.extend_ascii(&tail[start..i]);
        }
        let c = tail[i];
        if c < 0x80 {
            write_ctrl_escape(c, quote, out);
            i += 1;
        } else if let Some(valid) = ascii_str {
            let ch = valid[i..].chars().next().unwrap_or('\u{FFFD}');
            for u in ch.encode_utf16(&mut [0u16; 2]) {
                write_hex4(*u, out);
            }
            i += ch.len_utf8();
        } else {
            write_hex4(u16::from(c), out);
            i += 1;
        }
        start = i;
        i += find(&tail[i..]);
    }
    if start < tail.len() {
        out.extend_ascii(&tail[start..]);
    }
}

/// Writes UTF-8 bytes `s` as a double-quoted RFC 8259 JSON string into `out`.
#[doc(hidden)]
#[inline]
pub fn write_json_escaped_str(s: &[u8], ascii: bool, out: &mut Vec<u8>) {
    write_quoted_escaped_str_sink(s, b'"', ascii, out);
}

#[allow(dead_code)]
#[inline]
pub(crate) fn write_json_escaped_str_sink<S: AsciiSink>(s: &[u8], ascii: bool, out: &mut S) {
    write_quoted_escaped_str_sink(s, b'"', ascii, out);
}

#[inline]
fn write_ctrl_escape<S: AsciiSink>(c: u8, quote: u8, out: &mut S) {
    match c {
        x if x == quote => out.extend_ascii(&[b'\\', quote]),
        b'\\' => out.extend_ascii(b"\\\\"),
        0x08 => out.extend_ascii(b"\\b"),
        0x0c => out.extend_ascii(b"\\f"),
        b'\n' => out.extend_ascii(b"\\n"),
        b'\r' => out.extend_ascii(b"\\r"),
        b'\t' => out.extend_ascii(b"\\t"),
        _ => write_hex4(u16::from(c), out),
    }
}

#[inline]
fn write_hex4<S: AsciiSink>(v: u16, out: &mut S) {
    const H: &[u8; 16] = b"0123456789abcdef";
    out.extend_ascii(&[
        b'\\',
        b'u',
        H[((v >> 12) & 0xF) as usize],
        H[((v >> 8) & 0xF) as usize],
        H[((v >> 4) & 0xF) as usize],
        H[(v & 0xF) as usize],
    ]);
}

#[allow(dead_code)]
pub(crate) const C_NULL: usize = 0;
#[allow(dead_code)]
pub(crate) const C_FALSE: usize = 1;
#[allow(dead_code)]
pub(crate) const C_TRUE: usize = 2;
#[allow(dead_code)]
pub(crate) const C_NUM: usize = 3;
#[allow(dead_code)]
pub(crate) const C_STR: usize = 4;
#[allow(dead_code)]
pub(crate) const C_ARR: usize = 5;
#[allow(dead_code)]
pub(crate) const C_OBJ: usize = 6;
#[allow(dead_code)]
pub(crate) const C_FIELD: usize = 7;

const JSON_FLUSH_THRESHOLD: usize = 16 * 1024;
#[allow(dead_code)]
const MAX_JSON_WRITE_DEPTH: usize = 10_000;

#[allow(dead_code)]
#[derive(Debug, Clone)]
pub(crate) struct ColorPalette([String; 8]);

#[allow(dead_code)]
impl ColorPalette {
    const DEFAULTS: [&'static str; 8] = [
        "1;30", "0;39", "0;39", "0;39", "0;32", "1;39", "1;39", "1;34",
    ];

    pub(crate) fn from_opt(spec: Option<&str>) -> Self {
        let mut slots = core::array::from_fn(|i| String::from(Self::DEFAULTS[i]));
        if let Some(s) = spec {
            for (i, part) in s.split(':').take(8).enumerate() {
                if !part.is_empty() {
                    slots[i] = String::from(part);
                }
            }
        }
        Self(slots)
    }
}

const NL_SPACES: [u8; 65] = {
    let mut b = [b' '; 65];
    b[0] = b'\n';
    b
};
const NL_TABS: [u8; 65] = {
    let mut b = [b'\t'; 65];
    b[0] = b'\n';
    b
};

/// Shared buffered [`ByteWrite`] sink eliminating duplicated flush/indent/buffer loops across
/// text, markup, and config writers.
#[allow(dead_code)]
pub(crate) struct BufferedWriteSink<'a> {
    out: &'a mut dyn ByteWrite,
    pub(crate) buf: Vec<u8>,
    pub(crate) written: u64,
    flush_threshold: usize,
    pub(crate) compact: bool,
    pub(crate) indent: u8,
    pub(crate) tab: bool,
}

#[allow(unused_macros)]
macro_rules! impl_buf_sink_deref {
    ($ty:ty, $lt:lifetime) => {
        impl<$lt> core::ops::Deref for $ty {
            type Target = $crate::model::write::BufferedWriteSink<$lt>;
            #[inline(always)]
            fn deref(&self) -> &Self::Target {
                &self.inner
            }
        }
        impl<$lt> core::ops::DerefMut for $ty {
            #[inline(always)]
            fn deref_mut(&mut self) -> &mut Self::Target {
                &mut self.inner
            }
        }
    };
}
#[allow(unused_imports)]
pub(crate) use impl_buf_sink_deref;

#[allow(dead_code)]
impl<'a> BufferedWriteSink<'a> {
    #[inline]
    pub(crate) fn new(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        cap: usize,
        flush_threshold: usize,
    ) -> Self {
        Self::with_buf(out, opts, Vec::with_capacity(cap), flush_threshold)
    }
    #[inline]
    pub(crate) fn with_buf(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        mut buf: Vec<u8>,
        flush_threshold: usize,
    ) -> Self {
        buf.clear();
        Self {
            out,
            buf,
            written: 0,
            flush_threshold,
            compact: opts.compact,
            indent: opts.indent,
            tab: opts.tab,
        }
    }
    #[inline]
    pub(crate) fn into_buf(self) -> Vec<u8> {
        self.buf
    }
    #[inline(always)]
    pub(crate) fn set_flush_threshold(&mut self, threshold: usize) -> usize {
        core::mem::replace(&mut self.flush_threshold, threshold)
    }
    #[inline(always)]
    pub(crate) fn flush_if_full(&mut self) -> Result<(), WriteError> {
        if self.buf.len() >= self.flush_threshold {
            self.flush()?;
        }
        Ok(())
    }
    #[inline]
    pub(crate) fn flush(&mut self) -> Result<(), WriteError> {
        if !self.buf.is_empty() {
            self.out.write_all(&self.buf)?;
            self.written += self.buf.len() as u64;
            self.buf.clear();
        }
        Ok(())
    }
    #[inline(always)]
    pub(crate) fn push_byte(&mut self, b: u8) -> Result<(), WriteError> {
        self.buf.push(b);
        self.flush_if_full()
    }
    #[inline(always)]
    pub(crate) fn push_bytes(&mut self, s: &[u8]) -> Result<(), WriteError> {
        self.buf.extend_from_slice(s);
        self.flush_if_full()
    }
    #[inline]
    pub(crate) fn push_wrapped(
        &mut self,
        pre: &[u8],
        body: &[u8],
        suf: &[u8],
    ) -> Result<(), WriteError> {
        self.buf.reserve(pre.len() + body.len() + suf.len());
        self.buf.extend_from_slice(pre);
        self.buf.extend_from_slice(body);
        self.buf.extend_from_slice(suf);
        self.flush_if_full()
    }
    #[inline]
    pub(crate) fn emit_buf(&mut self, f: impl FnOnce(&mut Vec<u8>)) -> Result<(), WriteError> {
        f(&mut self.buf);
        self.flush_if_full()
    }
    #[inline]
    pub(crate) fn push_pad(&mut self, nl: bool, cols: usize, tab: bool) {
        if cols <= 64 {
            let src = if tab { &NL_TABS } else { &NL_SPACES };
            self.buf.extend_from_slice(&src[usize::from(!nl)..=cols]);
        } else {
            if nl {
                self.buf.push(b'\n');
            }
            self.buf
                .resize(self.buf.len() + cols, if tab { b'\t' } else { b' ' });
        }
    }
    #[inline]
    pub(crate) fn push_indent_noflush(&mut self, depth: usize) {
        if !self.compact {
            let n = if self.tab {
                depth
            } else {
                depth.saturating_mul(usize::from(self.indent))
            };
            self.push_pad(true, n, self.tab);
        }
    }
    #[inline]
    pub(crate) fn push_indent(&mut self, depth: usize) -> Result<(), WriteError> {
        self.push_indent_noflush(depth);
        self.flush_if_full()
    }
    #[inline]
    pub(crate) fn indent_if(&mut self, cond: bool, depth: usize) -> Result<(), WriteError> {
        if cond {
            self.push_indent(depth)
        } else {
            Ok(())
        }
    }
}

#[allow(dead_code)]
#[inline]
pub(crate) fn validate_indent(opts: &WriteOptions) -> Result<(), WriteError> {
    if opts.indent > 7 {
        Err(WriteError::BadOption("indent must be between 0 and 7"))
    } else {
        Ok(())
    }
}

#[allow(dead_code)]
#[inline]
pub(crate) fn finish_report(
    out: &mut dyn ByteWrite,
    bytes_written: u64,
) -> Result<WriteReport, WriteError> {
    out.flush()?;
    Ok(WriteReport {
        bytes_written,
        dropped_facts: FactMask::NONE,
    })
}

#[allow(dead_code)]
#[inline]
pub(crate) fn check_facts_policy(
    policy: FactsPolicy,
    dropped: FactMask,
    msg: &'static str,
) -> Result<(), WriteError> {
    if policy == FactsPolicy::Refuse && !dropped.is_empty() {
        Err(WriteError::UnsupportedValue(msg))
    } else {
        Ok(())
    }
}

#[allow(dead_code)]
#[inline]
pub(crate) fn emit_writer_doc(
    out: &mut dyn ByteWrite,
    opts: &WriteOptions,
    total_bytes: &mut u64,
    cap: usize,
    flush_threshold: usize,
    body: impl FnOnce(&mut BufferedWriteSink<'_>) -> Result<FactMask, WriteError>,
) -> Result<WriteReport, WriteError> {
    let mut sink = BufferedWriteSink::new(out, opts, cap, flush_threshold);
    let dropped_facts = body(&mut sink)?;
    sink.flush()?;
    *total_bytes += sink.written;
    Ok(WriteReport {
        bytes_written: sink.written,
        dropped_facts,
    })
}

#[allow(dead_code)]
#[inline]
pub(crate) fn write_single_doc(
    mut writer: impl FormatWriter,
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    let report = writer.write_tree(tape, facts, out)?;
    let _ = writer.finish(out)?;
    Ok(report)
}

#[allow(dead_code)]
#[inline]
pub(crate) fn for_each_obj_pair<E>(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    mut f: impl FnMut(usize, usize) -> Result<(), E>,
) -> Result<(), E> {
    let nodes = tape.nodes();
    let end = obj_idx
        .saturating_add(nodes[obj_idx].n() as usize)
        .min(nodes.len());
    let mut ki = obj_idx + 1;
    while ki < end {
        let vi = tape.next_sibling(ki);
        if vi >= end {
            break;
        }
        f(ki, vi)?;
        ki = tape.next_sibling(vi);
    }
    Ok(())
}

#[allow(dead_code)]
pub(crate) fn collect_obj_pairs(tape: &TreeTape<'_>, obj_idx: usize) -> Vec<(usize, usize)> {
    let mut pairs = Vec::new();
    let _ = for_each_obj_pair::<core::convert::Infallible>(tape, obj_idx, |ki, vi| {
        pairs.push((ki, vi));
        Ok(())
    });
    pairs
}

#[allow(dead_code)]
pub(crate) fn collect_obj_pairs_sorted(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    sort_keys: bool,
    s1: &mut Vec<u8>,
    s2: &mut Vec<u8>,
) -> Vec<(usize, usize)> {
    let mut pairs = collect_obj_pairs(tape, obj_idx);
    if sort_keys {
        let nodes = tape.nodes();
        pairs.sort_unstable_by(|&(ka, _), &(kb, _)| {
            decode_tape_str_bytes(tape, nodes[ka], s1)
                .cmp(decode_tape_str_bytes(tape, nodes[kb], s2))
                .then_with(|| ka.cmp(&kb))
        });
    }
    pairs
}

#[cfg(any(feature = "fmt-xml", feature = "fmt-html"))]
#[allow(dead_code)]
pub(crate) fn for_each_ns_decl<'a>(
    tape: &'a TreeTape<'a>,
    facts: Option<&'a TreeFacts>,
    elem_idx: u32,
    fallback_tape: bool,
    mut f: impl FnMut(Option<&'a [u8]>, bool, &'a [u8]) -> Result<(), WriteError>,
) -> Result<(), WriteError> {
    if let Some(ns) = facts.map(TreeFacts::namespaces) {
        if let Some(sc_id) = ns.scope_at(elem_idx).filter(|&id| {
            ns.scopes()
                .get(id as usize)
                .is_some_and(|s| s.node == elem_idx)
        }) {
            for b in ns.scope_bindings(sc_id) {
                let uri = ns.uri_bytes(b.uri).unwrap_or(&[]);
                f(
                    ns.prefix_bytes(b.prefix),
                    b.prefix == PrefixId::DEFAULT,
                    uri,
                )?;
            }
            return Ok(());
        }
        if !fallback_tape {
            return Ok(());
        }
    }
    if let Some(ns) = tape.ns_scopes() {
        for b in ns.declared_bindings(elem_idx) {
            let uri = ns.uri_bytes(b.uri).unwrap_or(&[]);
            f(
                ns.prefix_bytes(b.prefix),
                b.prefix == PrefixId::DEFAULT,
                uri,
            )?;
        }
    }
    Ok(())
}

#[allow(dead_code)]
#[inline]
pub(crate) fn write_tape_num_bool(node: Node, allow_decimal: bool, buf: &mut Vec<u8>) -> bool {
    match node.kind() {
        Some(NodeKind::True) => buf.extend_from_slice(b"true"),
        Some(NodeKind::False) => buf.extend_from_slice(b"false"),
        Some(NodeKind::Int) => write_i64_bytes(node.lo() as i64, buf),
        Some(NodeKind::Uint) => write_u64_bytes(node.lo(), buf),
        Some(NodeKind::Decimal64) if allow_decimal => write_decimal128_bytes(
            i128::from(node.lo() as i64),
            ((node.n() >> 8) & 0xFF) as i8,
            buf,
        ),
        _ => return false,
    }
    true
}

#[allow(dead_code)]
#[inline]
pub(crate) fn write_tape_temporal(node: Node, preserve_tz: bool, buf: &mut Vec<u8>) -> bool {
    match node.kind() {
        Some(NodeKind::Date32) => write_date32_bytes(node.lo() as i32, buf),
        Some(NodeKind::Timestamp64) => write_timestamp64_raw_bytes(
            node.lo() as i64,
            ((node.n() >> 16) & 3) as u8,
            if preserve_tz { node.n() as u16 } else { 0 },
            buf,
        ),
        _ => return false,
    }
    true
}

/// Iteratively encodes any [`ScalarValue`] (including nested `Variant`) into an owned
/// [`TreeTape<'static>`] via [`ValueView`], unifying `FormatWriter::write_scalar` and batch cells.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn scalar_to_tape(
    root: &ScalarValue,
    ext: bool,
) -> Result<TreeTape<'static>, WriteError> {
    use crate::model::{DemandSink, NodeKind as NK, NodeRole as NR, SinkAction, TapeSink};
    enum F<'a> {
        L(&'a [ScalarValue], usize),
        S(&'a [(Box<str>, ScalarValue)], usize),
        VA(VariantArrayRef<'a>, usize),
        VO(VariantObjectRef<'a>, usize),
    }
    struct Enc<'a> {
        s: TapeSink<'static>,
        r: <TapeSink<'static> as DemandSink>::Regs,
        st: Vec<F<'a>>,
        ext: bool,
        num: Vec<u8>,
    }
    impl<'a> Enc<'a> {
        fn step(
            &mut self,
            res: (<TapeSink<'static> as DemandSink>::Regs, SinkAction),
        ) -> Result<(), WriteError> {
            self.r = res.0;
            (res.1 != SinkAction::Abort)
                .then_some(())
                .ok_or(WriteError::OutOfMemory)
        }
        fn key(&mut self, k: &[u8]) -> Result<(), WriteError> {
            let fl = u16::from(k.is_ascii()) * node_flags::PURE_ASCII;
            let r = self.s.on_scalar_bytes(self.r, k, NK::String, NR::Key, fl);
            self.step(r)
        }
        fn open(&mut self, k: NK, f: F<'a>) -> Result<(), WriteError> {
            self.st.push(f);
            let r = self.s.on_open(self.r, 0, k, NR::Value);
            self.step(r)
        }
        fn view(&mut self, v: ValueView<'a>) -> Result<bool, WriteError> {
            use ValueView as V;
            let (s, r) = (&mut self.s, self.r);
            let res = match v {
                V::Null | V::Absent => s.on_scalar(r, 0, 0, NK::Null, NR::Value, 0),
                V::Bool(b) => {
                    s.on_scalar(r, 0, 0, if b { NK::True } else { NK::False }, NR::Value, 0)
                }
                V::Int32(n) => s.on_typed_scalar(r, i64::from(n) as u64, 0, NK::Int, NR::Value, 0),
                V::Int64(n) => s.on_typed_scalar(r, n as u64, 0, NK::Int, NR::Value, 0),
                V::UInt64(n) => s.on_typed_scalar(r, n, 0, NK::Uint, NR::Value, 0),
                V::Float64(f) => s.on_typed_scalar(r, f.to_bits(), 0, NK::Float, NR::Value, 0),
                V::Int128(n) => {
                    self.num.clear();
                    write_i128_bytes(n.get(), &mut self.num);
                    s.on_scalar_bytes(r, &self.num, NK::Number, NR::Value, 0)
                }
                V::Utf8(b) => {
                    let fl = u16::from(b.is_ascii()) * node_flags::PURE_ASCII;
                    s.on_scalar_bytes(r, b, NK::String, NR::Value, fl)
                }
                V::Decimal128 { value, scale, .. } if self.ext => {
                    self.num.clear();
                    write_decimal128_bytes(value.get(), scale, &mut self.num);
                    s.on_scalar_bytes(r, &self.num, NK::Number, NR::Value, 0)
                }
                V::Date32(d) if self.ext => {
                    s.on_typed_scalar(r, i64::from(d) as u64, 0, NK::Date32, NR::Value, 0)
                }
                V::Timestamp64 { ticks, unit, tz_id } if self.ext => {
                    let u: u32 = match unit {
                        TimeUnit::Second => 0,
                        TimeUnit::Millisecond => 1,
                        TimeUnit::Microsecond => 2,
                        TimeUnit::Nanosecond => 3,
                    };
                    s.on_typed_scalar(
                        r,
                        ticks as u64,
                        (u << 16) | u32::from(tz_id),
                        NK::Timestamp64,
                        NR::Value,
                        0,
                    )
                }
                V::Binary(b) if self.ext => s.on_scalar_bytes(r, b, NK::Bytes, NR::Value, 0),
                V::Variant(raw) if self.ext => {
                    let vr = decode_variant_framed(raw)
                        .and_then(|(m, v)| VariantRef::decode(m, v))
                        .unwrap_or(VariantRef::Null);
                    return self.var(vr).map(|()| true);
                }
                V::List(_) | V::Struct(_) => return Ok(false),
                _ => {
                    return Err(WriteError::UnsupportedValue(
                        "unsupported scalar value for HTML writer",
                    ));
                }
            };
            self.step(res).map(|()| true)
        }
        fn var(&mut self, vr: VariantRef<'a>) -> Result<(), WriteError> {
            if let Some(v) = vr.as_value_view() {
                return self.view(v).map(|_| ());
            }
            match vr {
                VariantRef::Array(a) => self.open(NK::Array, F::VA(a, 0)),
                VariantRef::Object(o) => self.open(NK::Object, F::VO(o, 0)),
                _ => self.view(ValueView::Null).map(|_| ()),
            }
        }
        fn scalar(&mut self, val: &'a ScalarValue) -> Result<(), WriteError> {
            if self.view(val.as_view())? {
                return Ok(());
            }
            match val {
                ScalarValue::List(it) => self.open(NK::Array, F::L(it, 0)),
                ScalarValue::Struct(fs) => self.open(NK::Object, F::S(fs, 0)),
                _ => unreachable!(),
            }
        }
    }
    let mut s = TapeSink::new(b"");
    let r = s.init_regs();
    let mut enc = Enc {
        s,
        r,
        st: Vec::new(),
        ext,
        num: Vec::new(),
    };
    enc.scalar(root)?;
    while let Some(top) = enc.st.last_mut() {
        match top {
            F::L(it, n) if *n < it.len() => {
                let v = &it[*n];
                *n += 1;
                enc.scalar(v)?;
            }
            F::S(fs, n) if *n < fs.len() => {
                let (k, v) = &fs[*n];
                *n += 1;
                enc.key(k.as_bytes())?;
                enc.scalar(v)?;
            }
            F::VA(a, n) if *n < a.len() => {
                let e = a.get(*n).unwrap_or(VariantRef::Null);
                *n += 1;
                enc.var(e)?;
            }
            F::VO(o, n) if *n < o.len() => {
                let it = o.get_at(*n);
                *n += 1;
                if let Some((k, v)) = it {
                    enc.key(k)?;
                    enc.var(v)?;
                }
            }
            F::L(..) | F::VA(..) => {
                enc.st.pop();
                enc.r = enc.s.on_close(enc.r, 0, NK::Array).0;
            }
            F::S(..) | F::VO(..) => {
                enc.st.pop();
                enc.r = enc.s.on_close(enc.r, 0, NK::Object).0;
            }
        }
    }
    enc.s.finish_regs(enc.r);
    enc.s.finish(0).map_err(|_| WriteError::OutOfMemory)
}

#[cfg(feature = "fmt-config")]
#[allow(dead_code)]
pub(crate) fn collect_kv_entries<V>(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    sort_keys: bool,
    scratch: &mut Vec<u8>,
    mut fmt_val: impl FnMut(usize, &mut Vec<u8>) -> Result<V, WriteError>,
) -> Result<Vec<(String, usize, usize, V)>, WriteError> {
    let mut entries = Vec::new();
    for_each_obj_pair(tape, obj_idx, |ki, vi| -> Result<(), WriteError> {
        let k = crate::model::cst::helpers::decode_tape_str(tape, ki, scratch)?;
        let v = fmt_val(vi, scratch)?;
        entries.push((k, ki, vi, v));
        Ok(())
    })?;
    if sort_keys {
        crate::model::sort_by_cold(&mut entries, &mut |a, b| a.0.cmp(&b.0));
    }
    Ok(entries)
}

#[cfg(feature = "fmt-config")]
#[allow(dead_code)]
pub(crate) fn collect_tape_member_vals(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    sort_keys: bool,
    scratch: &mut Vec<u8>,
) -> Result<Vec<(String, usize)>, WriteError> {
    Ok(
        crate::model::cst::helpers::collect_tape_members(tape, obj_idx, sort_keys, scratch)?
            .into_iter()
            .map(|(k, _, vi)| (k, vi))
            .collect(),
    )
}

#[cfg(feature = "fmt-config")]
#[allow(dead_code)]
pub(crate) fn emit_flat_kv_doc(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    opts: &WriteOptions,
    spec: (FactMask, &[&[u8]], bool),
    sink: (&mut dyn ByteWrite, &mut u64),
    mut emit_key: impl FnMut(&str, &mut Vec<u8>) -> Result<(), WriteError>,
    mut fmt_str: impl FnMut(&str, Option<FactStyle>, &mut Vec<u8>),
) -> Result<WriteReport, WriteError> {
    let (out, total_bytes) = sink;
    let (keep_facts, comment_keep, inline_val_comment) = spec;
    if tape.nodes().first().and_then(|n| n.kind()) != Some(NodeKind::Object) {
        return Err(WriteError::UnsupportedValue("root must be an object"));
    }
    let dropped = present_facts(tape, facts) - keep_facts;
    check_facts_policy(
        opts.facts_policy,
        dropped,
        "format cannot represent dropped facts",
    )?;
    let mut scratch = Vec::new();
    let entries = collect_kv_entries(tape, 0, opts.sort_keys, &mut scratch, |vi, sc| {
        crate::model::cst::helpers::format_kv_tape_scalar(
            tape,
            facts,
            vi,
            true,
            false,
            sc,
            |s, st, o| fmt_str(s, st, o),
        )
    })?;
    let mut buf = Vec::new();
    let emit_c = |idx: usize, inline: bool, b: &mut Vec<u8>| {
        emit_comments_with(tape, facts, idx, b"# ", comment_keep, inline, |_| {}, b);
    };
    emit_c(0, false, &mut buf);
    for (k, ki, vi, v) in entries {
        emit_c(ki, false, &mut buf);
        if !inline_val_comment {
            emit_c(vi, false, &mut buf);
        }
        emit_key(&k, &mut buf)?;
        buf.push(b'=');
        buf.extend_from_slice(&v);
        if inline_val_comment {
            emit_c(vi, true, &mut buf);
        }
        buf.push(b'\n');
    }
    crate::model::cst::helpers::finish_buf_write(&buf, out, total_bytes, dropped)
}

#[allow(dead_code)]
pub(crate) struct JsonSink<'a> {
    inner: BufferedWriteSink<'a>,
    color: Option<&'a ColorPalette>,
    spaced: bool,
    pub(crate) sort_keys: bool,
    ascii: bool,
    allow_non_finite: bool,
    binary_format: BinaryFormat,
    pub(crate) show_tags: bool,
}

impl_buf_sink_deref!(JsonSink<'a>, 'a);

#[allow(dead_code)]
impl<'a> JsonSink<'a> {
    pub(crate) fn with_buffers(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        color: Option<&'a ColorPalette>,
        spaced: bool,
        mut buf: Vec<u8>,
        _tmp: String,
    ) -> Self {
        if !spaced && buf.capacity() < JSON_FLUSH_THRESHOLD {
            buf.reserve(JSON_FLUSH_THRESHOLD - buf.capacity());
        }
        let mut inner = BufferedWriteSink::with_buf(out, opts, buf, JSON_FLUSH_THRESHOLD);
        inner.compact = opts.compact || spaced;
        Self {
            inner,
            color,
            spaced,
            sort_keys: opts.sort_keys,
            ascii: opts.ascii,
            allow_non_finite: opts.allow_non_finite,
            binary_format: opts.binary_format,
            show_tags: opts.show_tags,
        }
    }

    #[inline]
    pub(crate) fn set_allow_non_finite(&mut self, allow: bool) {
        self.allow_non_finite = allow;
    }

    pub(crate) fn into_buffers(self) -> (Vec<u8>, String) {
        (self.inner.into_buf(), String::new())
    }

    pub(crate) fn new(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        color: Option<&'a ColorPalette>,
        spaced: bool,
    ) -> Self {
        Self::with_buffers(out, opts, color, spaced, Vec::new(), String::new())
    }

    pub(crate) fn compact_to(out: &'a mut dyn ByteWrite, spaced: bool) -> Self {
        Self::new(
            out,
            &WriteOptions {
                compact: true,
                ..WriteOptions::default()
            },
            None,
            spaced,
        )
    }

    pub(crate) fn compact_direct(out: &'a mut dyn ByteWrite) -> Self {
        let mut s = Self::compact_to(out, true);
        s.spaced = false;
        s
    }

    #[inline]
    pub(crate) fn flush_buf(&mut self) -> Result<(), WriteError> {
        self.inner.flush()
    }

    #[inline]
    pub(crate) fn push_record_end(&mut self, opts: &WriteOptions) -> Result<(), WriteError> {
        if opts.nul_terminated {
            self.push_byte(0)
        } else if !opts.join_output {
            self.push_byte(b'\n')
        } else {
            Ok(())
        }
    }

    #[inline]
    pub(crate) fn write_raw_str(
        &mut self,
        raw: &[u8],
        opts: &WriteOptions,
    ) -> Result<(), WriteError> {
        if opts.nul_terminated && raw.contains(&0) {
            return Err(WriteError::UnsupportedValue(
                "cannot write string containing NUL byte with --raw-output0",
            ));
        }
        self.push_bytes(raw)
    }

    #[inline]
    pub(crate) fn write_framed_record(
        &mut self,
        record_sep: bool,
        opts: &WriteOptions,
        body: impl FnOnce(&mut Self) -> Result<(), WriteError>,
    ) -> Result<(), WriteError> {
        if record_sep || opts.framing == Some(RecordFraming::RecordSeparator) {
            self.push_byte(0x1E)?;
        }
        body(self)?;
        self.push_record_end(opts)?;
        self.flush_buf()
    }

    fn emit_in_color(
        &mut self,
        slot: usize,
        f: impl FnOnce(&mut Vec<u8>),
    ) -> Result<(), WriteError> {
        if let Some(pal) = self.color {
            self.inner.buf.extend_from_slice(b"\x1b[");
            self.inner.buf.extend_from_slice(pal.0[slot].as_bytes());
            self.inner.buf.push(b'm');
            f(&mut self.inner.buf);
            self.inner.buf.extend_from_slice(b"\x1b[0m");
        } else {
            f(&mut self.inner.buf);
        }
        self.inner.flush_if_full()
    }

    #[inline]
    pub(crate) fn push_colored(&mut self, slot: usize, s: &[u8]) -> Result<(), WriteError> {
        self.emit_in_color(slot, |buf| buf.extend_from_slice(s))
    }

    #[inline]
    pub(crate) fn push_json_str(&mut self, s: &[u8], slot: usize) -> Result<(), WriteError> {
        let ascii = self.ascii;
        self.emit_in_color(slot, |buf| write_json_escaped_str(s, ascii, buf))
    }

    #[inline]
    pub(crate) fn push_i64(&mut self, v: i64) -> Result<(), WriteError> {
        self.emit_in_color(C_NUM, |buf| write_i64_bytes(v, buf))
    }

    #[inline]
    pub(crate) fn push_u64(&mut self, v: u64) -> Result<(), WriteError> {
        self.emit_in_color(C_NUM, |buf| write_u64_bytes(v, buf))
    }

    #[inline]
    pub(crate) fn push_i128(&mut self, v: i128) -> Result<(), WriteError> {
        self.emit_in_color(C_NUM, |buf| write_i128_bytes(v, buf))
    }

    #[inline]
    pub(crate) fn push_decimal128(&mut self, value: i128, scale: i8) -> Result<(), WriteError> {
        self.emit_in_color(C_NUM, |buf| write_decimal128_bytes(value, scale, buf))
    }

    #[inline]
    fn emit_quoted_str(&mut self, f: impl FnOnce(&mut Vec<u8>)) -> Result<(), WriteError> {
        self.emit_in_color(C_STR, |buf| {
            buf.push(b'"');
            f(buf);
            buf.push(b'"');
        })
    }

    #[inline]
    pub(crate) fn push_date32(&mut self, days: i32) -> Result<(), WriteError> {
        self.emit_quoted_str(|buf| write_date32_bytes(days, buf))
    }

    #[cfg(feature = "__columnar")]
    #[inline]
    pub(crate) fn push_timestamp64(
        &mut self,
        ticks: i64,
        unit: TimeUnit,
        tz_id: u16,
    ) -> Result<(), WriteError> {
        self.emit_quoted_str(|buf| write_timestamp64_bytes(ticks, unit, tz_id, buf))
    }

    #[inline]
    pub(crate) fn push_f64(&mut self, f: f64) -> Result<(), WriteError> {
        if !f.is_finite() {
            if self.allow_non_finite {
                return self.push_colored(
                    C_NUM,
                    if f.is_nan() {
                        b"NaN"
                    } else if f.is_sign_negative() {
                        b"-Infinity"
                    } else {
                        b"Infinity"
                    },
                );
            }
            return self.push_colored(C_NULL, b"null");
        }
        self.emit_in_color(C_NUM, |buf| write_f64_json_bytes(f, buf))
    }

    #[inline]
    pub(crate) fn push_binary(&mut self, raw: &[u8]) -> Result<(), WriteError> {
        let fmt = self.binary_format;
        self.emit_quoted_str(|buf| match fmt {
            BinaryFormat::Base64 => encode_base64_std_sink(raw, buf),
            BinaryFormat::Hex => encode_hex_lower_sink(raw, buf),
        })
    }

    #[inline]
    pub(crate) fn push_f64_display(&mut self, f: f64) -> Result<(), WriteError> {
        self.emit_in_color(C_NUM, |buf| write_f64_display_bytes(f, buf))
    }

    #[inline]
    pub(crate) fn colon(&self) -> &'static [u8] {
        if self.compact && !self.spaced {
            b":"
        } else {
            b": "
        }
    }

    #[inline]
    pub(crate) fn comma(&self) -> &'static [u8] {
        if self.spaced { b", " } else { b"," }
    }
}

/// Emits all `FactKind::Comment` facts attached to `idx` as indented line comments (`inline = false`)
/// or trailing inline comments (`inline = true`). Returns `true` if at least one line was written.
#[cfg(any(feature = "fmt-config", feature = "fmt-protobuf"))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn emit_comments_with(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    idx: usize,
    prefix: &[u8],
    keep_prefixes: &[&[u8]],
    inline: bool,
    mut push_indent: impl FnMut(&mut Vec<u8>),
    out: &mut Vec<u8>,
) -> bool {
    let (Some(f), Ok(ni)) = (facts, u32::try_from(idx)) else {
        return false;
    };
    let (src, mut wrote) = (tape.src(), false);
    for e in f.facts_for(ni) {
        if let crate::model::facts::FactKind::Comment(sp) = e.kind
            && let Some(raw) = f.resolve_span(sp, src)
            && !raw.is_empty()
        {
            for (li, line) in raw.split(|&b| b == b'\n').enumerate() {
                let line = line.strip_suffix(b"\r").unwrap_or(line);
                if inline {
                    if !wrote {
                        out.push(b' ');
                    } else {
                        out.push(b'\n');
                        push_indent(out);
                    }
                } else {
                    push_indent(out);
                }
                if li > 0 || !keep_prefixes.iter().any(|p| line.starts_with(p)) {
                    out.extend_from_slice(prefix);
                }
                for &b in line {
                    out.push(if (b < 0x20 && b != b'\t') || b == 0x7F {
                        b' '
                    } else {
                        b
                    });
                }
                if !inline {
                    out.push(b'\n');
                }
                wrote = true;
            }
        }
    }
    wrote
}

#[cfg(any(feature = "fmt-binary", feature = "fmt-yaml"))]
#[allow(clippy::type_complexity)]
pub(crate) fn collect_markup_children<'a>(
    tape: &'a TreeTape<'a>,
    idx: usize,
    is_doc: bool,
    collect_attrs: bool,
    fallback_tag: Option<&'a [u8]>,
    scratch: &mut Vec<u8>,
) -> (
    Vec<(String, &'a [u8])>,
    Vec<(&'a [u8], Vec<usize>)>,
    Vec<u8>,
    bool,
) {
    let nodes = tape.nodes();
    let end = idx
        .saturating_add(nodes.get(idx).map_or(0, |n| n.n() as usize))
        .min(nodes.len());
    let (mut attrs, mut children, mut text, mut has_comment) = (
        Vec::<(String, &'a [u8])>::new(),
        crate::model::TagGroups::<&'a [u8]>::new(),
        Vec::<u8>::new(),
        false,
    );
    let mut cur = idx + if is_doc { 1 } else { 2 };
    let collect_attrs = collect_attrs && !is_doc;
    while cur < end {
        let n = nodes[cur];
        match n.kind() {
            Some(NodeKind::String) if n.role() == Some(NodeRole::Key) => {
                if collect_attrs && cur + 1 < end && nodes[cur + 1].kind() == Some(NodeKind::Attr) {
                    let k = alloc::format!("@{}", tape.decode_string_lossy(n, scratch));
                    attrs.push((k, tape.raw_bytes(nodes[cur + 1]).unwrap_or(&[])));
                }
                cur += 2;
            }
            Some(NodeKind::Element) => {
                if let Some(tag) = nodes
                    .get(cur + 1)
                    .and_then(|tn| tape.raw_bytes(*tn))
                    .or(fallback_tag)
                {
                    children.push(tag, cur);
                }
                cur = tape.next_sibling(cur);
            }
            Some(NodeKind::Text) if !n.is_ws_only() => {
                if let Some(raw) = tape.raw_bytes(n) {
                    text.extend_from_slice(raw);
                }
                cur += 1;
            }
            Some(NodeKind::Comment) => {
                has_comment = true;
                cur += 1;
            }
            _ => cur = tape.next_sibling(cur),
        }
    }
    (attrs, children.into_vec(), text, has_comment)
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn emit_checked_str(
    b: &[u8],
    slot: usize,
    strict: bool,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    if strict && core::str::from_utf8(b).is_err() {
        return Err(WriteError::BadOption("syntax"));
    }
    sink.push_json_str(b, slot)
}

#[allow(dead_code)]
#[inline]
pub(crate) fn decode_tape_str_bytes<'a>(
    tape: &'a TreeTape<'_>,
    node: Node,
    buf: &'a mut Vec<u8>,
) -> &'a [u8] {
    if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
        tape.raw_bytes(node).unwrap_or(&[])
    } else {
        buf.clear();
        let _ = tape.decode_string(node, buf);
        buf.as_slice()
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn emit_tape_str(
    tape: &TreeTape<'_>,
    node: crate::model::Node,
    slot: usize,
    strict: bool,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if strict {
        scratch.clear();
        if !matches!(tape.decode_string(node, scratch), Some(Ok(()))) {
            return Err(WriteError::BadOption("syntax"));
        }
        emit_checked_str(scratch, slot, true, sink)
    } else {
        sink.push_json_str(decode_tape_str_bytes(tape, node, scratch), slot)
    }
}

/// Comment emission callback used by extended JSON writers (JSONC/JSON5) inside
/// [`write_tape_json_with_facts`].
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
pub(crate) type CommentEmitFn =
    fn(&TreeTape<'_>, &TreeFacts, usize, usize, &mut JsonSink<'_>, bool) -> Result<(), WriteError>;

/// Canonical [`TreeTape`] (JSON, YAML, XML) to JSON serializer shared by
/// `JsonWriter` (`strict = false`) and CST JSON export (`strict = true`).
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
enum TapeAct<'a> {
    Val(usize, usize),
    RawVal(usize, usize),
    Elem(usize, usize),
    DocMulti(usize, usize),
    Arr(usize, usize, usize, bool),
    Obj(usize, usize, usize, bool),
    ObjKey(usize, usize, usize, bool),
    Key(Cow<'a, [u8]>, usize, bool),
    Str(Cow<'a, [u8]>),
    Open(usize, &'static [u8]),
    Sep(usize, usize),
    Close(usize, &'static [u8], usize),
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[inline]
fn tape_key_bytes<'a>(tape: &'a TreeTape<'_>, kn: Node, buf: &'a mut Vec<u8>) -> &'a [u8] {
    match kn.kind() {
        Some(NodeKind::Null) => b"null",
        Some(NodeKind::True) => b"true",
        Some(NodeKind::False) => b"false",
        Some(NodeKind::Float) => {
            let f = f64::from_bits(kn.lo());
            if f.is_nan() {
                b"NaN"
            } else if f.is_infinite() {
                if f.is_sign_negative() {
                    b"-Infinity"
                } else {
                    b"Infinity"
                }
            } else {
                buf.clear();
                write_f64_json_bytes(f, buf);
                buf.as_slice()
            }
        }
        Some(NodeKind::Int | NodeKind::Uint | NodeKind::Decimal64) => {
            buf.clear();
            write_tape_num_bool(kn, true, buf);
            buf.as_slice()
        }
        Some(NodeKind::Date32 | NodeKind::Timestamp64) => {
            buf.clear();
            write_tape_temporal(kn, true, buf);
            buf.as_slice()
        }
        _ => decode_tape_str_bytes(tape, kn, buf),
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[inline]
fn tape_keys_eq(
    tape: &TreeTape<'_>,
    a: crate::model::Node,
    b: crate::model::Node,
    s1: &mut Vec<u8>,
    s2: &mut Vec<u8>,
) -> bool {
    if a.kind() == Some(NodeKind::String)
        && b.kind() == Some(NodeKind::String)
        && ((a.flags() | b.flags()) & node_flags::NEEDS_DECODE) == 0
    {
        tape.raw_bytes(a) == tape.raw_bytes(b)
    } else {
        tape_key_bytes(tape, a, s1) == tape_key_bytes(tape, b, s2)
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn emit_strict_key(
    tape: &TreeTape<'_>,
    kn: crate::model::Node,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    match kn.kind() {
        Some(NodeKind::String) => {
            scratch.clear();
            if !matches!(tape.decode_string(kn, scratch), Some(Ok(()))) {
                return Err(WriteError::BadOption("syntax"));
            }
            emit_checked_str(scratch, C_FIELD, true, sink)
        }
        Some(NodeKind::Number) => {
            let b = tape.raw_bytes(kn).ok_or(WriteError::BadOption("target"))?;
            emit_checked_str(b, C_FIELD, true, sink)
        }
        Some(NodeKind::True) => emit_checked_str(b"true", C_FIELD, true, sink),
        Some(NodeKind::False) => emit_checked_str(b"false", C_FIELD, true, sink),
        Some(NodeKind::Null) => emit_checked_str(b"null", C_FIELD, true, sink),
        _ => Err(WriteError::UnsupportedValue("unspellable key")),
    }
}

/// Reusable generation-stamped open-addressed table for O(K) object duplicate-key detection.
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
struct KeyDedupTable {
    slots: Vec<(u32, u32)>,
    epoch: u32,
    seed: u64,
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
impl KeyDedupTable {
    #[inline]
    fn new() -> Self {
        Self {
            slots: Vec::new(),
            epoch: 0,
            seed: crate::model::columnar::hash::DEFAULT_HASH_SEED ^ 0x5752_4954,
        }
    }

    #[inline]
    fn reset(&mut self, min_entries: usize) {
        let need = min_entries.max(16).saturating_mul(2).next_power_of_two();
        if self.slots.len() < need {
            self.slots.clear();
            self.slots.resize(need, (0, 0));
            self.epoch = 1;
        } else {
            self.epoch = self.epoch.wrapping_add(1);
            if self.epoch == 0 {
                self.slots.fill((0, 0));
                self.epoch = 1;
            }
        }
    }

    #[inline]
    fn hash_key(&self, tape: &TreeTape<'_>, kn: crate::model::Node, s: &mut Vec<u8>) -> u64 {
        crate::model::columnar::hash::hash_bytes(tape_key_bytes(tape, kn, s), self.seed)
    }

    #[inline]
    fn insert_unchecked(&mut self, h: u64, val: u32) {
        let mask = self.slots.len() - 1;
        let mut slot = (h as usize) & mask;
        while self.slots[slot].0 == self.epoch {
            slot = (slot + 1) & mask;
        }
        self.slots[slot] = (self.epoch, val);
    }

    /// Probes for `kn`; inserts `new_val` if absent and returns `None`, else returns `Some(existing)`.
    #[inline]
    fn probe_or_insert(
        &mut self,
        tape: &TreeTape<'_>,
        kn: crate::model::Node,
        new_val: u32,
        key_for_slot: impl Fn(u32) -> usize,
        s1: &mut Vec<u8>,
        s2: &mut Vec<u8>,
    ) -> Option<u32> {
        let h = self.hash_key(tape, kn, s1);
        let mask = self.slots.len() - 1;
        let mut slot = (h as usize) & mask;
        let nodes = tape.nodes();
        loop {
            let (g, existing) = self.slots[slot];
            if g != self.epoch {
                self.slots[slot] = (self.epoch, new_val);
                return None;
            }
            if tape_keys_eq(tape, nodes[key_for_slot(existing)], kn, s1, s2) {
                return Some(existing);
            }
            slot = (slot + 1) & mask;
        }
    }

    /// Returns `true` if object `idx..end` has no duplicate keys (O(K), zero heap alloc for `<= 8`
    /// keys and O(1) epoch reset for wide objects).
    fn is_unique_object(
        &mut self,
        tape: &TreeTape<'_>,
        idx: usize,
        end: usize,
        s1: &mut Vec<u8>,
        s2: &mut Vec<u8>,
    ) -> bool {
        let nodes = tape.nodes();
        let (mut ki, mut small, mut n_small) = (idx + 1, [(0u64, 0usize); 8], 0usize);
        while ki < end && n_small < 8 {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                return true;
            }
            let next_ki = tape.next_sibling(vi);
            if n_small == 0 && next_ki >= end {
                return true;
            }
            let kn = nodes[ki];
            let h = self.hash_key(tape, kn, s1);
            if small[..n_small]
                .iter()
                .any(|&(ph, pki)| ph == h && tape_keys_eq(tape, nodes[pki], kn, s1, s2))
            {
                return false;
            }
            small[n_small] = (h, ki);
            n_small += 1;
            ki = next_ki;
        }
        if ki >= end {
            return true;
        }
        let hint = tape.container_len(idx as u32).unwrap_or(0) as usize;
        self.reset(hint.max(16));
        for &(h, pki) in &small[..n_small] {
            self.insert_unchecked(h, pki as u32);
        }
        let mut inserted = n_small;
        while ki < end {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            if inserted * 2 >= self.slots.len() {
                self.reset(inserted * 2);
                let mut rki = idx + 1;
                while rki < ki {
                    let rvi = tape.next_sibling(rki);
                    let rh = self.hash_key(tape, nodes[rki], s1);
                    self.insert_unchecked(rh, rki as u32);
                    rki = tape.next_sibling(rvi);
                }
            }
            if self
                .probe_or_insert(tape, nodes[ki], ki as u32, |v| v as usize, s1, s2)
                .is_some()
            {
                return false;
            }
            inserted += 1;
            ki = tape.next_sibling(vi);
        }
        true
    }

    /// Collects deduplicated `(key_idx, val_idx)` pairs in first-key order (last value wins) in O(K).
    fn collect_dedup_pairs(
        &mut self,
        tape: &TreeTape<'_>,
        idx: usize,
        end: usize,
        s1: &mut Vec<u8>,
        s2: &mut Vec<u8>,
    ) -> Vec<(usize, usize)> {
        let nodes = tape.nodes();
        let hint = tape.container_len(idx as u32).unwrap_or(0) as usize;
        let mut pairs: Vec<(usize, usize)> = Vec::with_capacity(hint.min(1024));
        self.reset(hint.max(16));
        let mut ki = idx + 1;
        while ki < end {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            if pairs.len() * 2 >= self.slots.len() {
                self.reset(pairs.len() * 2);
                for (pos, &(pki, _)) in pairs.iter().enumerate() {
                    let rh = self.hash_key(tape, nodes[pki], s1);
                    self.insert_unchecked(rh, pos as u32);
                }
            }
            let new_pos = pairs.len() as u32;
            match self.probe_or_insert(tape, nodes[ki], new_pos, |p| pairs[p as usize].0, s1, s2) {
                Some(pos) => pairs[pos as usize].1 = vi,
                None => pairs.push((ki, vi)),
            }
            ki = tape.next_sibling(vi);
        }
        pairs
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[inline]
fn emit_tape_scalar(
    tape: &TreeTape<'_>,
    idx: usize,
    strict: bool,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
) -> Result<bool, WriteError> {
    let Some(&node) = tape.nodes().get(idx) else {
        if strict {
            return Err(WriteError::BadOption("target"));
        }
        sink.push_colored(C_NULL, b"null")?;
        return Ok(true);
    };
    match node.kind() {
        Some(NodeKind::Null) => sink.push_colored(C_NULL, b"null")?,
        Some(NodeKind::False) => sink.push_colored(C_FALSE, b"false")?,
        Some(NodeKind::True) => sink.push_colored(C_TRUE, b"true")?,
        Some(NodeKind::Number) => match tape.raw_bytes(node) {
            Some(b) => sink.push_colored(C_NUM, b)?,
            None if strict => return Err(WriteError::BadOption("target")),
            None => sink.push_colored(C_NUM, b"0")?,
        },
        Some(NodeKind::Float) => {
            let f = f64::from_bits(node.lo());
            if strict {
                if !f.is_finite() {
                    return Err(WriteError::UnsupportedValue("non-finite float"));
                }
                sink.push_f64_display(f)?;
            } else {
                sink.push_f64(f)?;
            }
        }
        Some(NodeKind::String) => emit_tape_str(tape, node, C_STR, strict, sink, scratch)?,
        Some(NodeKind::Array | NodeKind::Object) => return Ok(false),
        Some(NodeKind::Document | NodeKind::Element) if !strict => return Ok(false),
        Some(NodeKind::Int) if !strict => sink.push_i64(node.lo() as i64)?,
        Some(NodeKind::Uint) if !strict => sink.push_u64(node.lo())?,
        Some(NodeKind::Date32) if !strict => sink.push_date32(node.lo() as i32)?,
        Some(NodeKind::Timestamp64) if !strict => {
            sink.emit_quoted_str(|buf| {
                write_tape_temporal(node, true, buf);
            })?;
        }
        Some(NodeKind::Decimal64) if !strict => {
            sink.push_decimal128(i128::from(node.lo() as i64), ((node.n() >> 8) & 0xFF) as i8)?
        }
        Some(NodeKind::Bytes) if !strict => {
            sink.push_binary(tape.raw_bytes(node).unwrap_or(&[]))?;
        }
        Some(NodeKind::Text | NodeKind::Attr) if !strict => {
            sink.push_json_str(decode_tape_str_bytes(tape, node, scratch), C_STR)?;
        }
        _ if strict => return Err(WriteError::UnsupportedValue("unspellable node")),
        _ => sink.push_colored(C_NULL, b"null")?,
    }
    Ok(true)
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn push_act_list<'a>(stack: &mut Vec<TapeAct<'a>>, items: Vec<TapeAct<'a>>, depth: usize) {
    if items.len() == 1 {
        return stack.extend(items);
    }
    stack.push(TapeAct::Close(C_ARR, b"]", depth));
    for (i, act) in items.into_iter().enumerate().rev() {
        stack.push(act);
        stack.push(TapeAct::Sep(
            if i == 0 { usize::MAX } else { C_ARR },
            depth + 1,
        ));
    }
    stack.push(TapeAct::Open(C_ARR, b"["));
}

/// Streams the JSON representation of the [`TreeTape`] subtree rooted at `root_idx` directly
/// to `out` honoring `opts` (indentation, key sorting, color, ASCII, raw/join/NUL framing)
/// without cloning into an intermediate `ScalarValue`.
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[doc(hidden)]
pub fn write_tape_json_at(
    tape: &TreeTape<'_>,
    root_idx: usize,
    opts: &WriteOptions,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    validate_indent(opts)?;
    let pal = opts
        .color
        .then(|| ColorPalette::from_opt(opts.jq_colors.as_deref()));
    let mut sink = JsonSink::new(out, opts, pal.as_ref(), false);
    let mut scratch = Vec::new();
    let raw_out = opts.raw_output || opts.join_output || opts.nul_terminated;
    sink.write_framed_record(false, opts, |sink| {
        if raw_out
            && let Some(&node) = tape.nodes().get(root_idx)
            && node.kind() == Some(NodeKind::String)
        {
            sink.write_raw_str(decode_tape_str_bytes(tape, node, &mut scratch), opts)
        } else {
            write_tape_json_at_inner(tape, root_idx, sink, &mut scratch, false, None, None)
        }
    })?;
    Ok(WriteReport {
        bytes_written: sink.written,
        dropped_facts: FactMask::NONE,
    })
}

/// Canonical iterative [`TreeTape`] (JSON, YAML, XML) to JSON serializer shared by
/// `JsonWriter` (`strict = false`) and CST JSON export (`strict = true`).
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[allow(dead_code)]
pub(crate) fn write_tape_json(
    tape: &TreeTape<'_>,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
    strict: bool,
) -> Result<(), WriteError> {
    write_tape_json_at_inner(tape, 0, sink, scratch, strict, None, None)
}

/// [`TreeTape`] to JSON serializer with optional [`TreeFacts`] for JSONC/JSON5 comments and
/// `show_tags` tag wrapping, falling straight through to the zero-allocation recursive fast path
/// when no comments, tags, or key sorting are active.
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[allow(dead_code)]
pub(crate) fn write_tape_json_with_facts(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    comment_fn: Option<CommentEmitFn>,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    write_tape_json_at_inner(tape, 0, sink, scratch, false, facts, comment_fn)
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn write_tape_json_fast_rec(
    tape: &TreeTape<'_>,
    idx: usize,
    depth: usize,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
    scratch2: &mut Vec<u8>,
    dedup: &mut KeyDedupTable,
) -> Result<(), WriteError> {
    if emit_tape_scalar(tape, idx, false, sink, scratch)? {
        return Ok(());
    }
    let nodes = tape.nodes();
    let node = nodes[idx];
    if depth >= 16 {
        return write_tape_json_iter(
            tape, idx, depth, sink, scratch, scratch2, dedup, false, None, None,
        );
    }
    match node.kind() {
        Some(NodeKind::Array) => {
            let end = idx.saturating_add(node.n() as usize).min(nodes.len());
            let mut cur = idx + 1;
            if cur >= end {
                return sink.push_colored(C_ARR, b"[]");
            }
            sink.push_colored(C_ARR, b"[")?;
            let mut first = true;
            while cur < end {
                if !first {
                    sink.push_colored(C_ARR, sink.comma())?;
                }
                first = false;
                sink.push_indent(depth + 1)?;
                write_tape_json_fast_rec(tape, cur, depth + 1, sink, scratch, scratch2, dedup)?;
                cur = tape.next_sibling(cur);
            }
            sink.push_indent(depth)?;
            sink.push_colored(C_ARR, b"]")
        }
        Some(NodeKind::Object) => {
            let end = idx.saturating_add(node.n() as usize).min(nodes.len());
            let mut ki = idx + 1;
            if ki >= end {
                return sink.push_colored(C_OBJ, b"{}");
            }
            if !dedup.is_unique_object(tape, idx, end, scratch, scratch2) {
                return write_tape_json_iter(
                    tape, idx, depth, sink, scratch, scratch2, dedup, false, None, None,
                );
            }
            sink.push_colored(C_OBJ, b"{")?;
            let mut first = true;
            while ki < end {
                let vi = tape.next_sibling(ki);
                if vi >= end {
                    break;
                }
                if !first {
                    sink.push_colored(C_OBJ, sink.comma())?;
                }
                first = false;
                sink.push_indent(depth + 1)?;
                sink.push_json_str(tape_key_bytes(tape, nodes[ki], scratch), C_FIELD)?;
                sink.push_colored(C_OBJ, sink.colon())?;
                write_tape_json_fast_rec(tape, vi, depth + 1, sink, scratch, scratch2, dedup)?;
                ki = tape.next_sibling(vi);
            }
            sink.push_indent(depth)?;
            sink.push_colored(C_OBJ, b"}")
        }
        _ => write_tape_json_iter(
            tape, idx, depth, sink, scratch, scratch2, dedup, false, None, None,
        ),
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
fn write_tape_json_at_inner(
    tape: &TreeTape<'_>,
    root_idx: usize,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
    strict: bool,
    facts: Option<&TreeFacts>,
    comment_fn: Option<CommentEmitFn>,
) -> Result<(), WriteError> {
    let nodes = tape.nodes();
    if nodes.get(root_idx).is_none() {
        return if strict {
            Ok(())
        } else {
            sink.push_colored(C_NULL, b"null")
        };
    }
    let mut dedup = KeyDedupTable::new();
    let mut scratch2: Vec<u8> = Vec::new();
    let needs_facts = facts.is_some() && (comment_fn.is_some() || sink.show_tags);
    if !strict && !sink.sort_keys && !needs_facts {
        return write_tape_json_fast_rec(
            tape,
            root_idx,
            0,
            sink,
            scratch,
            &mut scratch2,
            &mut dedup,
        );
    }
    write_tape_json_iter(
        tape,
        root_idx,
        0,
        sink,
        scratch,
        &mut scratch2,
        &mut dedup,
        strict,
        facts,
        comment_fn,
    )
}

#[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
#[allow(clippy::too_many_arguments)]
fn write_tape_json_iter(
    tape: &TreeTape<'_>,
    root_idx: usize,
    start_depth: usize,
    sink: &mut JsonSink<'_>,
    scratch: &mut Vec<u8>,
    scratch2: &mut Vec<u8>,
    dedup: &mut KeyDedupTable,
    strict: bool,
    facts: Option<&TreeFacts>,
    comment_fn: Option<CommentEmitFn>,
) -> Result<(), WriteError> {
    let nodes = tape.nodes();
    let Some(&root) = nodes.get(root_idx) else {
        return if strict {
            Ok(())
        } else {
            sink.push_colored(C_NULL, b"null")
        };
    };
    if let (Some(f), Some(cf)) = (facts, comment_fn) {
        cf(tape, f, root_idx, start_depth, sink, false)?;
    }
    let mut stack: Vec<TapeAct<'_>> = Vec::with_capacity(32);
    if strict && matches!(root.kind(), Some(NodeKind::Document | NodeKind::Element)) {
        if root.kind() == Some(NodeKind::Document) {
            match tape.doc_element_roots(root_idx) {
                DocElemRoots::Empty => return Err(WriteError::BadOption("target")),
                DocElemRoots::Single(root_elem) => {
                    let name = nodes
                        .get(root_elem + 1)
                        .and_then(|n| tape.raw_bytes(*n))
                        .ok_or(WriteError::BadOption("target"))?;
                    sink.push_colored(C_OBJ, b"{")?;
                    stack.extend([
                        TapeAct::Close(C_OBJ, b"}", start_depth),
                        TapeAct::Elem(root_elem, start_depth + 1),
                        TapeAct::Key(Cow::Borrowed(name), start_depth + 1, true),
                    ]);
                }
                DocElemRoots::Multi => stack.push(TapeAct::DocMulti(root_idx, start_depth)),
            }
        } else {
            let name = nodes
                .get(root_idx + 1)
                .and_then(|n| tape.raw_bytes(*n))
                .ok_or(WriteError::BadOption("target"))?;
            sink.push_colored(C_OBJ, b"{")?;
            stack.extend([
                TapeAct::Close(C_OBJ, b"}", start_depth),
                TapeAct::Elem(root_idx, start_depth + 1),
                TapeAct::Key(Cow::Borrowed(name), start_depth + 1, true),
            ]);
        }
    } else {
        stack.push(TapeAct::Val(root_idx, start_depth));
    }

    let emit_tags_wrap = |idx: usize,
                          depth: usize,
                          sink: &mut JsonSink<'_>,
                          stack: &mut Vec<TapeAct<'_>>|
     -> Result<bool, WriteError> {
        let Some(f) = facts.filter(|_| !strict && sink.show_tags) else {
            return Ok(false);
        };
        use crate::model::facts::FactKind as FK;
        let (colon, comma, mut d) = (sink.colon(), sink.comma(), depth);
        for e in f.facts_for(idx as u32) {
            let (tag_key, yaml_raw) = match e.kind {
                FK::CborTag(_) => (b"$tag".as_slice(), None),
                FK::MsgPackExt { .. } => (b"$ext".as_slice(), None),
                FK::YamlTag(sp) => {
                    let Some(raw) = f.resolve_span(sp, tape.src()) else {
                        continue;
                    };
                    (b"$tag".as_slice(), Some(raw))
                }
                _ => continue,
            };
            sink.push_colored(C_OBJ, b"{")?;
            sink.push_indent(d + 1)?;
            sink.push_json_str(tag_key, C_FIELD)?;
            sink.push_colored(C_OBJ, colon)?;
            match (e.kind, yaml_raw) {
                (_, Some(raw)) => sink.push_json_str(raw, C_STR)?,
                (FK::CborTag(t), _) => sink.push_u64(t)?,
                (FK::MsgPackExt { ext_type, .. }, _) => sink.push_i64(i64::from(ext_type))?,
                _ => {}
            }
            sink.push_colored(C_OBJ, comma)?;
            sink.push_indent(d + 1)?;
            sink.push_json_str(b"$value", C_FIELD)?;
            sink.push_colored(C_OBJ, colon)?;
            d += 1;
        }
        if d == depth {
            return Ok(false);
        }
        for level in depth..d {
            stack.push(TapeAct::Close(C_OBJ, b"}", level));
        }
        stack.push(TapeAct::RawVal(idx, d));
        Ok(true)
    };

    while let Some(act) = stack.pop() {
        match act {
            TapeAct::Open(slot, lit) => sink.push_colored(slot, lit)?,
            TapeAct::Sep(slot, depth) => {
                if slot != usize::MAX {
                    sink.push_colored(slot, sink.comma())?;
                }
                sink.push_indent(depth)?;
            }
            TapeAct::Close(slot, lit, depth) => {
                sink.push_indent(depth)?;
                sink.push_colored(slot, lit)?;
            }
            TapeAct::Str(b) => emit_checked_str(&b, C_STR, strict, sink)?,
            TapeAct::Key(bytes, depth, first) => {
                if !first {
                    sink.push_colored(C_OBJ, sink.comma())?;
                }
                sink.push_indent(depth)?;
                emit_checked_str(&bytes, C_FIELD, strict, sink)?;
                sink.push_colored(C_OBJ, sink.colon())?;
            }
            TapeAct::ObjKey(ki, vi, depth, first) => {
                if !first {
                    sink.push_colored(C_OBJ, sink.comma())?;
                }
                if let (Some(f), Some(cf)) = (facts, comment_fn) {
                    cf(tape, f, ki, depth, sink, true)?;
                    if vi != ki {
                        cf(tape, f, vi, depth, sink, true)?;
                    }
                }
                sink.push_indent(depth)?;
                sink.push_json_str(tape_key_bytes(tape, nodes[ki], scratch), C_FIELD)?;
                sink.push_colored(C_OBJ, sink.colon())?;
            }
            TapeAct::Obj(mut ki, end, depth, mut first) => loop {
                let vi = if ki >= end {
                    end
                } else if strict {
                    ki + 1
                } else {
                    tape.next_sibling(ki)
                };
                if vi >= end {
                    sink.push_indent(depth - 1)?;
                    sink.push_colored(C_OBJ, b"}")?;
                    break;
                }
                if !first {
                    sink.push_colored(C_OBJ, sink.comma())?;
                }
                first = false;
                if let (Some(f), Some(cf)) = (facts, comment_fn) {
                    cf(tape, f, ki, depth, sink, true)?;
                    if vi != ki {
                        cf(tape, f, vi, depth, sink, true)?;
                    }
                }
                sink.push_indent(depth)?;
                if strict {
                    emit_strict_key(tape, nodes[ki], sink, scratch)?;
                } else {
                    sink.push_json_str(tape_key_bytes(tape, nodes[ki], scratch), C_FIELD)?;
                }
                sink.push_colored(C_OBJ, sink.colon())?;
                let next_ki = tape.next_sibling(vi);
                if (sink.show_tags && facts.is_some())
                    || !emit_tape_scalar(tape, vi, strict, sink, scratch)?
                {
                    stack.push(TapeAct::Obj(next_ki, end, depth, false));
                    stack.push(TapeAct::Val(vi, depth));
                    break;
                }
                ki = next_ki;
            },
            TapeAct::Arr(mut cur, end, depth, mut first) => {
                while cur < end {
                    if !first {
                        sink.push_colored(C_ARR, sink.comma())?;
                    }
                    first = false;
                    if let (Some(f), Some(cf)) = (facts, comment_fn) {
                        cf(tape, f, cur, depth, sink, true)?;
                    }
                    sink.push_indent(depth)?;
                    if (sink.show_tags && facts.is_some())
                        || !emit_tape_scalar(tape, cur, strict, sink, scratch)?
                    {
                        stack.push(TapeAct::Arr(tape.next_sibling(cur), end, depth, false));
                        stack.push(TapeAct::Val(cur, depth));
                        break;
                    }
                    cur += 1;
                }
                if cur >= end {
                    sink.push_indent(depth - 1)?;
                    sink.push_colored(C_ARR, b"]")?;
                }
            }
            TapeAct::Val(idx, depth) => {
                if !strict && depth > MAX_JSON_WRITE_DEPTH {
                    return Err(WriteError::UnsupportedValue(
                        "JSON nesting depth limit exceeded",
                    ));
                }
                if emit_tags_wrap(idx, depth, sink, &mut stack)? {
                    continue;
                }
                stack.push(TapeAct::RawVal(idx, depth));
            }
            TapeAct::RawVal(idx, depth) => {
                if !strict && depth > MAX_JSON_WRITE_DEPTH {
                    return Err(WriteError::UnsupportedValue(
                        "JSON nesting depth limit exceeded",
                    ));
                }
                if emit_tape_scalar(tape, idx, strict, sink, scratch)? {
                    continue;
                }
                let node = nodes[idx];
                match node.kind() {
                    Some(NodeKind::Array) => {
                        let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                        if idx + 1 >= end {
                            sink.push_colored(C_ARR, b"[]")?;
                        } else {
                            if !strict && depth + 1 > MAX_JSON_WRITE_DEPTH {
                                return Err(WriteError::UnsupportedValue(
                                    "JSON nesting depth limit exceeded",
                                ));
                            }
                            sink.push_colored(C_ARR, b"[")?;
                            stack.push(TapeAct::Arr(idx + 1, end, depth + 1, true));
                        }
                    }
                    Some(NodeKind::Object) => {
                        let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                        if idx + 1 >= end {
                            sink.push_colored(C_OBJ, b"{}")?;
                        } else if strict {
                            if idx + 2 > end {
                                sink.push_colored(C_OBJ, b"{}")?;
                            } else {
                                sink.push_colored(C_OBJ, b"{")?;
                                stack.push(TapeAct::Obj(idx + 1, end, depth + 1, true));
                            }
                        } else if !sink.sort_keys
                            && dedup.is_unique_object(tape, idx, end, scratch, scratch2)
                        {
                            if tape.next_sibling(idx + 1) >= end {
                                sink.push_colored(C_OBJ, b"{}")?;
                            } else {
                                if depth + 1 > MAX_JSON_WRITE_DEPTH {
                                    return Err(WriteError::UnsupportedValue(
                                        "JSON nesting depth limit exceeded",
                                    ));
                                }
                                sink.push_colored(C_OBJ, b"{")?;
                                stack.push(TapeAct::Obj(idx + 1, end, depth + 1, true));
                            }
                        } else {
                            let mut pairs =
                                dedup.collect_dedup_pairs(tape, idx, end, scratch, scratch2);
                            if pairs.is_empty() {
                                sink.push_colored(C_OBJ, b"{}")?;
                            } else {
                                if sink.sort_keys {
                                    pairs.sort_by(|&(ka, _), &(kb, _)| {
                                        tape_key_bytes(tape, nodes[ka], scratch)
                                            .cmp(tape_key_bytes(tape, nodes[kb], scratch2))
                                    });
                                }
                                sink.push_colored(C_OBJ, b"{")?;
                                stack.push(TapeAct::Close(C_OBJ, b"}", depth));
                                for (i, (ki, vi)) in pairs.into_iter().enumerate().rev() {
                                    stack.push(TapeAct::Val(vi, depth + 1));
                                    stack.push(TapeAct::ObjKey(ki, vi, depth + 1, i == 0));
                                }
                            }
                        }
                    }
                    Some(NodeKind::Document) if !strict => match tape.doc_element_roots(idx) {
                        DocElemRoots::Empty => sink.push_colored(C_NULL, b"null")?,
                        DocElemRoots::Single(el) => stack.push(TapeAct::Elem(el, depth)),
                        DocElemRoots::Multi => stack.push(TapeAct::DocMulti(idx, depth)),
                    },
                    Some(NodeKind::Element) if !strict => stack.push(TapeAct::Elem(idx, depth)),
                    _ => unreachable!(),
                }
            }
            act @ (TapeAct::Elem(..) | TapeAct::DocMulti(..)) => {
                let (idx, depth, is_doc) = match act {
                    TapeAct::Elem(idx, depth) => (idx, depth, false),
                    TapeAct::DocMulti(idx, depth) => (idx, depth, true),
                    _ => unreachable!(),
                };
                if !strict && depth > MAX_JSON_WRITE_DEPTH {
                    return Err(WriteError::UnsupportedValue(
                        "JSON nesting depth limit exceeded",
                    ));
                }
                let end = idx
                    .saturating_add(
                        nodes.get(idx).ok_or(WriteError::BadOption("target"))?.n() as usize
                    )
                    .min(nodes.len());
                let (mut attrs, mut children, mut text_runs) = (
                    Vec::<(String, &[u8])>::new(),
                    crate::model::TagGroups::<&[u8]>::new(),
                    Vec::<Vec<u8>>::new(),
                );
                let (mut text_at, mut in_text, mut cur) =
                    (None, false, idx + if is_doc { 1 } else { 2 });
                while cur < end {
                    let n = nodes[cur];
                    match n.kind() {
                        Some(NodeKind::String) if n.role() == Some(NodeRole::Key) => {
                            if !is_doc
                                && !strict
                                && cur + 1 < end
                                && nodes[cur + 1].kind() == Some(NodeKind::Attr)
                            {
                                let k = alloc::format!("@{}", tape.decode_string_lossy(n, scratch));
                                attrs.push((k, tape.raw_bytes(nodes[cur + 1]).unwrap_or(&[])));
                            }
                            cur += 2;
                        }
                        Some(NodeKind::Element) => {
                            in_text = false;
                            let tag = nodes
                                .get(cur + 1)
                                .and_then(|tn| tape.raw_bytes(*tn))
                                .ok_or(WriteError::BadOption("target"))?;
                            children.push(tag, cur);
                            cur = tape.next_sibling(cur);
                        }
                        Some(NodeKind::Text) if (!is_doc && strict) || !n.is_ws_only() => {
                            if !in_text {
                                if text_runs.is_empty() {
                                    text_at = Some(children.len());
                                }
                                text_runs.push(Vec::new());
                                in_text = true;
                            }
                            text_runs.last_mut().unwrap().extend_from_slice(
                                tape.raw_bytes(n).ok_or(WriteError::BadOption("target"))?,
                            );
                            cur += 1;
                        }
                        _ => cur = tape.next_sibling(cur),
                    }
                }
                let mut children = children.into_vec();
                if attrs.is_empty() && children.is_empty() {
                    if strict {
                        match text_runs.first() {
                            Some(first) => emit_checked_str(first, C_STR, true, sink)?,
                            None => sink.push_colored(C_NULL, b"null")?,
                        }
                    } else {
                        let text: Vec<u8> = text_runs.into_iter().flatten().collect();
                        sink.push_json_str(&text, C_STR)?;
                    }
                    continue;
                }
                if !strict {
                    if sink.sort_keys {
                        children.sort_by(|a, b| a.0.cmp(b.0));
                    }
                    let joined: Vec<u8> = text_runs.into_iter().flatten().collect();
                    (text_runs, text_at) = if joined.is_empty() {
                        (Vec::new(), None)
                    } else {
                        (alloc::vec![joined], Some(0))
                    };
                }
                sink.push_colored(C_OBJ, b"{")?;
                stack.push(TapeAct::Close(C_OBJ, b"}", depth));
                let mut rem = attrs.len() + usize::from(text_at.is_some()) + children.len();
                for ci in (0..=children.len()).rev() {
                    if text_at == Some(ci) {
                        rem -= 1;
                        let runs = core::mem::take(&mut text_runs);
                        push_act_list(
                            &mut stack,
                            runs.into_iter()
                                .map(|r| TapeAct::Str(Cow::Owned(r)))
                                .collect(),
                            depth + 1,
                        );
                        stack.push(TapeAct::Key(Cow::Borrowed(b"#text"), depth + 1, rem == 0));
                    }
                    if ci > 0 {
                        rem -= 1;
                        let (tag, list) = children.pop().unwrap();
                        let cd = if list.len() == 1 {
                            depth + 1
                        } else {
                            depth + 2
                        };
                        push_act_list(
                            &mut stack,
                            list.into_iter().map(|i| TapeAct::Elem(i, cd)).collect(),
                            depth + 1,
                        );
                        stack.push(TapeAct::Key(Cow::Borrowed(tag), depth + 1, rem == 0));
                    }
                }
                for (k, v) in attrs.into_iter().rev() {
                    rem -= 1;
                    stack.push(TapeAct::Str(Cow::Borrowed(v)));
                    stack.push(TapeAct::Key(
                        Cow::Owned(k.into_bytes()),
                        depth + 1,
                        rem == 0,
                    ));
                }
            }
        }
    }
    Ok(())
}

#[cfg(feature = "__columnar")]
enum VariantObjIter<'a> {
    Raw(VariantObjectRef<'a>),
    Sorted(Vec<(&'a [u8], VariantRef<'a>)>),
}

#[cfg(feature = "__columnar")]
impl<'a> VariantObjIter<'a> {
    #[inline]
    fn len(&self) -> usize {
        match self {
            Self::Raw(o) => o.len(),
            Self::Sorted(v) => v.len(),
        }
    }
    #[inline]
    fn get_at(&self, i: usize) -> Option<(&'a [u8], VariantRef<'a>)> {
        match self {
            Self::Raw(o) => o.get_at(i),
            Self::Sorted(v) => v.get(i).copied(),
        }
    }
}

#[cfg(feature = "__columnar")]
enum VariantFrame<'a> {
    Array {
        arr: VariantArrayRef<'a>,
        idx: usize,
        depth: usize,
    },
    Object {
        iter: VariantObjIter<'a>,
        idx: usize,
        depth: usize,
        first: bool,
    },
}

/// Shared scalar JSON emitter over borrowed [`ValueView`], unifying `VariantRef`,
/// `ColumnVector` row, and `ScalarValue` scalar serialization without duplicating formatting logic.
/// Returns `Ok(false)` for container/variant values requiring recursive/iterative traversal.
#[cfg(feature = "__columnar")]
#[inline(never)]
fn emit_value_view_scalar(
    view: ValueView<'_>,
    sink: &mut JsonSink<'_>,
) -> Result<bool, WriteError> {
    match view {
        ValueView::Null | ValueView::Absent => sink.push_colored(C_NULL, b"null")?,
        ValueView::Bool(false) => sink.push_colored(C_FALSE, b"false")?,
        ValueView::Bool(true) => sink.push_colored(C_TRUE, b"true")?,
        ValueView::Int32(v) => sink.push_i64(i64::from(v))?,
        ValueView::Int64(v) => sink.push_i64(v)?,
        ValueView::UInt64(v) => sink.push_u64(v)?,
        ValueView::Int128(v) => sink.push_i128(v.get())?,
        ValueView::Decimal128 { value, scale, .. } => sink.push_decimal128(value.get(), scale)?,
        ValueView::Date32(d) => sink.push_date32(d)?,
        ValueView::Timestamp64 { ticks, unit, tz_id } => {
            sink.push_timestamp64(ticks, unit, tz_id)?
        }
        ValueView::Float64(f) => sink.push_f64(f)?,
        ValueView::Utf8(b) => sink.push_json_str(b, C_STR)?,
        ValueView::Binary(b) => sink.push_binary(b)?,
        ValueView::BigInt { .. }
        | ValueView::Variant(_)
        | ValueView::List(_)
        | ValueView::Struct(_) => return Ok(false),
    }
    Ok(true)
}

#[cfg(feature = "__columnar")]
#[inline]
fn emit_variant_scalar(vref: VariantRef<'_>, sink: &mut JsonSink<'_>) -> Result<bool, WriteError> {
    if let Some(view) = vref.as_value_view() {
        return emit_value_view_scalar(view, sink);
    }
    match vref {
        VariantRef::Array(arr) if arr.is_empty() => sink.push_colored(C_ARR, b"[]")?,
        VariantRef::Object(obj) if obj.is_empty() => sink.push_colored(C_OBJ, b"{}")?,
        VariantRef::Array(_) | VariantRef::Object(_) => return Ok(false),
        _ => unreachable!(),
    }
    Ok(true)
}

#[cfg(feature = "__columnar")]
fn open_variant_frame<'a>(
    vref: VariantRef<'a>,
    depth: usize,
    sink: &mut JsonSink<'_>,
    stack: &mut Vec<VariantFrame<'a>>,
) -> Result<(), WriteError> {
    match vref {
        VariantRef::Array(arr) => {
            sink.push_colored(C_ARR, b"[")?;
            stack.push(VariantFrame::Array { arr, idx: 0, depth });
        }
        VariantRef::Object(obj) => {
            sink.push_colored(C_OBJ, b"{")?;
            let iter = if sink.sort_keys {
                let mut pairs: Vec<(&'a [u8], VariantRef<'a>)> =
                    (0..obj.len()).filter_map(|i| obj.get_at(i)).collect();
                pairs.sort_by(|a, b| a.0.cmp(b.0));
                VariantObjIter::Sorted(pairs)
            } else {
                VariantObjIter::Raw(obj)
            };
            stack.push(VariantFrame::Object {
                iter,
                idx: 0,
                depth,
                first: true,
            });
        }
        _ => unreachable!(),
    }
    Ok(())
}

/// Writes a Parquet VARIANT v1 [`VariantRef`] iteratively as JSON into `sink` using an explicit
/// heap work stack (zero OS-stack recursion) without allocating intermediate [`ScalarValue`]s.
#[cfg(feature = "__columnar")]
pub(crate) fn write_variant_ref_json(
    vref: VariantRef<'_>,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    if depth > MAX_JSON_WRITE_DEPTH {
        return Err(WriteError::UnsupportedValue(
            "JSON nesting depth limit exceeded",
        ));
    }
    if emit_variant_scalar(vref, sink)? {
        return Ok(());
    }
    let mut stack: Vec<VariantFrame<'_>> = Vec::with_capacity(16);
    open_variant_frame(vref, depth, sink, &mut stack)?;
    let colon = sink.colon();
    while let Some(frame) = stack.last_mut() {
        let mut child: Option<(VariantRef<'_>, usize)> = None;
        let mut close: Option<(usize, &'static [u8], Option<usize>)> = None;
        match frame {
            VariantFrame::Array { arr, idx, depth } => {
                while *idx < arr.len() {
                    let i = *idx;
                    *idx += 1;
                    if i > 0 {
                        sink.push_colored(C_ARR, sink.comma())?;
                    }
                    sink.push_indent(*depth + 1)?;
                    match arr.get(i) {
                        Some(elem) => {
                            let cd = *depth + 1;
                            if cd > MAX_JSON_WRITE_DEPTH {
                                return Err(WriteError::UnsupportedValue(
                                    "JSON nesting depth limit exceeded",
                                ));
                            }
                            if !emit_variant_scalar(elem, sink)? {
                                child = Some((elem, cd));
                                break;
                            }
                        }
                        None => sink.push_colored(C_NULL, b"null")?,
                    }
                }
                if child.is_none() {
                    close = Some((C_ARR, b"]", Some(*depth)));
                }
            }
            VariantFrame::Object {
                iter,
                idx,
                depth,
                first,
            } => {
                let len = iter.len();
                while *idx < len {
                    let i = *idx;
                    *idx += 1;
                    let Some((k, v)) = iter.get_at(i) else {
                        continue;
                    };
                    if !*first {
                        sink.push_colored(C_OBJ, sink.comma())?;
                    }
                    *first = false;
                    sink.push_indent(*depth + 1)?;
                    sink.push_json_str(k, C_FIELD)?;
                    sink.push_colored(C_OBJ, colon)?;
                    let cd = *depth + 1;
                    if cd > MAX_JSON_WRITE_DEPTH {
                        return Err(WriteError::UnsupportedValue(
                            "JSON nesting depth limit exceeded",
                        ));
                    }
                    if !emit_variant_scalar(v, sink)? {
                        child = Some((v, cd));
                        break;
                    }
                }
                if child.is_none() {
                    close = Some((C_OBJ, b"}", (!*first).then_some(*depth)));
                }
            }
        }
        if let Some((cv, cd)) = child {
            open_variant_frame(cv, cd, sink, &mut stack)?;
        } else if let Some((slot, lit, indent_depth)) = close {
            stack.pop();
            if let Some(d) = indent_depth {
                sink.push_indent(d)?;
            }
            sink.push_colored(slot, lit)?;
        }
    }
    Ok(())
}

/// Writes physical row `row` of `col` directly as JSON into `sink` without allocating a
/// per-cell [`ScalarValue`].
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn write_col_row_json(
    col: &ColumnVector<'_>,
    row: usize,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    let dec = col.decode();
    if let Some(view) = dec.row_view(row) {
        if emit_value_view_scalar(view, sink)? {
            return Ok(());
        }
        if let ValueView::Variant(raw) = view {
            return write_variant_framed_json(raw, depth, sink);
        }
    }
    if let Some(vref) = dec.row_variant_ref(row) {
        return write_variant_ref_json(vref, depth, sink);
    }
    write_scalar_json(&col.slice_row_typed_scalar(row), depth, sink)
}

#[cfg(feature = "__columnar")]
#[inline]
fn write_variant_framed_json(
    raw: &[u8],
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    if let Some((meta, val_bytes)) = decode_variant_framed(raw)
        && let Some(vref) = VariantRef::decode(meta, val_bytes)
    {
        write_variant_ref_json(vref, depth, sink)
    } else {
        sink.push_colored(C_NULL, b"null")
    }
}

/// Writes a [`ScalarValue`] as JSON into `sink`, honoring indentation, color, and key sorting.
///
/// Uses an explicit heap work stack so deep nesting up to `MAX_JSON_WRITE_DEPTH` never overflows
/// the call stack.
#[cfg(feature = "__columnar")]
pub(crate) fn write_scalar_json(
    val: &ScalarValue,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    enum ScalarFrame<'a> {
        List {
            items: &'a [ScalarValue],
            idx: usize,
            depth: usize,
        },
        Struct {
            fields: &'a [(Box<str>, ScalarValue)],
            order: Option<Vec<usize>>,
            idx: usize,
            depth: usize,
        },
    }

    fn emit_or_push<'a>(
        v: &'a ScalarValue,
        depth: usize,
        sink: &mut JsonSink<'_>,
        stack: &mut Vec<ScalarFrame<'a>>,
    ) -> Result<(), WriteError> {
        if depth > MAX_JSON_WRITE_DEPTH {
            return Err(WriteError::UnsupportedValue(
                "JSON nesting depth limit exceeded",
            ));
        }
        if emit_value_view_scalar(v.as_view(), sink)? {
            return Ok(());
        }
        match v {
            ScalarValue::Variant(raw) => write_variant_framed_json(raw, depth, sink),
            ScalarValue::List(items) => {
                if items.is_empty() {
                    sink.push_colored(C_ARR, b"[]")
                } else {
                    sink.push_colored(C_ARR, b"[")?;
                    stack.push(ScalarFrame::List {
                        items,
                        idx: 0,
                        depth,
                    });
                    Ok(())
                }
            }
            ScalarValue::Struct(fields) => {
                if fields.is_empty() {
                    sink.push_colored(C_OBJ, b"{}")
                } else {
                    let order = if sink.sort_keys {
                        let mut ord: Vec<usize> = (0..fields.len()).collect();
                        ord.sort_by(|&a, &b| fields[a].0.as_bytes().cmp(fields[b].0.as_bytes()));
                        Some(ord)
                    } else {
                        None
                    };
                    sink.push_colored(C_OBJ, b"{")?;
                    stack.push(ScalarFrame::Struct {
                        fields,
                        order,
                        idx: 0,
                        depth,
                    });
                    Ok(())
                }
            }
            _ => unreachable!(),
        }
    }

    let mut stack: Vec<ScalarFrame<'_>> = Vec::with_capacity(16);
    emit_or_push(val, depth, sink, &mut stack)?;
    let colon = sink.colon();
    while let Some(frame) = stack.last_mut() {
        match frame {
            ScalarFrame::List { items, idx, depth } => {
                if *idx < items.len() {
                    let i = *idx;
                    let d = *depth;
                    *idx += 1;
                    if i > 0 {
                        sink.push_colored(C_ARR, sink.comma())?;
                    }
                    sink.push_indent(d + 1)?;
                    let item = &items[i];
                    emit_or_push(item, d + 1, sink, &mut stack)?;
                } else {
                    let d = *depth;
                    stack.pop();
                    sink.push_indent(d)?;
                    sink.push_colored(C_ARR, b"]")?;
                }
            }
            ScalarFrame::Struct {
                fields,
                order,
                idx,
                depth,
            } => {
                if *idx < fields.len() {
                    let i = *idx;
                    let d = *depth;
                    *idx += 1;
                    let fidx = order.as_ref().map_or(i, |o| o[i]);
                    if i > 0 {
                        sink.push_colored(C_OBJ, sink.comma())?;
                    }
                    sink.push_indent(d + 1)?;
                    sink.push_json_str(fields[fidx].0.as_bytes(), C_FIELD)?;
                    sink.push_colored(C_OBJ, colon)?;
                    let fval = &fields[fidx].1;
                    emit_or_push(fval, d + 1, sink, &mut stack)?;
                } else {
                    let d = *depth;
                    stack.pop();
                    sink.push_indent(d)?;
                    sink.push_colored(C_OBJ, b"}")?;
                }
            }
        }
    }
    Ok(())
}

/// Formats a [`ScalarValue`] as compact RFC 8259 JSON into `out`.
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub fn format_scalar_json(val: &ScalarValue, out: &mut String) {
    let mut bytes = Vec::new();
    let mut sink = JsonSink::compact_to(&mut bytes, false);
    if write_scalar_json(val, 0, &mut sink).is_ok()
        && sink.flush_buf().is_ok()
        && let Ok(s) = core::str::from_utf8(&bytes)
    {
        out.push_str(s);
    }
}

/// Computes the exact [`FactMask`] of semantic facts present across `tape` and optional `facts`.
#[must_use]
#[allow(dead_code)]
pub(crate) fn present_facts(tape: &TreeTape<'_>, facts: Option<&TreeFacts>) -> FactMask {
    let mut mask = facts.map_or(FactMask::NONE, TreeFacts::mask);
    if tape.ns_scopes().is_some_and(|ns| !ns.is_empty()) {
        mask.insert(FactMask::XML_NAMESPACE);
    }
    for node in tape.nodes() {
        match node.kind() {
            Some(NodeKind::Attr) => mask.insert(FactMask::XML_ATTR),
            Some(NodeKind::Pi) => mask.insert(FactMask::XML_PI),
            Some(NodeKind::Doctype) => mask.insert(FactMask::XML_DOCTYPE),
            Some(NodeKind::Comment) => mask.insert(FactMask::COMMENT),
            _ => {}
        }
    }
    mask
}

/// Fast-path wrapper around [`present_facts`] that skips scanning non-markup tapes when no
/// [`TreeFacts`] or namespace scopes are attached.
#[allow(dead_code)]
#[inline]
pub(crate) fn present_facts_fast(tape: &TreeTape<'_>, facts: Option<&TreeFacts>) -> FactMask {
    let has_markup_root = matches!(
        tape.nodes().first().and_then(|n| n.kind()),
        Some(
            NodeKind::Document
                | NodeKind::Element
                | NodeKind::Attr
                | NodeKind::Pi
                | NodeKind::Doctype
                | NodeKind::Comment
        )
    );
    if facts.is_none() && tape.ns_scopes().is_none() && !has_markup_root {
        FactMask::NONE
    } else {
        present_facts(tape, facts)
    }
}

/// Streaming tree / scalar format writer targeting any [`ByteWrite`].
pub trait FormatWriter: Send {
    /// Target format produced by this writer.
    fn format(&self) -> FormatId;

    /// Writes a single parsed [`TreeTape`] document (with optional [`TreeFacts`]) to `out`.
    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError>;

    /// Writes a single owned [`ScalarValue`] document to `out`.
    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError>;

    /// Emits any trailing framing/footer bytes and flushes writer state.
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError>;
}

impl FormatWriter for Box<dyn FormatWriter> {
    #[inline]
    fn format(&self) -> FormatId {
        (**self).format()
    }
    #[inline]
    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        (**self).write_tree(tape, facts, out)
    }
    #[cfg(feature = "__columnar")]
    #[inline]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        (**self).write_scalar(value, out)
    }
    #[inline]
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        (**self).finish(out)
    }
}

/// Opaque worker-encoded payload committed in order by [`FormatBatchWriter::commit_chunk`].
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub struct EncodedChunk {
    /// Logical rows encoded in this chunk.
    pub rows: usize,
    /// Format-specific encoded payload (e.g. compressed Parquet row-group pages and stats).
    pub payload: Box<dyn core::any::Any + Send>,
}

/// Worker-local builder accumulating borrowed [`VectorBatch`]es into [`EncodedChunk`]s in parallel.
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub trait BatchChunkBuilder: Send {
    /// Appends active rows of `batch`, pushing any completed chunks into `done`.
    fn push_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        done: &mut Vec<EncodedChunk>,
    ) -> Result<(), WriteError>;
    /// Encodes remaining buffered rows into an [`EncodedChunk`], resetting this builder.
    fn finish_chunk(&mut self) -> Result<Option<EncodedChunk>, WriteError>;
}

/// Streaming columnar [`VectorBatch`] writer emitting directly to [`ByteWrite`] in bounded RAM.
#[cfg(feature = "__columnar")]
pub trait FormatBatchWriter: Send {
    /// Target format produced by this writer.
    fn format(&self) -> FormatId;

    /// Initializes the stream with output column names and logical types (e.g., writes CSV header).
    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError>;

    /// Streams all active rows of `batch` directly into `out`.
    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError>;

    /// Emits any trailing framing/footer bytes and returns the cumulative [`WriteReport`].
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError>;

    /// Creates a worker-local [`BatchChunkBuilder`] for parallel chunk encoding + ordered commits.
    #[doc(hidden)]
    fn new_chunk_builder(&self) -> Option<Box<dyn BatchChunkBuilder>> {
        None
    }

    /// Commits a worker-encoded [`EncodedChunk`] sequentially to `out` in deterministic order.
    #[doc(hidden)]
    fn commit_chunk(&mut self, _: EncodedChunk, _: &mut dyn ByteWrite) -> Result<(), WriteError> {
        Err(WriteError::BadOption(
            "writer does not support parallel chunk commits",
        ))
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for Box<dyn FormatBatchWriter> {
    #[inline]
    fn format(&self) -> FormatId {
        (**self).format()
    }
    #[inline]
    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        (**self).begin(column_names, schema, out)
    }
    #[inline]
    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        (**self).write_batch(batch, out)
    }
    #[inline]
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        (**self).finish(out)
    }
    #[inline]
    fn new_chunk_builder(&self) -> Option<Box<dyn BatchChunkBuilder>> {
        (**self).new_chunk_builder()
    }
    #[inline]
    fn commit_chunk(
        &mut self,
        chunk: EncodedChunk,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        (**self).commit_chunk(chunk, out)
    }
}

/// Shared columnar writer column-name and sort-order layout helper.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
#[derive(Debug, Clone, Default)]
pub(crate) struct BatchColLayout {
    pub(crate) names: Vec<String>,
    pub(crate) order: Vec<usize>,
}

#[cfg(feature = "__columnar")]
#[allow(dead_code)]
impl BatchColLayout {
    pub(crate) fn ensure(&mut self, column_names: &[&str], ncols: usize, sort_keys: bool) {
        let _ = self.ensure_validated(column_names, ncols, sort_keys, |_| Ok(()));
    }

    pub(crate) fn ensure_validated(
        &mut self,
        column_names: &[&str],
        ncols: usize,
        sort_keys: bool,
        mut validate: impl FnMut(&str) -> Result<(), WriteError>,
    ) -> Result<bool, WriteError> {
        let mut rebuilt = false;
        if !column_names.is_empty() {
            self.names.clear();
            self.order.clear();
            rebuilt = true;
        }
        if self.names.len() < ncols {
            for i in self.names.len()..ncols {
                let name = column_names
                    .get(i)
                    .filter(|s| !s.is_empty())
                    .map_or_else(|| alloc::format!("col_{i}"), |&s| String::from(s));
                validate(&name)?;
                self.names.push(name);
                self.order.push(i);
            }
            rebuilt = true;
        }
        if rebuilt && sort_keys {
            let names = &self.names;
            crate::model::sort_by_cold(&mut self.order, &mut |&a, &b| {
                names[a].as_bytes().cmp(names[b].as_bytes())
            });
        }
        Ok(rebuilt)
    }
}

/// Unwraps nested dictionary encodings on `(col, row)`, returning `Ok(None)` for null cells.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn unwrap_dict<'a>(
    mut col: &'a ColumnVector<'a>,
    mut row: usize,
    max_depth: usize,
    err_msg: &'static str,
) -> Result<Option<(&'a ColumnVector<'a>, usize)>, WriteError> {
    let mut depth = 0usize;
    loop {
        if !col.is_valid(row) {
            return Ok(None);
        }
        match &col.data {
            crate::model::columnar::ColumnData::Dictionary { keys, values } => {
                depth += 1;
                if depth > max_depth {
                    return Err(WriteError::UnsupportedValue(err_msg));
                }
                row = keys.get(row);
                col = values;
            }
            _ => return Ok(Some((col, row))),
        }
    }
}

/// Flush buffer threshold for direct binary -> NDJSON transcoders (`64 KiB`).
#[cfg(feature = "fmt-binary")]
pub(crate) const TRANSCODE_FLUSH: usize = 64 * 1024;

/// Zero-`TreeTape` [`crate::model::DemandSink`] emitting compact JSON bytes directly from
/// streaming binary decoders (CBOR, MessagePack).
#[cfg(feature = "fmt-binary")]
pub(crate) struct JsonEncodeSink<'src> {
    src: &'src [u8],
    pub(crate) out: Vec<u8>,
    stack: Vec<u8>,
    skip_key: usize,
}

#[cfg(feature = "fmt-binary")]
impl<'src> JsonEncodeSink<'src> {
    pub(crate) fn new(src: &'src [u8]) -> Self {
        let cap = TRANSCODE_FLUSH.min(src.len().saturating_mul(2).max(1024));
        Self {
            src,
            out: Vec::with_capacity(cap),
            stack: Vec::with_capacity(16),
            skip_key: 0,
        }
    }

    #[inline(always)]
    fn before(&mut self) -> Option<bool> {
        if self.skip_key > 0 {
            return None;
        }
        let Some(t) = self.stack.last_mut() else {
            return Some(false);
        };
        let k = (*t & 3) == 3;
        if (*t & 1) == 0 || k {
            if (*t & 4) != 0 {
                self.out.push(b',');
            }
            *t = (*t | 4) & !2;
        } else {
            self.out.push(b':');
            *t |= 2;
        }
        Some(k)
    }
}

#[cfg(feature = "fmt-binary")]
impl crate::model::DemandSink for JsonEncodeSink<'_> {
    const CAN_SKIP: bool = false;
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, _: ()) {}
    fn on_scalar(
        &mut self,
        _: (),
        o: u64,
        n: u32,
        k: NodeKind,
        r: NodeRole,
        f: u16,
    ) -> ((), crate::model::SinkAction) {
        let s = &self.src[o as usize..o as usize + n as usize];
        self.on_scalar_bytes((), s, k, r, f)
    }
    fn on_scalar_bytes(
        &mut self,
        _: (),
        b: &[u8],
        k: NodeKind,
        _: NodeRole,
        _: u16,
    ) -> ((), crate::model::SinkAction) {
        let Some(is_k) = self.before() else {
            return ((), crate::model::SinkAction::Continue);
        };
        match k {
            NodeKind::String => write_json_escaped_str(b, false, &mut self.out),
            NodeKind::Bytes => {
                self.out.push(b'"');
                encode_base64_std_sink(b, &mut self.out);
                self.out.push(b'"');
            }
            _ => {
                let s = match k {
                    NodeKind::Number => b,
                    NodeKind::True => b"true",
                    NodeKind::False => b"false",
                    _ => b"null",
                };
                if is_k {
                    self.out.push(b'"');
                }
                self.out.extend_from_slice(s);
                if is_k {
                    self.out.push(b'"');
                }
            }
        }
        ((), crate::model::SinkAction::Continue)
    }
    fn on_typed_scalar(
        &mut self,
        _: (),
        lo: u64,
        m: u32,
        k: NodeKind,
        _: NodeRole,
        _: u16,
    ) -> ((), crate::model::SinkAction) {
        let Some(is_k) = self.before() else {
            return ((), crate::model::SinkAction::Continue);
        };
        let (o, q) = (
            &mut self.out,
            is_k || matches!(k, NodeKind::Date32 | NodeKind::Timestamp64),
        );
        if q {
            o.push(b'"');
        }
        match k {
            NodeKind::Int => write_i64_bytes(lo as i64, o),
            NodeKind::Uint => write_u64_bytes(lo, o),
            NodeKind::Float => match f64::from_bits(lo) {
                f if is_k && f.is_nan() => o.extend_from_slice(b"NaN"),
                f if is_k && f.is_infinite() => {
                    o.extend_from_slice(if f < 0.0 { b"-Infinity" } else { b"Infinity" });
                }
                f => write_f64_json_bytes(f, o),
            },
            NodeKind::False => o.extend_from_slice(b"false"),
            NodeKind::True => o.extend_from_slice(b"true"),
            NodeKind::Date32 => write_date32_bytes(lo as i32, o),
            NodeKind::Timestamp64 => {
                write_timestamp64_raw_bytes(lo as i64, ((m >> 16) & 3) as u8, m as u16, o);
            }
            NodeKind::Decimal64 => write_decimal128_bytes(i128::from(lo as i64), (m >> 8) as i8, o),
            _ => o.extend_from_slice(b"null"),
        }
        if q {
            o.push(b'"');
        }
        ((), crate::model::SinkAction::Continue)
    }
    fn on_open(
        &mut self,
        _: (),
        _: u64,
        k: NodeKind,
        _: NodeRole,
    ) -> ((), crate::model::SinkAction) {
        match self.before() {
            None => self.skip_key += 1,
            Some(true) => {
                self.out.extend_from_slice(b"\"\"");
                self.skip_key = 1;
            }
            Some(false) => {
                let m = k == NodeKind::Object;
                self.out.push(if m { b'{' } else { b'[' });
                self.stack.push(u8::from(m) * 3);
            }
        }
        ((), crate::model::SinkAction::Continue)
    }
    fn on_close(&mut self, _: (), _: u64, _: NodeKind) -> ((), crate::model::SinkAction) {
        if self.skip_key > 0 {
            self.skip_key -= 1;
        } else if let Some(f) = self.stack.pop() {
            self.out.push(if (f & 1) != 0 { b'}' } else { b']' });
        }
        ((), crate::model::SinkAction::Continue)
    }
}

/// Shared parallel zero-`TreeTape` binary sequence -> compact NDJSON transcoder via [`Executor`].
#[cfg(feature = "fmt-binary")]
#[allow(clippy::too_many_arguments)]
pub(crate) fn transcode_to_ndjson_parallel<E: Send + From<IoError>>(
    src: &[u8],
    exec: &dyn crate::host::Executor,
    cancel: &dyn crate::host::CancelToken,
    out: &mut dyn ByteWrite,
    cancelled_err: fn() -> E,
    stream_fn: &(impl Fn(&[u8], &mut dyn ByteWrite) -> Result<u64, E> + Sync),
    find_chunks: impl FnOnce(&[u8], usize) -> Option<Vec<(usize, usize)>>,
) -> Result<u64, E> {
    if cancel.is_cancelled() {
        return Err(cancelled_err());
    }
    let w = exec.parallelism();
    if w <= 1 || src.len() < TRANSCODE_FLUSH {
        return stream_fn(src, out);
    }
    let tgt = (src.len() / (w * 2)).clamp(32 * 1024, 512 * 1024);
    let Some(chunks) = find_chunks(src, tgt).filter(|c| !c.is_empty()) else {
        return stream_fn(src, out);
    };
    let mut written = 0u64;
    for wave in chunks.chunks(w) {
        let slots: Vec<_> = wave
            .iter()
            .map(|_| crate::host::SyncLock::new(None))
            .collect();
        exec.run_parallel(wave.len(), &|wid, active| {
            for tid in (wid..wave.len()).step_by(active.max(1)) {
                if cancel.is_cancelled() {
                    break;
                }
                let (s, e) = wave[tid];
                let mut buf = Vec::with_capacity(e - s + ((e - s) >> 2));
                let res = stream_fn(&src[s..e], &mut buf).map(|_| buf);
                slots[tid].with(|slot| *slot = Some(res));
            }
        });
        for slot in slots {
            let buf = slot.into_inner().unwrap_or_else(|| Err(cancelled_err()))?;
            out.write_all(&buf)?;
            written += buf.len() as u64;
        }
    }
    Ok(written)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "__columnar")]
    use crate::model::columnar::ColumnData;

    #[test]
    fn int_formatting_matches_core_fmt() {
        let mut buf = Vec::new();
        for n in (0u64..=10_005).chain([
            99_999,
            100_000,
            99_999_999,
            100_000_000,
            9_999_999_999_999_999,
            10_000_000_000_000_000,
            u64::MAX - 1,
            u64::MAX,
        ]) {
            buf.clear();
            write_u64_bytes(n, &mut buf);
            assert_eq!(core::str::from_utf8(&buf).unwrap(), alloc::format!("{n}"));
        }
        for v in [
            i64::MIN,
            i64::MIN + 1,
            -100_000_000,
            -1,
            0,
            1,
            100_000_000,
            i64::MAX,
        ] {
            buf.clear();
            write_i64_bytes(v, &mut buf);
            assert_eq!(core::str::from_utf8(&buf).unwrap(), alloc::format!("{v}"));
        }
        for v in [
            i128::MIN,
            i128::MIN + 1,
            -10_000_000_000_000_000_i128,
            -1,
            0,
            1,
            10_000_000_000_000_000_i128,
            10_000_000_000_000_000_000_000_000_000_000_000_i128,
            i128::MAX - 1,
            i128::MAX,
        ] {
            buf.clear();
            write_i128_bytes(v, &mut buf);
            assert_eq!(core::str::from_utf8(&buf).unwrap(), alloc::format!("{v}"));
        }
    }

    #[test]
    fn float_formatting_parity_json_and_display() {
        let cases = [
            0.0,
            -0.0,
            f64::NAN,
            f64::INFINITY,
            f64::NEG_INFINITY,
            1.0,
            -42.0,
            9_007_199_254_740_991.0,
            9_007_199_254_740_992.0,
            0.1,
            0.2,
            0.3,
            0.1 + 0.2,
            19.99,
            -19.99,
            1e-4,
            9.9999e-5,
            1e-5,
            1e-6,
            1e-7,
            123_456.789,
            999_999_999.999999,
            1e9 + 0.5,
            1e20,
            1e21,
            -1e25,
            core::f64::consts::PI,
            core::f64::consts::E,
            f64::MIN_POSITIVE,
            f64::from_bits(1),
            f64::MAX,
            f64::MIN,
        ];
        for f in cases {
            let want_json = if !f.is_finite() {
                String::from("null")
            } else if f == 0.0 {
                String::from("0")
            } else {
                let abs = f.abs();
                if abs < 9_007_199_254_740_992.0 && (f as i64) as f64 == f {
                    alloc::format!("{}", f as i64)
                } else if !(1e-4..1e21).contains(&abs) {
                    let s = alloc::format!("{f:e}");
                    let (m, e) = s.split_once('e').unwrap();
                    let sign = if e.starts_with('-') { "" } else { "+" };
                    alloc::format!("{m}e{sign}{e}")
                } else {
                    alloc::format!("{f}")
                }
            };
            let mut got_s = String::new();
            format_f64_json(f, &mut got_s);
            assert_eq!(got_s, want_json, "format_f64_json mismatch for {f:?}");
            let mut got_b = Vec::new();
            write_f64_json_bytes(f, &mut got_b);
            assert_eq!(
                core::str::from_utf8(&got_b).unwrap(),
                want_json,
                "write_f64_json_bytes mismatch for {f:?}"
            );
            if f.is_finite() {
                got_b.clear();
                write_f64_display_bytes(f, &mut got_b);
                assert_eq!(
                    core::str::from_utf8(&got_b).unwrap(),
                    alloc::format!("{f}"),
                    "write_f64_display_bytes mismatch for {f:?}"
                );
            }
        }
    }

    #[test]
    fn f32_json_matches_std_shortest_and_jq_exponent_spelling() {
        let cases = [
            0.0f32,
            -0.0,
            f32::NAN,
            -f32::NAN,
            f32::INFINITY,
            f32::NEG_INFINITY,
            1.0,
            -2.5,
            0.1,
            1e-4,
            9.9999e-5,
            1e-7,
            16_777_217.0,
            1e20,
            1e21,
            -3.4e38,
            core::f32::consts::PI,
            f32::MIN_POSITIVE,
            f32::from_bits(1),
            f32::from_bits((1u32 << 23) - 1),
            f32::MAX,
            f32::MIN,
        ];
        let mut got = String::new();
        for f in cases {
            let abs = f.abs();
            let want = if !f.is_finite() {
                String::from("null")
            } else if f == 0.0 {
                String::from("0")
            } else if !(1e-4..1e21).contains(&abs) {
                let s = alloc::format!("{f:e}");
                let (m, e) = s.split_once('e').unwrap();
                let sign = if e.starts_with('-') { "" } else { "+" };
                alloc::format!("{m}e{sign}{e}")
            } else {
                alloc::format!("{f}")
            };
            got.clear();
            write_f32_json_bytes(f, &mut got);
            assert_eq!(got, want, "write_f32_json_bytes mismatch for {f:?}");
            if f.is_finite() {
                assert_eq!(got.parse::<f32>().unwrap(), f, "round trip of {f:?}");
            }
        }
    }

    #[test]
    fn date_timestamp_decimal_and_string_escape_parity() {
        let mut s = String::new();
        for days in [-719_528, -1, 0, 19_723, 2_932_897] {
            s.clear();
            format_date32(days, &mut s);
            let (y, m, d) = civil_from_days_i64(i64::from(days));
            let sign = if y < 0 { "-" } else { "" };
            assert_eq!(
                s,
                alloc::format!("{sign}{:04}-{m:02}-{d:02}", y.unsigned_abs())
            );
        }
        #[cfg(feature = "__columnar")]
        {
            for (ticks, unit, tz, want) in [
                (0, TimeUnit::Second, 0, "1970-01-01T00:00:00"),
                (1_005, TimeUnit::Millisecond, 1, "1970-01-01T00:00:01.005Z"),
                (
                    1_000_042,
                    TimeUnit::Microsecond,
                    1,
                    "1970-01-01T00:00:01.000042Z",
                ),
                (
                    1_000_000_007,
                    TimeUnit::Nanosecond,
                    0,
                    "1970-01-01T00:00:01.000000007",
                ),
            ] {
                s.clear();
                format_timestamp64(ticks, unit, tz, &mut s);
                assert_eq!(s, want);
            }
        }
        for (val, sc, want) in [
            (0, 0, "0"),
            (0, -1, "0"),
            (0, -2, "0"),
            (0, -128, "0"),
            (0, 2, "0.00"),
            (12345, 2, "123.45"),
            (-5, 3, "-0.005"),
            (42, -3, "42000"),
            (-42, -3, "-42000"),
            (i128::MIN, 0, "-170141183460469231731687303715884105728"),
        ] {
            s.clear();
            format_decimal128(val, sc, &mut s);
            assert_eq!(s, want);
        }

        // WriteError::source exposes underlying IoError.
        let io_err = WriteError::Io(IoError::BrokenPipe);
        assert!(core::error::Error::source(&io_err).is_some());
        assert!(core::error::Error::source(&WriteError::OutOfMemory).is_none());

        // SIMD string escape parity (ASCII, DEL 0x7F, controls, valid UTF-8, surrogate pairs, invalid UTF-8).
        let samples: &[&[u8]] = &[
            b"",
            b"clean_short",
            b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef_clean_long_ascii",
            b"a\x00b\x1fc\x7fd\"e\\f'g\nh\ri\tj",
            "héllo 😀 日本語 \"quote\" \\ \x7f tail".as_bytes(),
            b"prefix_\xff\xfe_bad_utf8_\x01",
        ];
        for &raw in samples {
            for quote in *b"\"'" {
                for ascii in [false, true] {
                    let mut out = Vec::new();
                    write_quoted_escaped_str(raw, quote, ascii, &mut out);
                    let got = core::str::from_utf8(&out).unwrap();
                    assert!(got.starts_with(quote as char) && got.ends_with(quote as char));
                    if raw == b"a\x00b\x1fc\x7fd\"e\\f'g\nh\ri\tj" && quote == b'"' {
                        assert_eq!(got, "\"a\\u0000b\\u001fc\\u007fd\\\"e\\\\f'g\\nh\\ri\\tj\"");
                    }
                    if raw == "héllo 😀 日本語 \"quote\" \\ \x7f tail".as_bytes() && quote == b'"'
                    {
                        if ascii {
                            assert!(got.contains("\\u00e9") && got.contains("\\ud83d\\ude00"));
                        } else {
                            assert!(got.contains("héllo 😀 日本語") && got.contains("\\u007f"));
                        }
                    }
                }
            }
        }
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn nested_variant_json_and_format_scalar_no_stack_overflow() {
        use crate::model::columnar::{
            BufferBacking, BufferBackingList, VariantColumn, VariantSubtreeEncoder,
        };

        // Build nested VARIANT `{"a":1,"arr":[1,2],"n":{"k":[1,{"z":"hi"}]}}`.
        let mut enc = VariantSubtreeEncoder::with_seed(7);
        enc.reset(false);
        assert!(enc.open_container(true));
        enc.push_key(b"a");
        enc.push_i64(1);
        enc.push_key(b"n");
        assert!(enc.open_container(true));
        enc.push_key(b"k");
        assert!(enc.open_container(false));
        enc.push_i64(1);
        assert!(enc.open_container(true));
        enc.push_key(b"z");
        enc.push_scalar_with(|b| {
            crate::model::columnar::variant_enc::encode_scalar(
                b,
                &ScalarValue::Utf8(String::from("hi")),
            );
        });
        assert!(!enc.close_container());
        assert!(!enc.close_container());
        assert!(!enc.close_container());
        enc.push_key(b"arr");
        assert!(enc.open_container(false));
        enc.push_i64(1);
        enc.push_i64(2);
        assert!(!enc.close_container());
        assert!(enc.close_container());
        let (mut meta, mut val) = (Vec::new(), Vec::new());
        assert!(enc.finish_into(&mut meta, &mut val));

        // 1. ScalarValue::Variant via format_scalar_json (nested containers without stack overflow).
        let sv = ScalarValue::variant(&meta, &val);
        let mut out_str = String::new();
        format_scalar_json(&sv, &mut out_str);
        assert_eq!(out_str, r#"{"a":1,"arr":[1,2],"n":{"k":[1,{"z":"hi"}]}}"#);

        // 2. ColumnData::Variant via write_col_row_json (with sort_keys=true & false).
        let mut bufs = BufferBackingList::new();
        let _ = bufs.push(BufferBacking::from_vec(val.clone()));
        let view = crate::model::columnar::StringView::try_from_slice(&val, 0, 0).unwrap();
        let vc = VariantColumn::from_parts(meta, alloc::vec![view], bufs);
        let col = ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc)));
        for sort_keys in [false, true] {
            let mut bytes = Vec::new();
            let opts = WriteOptions {
                compact: true,
                sort_keys,
                ..WriteOptions::default()
            };
            let mut sink = JsonSink::new(&mut bytes, &opts, None, false);
            write_col_row_json(&col, 0, 0, &mut sink).unwrap();
            sink.flush_buf().unwrap();
            assert_eq!(
                core::str::from_utf8(&bytes).unwrap(),
                r#"{"a":1,"arr":[1,2],"n":{"k":[1,{"z":"hi"}]}}"#
            );
        }
    }

    #[cfg(any(feature = "fmt-json", feature = "fmt-yaml", feature = "fmt-xml"))]
    #[test]
    fn non_finite_float_keys_preserve_distinct_names() {
        use crate::model::{Node, NodeRole};

        let mut tape = TreeTape::new(b"");
        tape.nodes = alloc::vec![
            Node::new_raw(0, 9, NodeKind::Object, NodeRole::Value, 4),
            Node::new_raw(f64::NAN.to_bits(), 0, NodeKind::Float, NodeRole::Key, 0),
            Node::new_raw(1, 0, NodeKind::Int, NodeRole::Value, 0),
            Node::new_raw(
                f64::INFINITY.to_bits(),
                0,
                NodeKind::Float,
                NodeRole::Key,
                0,
            ),
            Node::new_raw(2, 0, NodeKind::Int, NodeRole::Value, 0),
            Node::new_raw(
                f64::NEG_INFINITY.to_bits(),
                0,
                NodeKind::Float,
                NodeRole::Key,
                0,
            ),
            Node::new_raw(3, 0, NodeKind::Int, NodeRole::Value, 0),
            Node::new_raw(0, 0, NodeKind::Null, NodeRole::Key, 0),
            Node::new_raw(4, 0, NodeKind::Int, NodeRole::Value, 0),
        ];
        let mut out = Vec::new();
        let mut scratch = Vec::new();
        let opts = WriteOptions {
            compact: true,
            ..WriteOptions::default()
        };
        let mut sink = JsonSink::new(&mut out, &opts, None, false);
        write_tape_json(&tape, &mut sink, &mut scratch, false).unwrap();
        sink.flush_buf().unwrap();
        assert_eq!(
            core::str::from_utf8(&out).unwrap(),
            r#"{"NaN":1,"Infinity":2,"-Infinity":3,"null":4}"#
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn malformed_all_none_variant_object_emits_empty_braces_in_pretty_mode() {
        use crate::model::columnar::VariantRef;

        // Object header (basic_type=2, field_offset_size=1, field_id_size=1, is_large=0)
        // with num_elements=1, field_id=99 (out of bounds for empty metadata), offset=0..0.
        let meta = [0x01u8, 0x00, 0x00];
        let val = [0x02u8, 0x01, 0x63, 0x00, 0x00];
        let vref = VariantRef::decode(&meta, &val).unwrap();
        for sort_keys in [false, true] {
            let mut out = Vec::new();
            let opts = WriteOptions {
                compact: false,
                indent: 2,
                sort_keys,
                ..WriteOptions::default()
            };
            let mut sink = JsonSink::new(&mut out, &opts, None, false);
            write_variant_ref_json(vref, 0, &mut sink).unwrap();
            sink.flush_buf().unwrap();
            assert_eq!(core::str::from_utf8(&out).unwrap(), "{}");
        }
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn write_scalar_json_handles_deep_nesting_iteratively() {
        let depth = 2000usize;
        let mut val = ScalarValue::Int64(42);
        for _ in 0..depth {
            val = ScalarValue::List(alloc::vec![val]);
        }
        let mut out = String::new();
        format_scalar_json(&val, &mut out);
        assert_eq!(out.len(), depth * 2 + 2);
        assert!(out.starts_with("[[[["));
        assert!(out.ends_with("]]]]"));
        assert!(out.contains("[42]"));
    }

    #[cfg(feature = "fmt-binary")]
    #[test]
    fn json_encode_sink_handles_date32_and_bool_bytes() {
        use crate::model::{DemandSink, NodeRole};

        let mut sink = JsonEncodeSink::new(b"");
        let _ = sink.on_open((), 0, NodeKind::Array, NodeRole::Value);
        let _ = sink.on_typed_scalar((), 0, 0, NodeKind::Date32, NodeRole::Value, 0);
        let _ = sink.on_scalar_bytes((), b"", NodeKind::True, NodeRole::Value, 0);
        let _ = sink.on_scalar_bytes((), b"", NodeKind::False, NodeRole::Value, 0);
        let _ = sink.on_close((), 0, NodeKind::Array);
        assert_eq!(
            core::str::from_utf8(&sink.out).unwrap(),
            r#"["1970-01-01",true,false]"#
        );
    }
}
