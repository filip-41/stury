//! Layer-3 streaming writer contracts ([`FormatWriter`], `FormatBatchWriter`), options,
//! error classification, shared JSON formatting primitives, and fact-presence inspection
//! (`no_std + alloc`, zero engine dependency).

#![forbid(unsafe_code)]

mod json;

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteWrite, IoError};
use crate::model::datetime::civil_from_days_i64;
#[cfg(any(feature = "fmt-xml", feature = "fmt-html"))]
use crate::model::facts::PrefixId;
use crate::model::facts::{FactKind, FactMask, FactStyle, TreeFacts};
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

#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use json::format_scalar_json;
#[doc(hidden)]
pub use json::write_tape_json_at;
#[allow(unused_imports)]
pub(crate) use json::{
    CommentEmitFn, JsonSink, write_tape_json, write_tape_json_compact_at,
    write_tape_json_with_facts,
};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use json::{write_col_row_json, write_scalar_json, write_variant_ref_json};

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

impl WriteOptions {
    /// Whether top-level strings should be emitted unquoted. Disabled when `ascii` is set
    /// (matching `jq -a` combined with `-r`, `-j`, or `--raw-output0`), while preserving the
    /// record terminator (`join_output` / `nul_terminated`).
    #[inline]
    pub(crate) const fn emit_raw_strings(&self) -> bool {
        (self.raw_output || self.join_output || self.nul_terminated) && !self.ascii
    }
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

/// Formats Unix epoch days (`Date32`) as ISO-8601 `YYYY-MM-DD` (or `-YYYY-MM-DD`).
#[doc(hidden)]
#[must_use]
pub fn format_date32_iso(days: i32) -> String {
    let mut out = String::with_capacity(11);
    write_date32_bytes(days, &mut out);
    out
}

#[inline(never)]
fn format_timestamp_parts(
    secs: i128,
    frac: u32,
    frac_width: usize,
    trim_zeros: bool,
    sep: u8,
    utc: bool,
    out: &mut StackFmtBuf<48>,
) {
    let days_wide = secs.div_euclid(86_400);
    let days = i64::try_from(days_wide).unwrap_or(if days_wide < 0 { i64::MIN } else { i64::MAX });
    let sod = secs.rem_euclid(86_400) as u32;
    let (y, mo, d) = civil_from_days_i64(days);
    put_ymd_buf(y, mo, d, out);
    let mut hms = [sep, 0, 0, b':', 0, 0, b':', 0, 0];
    put_pair((sod / 3600) as usize, &mut hms, 1);
    put_pair(((sod % 3600) / 60) as usize, &mut hms, 4);
    put_pair((sod % 60) as usize, &mut hms, 7);
    out.ext(&hms);
    if frac > 0 && frac_width > 0 {
        out.push(b'.');
        let hi = frac / 100_000_000;
        let mut d8 = [0u8; 8];
        put_8digits_jeaiii(frac - hi * 100_000_000, &mut d8, 0);
        if frac_width == 9 {
            out.push(b'0' + hi as u8);
            out.ext(&d8);
        } else {
            let start = 8 - frac_width;
            let mut end = 8usize;
            if trim_zeros {
                while end > start + 1 && d8[end - 1] == b'0' {
                    end -= 1;
                }
            }
            out.ext(&d8[start..end]);
        }
    }
    if utc {
        out.push(b'Z');
    }
}

/// Appends ISO-8601 `YYYY-MM-DD<sep>HH:MM:SS[.frac]` for UTC microseconds, stripping trailing zeros.
pub(crate) fn format_timestamp_us_sep(us: i64, sep: u8, out: &mut String) {
    let t = i128::from(us);
    let mut sb = StackFmtBuf::<48>::new();
    format_timestamp_parts(
        t.div_euclid(1_000_000),
        t.rem_euclid(1_000_000) as u32,
        6,
        true,
        sep,
        false,
        &mut sb,
    );
    out.extend_ascii(sb.as_slice());
}

/// Formats UTC microseconds since `1970-01-01T00:00:00Z` as `YYYY-MM-DDTHH:MM:SS[.frac]`,
/// stripping trailing fractional zeros.
#[doc(hidden)]
#[must_use]
pub fn format_timestamp_us_iso(us: i64) -> String {
    let mut out = String::with_capacity(27);
    format_timestamp_us_sep(us, b'T', &mut out);
    out
}

/// Appends ISO-8601 `YYYY-MM-DDTHH:MM:SS[.sub_ns:09]` for nanosecond epoch timestamps (zero `Z`).
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn format_timestamp_ns_fixed(ns: i128, out: &mut String) {
    let mut sb = StackFmtBuf::<48>::new();
    format_timestamp_parts(
        ns.div_euclid(1_000_000_000),
        ns.rem_euclid(1_000_000_000) as u32,
        9,
        false,
        b'T',
        false,
        &mut sb,
    );
    out.extend_ascii(sb.as_slice());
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
    let (tps, width): (i128, usize) = match unit_code {
        0 => (1, 0),
        1 => (1_000, 3),
        2 => (1_000_000, 6),
        _ => (1_000_000_000, 9),
    };
    let t = i128::from(ticks);
    let mut sb = StackFmtBuf::<48>::new();
    format_timestamp_parts(
        t.div_euclid(tps),
        t.rem_euclid(tps) as u32,
        width,
        false,
        b'T',
        tz_id != 0,
        &mut sb,
    );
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

/// Decodes RFC 4648 standard or URL-safe Base64 (with optional padding and optional ASCII
/// whitespace when `allow_ws` is true).
#[allow(dead_code)]
pub(crate) fn decode_base64_bytes(input: &[u8], allow_ws: bool) -> Option<Vec<u8>> {
    #[inline]
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' | b'-' => Some(62),
            b'/' | b'_' => Some(63),
            _ => None,
        }
    }
    let mut out = Vec::with_capacity((input.len() / 4) * 3);
    let (mut buf, mut n, mut pad_count) = (0u32, 0u8, 0u8);
    for &b in input {
        if allow_ws && b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            if n < 2 || pad_count >= 2 {
                return None;
            }
            pad_count += 1;
            continue;
        }
        if pad_count > 0 {
            return None;
        }
        let v = val(b)?;
        buf = (buf << 6) | u32::from(v);
        n += 1;
        if n == 4 {
            out.push((buf >> 16) as u8);
            out.push((buf >> 8) as u8);
            out.push(buf as u8);
            buf = 0;
            n = 0;
        }
    }
    if pad_count > 0 && n + pad_count != 4 {
        return None;
    }
    match n {
        0 => Some(out),
        1 => None,
        2 => {
            out.push((buf >> 4) as u8);
            Some(out)
        }
        3 => {
            out.push((buf >> 10) as u8);
            out.push((buf >> 2) as u8);
            Some(out)
        }
        _ => None,
    }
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

