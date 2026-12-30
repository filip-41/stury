//! Typed model validation, RFC 9457 problem reports, cross-format [`TapeDecode`] / [`TapeEncode`]
//! codecs, and filtered/redacted dumping (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;
use core::marker::PhantomData;

use crate::host::ByteWrite;
use crate::model::tape_sink::{TapeRegs, TapeSink};
use crate::model::write::{
    FormatWriter, WriteError, WriteReport, encode_base64_std, write_date32_bytes,
    write_decimal128_bytes, write_f64_json_bytes, write_i64_bytes, write_i128_bytes,
    write_json_escaped_str, write_timestamp64_raw_bytes, write_u64_bytes,
};
use crate::model::{
    DemandSink, DocElemRoots, Node, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction,
    TreeTape, node_flags,
};

const MAX_TAPE_DEPTH: usize = 256;

/// Single field or model validation failure with RFC 6901 JSON Pointer location.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationIssue {
    /// RFC 6901 JSON Pointer locating the failing field (e.g. `"/email"`, `""` for root).
    pub pointer: String,
    /// Stable machine-readable rule code (e.g. `"min_length"`, `"format"`, `"minimum"`).
    pub code: &'static str,
    /// Human-readable description of the violation.
    pub message: String,
    /// Optional zero-based byte offset in the input document.
    pub offset: Option<usize>,
}

/// List of collected [`ValidationIssue`]s (re-exported for `no_std`-compatible derive expansion).
pub type IssueList = Vec<ValidationIssue>;

/// RFC 9457 `application/problem+json` report collecting every validation or decode error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProblemReport {
    /// HTTP-compatible status code (`422` for validation failures, `400` for decode errors).
    pub status: u16,
    /// Short human-readable summary of the problem type.
    pub title: String,
    /// Human-readable explanation specific to this occurrence.
    pub detail: String,
    /// Every collected issue (validation never stops at the first violation).
    pub issues: Vec<ValidationIssue>,
}

/// Options controlling filtered and redacted model serialization.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DumpOptions<'a> {
    /// Omit object fields whose value is `null` (`Option::None`).
    pub exclude_none: bool,
    /// Omit object fields whose value equals their default (`null`, `false`, `0`, `""`, `[]`, `{}`).
    pub exclude_defaults: bool,
    /// RFC 6901 JSON Pointer paths replaced by `redaction_mask` (e.g. `&["/password"]`).
    pub redact_paths: &'a [&'a str],
    /// Replacement mask string emitted for redacted paths (default `"[REDACTED]"`).
    pub redaction_mask: &'a str,
}