/// Appends `s` as a double-quoted RFC 8259 JSON string directly into `out` (zero temp `Vec`).
#[doc(hidden)]
#[allow(dead_code)]
#[inline]
pub fn push_json_escaped_str(s: &str, out: &mut String) {
    write_quoted_escaped_str_sink(s.as_bytes(), b'"', false, out);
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
pub(crate) fn write_tape_to_writer<W: FormatWriter + ?Sized>(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    writer: &mut W,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    let (r1, r2) = (writer.write_tree(tape, facts, out)?, writer.finish(out)?);
    Ok(WriteReport {
        bytes_written: r1.bytes_written.max(r2.bytes_written),
        dropped_facts: r1.dropped_facts | r2.dropped_facts,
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
    write_tape_to_writer(tape, facts, &mut writer, out)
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
pub(crate) fn collect_obj_pairs_sorted(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    sort_keys: bool,
    s1: &mut Vec<u8>,
    s2: &mut Vec<u8>,
) -> Vec<(usize, usize)> {
    let mut pairs = Vec::new();
    let _ = for_each_obj_pair::<core::convert::Infallible>(tape, obj_idx, |ki, vi| {
        pairs.push((ki, vi));
        Ok(())
    });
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
    let ns = match facts.map(TreeFacts::namespaces) {
        Some(ns) if !ns.declared_bindings(elem_idx).is_empty() || !fallback_tape => Some(ns),
        _ => tape.ns_scopes(),
    };
    if let Some(ns) = ns {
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
        Some(NodeKind::Decimal64) if allow_decimal => {
            write_decimal128_bytes(i128::from(node.lo() as i64), node.decimal_scale(), buf)
        }
        _ => return false,
    }
    true
}

#[allow(dead_code)]
#[inline]
pub(crate) fn write_tape_temporal(node: Node, preserve_tz: bool, buf: &mut Vec<u8>) -> bool {
    match node.kind() {
        Some(NodeKind::Date32) => write_date32_bytes(node.lo() as i32, buf),
        Some(NodeKind::Timestamp64) => {
            let (ticks, unit, tz) = node.timestamp_parts();
            write_timestamp64_raw_bytes(ticks, unit, if preserve_tz { tz } else { 0 }, buf);
        }
        _ => return false,
    }
    true
}

/// Formats a `Date32`, `Timestamp64`, or `Decimal64` tape node into its canonical string.
#[inline]
pub(crate) fn format_tape_date_ts_dec(node: Node) -> String {
    let mut s = String::new();
    match node.kind() {
        Some(NodeKind::Date32) => write_date32_bytes(node.lo() as i32, &mut s),
        Some(NodeKind::Timestamp64) => {
            let (ticks, unit, tz) = node.timestamp_parts();
            write_timestamp64_raw_bytes(ticks, unit, tz, &mut s);
        }
        _ => write_decimal128_bytes(i128::from(node.lo() as i64), node.decimal_scale(), &mut s),
    }
    s
}

/// Iteratively encodes any [`ScalarValue`] (including nested `Variant`) into an owned
/// [`TreeTape<'static>`] via [`ValueView`] and [`crate::model::typed_model::TapeBuilder`],
/// unifying `FormatWriter::write_scalar` and batch cells.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn scalar_to_tape(
    root: &ScalarValue,
    ext: bool,
) -> Result<TreeTape<'static>, WriteError> {
    use crate::model::typed_model::TapeBuilder;
    use crate::model::{NodeKind as NK, NodeRole as NR};
    enum F<'a> {
        L(&'a [ScalarValue], usize),
        S(&'a [(Box<str>, ScalarValue)], usize),
        VA(VariantArrayRef<'a>, usize),
        VO(VariantObjectRef<'a>, usize),
    }
    struct Enc<'a> {
        b: TapeBuilder,
        st: Vec<F<'a>>,
        ext: bool,
        num: Vec<u8>,
    }
    impl<'a> Enc<'a> {
        fn open(&mut self, is_obj: bool, f: F<'a>) {
            self.st.push(f);
            if is_obj {
                self.b.begin_object();
            } else {
                self.b.begin_array();
            }
        }
        fn view(&mut self, v: ValueView<'a>) -> Result<bool, WriteError> {
            use ValueView as V;
            match v {
                V::Null | V::Absent => self.b.null(),
                V::Bool(b) => self.b.bool(b),
                V::Int32(n) => self.b.i64(i64::from(n)),
                V::Int64(n) => self.b.i64(n),
                V::UInt64(n) => self.b.u64(n),
                V::Float64(f) => self.b.f64(f),
                V::Int128(n) => {
                    self.num.clear();
                    write_i128_bytes(n.get(), &mut self.num);
                    self.b.raw_number(&self.num);
                }
                V::Utf8(b) => self.b.str_bytes(b),
                V::Decimal128 { value, scale, .. } if self.ext => {
                    self.num.clear();
                    write_decimal128_bytes(value.get(), scale, &mut self.num);
                    self.b.raw_number(&self.num);
                }
                V::Date32(d) if self.ext => {
                    self.b
                        .emit_typed(i64::from(d) as u64, 0, NK::Date32, NR::Value);
                }
                V::Timestamp64 { ticks, unit, tz_id } if self.ext => {
                    let u: u32 = match unit {
                        TimeUnit::Second => 0,
                        TimeUnit::Millisecond => 1,
                        TimeUnit::Microsecond => 2,
                        TimeUnit::Nanosecond => 3,
                    };
                    self.b.emit_typed(
                        ticks as u64,
                        (u << 16) | u32::from(tz_id),
                        NK::Timestamp64,
                        NR::Value,
                    );
                }
                V::Binary(b) if self.ext => self.b.bytes(b),
                V::Variant(raw) if self.ext => {
                    let vr = decode_variant_framed(raw)
                        .and_then(|(m, v)| VariantRef::decode(m, v))
                        .unwrap_or(VariantRef::Null);
                    return self.var(vr).map(|()| true);
                }
                V::List(_) | V::Struct(_) => return Ok(false),
                _ => {
                    return Err(WriteError::UnsupportedValue(
                        "unsupported scalar value for tape conversion",
                    ));
                }
            }
            Ok(true)
        }
        fn var(&mut self, vr: VariantRef<'a>) -> Result<(), WriteError> {
            if let Some(v) = vr.as_value_view() {
                return self.view(v).map(|_| ());
            }
            match vr {
                VariantRef::Array(a) => {
                    self.open(false, F::VA(a, 0));
                    Ok(())
                }
                VariantRef::Object(o) => {
                    self.open(true, F::VO(o, 0));
                    Ok(())
                }
                _ => self.view(ValueView::Null).map(|_| ()),
            }
        }
        fn scalar(&mut self, val: &'a ScalarValue) -> Result<(), WriteError> {
            if self.view(val.as_view())? {
                return Ok(());
            }
            match val {
                ScalarValue::List(it) => self.open(false, F::L(it, 0)),
                ScalarValue::Struct(fs) => self.open(true, F::S(fs, 0)),
                _ => unreachable!(),
            }
            Ok(())
        }
    }
    let mut enc = Enc {
        b: TapeBuilder::new(),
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
                enc.b.key_bytes(k.as_bytes());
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
                    enc.b.key_bytes(k);
                    enc.var(v)?;
                }
            }
            F::L(..) | F::VA(..) => {
                enc.st.pop();
                enc.b.end_array();
            }
            F::S(..) | F::VO(..) => {
                enc.st.pop();
                enc.b.end_object();
            }
        }
    }
    enc.b.finish().map_err(|_| WriteError::OutOfMemory)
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
#[allow(dead_code)]
#[inline]
pub(crate) fn tape_style_of(facts: Option<&TreeFacts>, idx: usize) -> Option<FactStyle> {
    u32::try_from(idx).ok().and_then(|i| {
        facts?.facts_for(i).iter().find_map(|e| match e.kind {
            FactKind::Style(st) => Some(st),
            _ => None,
        })
    })
}
#[allow(dead_code)]
pub(crate) fn decode_tape_str(
    tape: &TreeTape<'_>,
    idx: usize,
    buf: &mut Vec<u8>,
) -> Result<String, WriteError> {
    let n = *tape
        .nodes()
        .get(idx)
        .filter(|n| n.kind() == Some(NodeKind::String))
        .ok_or(WriteError::UnsupportedValue("expected string"))?;
    let b = if (n.flags() & node_flags::NEEDS_DECODE) == 0 {
        tape.raw_bytes(n).unwrap_or(&[])
    } else {
        buf.clear();
        if !matches!(tape.decode_string(n, buf), Some(Ok(()))) {
            return Err(WriteError::UnsupportedValue("decode failed"));
        }
        buf.as_slice()
    };
    core::str::from_utf8(b)
        .map(String::from)
        .map_err(|_| WriteError::UnsupportedValue("invalid UTF-8"))
}
#[allow(dead_code)]
pub(crate) fn decode_tape_key(
    tape: &TreeTape<'_>,
    kn: Node,
    sc: &mut Vec<u8>,
) -> Result<String, WriteError> {
    match kn.kind() {
        Some(NodeKind::String) => {
            Ok(String::from_utf8_lossy(decode_tape_str_bytes(tape, kn, sc)).into_owned())
        }
        Some(NodeKind::Int) => {
            let mut s = String::new();
            write_i64_bytes(kn.lo() as i64, &mut s);
            Ok(s)
        }
        Some(NodeKind::Uint) => {
            let mut s = String::new();
            write_u64_bytes(kn.lo(), &mut s);
            Ok(s)
        }
        _ => Err(WriteError::UnsupportedValue("unspellable key")),
    }
}
#[allow(dead_code)]
pub(crate) fn collect_tape_members(
    tape: &TreeTape<'_>,
    oi: usize,
    sort_keys: bool,
    sc: &mut Vec<u8>,
) -> Result<Vec<(String, usize, usize)>, WriteError> {
    let mut ms = Vec::new();
    for_each_obj_pair(tape, oi, |ki, vi| -> Result<(), WriteError> {
        ms.push((decode_tape_key(tape, tape.nodes()[ki], sc)?, ki, vi));
        Ok(())
    })?;
    if sort_keys {
        ms.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    }
    Ok(ms)
}
#[allow(dead_code)]
pub(crate) fn finish_buf_write(
    buf: &[u8],
    out: &mut dyn ByteWrite,
    total: &mut u64,
    dropped: FactMask,
) -> Result<WriteReport, WriteError> {
    out.write_all(buf)?;
    let w = buf.len() as u64;
    *total += w;
    Ok(WriteReport {
        bytes_written: w,
        dropped_facts: dropped,
    })
}
#[allow(dead_code)]
pub(crate) fn format_kv_tape_scalar(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    vn: usize,
    allow_null: bool,
    norm_nz: bool,
    sc: &mut Vec<u8>,
    fmt_str: impl FnOnce(&str, Option<FactStyle>, &mut Vec<u8>),
) -> Result<Vec<u8>, WriteError> {
    let (n, mut o) = (tape.nodes()[vn], Vec::new());
    if write_tape_num_bool(n, false, &mut o) {
        return Ok(o);
    }
    match n.kind() {
        Some(NodeKind::Null) if allow_null => {}
        Some(NodeKind::Float) => {
            let f = f64::from_bits(n.lo());
            if !f.is_finite() {
                return Err(WriteError::UnsupportedValue(
                    "non-finite floats unsupported",
                ));
            }
            write_f64_json_bytes(f, &mut o);
            if norm_nz && o == b"-0" {
                o.remove(0);
            }
        }
        Some(NodeKind::Number) => {
            let r = tape.raw_bytes(n).unwrap_or(&[]);
            o.extend_from_slice(if norm_nz && r == b"-0" { b"0" } else { r });
        }
        Some(NodeKind::String) => {
            let s = decode_tape_str(tape, vn, sc)?;
            fmt_str(&s, tape_style_of(facts, vn), &mut o);
        }
        _ => return Err(WriteError::UnsupportedValue("unsupported value")),
    }
    Ok(o)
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
        let k = decode_tape_str(tape, ki, scratch)?;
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
    Ok(collect_tape_members(tape, obj_idx, sort_keys, scratch)?
        .into_iter()
        .map(|(k, _, vi)| (k, vi))
        .collect())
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
    let ((out, total_bytes), (keep_facts, comment_keep, inline_val_comment)) = (sink, spec);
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
        format_kv_tape_scalar(tape, facts, vi, true, false, sc, |s, st, o| {
            fmt_str(s, st, o)
        })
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
    finish_buf_write(&buf, out, total_bytes, dropped)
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
        if let FactKind::Comment(sp) = e.kind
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

/// Computes the exact [`FactMask`] of semantic facts present across `tape` and optional `facts`.
#[must_use]
#[allow(dead_code)]
#[doc(hidden)]
pub fn present_facts(tape: &TreeTape<'_>, facts: Option<&TreeFacts>) -> FactMask {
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
    pub rows: usize,
    pub payload: Box<dyn core::any::Any + Send>,
}

/// Worker-local builder accumulating borrowed [`VectorBatch`]es into [`EncodedChunk`]s in parallel.
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub trait BatchChunkBuilder: Send {
    fn push_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        done: &mut Vec<EncodedChunk>,
    ) -> Result<(), WriteError>;
    fn finish_chunk(&mut self) -> Result<Option<EncodedChunk>, WriteError>;
}

/// Streaming columnar [`VectorBatch`] writer emitting directly to [`ByteWrite`] in bounded RAM.
#[cfg(feature = "__columnar")]
pub trait FormatBatchWriter: Send {
    /// Target format produced by this writer.
    fn format(&self) -> FormatId;
    /// Initializes the stream with output column names and logical types.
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
    #[doc(hidden)]
    fn new_chunk_builder(&self) -> Option<Box<dyn BatchChunkBuilder>> {
        None
    }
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

    fn ref_json_exp(exp_str: String) -> String {
        let (m, e) = exp_str.split_once('e').unwrap();
        let sign = if e.starts_with('-') { "" } else { "+" };
        alloc::format!("{m}e{sign}{e}")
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
            } else if f.abs() < 9_007_199_254_740_992.0 && (f as i64) as f64 == f {
                alloc::format!("{}", f as i64)
            } else if !(1e-4..1e21).contains(&f.abs()) {
                ref_json_exp(alloc::format!("{f:e}"))
            } else {
                alloc::format!("{f}")
            };
            let (mut got_s, mut got_b) = (String::new(), Vec::new());
            write_f64_json_bytes(f, &mut got_s);
            write_f64_json_bytes(f, &mut got_b);
            assert_eq!(got_s, want_json, "f64 String mismatch for {f:?}");
            assert_eq!(
                core::str::from_utf8(&got_b).unwrap(),
                want_json,
                "f64 Vec mismatch for {f:?}"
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
            let want = if !f.is_finite() {
                String::from("null")
            } else if f == 0.0 {
                String::from("0")
            } else if !(1e-4..1e21).contains(&f.abs()) {
                ref_json_exp(alloc::format!("{f:e}"))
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
            write_date32_bytes(days, &mut s);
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
                write_timestamp64_bytes(ticks, unit, tz, &mut s);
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
                    write_quoted_escaped_str_sink(raw, quote, ascii, &mut out);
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
}