impl ProblemReport {
    /// Builds a `422 Unprocessable Content` validation report from collected `issues`.
    #[must_use]
    pub fn validation(issues: Vec<ValidationIssue>) -> Self {
        let d = if issues.len() == 1 {
            issues[0].message.clone()
        } else {
            format!("{} validation errors", issues.len())
        };
        Self {
            status: 422,
            title: String::from("Validation Failed"),
            detail: d,
            issues,
        }
    }
    /// Builds a `400 Bad Request` report from a [`ParseError`].
    #[must_use]
    pub fn decode_error(err: ParseError) -> Self {
        let m = err.to_string();
        let i =
            ValidationIssue::new("", "decode_error", m.clone()).with_offset(err.offset as usize);
        Self {
            status: 400,
            title: String::from("Decode Failed"),
            detail: m,
            issues: vec![i],
        }
    }
    /// Appends an additional [`ValidationIssue`].
    #[inline]
    pub fn push(&mut self, issue: ValidationIssue) {
        self.issues.push(issue);
    }
    /// Returns `true` if no issues are recorded.
    #[inline]
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.issues.is_empty()
    }
    /// Serializes this report as RFC 9457 `application/problem+json`.
    #[must_use]
    pub fn to_rfc9457_json(&self) -> String {
        let mut o = Vec::with_capacity(128 + self.issues.len() * 64);
        let ps = |o: &mut Vec<u8>, k: &[u8], v: &str| {
            o.extend_from_slice(k);
            write_json_escaped_str(v.as_bytes(), false, o);
        };
        ps(&mut o, br#"{"type":"about:blank","title":"#, &self.title);
        o.extend_from_slice(br#","status":"#);
        write_u64_bytes(u64::from(self.status), &mut o);
        ps(&mut o, br#","detail":"#, &self.detail);
        o.extend_from_slice(br#","errors":["#);
        for (i, iss) in self.issues.iter().enumerate() {
            let pfx: &[u8] = if i > 0 {
                br#",{"pointer":"#
            } else {
                br#"{"pointer":"#
            };
            ps(&mut o, pfx, &iss.pointer);
            ps(&mut o, br#","code":"#, iss.code);
            ps(&mut o, br#","message":"#, &iss.message);
            if let Some(off) = iss.offset {
                o.extend_from_slice(br#","offset":"#);
                write_u64_bytes(off as u64, &mut o);
            }
            o.push(b'}');
        }
        o.extend_from_slice(b"]}");
        String::from_utf8(o).unwrap_or_default()
    }
}

/// Appends an RFC 6901 JSON Pointer token (`~` -> `~0`, `/` -> `~1`) onto `prefix`.
#[doc(hidden)]
#[must_use]
pub fn join_pointer(prefix: &str, seg: &str) -> String {
    crate::model::pointer::join(prefix, seg)
}

/// Concatenates a parent JSON Pointer prefix with a relative issue pointer (used by `stury-derive`).
#[doc(hidden)]
#[inline]
#[must_use]
pub fn prefix_pointer(prefix: &str, child: &str) -> String {
    format!("{prefix}{child}")
}

/// Extracts a string slice for string-level model validators (skips `Option::None`).
#[doc(hidden)]
pub trait AsModelStr {
    /// Returns the underlying `&str`, or `None` for an unset `Option`.
    fn as_model_str(&self) -> Option<&str>;
}
/// Extracts a numeric `f64` for numeric model validators (skips `Option::None`).
#[doc(hidden)]
pub trait AsModelNum {
    /// Returns the numeric value as `f64`, or `None` for an unset `Option`.
    fn as_model_f64(&self) -> Option<f64>;
}
/// Extracts an item count for collection model validators (skips `Option::None`).
#[doc(hidden)]
pub trait AsModelItems {
    /// Returns the item count, or `None` for an unset `Option`.
    fn model_item_len(&self) -> Option<usize>;
}

macro_rules! impl_model_support {
    (str: $($t:ty => |$s:ident| $e:expr),*; num: $($nt:ty),*; wrap: $($tr:ident :: $m:ident -> $r:ty),*;
     items: $([$($g:tt)*] $it:ty => |$x:ident| $ie:expr),*;
     vals: $($(#[$doc:meta])* fn $vfn:ident ($v:ident : $vt:ty, $p:ident : $pt:ty) code $code:literal ok $ok:expr => $msg:expr;)*) => {
        impl ValidationIssue {
            /// Creates a new [`ValidationIssue`] with no byte offset.
            #[inline] #[must_use] pub fn new(pointer: impl Into<String>, code: &'static str, msg: impl Into<String>) -> Self { Self { pointer: pointer.into(), code, message: msg.into(), offset: None } }
            /// Attaches a zero-based byte `offset` to this issue.
            #[inline] #[must_use] pub const fn with_offset(mut self, offset: usize) -> Self { self.offset = Some(offset); self }
        }
        impl From<ParseError> for ProblemReport { #[inline] fn from(e: ParseError) -> Self { Self::decode_error(e) } }
        impl fmt::Display for ProblemReport { fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{} ({}): {}", self.title, self.status, self.detail) } }
        impl core::error::Error for ProblemReport {}
        impl Default for DumpOptions<'static> { #[inline] fn default() -> Self { Self::new() } }
        impl DumpOptions<'static> {
            /// Creates default [`DumpOptions`] (`redaction_mask = "[REDACTED]"`).
            #[inline] #[must_use] pub const fn new() -> Self { Self { exclude_none: false, exclude_defaults: false, redact_paths: &[], redaction_mask: "[REDACTED]" } }
        }
        $(impl AsModelStr for $t { #[inline] fn as_model_str(&self) -> Option<&str> { let $s = self; $e } })*
        $(impl AsModelNum for $nt { #[inline] fn as_model_f64(&self) -> Option<f64> { Some(*self as f64) } })*
        $(impl<$($g)*> AsModelItems for $it { #[inline] fn model_item_len(&self) -> Option<usize> { let $x = self; Some($ie) } })*
        $(impl<T: $tr + ?Sized> $tr for Box<T> { #[inline] fn $m(&self) -> $r { (**self).$m() } }
          impl<T: $tr> $tr for Option<T> { #[inline] fn $m(&self) -> $r { self.as_ref().and_then($tr::$m) } })*
        $($(#[$doc])* pub fn $vfn($v: $vt, $p: $pt, pointer: &str, out: &mut Vec<ValidationIssue>) { let ok: bool = $ok; if !ok { out.push(ValidationIssue::new(pointer, $code, $msg)); } })*
    };
}
impl_model_support! {
    str: str => |s| Some(s), &str => |s| Some(s), String => |s| Some(s.as_str()), Cow<'_, str> => |s| Some(s.as_ref());
    num: i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, f32, f64;
    wrap: AsModelStr::as_model_str -> Option<&str>, AsModelNum::as_model_f64 -> Option<f64>, AsModelItems::model_item_len -> Option<usize>;
    items: [T] [T] => |x| x.len(), [T] Vec<T> => |x| x.len(), [T, const N: usize] [T; N] => |_x| N, [K, V] BTreeMap<K, V> => |x| x.len();
    vals:
    /// Validates that `val` contains at least `min` Unicode scalar values.
    fn validate_min_len(val: &str, min: usize) code "min_length" ok val.chars().count() >= min => format!("length {} is less than minimum {min}", val.chars().count());
    /// Validates that `val` contains at most `max` Unicode scalar values.
    fn validate_max_len(val: &str, max: usize) code "max_length" ok val.chars().count() <= max => format!("length {} exceeds maximum {max}", val.chars().count());
    /// Validates `val >= min` (rejects `NaN`).
    fn validate_minimum(val: f64, min: f64) code "minimum" ok val >= min => format!("value {val} is less than minimum {min}");
    /// Validates `val <= max` (rejects `NaN`).
    fn validate_maximum(val: f64, max: f64) code "maximum" ok val <= max => format!("value {val} exceeds maximum {max}");
    /// Validates `val > min` (rejects `NaN`).
    fn validate_exclusive_minimum(val: f64, min: f64) code "exclusive_minimum" ok val > min => format!("value {val} must be strictly greater than {min}");
    /// Validates `val < max` (rejects `NaN`).
    fn validate_exclusive_maximum(val: f64, max: f64) code "exclusive_maximum" ok val < max => format!("value {val} must be strictly less than {max}");
    /// Validates that `val` is a multiple of `step` (`step > 0`).
    fn validate_multiple_of(val: f64, step: f64) code "multiple_of" ok step > 0.0 && step.is_finite() && val.is_finite() && { let r = (val % step).abs(); let e = step * 1e-9; r <= e || (step - r).abs() <= e } => format!("value {val} is not a multiple of {step}");
    /// Validates that a collection has at least `min` items.
    fn validate_min_items(len: usize, min: usize) code "min_items" ok len >= min => format!("item count {len} is less than minimum {min}");
    /// Validates that a collection has at most `max` items.
    fn validate_max_items(len: usize, max: usize) code "max_items" ok len <= max => format!("item count {len} exceeds maximum {max}");
    /// Validates `val` against a pure `no_std` pattern (`^`, `$`, `.`, `*`, `+`, `?`, `[a-z]`, `\d`, `\w`, `\s`).
    fn validate_pattern(val: &str, pattern: &str) code "pattern" ok matches_pattern(val, pattern) => format!("value does not match pattern `{pattern}`");
    /// Validates `val` against a built-in format (`email`, `uri`, `uuid`, `ipv4`, `ipv6`, `date`, `date-time`, `hostname`).
    fn validate_format(val: &str, format: &str) code "format" ok is_valid_format(val, format) => format!("value is not a valid `{format}`");
}

/// Returns `true` when `val` conforms to `format` (`email`, `uri`, `uuid`, `ipv4`, `ipv6`,
/// `date`, `date-time`, `hostname`, and standard RFC format names).
#[must_use]
pub(crate) fn is_valid_format(val: &str, format: &str) -> bool {
    if format == "email" {
        return val.rsplit_once('@').is_some_and(|(_, d)| d.contains('.'))
            && crate::model::format_validate::valid_email(val, false);
    }
    crate::model::format_validate::valid_format_name(val, format)
}

fn matches_pattern(val: &str, pat: &str) -> bool {
    #[cfg(feature = "__regex")]
    if let Ok(re) = regex_automata::nfa::thompson::pikevm::PikeVM::new(pat) {
        let mut cache = re.create_cache();
        return re.is_match(&mut cache, val);
    }
    fn step(p: &[char], t: &[char], a_e: bool, lim: &mut usize) -> bool {
        if *lim == 0 {
            return false;
        }
        *lim -= 1;
        if p.is_empty() {
            return !a_e || t.is_empty();
        }
        let end = match p[0] {
            '\\' if p.len() > 1 => 2,
            '[' => {
                let off = 1 + usize::from(p.get(1) == Some(&'^'));
                let Some(k) = p[off..].iter().position(|&c| c == ']') else {
                    return false;
                };
                off + k + 1
            }
            _ => 1,
        };
        let (atom, rest) = (&p[..end], &p[end..]);
        let hit = |c: char| match atom {
            ['.'] => c != '\n',
            ['\\', 'd'] => c.is_ascii_digit(),
            ['\\', 'w'] => c.is_ascii_alphanumeric() || c == '_',
            ['\\', 's'] => c.is_ascii_whitespace(),
            ['\\', x] | [x] => c == *x,
            ['[', inner @ .., ']'] => {
                let (neg, mut s) = inner
                    .strip_prefix(&['^'])
                    .map_or((false, inner), |r| (true, r));
                let mut ok = false;
                while let Some(&a) = s.first() {
                    if let [_, '-', b, tail @ ..] = s {
                        (ok, s) = (ok || (a..=*b).contains(&c), tail);
                    } else {
                        (ok, s) = (ok || c == a, &s[1..]);
                    }
                }
                ok ^ neg
            }
            _ => false,
        };
        match rest.first().copied() {
            Some('*') => {
                step(&rest[1..], t, a_e, lim)
                    || t.first()
                        .is_some_and(|&c| hit(c) && step(p, &t[1..], a_e, lim))
            }
            Some('+') => t.first().is_some_and(|&c| {
                hit(c) && (step(&rest[1..], &t[1..], a_e, lim) || step(p, &t[1..], a_e, lim))
            }),
            Some('?') => {
                step(&rest[1..], t, a_e, lim)
                    || t.first()
                        .is_some_and(|&c| hit(c) && step(&rest[1..], &t[1..], a_e, lim))
            }
            _ => t
                .first()
                .is_some_and(|&c| hit(c) && step(rest, &t[1..], a_e, lim)),
        }
    }
    let (p, a_s) = pat.strip_prefix('^').map_or((pat, false), |r| (r, true));
    let (p, a_e) = p
        .strip_suffix('$')
        .filter(|r| !r.ends_with('\\'))
        .map_or((p, false), |r| (r, true));
    let (ps, tx): (Vec<char>, Vec<char>) = (p.chars().collect(), val.chars().collect());
    let mut lim = 16_384;
    if a_s {
        step(&ps, &tx, a_e, &mut lim)
    } else {
        (0..=tx.len()).any(|i| step(&ps, &tx[i..], a_e, &mut lim))
    }
}

/// Safe, `no_std` builder producing an owned [`TreeTape<'static>`] for any [`FormatWriter`].
#[doc(hidden)]
pub struct TapeBuilder {
    sink: TapeSink<'static>,
    regs: TapeRegs,
    depth: usize,
    err: Option<ParseError>,
}
impl Default for TapeBuilder {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}
macro_rules! tb_fns { ($($(#[$m:meta])* fn $name:ident ($($a:ident : $t:ty),*) => |$s:ident| $body:expr;)*) => {
    impl TapeBuilder {
        /// Creates an empty [`TapeBuilder`].
        #[must_use] pub fn new() -> Self { Self::with_capacity(32) }
        /// Creates an empty [`TapeBuilder`] pre-sized for `nodes` tape entries.
        #[must_use] pub fn with_capacity(nodes: usize) -> Self { let mut sink = TapeSink::with_capacity(b"", nodes.max(32)); let regs = sink.init_regs(); Self { sink, regs, depth: 0, err: None } }
        #[inline] fn step(&mut self, (regs, act): (TapeRegs, SinkAction)) { self.regs = regs; if act == SinkAction::Abort && self.err.is_none() { self.err = Some(ParseError::new(0, self.sink.failure_kind().unwrap_or(ParseErrorKind::SinkAborted))); } }
        #[inline] fn emit(&mut self, p: u64, b: Option<(&[u8], u16)>, k: NodeKind, role: NodeRole) { if self.err.is_none() { let r = match b { Some((sl, fl)) => self.sink.on_scalar_bytes(self.regs, sl, k, role, fl), None => self.sink.on_typed_scalar(self.regs, p, 0, k, role, 0) }; self.step(r); } }
        #[inline] fn emit_typed(&mut self, lo: u64, meta: u32, k: NodeKind, role: NodeRole) { if self.err.is_none() { let r = self.sink.on_typed_scalar(self.regs, lo, meta, k, role, 0); self.step(r); } }
        #[inline] fn container(&mut self, k: NodeKind, open: bool) {
            if self.err.is_some() { return; }
            if open && self.depth >= MAX_TAPE_DEPTH { self.err = Some(ParseError::new(0, ParseErrorKind::DepthExceeded)); }
            else if open { self.depth += 1; let r = self.sink.on_open(self.regs, 0, k, NodeRole::Value); self.step(r); }
            else if self.depth > 0 { self.depth -= 1; let r = self.sink.on_close(self.regs, 0, k); self.step(r); }
        }
        /// Finalizes and returns the built [`TreeTape<'static>`].
        pub fn finish(mut self) -> Result<TreeTape<'static>, ParseError> { self.sink.finish_regs(self.regs); if let Some(e) = self.err { return Err(e); } self.sink.finish(0) }
        $($(#[$m])* #[inline] pub fn $name(&mut self $(, $a: $t)*) { let $s = self; $body })*
    }
}; }
tb_fns! {
    /// Appends a `null` value node.
    fn null() => |s| s.emit(0, None, NodeKind::Null, NodeRole::Value);
    /// Appends a boolean value node.
    fn bool(v: bool) => |s| s.emit(u64::from(v), None, if v { NodeKind::True } else { NodeKind::False }, NodeRole::Value);
    /// Appends a signed 64-bit integer value node.
    fn i64(v: i64) => |s| s.emit(v as u64, None, NodeKind::Int, NodeRole::Value);
    /// Appends an unsigned 64-bit integer value node.
    fn u64(v: u64) => |s| s.emit(v, None, NodeKind::Uint, NodeRole::Value);
    /// Appends an IEEE-754 `f64` value node.
    fn f64(v: f64) => |s| s.emit(v.to_bits(), None, NodeKind::Float, NodeRole::Value);
    /// Appends a UTF-8 string value node.
    fn str(st: &str) => |s| s.emit(0, Some((st.as_bytes(), if st.is_ascii() { node_flags::PURE_ASCII } else { 0 })), NodeKind::String, NodeRole::Value);
    /// Appends a raw binary byte-slice value node.
    fn bytes(b: &[u8]) => |s| s.emit(0, Some((b, 0)), NodeKind::Bytes, NodeRole::Value);
    /// Appends a UTF-8 object member key node inside an open object.
    fn key(k: &str) => |s| s.emit(0, Some((k.as_bytes(), if k.is_ascii() { node_flags::PURE_ASCII } else { 0 })), NodeKind::String, NodeRole::Key);
    /// Opens an array container (`[...]`).
    fn begin_array() => |s| s.container(NodeKind::Array, true);
    /// Closes the innermost open array container.
    fn end_array() => |s| s.container(NodeKind::Array, false);
    /// Opens an object container (`{...}`).
    fn begin_object() => |s| s.container(NodeKind::Object, true);
    /// Closes the innermost open object container.
    fn end_object() => |s| s.container(NodeKind::Object, false);
    /// Appends a signed 128-bit integer node (`Int` when in `i64` range, else canonical decimal).
    fn i128(v: i128) => |s| if let Ok(iv) = i64::try_from(v) { s.i64(iv); } else { let mut b = Vec::with_capacity(40); write_i128_bytes(v, &mut b); s.emit(0, Some((&b, node_flags::PURE_ASCII)), NodeKind::Number, NodeRole::Value); };
    /// Appends an unsigned 128-bit integer node (`Uint` when in `u64` range, else canonical decimal).
    fn u128(v: u128) => |s| if let Ok(uv) = u64::try_from(v) { s.u64(uv); } else { let st = v.to_string(); s.emit(0, Some((st.as_bytes(), node_flags::PURE_ASCII)), NodeKind::Number, NodeRole::Value); };
}

#[inline]
fn resolve_node(tp: &TreeTape<'_>, idx: usize) -> Option<(usize, Node)> {
    let nodes = tp.nodes();
    let n = *nodes.get(idx)?;
    if n.kind() == Some(NodeKind::Document)
        && let DocElemRoots::Single(el) = tp.doc_element_roots(idx)
    {
        return Some((el, nodes[el]));
    }
    Some((idx, n))
}

#[inline]
fn node_end(tp: &TreeTape<'_>, idx: usize, n: Node) -> usize {
    idx.saturating_add(n.n() as usize).min(tp.nodes().len())
}

fn decode_str_node<'de>(tp: &'de TreeTape<'de>, idx: usize) -> Option<Cow<'de, str>> {
    let (_, n) = resolve_node(tp, idx)?;
    match n.kind() {
        Some(NodeKind::String | NodeKind::Text | NodeKind::Attr)
            if (n.flags() & node_flags::NEEDS_DECODE) == 0 =>
        {
            core::str::from_utf8(tp.raw_bytes(n)?)
                .ok()
                .map(Cow::Borrowed)
        }
        Some(NodeKind::String | NodeKind::Text | NodeKind::Attr) => {
            let mut b = Vec::new();
            tp.decode_string(n, &mut b)?.ok()?;
            String::from_utf8(b).ok().map(Cow::Owned)
        }
        Some(k @ (NodeKind::Date32 | NodeKind::Timestamp64 | NodeKind::Decimal64)) => {
            let mut s = String::new();
            match k {
                NodeKind::Date32 => write_date32_bytes(n.lo() as i32, &mut s),
                NodeKind::Timestamp64 => write_timestamp64_raw_bytes(
                    n.lo() as i64,
                    ((n.n() >> 16) & 3) as u8,
                    (n.n() & 0xFFFF) as u16,
                    &mut s,
                ),
                _ => write_decimal128_bytes(
                    i128::from(n.lo() as i64),
                    ((n.n() >> 8) & 0xFF) as i8,
                    &mut s,
                ),
            }
            Some(Cow::Owned(s))
        }
        _ => None,
    }
}

fn decode_key_str<'de>(tp: &'de TreeTape<'de>, idx: usize) -> Option<Cow<'de, str>> {
    let n = *tp.nodes().get(idx)?;
    match n.kind() {
        Some(NodeKind::Null) => Some(Cow::Borrowed("null")),
        Some(NodeKind::True) => Some(Cow::Borrowed("true")),
        Some(NodeKind::False) => Some(Cow::Borrowed("false")),
        Some(NodeKind::Int) => Some(Cow::Owned((n.lo() as i64).to_string())),
        Some(NodeKind::Uint) => Some(Cow::Owned(n.lo().to_string())),
        Some(NodeKind::Number) => core::str::from_utf8(tp.raw_bytes(n)?)
            .ok()
            .map(Cow::Borrowed),
        _ => decode_str_node(tp, idx),
    }
}

/// Format-agnostic decoding from any [`TreeTape`] (JSON, YAML, TOML, XML, CBOR, MsgPack, etc.).
pub trait TapeDecode: Sized {
    /// Decodes `Self` from node `idx` inside `tape`.
    fn decode_tape(tape: &TreeTape<'_>, idx: usize) -> Result<Self, ParseError>;
    /// Decodes `Self` from the root (index `0`) of `tape`.
    #[inline]
    fn from_tape(tape: &TreeTape<'_>) -> Result<Self, ParseError> {
        Self::decode_tape(tape, 0)
    }
}

/// Format-agnostic encoding into a [`TapeBuilder`] / [`TreeTape`] for any [`FormatWriter`].
pub trait TapeEncode {
    /// Emits `self` into `builder`.
    fn encode_tape(&self, builder: &mut TapeBuilder);
    /// Materializes `self` as an owned [`TreeTape<'static>`].
    #[inline]
    fn to_tape(&self) -> Result<TreeTape<'static>, ParseError> {
        let mut b = TapeBuilder::new();
        self.encode_tape(&mut b);
        b.finish()
    }
    /// Writes `self` using any streaming [`FormatWriter`] (JSON, YAML, TOML, CBOR, MsgPack, etc.).
    fn write_to<W: FormatWriter + ?Sized>(
        &self,
        writer: &mut W,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let t = self
            .to_tape()
            .map_err(|_| WriteError::UnsupportedValue("failed to build tape"))?;
        write_tape_to_writer(&t, writer, out)
    }
}

pub(crate) fn write_tape_to_writer<W: FormatWriter + ?Sized>(
    t: &TreeTape<'_>,
    w: &mut W,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    let (r1, r2) = (w.write_tree(t, None, out)?, w.finish(out)?);
    Ok(WriteReport {
        bytes_written: r1.bytes_written + r2.bytes_written,
        dropped_facts: r1.dropped_facts | r2.dropped_facts,
    })
}

macro_rules! impl_tape_codecs {
    (signed: $($t:ty),+; unsigned: $($u:ty),+; float: $($f:ty),+; str_enc: $($se:ty),+;
     null: $([$($ng:ident),*] $nt:ty => $nv:expr);*; deref: $($dt:ty),+;
     slice: $([$($sg:tt)*] $st:ty),+; tuples: $(($($idx:tt : $T:ident),+)),*) => {
        $(impl TapeEncode for $t { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { b.i128(*self as i128); } }
          impl TapeDecode for $t { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { tape_node_to_compact_json(tp, i).parse().map_err(|_| ParseError::new(0, ParseErrorKind::InvalidNumber)) } })+
        $(impl TapeEncode for $u { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { b.u128(*self as u128); } }
          impl TapeDecode for $u { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { tape_node_to_compact_json(tp, i).parse().map_err(|_| ParseError::new(0, ParseErrorKind::InvalidNumber)) } })+
        $(impl TapeEncode for $f { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { if self.is_finite() { b.f64(*self as f64); } else { b.null(); } } }
          impl TapeDecode for $f { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { tape_node_to_compact_json(tp, i).parse::<Self>().ok().filter(|v| v.is_finite()).ok_or_else(|| ParseError::new(0, ParseErrorKind::InvalidNumber)) } })+
        $(impl TapeEncode for $se { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { b.str(self); } })+
        $(impl<$($ng),*> TapeEncode for $nt { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { b.null(); } }
          impl<$($ng),*> TapeDecode for $nt { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { if is_null_node(tp, i) { Ok($nv) } else { Err(ParseError::new(0, ParseErrorKind::UnexpectedByte)) } } })*
        $(impl<T: TapeEncode + ?Sized> TapeEncode for $dt { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { (**self).encode_tape(b); } })+
        $(impl<T: TapeEncode $($sg)*> TapeEncode for $st { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { self.as_slice().encode_tape(b); } })+
        $(impl<$($T: TapeEncode),+> TapeEncode for ($($T,)+) { fn encode_tape(&self, b: &mut TapeBuilder) { b.begin_array(); $(self.$idx.encode_tape(b);)+ b.end_array(); } })*
        impl TapeEncode for bool { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { b.bool(*self); } }
        impl TapeDecode for bool { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { match resolve_node(tp, i).and_then(|(_, n)| n.kind()) { Some(NodeKind::True) => Ok(true), Some(NodeKind::False) => Ok(false), _ => Err(ParseError::new(0, ParseErrorKind::UnexpectedByte)) } } }
        impl TapeDecode for String { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { decode_str_node(tp, i).map(Cow::into_owned).ok_or_else(|| ParseError::new(0, ParseErrorKind::UnexpectedByte)) } }
        impl TapeEncode for char { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { let mut buf = [0u8; 4]; b.str(self.encode_utf8(&mut buf)); } }
        impl<T: TapeEncode> TapeEncode for Option<T> { #[inline] fn encode_tape(&self, b: &mut TapeBuilder) { match self { Some(v) => v.encode_tape(b), None => b.null() } } }
        impl<T: TapeDecode> TapeDecode for Option<T> { fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { if is_null_node(tp, i) { Ok(None) } else { T::decode_tape(tp, i).map(Some) } } }
        impl<T: TapeDecode> TapeDecode for Box<T> { #[inline] fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> { T::decode_tape(tp, i).map(Self::new) } }
        impl<T: TapeEncode> TapeEncode for [T] { fn encode_tape(&self, b: &mut TapeBuilder) { b.begin_array(); for x in self { x.encode_tape(b); } b.end_array(); } }
        impl<T: TapeDecode> TapeDecode for Vec<T> {
            fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> {
                let (idx, n) = resolve_node(tp, i).filter(|(_, n)| n.kind() == Some(NodeKind::Array)).ok_or_else(|| ParseError::new(0, ParseErrorKind::UnexpectedByte))?;
                let (end, mut cur, mut out) = (node_end(tp, idx, n), idx + 1, Self::new());
                while cur < end { out.push(T::decode_tape(tp, cur)?); cur = tp.next_sibling(cur); }
                Ok(out)
            }
        }
        impl<K: AsRef<str>, V: TapeEncode> TapeEncode for BTreeMap<K, V> { fn encode_tape(&self, b: &mut TapeBuilder) { b.begin_object(); for (k, v) in self { b.key(k.as_ref()); v.encode_tape(b); } b.end_object(); } }
        impl<V: TapeDecode> TapeDecode for BTreeMap<String, V> {
            fn decode_tape(tp: &TreeTape<'_>, i: usize) -> Result<Self, ParseError> {
                let (idx, n) = resolve_node(tp, i).filter(|(_, n)| n.kind() == Some(NodeKind::Object)).ok_or_else(|| ParseError::new(0, ParseErrorKind::UnexpectedByte))?;
                let (end, mut ki, mut out) = (node_end(tp, idx, n), idx + 1, Self::new());
                while ki < end {
                    let vi = tp.next_sibling(ki);
                    if vi >= end { break; }
                    let k = decode_key_str(tp, ki).ok_or_else(|| ParseError::new(0, ParseErrorKind::UnexpectedByte))?;
                    out.insert(k.into_owned(), V::decode_tape(tp, vi)?);
                    ki = tp.next_sibling(vi);
                }
                Ok(out)
            }
        }
    };
}
impl_tape_codecs! {
    signed: i8, i16, i32, i64, i128, isize; unsigned: u8, u16, u32, u64, u128, usize; float: f32, f64;
    str_enc: str, String, Cow<'_, str>;
    null: [] () => (); [T] PhantomData<T> => PhantomData;
    deref: &T, Box<T>; slice: [] Vec<T>, [, const N: usize] [T; N];
    tuples: (0: T0), (0: T0, 1: T1), (0: T0, 1: T1, 2: T2), (0: T0, 1: T1, 2: T2, 3: T3), (0: T0, 1: T1, 2: T2, 3: T3, 4: T4), (0: T0, 1: T1, 2: T2, 3: T3, 4: T4, 5: T5), (0: T0, 1: T1, 2: T2, 3: T3, 4: T4, 5: T5, 6: T6), (0: T0, 1: T1, 2: T2, 3: T3, 4: T4, 5: T5, 6: T6, 7: T7)
}

#[inline]
fn is_null_node(tp: &TreeTape<'_>, idx: usize) -> bool {
    resolve_node(tp, idx).is_some_and(|(idx, n)| {
        n.kind() == Some(NodeKind::Null)
            || (n.kind() == Some(NodeKind::Document)
                && tp.doc_element_roots(idx) == DocElemRoots::Empty)
    })
}

fn is_default_tape_node(tp: &TreeTape<'_>, idx: usize) -> bool {
    resolve_node(tp, idx).is_some_and(|(idx, n)| match n.kind() {
        Some(NodeKind::Null | NodeKind::False) => true,
        Some(NodeKind::Document) => tp.doc_element_roots(idx) == DocElemRoots::Empty,
        Some(NodeKind::Int | NodeKind::Uint) => n.lo() == 0,
        Some(NodeKind::Float) => f64::from_bits(n.lo()) == 0.0,
        Some(NodeKind::Number) => tp
            .raw_bytes(n)
            .and_then(|b| core::str::from_utf8(b).ok())
            .is_some_and(|s| s == "0" || s == "-0" || s.parse::<f64>() == Ok(0.0)),
        Some(NodeKind::String) => decode_str_node(tp, idx).is_some_and(|s| s.is_empty()),
        Some(NodeKind::Bytes) => tp.raw_bytes(n).is_some_and(<[u8]>::is_empty),
        Some(NodeKind::Array | NodeKind::Object) => tp.container_len(idx as u32) == Some(0),
        _ => false,
    })
}

/// Returns `true` when the subtrees at `ai` and `bi` encode to the same canonical JSON value.
#[doc(hidden)]
#[inline]
#[must_use]
pub fn tape_eq(a: &TreeTape<'_>, ai: usize, b: &TreeTape<'_>, bi: usize) -> bool {
    tape_node_to_compact_json(a, ai) == tape_node_to_compact_json(b, bi)
}

enum Dst<'a> {
    Tape(&'a mut TapeBuilder),
    Json(&'a mut Vec<u8>),
}
macro_rules! dst_fn { ($($f:ident ($($a:ident : $t:ty),*) => t |$b:ident| $tb:expr, j |$o:ident| $jb:expr;)*) => {
    impl Dst<'_> { $(fn $f(&mut self $(, $a: $t)*) { match self { Self::Tape($b) => $tb, Self::Json(r) => { let $o: &mut Vec<u8> = r; $jb } } })* }
}; }
dst_fn! {
    null() => t |b| b.null(), j |o| o.extend_from_slice(b"null");
    bool(v: bool) => t |b| b.bool(v), j |o| o.extend_from_slice(if v { b"true" } else { b"false" });
    i64(v: i64) => t |b| b.i64(v), j |o| write_i64_bytes(v, o);
    u64(v: u64) => t |b| b.u64(v), j |o| write_u64_bytes(v, o);
    f64(v: f64) => t |b| b.f64(v), j |o| write_f64_json_bytes(v, o);
    date32(days: i32) => t |b| b.emit_typed(i64::from(days) as u64, 0, NodeKind::Date32, NodeRole::Value), j |o| { o.push(b'"'); write_date32_bytes(days, o); o.push(b'"'); };
    timestamp64(lo: u64, meta: u32) => t |b| b.emit_typed(lo, meta, NodeKind::Timestamp64, NodeRole::Value), j |o| { o.push(b'"'); write_timestamp64_raw_bytes(lo as i64, ((meta >> 16) & 3) as u8, meta as u16, o); o.push(b'"'); };
    decimal64(lo: u64, meta: u32) => t |b| b.emit_typed(lo, meta, NodeKind::Decimal64, NodeRole::Value), j |o| write_decimal128_bytes(i128::from(lo as i64), (meta >> 8) as i8, o);
    num(r: &[u8]) => t |b| b.emit(0, Some((r, node_flags::PURE_ASCII)), NodeKind::Number, NodeRole::Value), j |o| o.extend_from_slice(r);
    str(s: &str) => t |b| b.str(s), j |o| write_json_escaped_str(s.as_bytes(), false, o);
    bytes(r: &[u8]) => t |b| b.bytes(r), j |o| { let mut s = String::new(); encode_base64_std(r, &mut s); write_json_escaped_str(s.as_bytes(), false, o); };
    arr(op: bool) => t |b| if op { b.begin_array() } else { b.end_array() }, j |o| o.push(if op { b'[' } else { b']' });
    obj(op: bool) => t |b| if op { b.begin_object() } else { b.end_object() }, j |o| o.push(if op { b'{' } else { b'}' });
    comma() => t |_b| {}, j |o| o.push(b',');
    key(k: &str, first: bool) => t |b| { let _ = first; b.key(k); }, j |o| { if !first { o.push(b','); } write_json_escaped_str(k.as_bytes(), false, o); o.push(b':'); };
}

fn walk_tape(
    tp: &TreeTape<'_>,
    root_idx: usize,
    root_ptr: &str,
    cfg: Option<(&DumpOptions<'_>, &[&str], &[&str])>,
    dst: &mut Dst<'_>,
) {
    enum XmlEntry {
        Text(String),
        Single(String, usize),
        Multi(String, Vec<usize>),
    }
    enum WalkFrame {
        Array {
            cur: usize,
            end: usize,
            i: usize,
            ptr: String,
        },
        Object {
            ki: usize,
            end: usize,
            first: bool,
            ptr: String,
        },
        Entries {
            entries: Vec<XmlEntry>,
            first: bool,
            ptr: String,
        },
        IdxList {
            indices: Vec<usize>,
            idx: usize,
            ptr: String,
        },
    }

    fn visit_node(
        tp: &TreeTape<'_>,
        idx: usize,
        ptr: String,
        cfg: Option<(&DumpOptions<'_>, &[&str], &[&str])>,
        dst: &mut Dst<'_>,
        stack: &mut Vec<WalkFrame>,
    ) {
        if let Some((o, xr, _)) = cfg
            && (o.redact_paths.contains(&ptr.as_str()) || xr.contains(&ptr.as_str()))
        {
            dst.str(o.redaction_mask);
            return;
        }
        let Some((idx, n)) = resolve_node(tp, idx) else {
            dst.null();
            return;
        };
        let end = node_end(tp, idx, n);
        match n.kind() {
            Some(NodeKind::Null) => dst.null(),
            Some(NodeKind::False) => dst.bool(false),
            Some(NodeKind::True) => dst.bool(true),
            Some(NodeKind::Int) => dst.i64(n.lo() as i64),
            Some(NodeKind::Uint) => dst.u64(n.lo()),
            Some(NodeKind::Float) => dst.f64(f64::from_bits(n.lo())),
            Some(NodeKind::Date32) => dst.date32(n.lo() as i32),
            Some(NodeKind::Timestamp64) => dst.timestamp64(n.lo(), n.n()),
            Some(NodeKind::Decimal64) => dst.decimal64(n.lo(), n.n()),
            Some(NodeKind::Number) => dst.num(tp.raw_bytes(n).unwrap_or(b"0")),
            Some(NodeKind::Bytes) => dst.bytes(tp.raw_bytes(n).unwrap_or(&[])),
            Some(NodeKind::Array) => {
                dst.arr(true);
                stack.push(WalkFrame::Array {
                    cur: idx + 1,
                    end,
                    i: 0,
                    ptr,
                });
            }
            Some(NodeKind::Object) => {
                dst.obj(true);
                stack.push(WalkFrame::Object {
                    ki: idx + 1,
                    end,
                    first: true,
                    ptr,
                });
            }
            Some(NodeKind::Document) => {
                if tp.doc_element_roots(idx) != DocElemRoots::Multi {
                    dst.null();
                    return;
                }
                let (groups, text_nodes) = tp.collect_doc_multi_children(idx);
                let mut non_ws_text = String::new();
                for ti in text_nodes {
                    if let Some(s) = decode_str_node(tp, ti) {
                        non_ws_text.push_str(&s);
                    }
                }
                if groups.is_empty() {
                    dst.str(&non_ws_text);
                    return;
                }
                let mut entries =
                    Vec::with_capacity(groups.len() + usize::from(!non_ws_text.is_empty()));
                if !non_ws_text.is_empty() {
                    entries.push(XmlEntry::Text(non_ws_text));
                }
                for (tag_bytes, list) in groups {
                    let tag = String::from(core::str::from_utf8(tag_bytes).unwrap_or(""));
                    if list.len() == 1 {
                        entries.push(XmlEntry::Single(tag, list[0]));
                    } else {
                        entries.push(XmlEntry::Multi(tag, list));
                    }
                }
                entries.reverse();
                dst.obj(true);
                stack.push(WalkFrame::Entries {
                    entries,
                    first: true,
                    ptr,
                });
            }
            Some(NodeKind::Element) => {
                let nodes = tp.nodes();
                let mut cur = idx + 2;
                let mut attrs: Vec<(String, usize)> = Vec::new();
                let mut children: crate::model::tape::TagGroups<&[u8]> =
                    crate::model::tape::TagGroups::new();
                let mut all_text = String::new();
                let mut non_ws_text = String::new();
                while cur < end {
                    let cn = nodes[cur];
                    if cn.kind() == Some(NodeKind::String)
                        && cn.role() == Some(NodeRole::Key)
                        && nodes
                            .get(cur + 1)
                            .is_some_and(|x| x.kind() == Some(NodeKind::Attr))
                    {
                        if let Some(k) = decode_str_node(tp, cur) {
                            attrs.push((format!("@{k}"), cur + 1));
                        }
                        cur += 2;
                        continue;
                    }
                    if cn.kind() == Some(NodeKind::Element) {
                        let tag = nodes
                            .get(cur + 1)
                            .and_then(|t| tp.raw_bytes(*t))
                            .unwrap_or(&[]);
                        children.push(tag, cur);
                    } else if cn.kind() == Some(NodeKind::Text)
                        && let Some(s) = decode_str_node(tp, cur)
                    {
                        all_text.push_str(&s);
                        if !cn.is_ws_only() {
                            non_ws_text.push_str(&s);
                        }
                    }
                    cur = tp.next_sibling(cur);
                }
                let children = children.into_vec();
                if attrs.is_empty() && children.is_empty() {
                    dst.str(&all_text);
                    return;
                }
                let mut entries = Vec::with_capacity(
                    attrs.len() + children.len() + usize::from(!non_ws_text.is_empty()),
                );
                for (k, vi) in attrs {
                    entries.push(XmlEntry::Single(k, vi));
                }
                if !non_ws_text.is_empty() {
                    entries.push(XmlEntry::Text(non_ws_text));
                }
                for (tag_bytes, list) in children {
                    let tag = String::from(core::str::from_utf8(tag_bytes).unwrap_or(""));
                    if list.len() == 1 {
                        entries.push(XmlEntry::Single(tag, list[0]));
                    } else {
                        entries.push(XmlEntry::Multi(tag, list));
                    }
                }
                entries.reverse();
                dst.obj(true);
                stack.push(WalkFrame::Entries {
                    entries,
                    first: true,
                    ptr,
                });
            }
            _ => match decode_str_node(tp, idx) {
                Some(s) => dst.str(&s),
                None => dst.null(),
            },
        }
    }

    let mut stack: Vec<WalkFrame> = Vec::with_capacity(16);
    visit_node(tp, root_idx, String::from(root_ptr), cfg, dst, &mut stack);
    while let Some(frame) = stack.last_mut() {
        match frame {
            WalkFrame::Array { cur, end, i, ptr } => {
                if *cur < *end {
                    let c = *cur;
                    let idx_i = *i;
                    *cur = tp.next_sibling(c);
                    *i += 1;
                    if idx_i > 0 {
                        dst.comma();
                    }
                    let cp = cfg.map_or_else(String::new, |_| format!("{ptr}/{idx_i}"));
                    visit_node(tp, c, cp, cfg, dst, &mut stack);
                } else {
                    stack.pop();
                    dst.arr(false);
                }
            }
            WalkFrame::Object {
                ki,
                end,
                first,
                ptr,
            } => {
                let mut emitted = None;
                while *ki < *end {
                    let k_idx = *ki;
                    let vi = tp.next_sibling(k_idx);
                    if vi >= *end {
                        *ki = *end;
                        break;
                    }
                    *ki = tp.next_sibling(vi);
                    if let Some(k) = decode_key_str(tp, k_idx) {
                        let cp = cfg.map_or_else(String::new, |_| join_pointer(ptr, &k));
                        let skip = cfg.is_some_and(|(o, xr, xe)| {
                            !(o.redact_paths.contains(&cp.as_str()) || xr.contains(&cp.as_str()))
                                && ((o.exclude_none && is_null_node(tp, vi))
                                    || (o.exclude_defaults
                                        && (is_default_tape_node(tp, vi)
                                            || xe.contains(&cp.as_str()))))
                        });
                        if !skip {
                            dst.key(&k, *first);
                            *first = false;
                            emitted = Some((vi, cp));
                            break;
                        }
                    }
                }
                if let Some((vi, cp)) = emitted {
                    visit_node(tp, vi, cp, cfg, dst, &mut stack);
                } else {
                    stack.pop();
                    dst.obj(false);
                }
            }
            WalkFrame::Entries {
                entries,
                first,
                ptr,
            } => {
                if let Some(entry) = entries.pop() {
                    let f = *first;
                    *first = false;
                    match entry {
                        XmlEntry::Text(text) => {
                            let cp = cfg.map_or_else(String::new, |_| join_pointer(ptr, "#text"));
                            dst.key("#text", f);
                            if let Some((o, xr, _)) = cfg
                                && (o.redact_paths.contains(&cp.as_str())
                                    || xr.contains(&cp.as_str()))
                            {
                                dst.str(o.redaction_mask);
                            } else {
                                dst.str(&text);
                            }
                        }
                        XmlEntry::Single(k, vi) => {
                            let cp = cfg.map_or_else(String::new, |_| join_pointer(ptr, &k));
                            dst.key(&k, f);
                            visit_node(tp, vi, cp, cfg, dst, &mut stack);
                        }
                        XmlEntry::Multi(k, indices) => {
                            let cp = cfg.map_or_else(String::new, |_| join_pointer(ptr, &k));
                            dst.key(&k, f);
                            dst.arr(true);
                            stack.push(WalkFrame::IdxList {
                                indices,
                                idx: 0,
                                ptr: cp,
                            });
                        }
                    }
                } else {
                    stack.pop();
                    dst.obj(false);
                }
            }
            WalkFrame::IdxList { indices, idx, ptr } => {
                if *idx < indices.len() {
                    let i = *idx;
                    let ci = indices[i];
                    *idx += 1;
                    if i > 0 {
                        dst.comma();
                    }
                    let ap = cfg.map_or_else(String::new, |_| format!("{ptr}/{i}"));
                    visit_node(tp, ci, ap, cfg, dst, &mut stack);
                } else {
                    stack.pop();
                    dst.arr(false);
                }
            }
        }
    }
}

/// Copies the root subtree of `tape` into `builder` (used by `stury-derive`).
#[doc(hidden)]
#[inline]
pub fn copy_tape_into(tape: &TreeTape<'_>, builder: &mut TapeBuilder) {
    walk_tape(tape, 0, "", None, &mut Dst::Tape(builder));
}

/// Applies [`DumpOptions`] filtering and redaction to `tape`, producing a new [`TreeTape<'static>`].
#[doc(hidden)]
pub fn filter_and_redact_tape(
    tape: &TreeTape<'_>,
    opts: &DumpOptions<'_>,
    xr: &[&str],
    xe: &[&str],
) -> Result<TreeTape<'static>, ParseError> {
    let mut b = TapeBuilder::new();
    walk_tape(tape, 0, "", Some((opts, xr, xe)), &mut Dst::Tape(&mut b));
    b.finish()
}
/// Serializes node `idx` of any [`TreeTape`] to compact RFC 8259 JSON without requiring `fmt-json`.
#[doc(hidden)]
#[must_use]
pub fn tape_node_to_compact_json(tape: &TreeTape<'_>, idx: usize) -> String {
    let mut o = Vec::with_capacity(64);
    walk_tape(tape, idx, "", None, &mut Dst::Json(&mut o));
    String::from_utf8(o).unwrap_or_default()
}
/// Serializes any [`TreeTape`] to compact RFC 8259 JSON without requiring `fmt-json`.
#[doc(hidden)]
#[must_use]
pub fn tape_to_compact_json(tape: &TreeTape<'_>) -> String {
    tape_node_to_compact_json(tape, 0)
}
/// Filters and redacts any parsed [`TreeTape`] according to `opts`, returning compact JSON.
#[allow(dead_code)]
#[must_use]
pub(crate) fn redact_json_value(tape: &TreeTape<'_>, opts: &DumpOptions<'_>) -> String {
    filter_and_redact_tape(tape, opts, &[], &[])
        .ok()
        .map_or_else(|| String::from("null"), |t| tape_to_compact_json(&t))
}

/// Validated, redactable typed model trait (typically derived via `#[derive(SturyModel)]`).
pub trait SturyModel: Sized {
    /// Collects all field and struct-level violations under JSON Pointer `prefix` into `issues`.
    fn validate_into(&self, prefix: &str, issues: &mut Vec<ValidationIssue>);
    /// Validates `self`, returning `Err(ProblemReport)` containing every violation if any fail.
    fn validate_model(&self) -> Result<(), ProblemReport> {
        let mut issues = Vec::new();
        self.validate_into("", &mut issues);
        issues
            .is_empty()
            .then_some(())
            .ok_or_else(|| ProblemReport::validation(issues))
    }
    /// Decodes `Self` from any [`TreeTape`] (JSON, YAML, TOML, XML, CBOR, MsgPack, etc.) and
    /// validates it, returning an RFC 9457 [`ProblemReport`] on decode or validation failure.
    fn load_validated_tape(tape: &TreeTape<'_>) -> Result<Self, ProblemReport>
    where
        Self: TapeDecode,
    {
        let value = Self::from_tape(tape).map_err(ProblemReport::decode_error)?;
        value.validate_model()?;
        Ok(value)
    }
    /// Static JSON Pointer paths of fields annotated with `#[stury(redact)]`.
    #[inline]
    #[must_use]
    fn redacted_paths() -> &'static [&'static str] {
        &[]
    }
    /// Encodes `self` into a filtered and redacted [`TreeTape<'static>`].
    fn to_dump_tape(&self, opts: &DumpOptions<'_>) -> Result<TreeTape<'static>, ParseError>
    where
        Self: TapeEncode,
    {
        filter_and_redact_tape(&self.to_tape()?, opts, Self::redacted_paths(), &[])
    }
    /// Dumps `self` as compact JSON honoring `exclude_none`, `exclude_defaults`, `redact_paths`,
    /// and any field-level `#[stury(redact)]` annotations.
    fn dump_with_options(&self, opts: &DumpOptions<'_>) -> String
    where
        Self: TapeEncode,
    {
        self.to_dump_tape(opts)
            .map_or_else(|_| String::from("null"), |t| tape_to_compact_json(&t))
    }
    /// Writes `self` (after filtering & redaction) to any [`FormatWriter`].
    fn dump_to_writer<W: FormatWriter + ?Sized>(
        &self,
        opts: &DumpOptions<'_>,
        writer: &mut W,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError>
    where
        Self: TapeEncode,
    {
        let t = self
            .to_dump_tape(opts)
            .map_err(|_| WriteError::UnsupportedValue("failed to build dump tape"))?;
        write_tape_to_writer(&t, writer, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_and_pattern_validators_cover_all_built_ins() {
        assert!(is_valid_format("ada@example.com", "email"));
        assert!(!is_valid_format("not-an-email", "email"));
        assert!(!is_valid_format("a..b@example.com", "email"));
        assert!(!is_valid_format("ada@localhost", "email"));

        assert!(is_valid_format(
            "550e8400-e29b-41d4-a716-446655440000",
            "uuid"
        ));
        assert!(!is_valid_format(
            "550e8400-e29b-41d4-a716-44665544000z",
            "uuid"
        ));

        assert!(is_valid_format("https://stury.dev/docs?a=1", "uri"));
        assert!(!is_valid_format("no scheme", "uri"));

        assert!(is_valid_format("192.168.0.1", "ipv4"));
        assert!(!is_valid_format("192.168.01.1", "ipv4"));
        assert!(!is_valid_format("256.0.0.1", "ipv4"));

        assert!(is_valid_format("2001:db8::1", "ipv6"));
        assert!(is_valid_format("::ffff:192.0.2.128", "ipv6"));
        assert!(!is_valid_format("2001::db8::1", "ipv6"));

        assert!(is_valid_format("2024-02-29", "date"));
        assert!(!is_valid_format("2023-02-29", "date"));

        assert!(is_valid_format("2026-04-12T15:30:00.123Z", "date-time"));
        assert!(is_valid_format("2026-04-12T15:30:00+02:00", "date-time"));
        assert!(!is_valid_format("2026-04-12T25:00:00Z", "date-time"));

        assert!(is_valid_format("api-1.example.com", "hostname"));
        assert!(!is_valid_format("-bad.example.com", "hostname"));

        let mut iss = Vec::new();
        validate_pattern("user_42", r"^[a-z0-9_]+$", "/handle", &mut iss);
        assert!(iss.is_empty());
        validate_pattern("BAD!", r"^[a-z0-9_]+$", "/handle", &mut iss);
        assert_eq!(iss.len(), 1);
        assert_eq!(iss[0].code, "pattern");
    }

    #[test]
    fn rfc9457_problem_report_formats_multiple_issues() {
        let mut report = ProblemReport::validation(vec![
            ValidationIssue::new("/email", "format", "value is not a valid `email`")
                .with_offset(12),
            ValidationIssue::new("/age", "maximum", "value 200 exceeds maximum 150"),
        ]);
        report.push(ValidationIssue::new(
            "/tags",
            "min_items",
            "item count 0 is less than minimum 1",
        ));
        let json = report.to_rfc9457_json();
        assert!(json.contains(r#""type":"about:blank""#));
        assert!(json.contains(r#""status":422"#));
        assert!(json.contains(r#""title":"Validation Failed""#));
        assert!(json.contains(r#""pointer":"/email","code":"format""#));
        assert!(json.contains(r#""offset":12"#));
        assert!(json.contains(r#""pointer":"/age","code":"maximum""#));
        assert!(json.contains(r#""pointer":"/tags","code":"min_items""#));
    }

    #[test]
    fn tape_builder_dump_options_redaction_and_manual_model() {
        struct SecretRecord {
            name: String,
            count: i64,
            nickname: Option<String>,
            password: String,
            token: String,
        }
        impl TapeEncode for SecretRecord {
            fn encode_tape(&self, b: &mut TapeBuilder) {
                b.begin_object();
                b.key("name");
                b.str(&self.name);
                b.key("count");
                b.i64(self.count);
                b.key("nickname");
                self.nickname.encode_tape(b);
                b.key("password");
                b.str(&self.password);
                b.key("auth");
                b.begin_object();
                b.key("token");
                b.str(&self.token);
                b.end_object();
                b.end_object();
            }
        }
        impl SturyModel for SecretRecord {
            fn validate_into(&self, p: &str, out: &mut Vec<ValidationIssue>) {
                validate_min_len(&self.name, 2, &join_pointer(p, "name"), out);
                validate_minimum(self.count as f64, 0.0, &join_pointer(p, "count"), out);
            }
            fn redacted_paths() -> &'static [&'static str] {
                &["/password"]
            }
        }

        let rec = SecretRecord {
            name: "ada".into(),
            count: 0,
            nickname: None,
            password: "pw".into(),
            token: "tok".into(),
        };
        rec.validate_model().unwrap();

        let opts = DumpOptions {
            exclude_none: true,
            exclude_defaults: true,
            redact_paths: &["/auth/token"],
            redaction_mask: "[REDACTED]",
        };
        let dumped = rec.dump_with_options(&opts);
        assert!(!dumped.contains("nickname"));
        assert!(!dumped.contains("count"));
        assert!(dumped.contains(r#""password":"[REDACTED]""#));
        assert!(dumped.contains(r#""token":"[REDACTED]""#));

        let tape = rec.to_tape().unwrap();
        let red = redact_json_value(&tape, &opts);
        assert!(red.contains(r#""token":"[REDACTED]""#));
        let map: BTreeMap<String, String> = {
            let mut b = TapeBuilder::new();
            b.begin_object();
            b.key("k");
            b.str("v");
            b.end_object();
            BTreeMap::from_tape(&b.finish().unwrap()).unwrap()
        };
        assert_eq!(map.get("k").map(String::as_str), Some("v"));
    }

    #[test]
    fn empty_document_is_null_and_default_node() {
        let mut sink = TapeSink::new(&[]);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let empty_doc = sink.finish(0).unwrap();

        assert!(is_null_node(&empty_doc, 0));
        assert!(is_default_tape_node(&empty_doc, 0));
        assert_eq!(Option::<String>::from_tape(&empty_doc).unwrap(), None);
        assert_eq!(<()>::from_tape(&empty_doc).unwrap(), ());

        // Embedded inside an object, `exclude_none` and `exclude_defaults` omit empty Documents.
        let mut obj_sink = TapeSink::new(&[]);
        let mut oregs = obj_sink.init_regs();
        (oregs, _) = obj_sink.on_open(oregs, 0, NodeKind::Object, NodeRole::Value);
        (oregs, _) = obj_sink.on_scalar_bytes(
            oregs,
            b"doc",
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        (oregs, _) = obj_sink.on_open(oregs, 0, NodeKind::Document, NodeRole::Value);
        (oregs, _) = obj_sink.on_close(oregs, 0, NodeKind::Document);
        (oregs, _) = obj_sink.on_scalar_bytes(
            oregs,
            b"keep",
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        (oregs, _) = obj_sink.on_scalar_bytes(
            oregs,
            b"ok",
            NodeKind::String,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        (oregs, _) = obj_sink.on_close(oregs, 0, NodeKind::Object);
        obj_sink.finish_regs(oregs);
        let obj_tape = obj_sink.finish(0).unwrap();

        assert_eq!(
            redact_json_value(
                &obj_tape,
                &DumpOptions {
                    exclude_none: true,
                    ..DumpOptions::new()
                }
            ),
            r#"{"keep":"ok"}"#
        );
        assert_eq!(
            redact_json_value(
                &obj_tape,
                &DumpOptions {
                    exclude_defaults: true,
                    ..DumpOptions::new()
                }
            ),
            r#"{"keep":"ok"}"#
        );
    }

    #[test]
    fn walk_tape_handles_deep_nesting_xml_groups_and_typed_scalars() {
        // 1. Deeply nested array (2000 levels) must not stack-overflow in walk_tape.
        let depth = 2000usize;
        let mut sink = TapeSink::new(&[]);
        let mut regs = sink.init_regs();
        for _ in 0..depth {
            (regs, _) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
        }
        (regs, _) = sink.on_typed_scalar(regs, 7, 0, NodeKind::Int, NodeRole::Value, 0);
        for _ in 0..depth {
            (regs, _) = sink.on_close(regs, 0, NodeKind::Array);
        }
        sink.finish_regs(regs);
        let deep_tape = sink.finish(0).unwrap();
        let json = tape_to_compact_json(&deep_tape);
        assert!(json.starts_with("[[[["));
        assert!(json.ends_with("]]]]"));
        assert!(json.contains("[7]"));
        assert_eq!(json.len(), depth * 2 + 1);

        // 2. XML Element with repeated sibling tags + `#text` + `@attr`.
        let mut xsink = TapeSink::new(&[]);
        let mut xregs = xsink.init_regs();
        (xregs, _) = xsink.on_open(xregs, 0, NodeKind::Element, NodeRole::Value);
        (xregs, _) = xsink.on_scalar_bytes(xregs, b"r", NodeKind::String, NodeRole::Value, 0);
        (xregs, _) = xsink.on_scalar_bytes(xregs, b"a", NodeKind::String, NodeRole::Key, 0);
        (xregs, _) = xsink.on_scalar_bytes(xregs, b"1", NodeKind::Attr, NodeRole::Value, 0);
        (xregs, _) = xsink.on_scalar_bytes(xregs, b"hi", NodeKind::Text, NodeRole::Value, 0);
        for txt in [&b"x"[..], &b"y"[..]] {
            (xregs, _) = xsink.on_open(xregs, 0, NodeKind::Element, NodeRole::Value);
            (xregs, _) = xsink.on_scalar_bytes(xregs, b"b", NodeKind::String, NodeRole::Value, 0);
            (xregs, _) = xsink.on_scalar_bytes(xregs, txt, NodeKind::Text, NodeRole::Value, 0);
            (xregs, _) = xsink.on_close(xregs, 0, NodeKind::Element);
        }
        (xregs, _) = xsink.on_close(xregs, 0, NodeKind::Element);
        xsink.finish_regs(xregs);
        let xml_tape = xsink.finish(0).unwrap();
        assert_eq!(
            tape_to_compact_json(&xml_tape),
            r##"{"@a":"1","#text":"hi","b":["x","y"]}"##
        );

        // 3. Typed scalars (Date32, Timestamp64, Decimal64) format to JSON and round-trip in copy_tape_into.
        let mut tsink = TapeSink::new(&[]);
        let mut tregs = tsink.init_regs();
        (tregs, _) = tsink.on_open(tregs, 0, NodeKind::Array, NodeRole::Value);
        (tregs, _) = tsink.on_typed_scalar(tregs, 0, 0, NodeKind::Date32, NodeRole::Value, 0);
        (tregs, _) = tsink.on_typed_scalar(
            tregs,
            0,
            1, // Second + UTC
            NodeKind::Timestamp64,
            NodeRole::Value,
            0,
        );
        (tregs, _) = tsink.on_typed_scalar(
            tregs,
            12_345,
            (2u32 << 8) | 9, // precision=9, scale=2
            NodeKind::Decimal64,
            NodeRole::Value,
            0,
        );
        (tregs, _) = tsink.on_close(tregs, 0, NodeKind::Array);
        tsink.finish_regs(tregs);
        let typed_tape = tsink.finish(0).unwrap();
        assert_eq!(
            tape_to_compact_json(&typed_tape),
            r#"["1970-01-01","1970-01-01T00:00:00Z",123.45]"#
        );
        let mut copied = TapeBuilder::new();
        copy_tape_into(&typed_tape, &mut copied);
        let copied_tape = copied.finish().unwrap();
        assert_eq!(
            tape_to_compact_json(&copied_tape),
            r#"["1970-01-01","1970-01-01T00:00:00Z",123.45]"#
        );

        // 4. tape_eq compares subtrees at the given indices ai, bi.
        assert!(tape_eq(&typed_tape, 1, &copied_tape, 1));
        assert!(!tape_eq(&typed_tape, 1, &copied_tape, 3));
    }
}
