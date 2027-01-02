//! Shared JSON formatting sink and iterative `TreeTape` / `VariantRef` / `ScalarValue` JSON
//! serializers (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
#[cfg(feature = "__columnar")]
use alloc::boxed::Box;
#[cfg(feature = "__columnar")]
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::facts::{FactMask, TreeFacts};
use crate::model::format::RecordFraming;
use crate::model::{DocElemRoots, MarkupField, Node, NodeKind, TreeTape, node_flags};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{
    ColumnVector, ScalarValue, TimeUnit, VariantArrayRef, VariantObjectRef, VariantRef,
    decode_variant_framed,
};
#[cfg(feature = "__columnar")]
use crate::model::value_view::ValueView;

#[cfg(feature = "__columnar")]
use super::write_timestamp64_bytes;
use super::{
    BinaryFormat, BufferedWriteSink, C_ARR, C_FALSE, C_FIELD, C_NULL, C_NUM, C_OBJ, C_STR, C_TRUE,
    ColorPalette, WriteError, WriteOptions, WriteReport, decode_tape_str_bytes,
    encode_base64_std_sink, encode_hex_lower_sink, impl_buf_sink_deref, validate_indent,
    write_date32_bytes, write_decimal128_bytes, write_escaped_str_body_sink,
    write_f64_display_bytes, write_f64_json_bytes, write_i64_bytes, write_i128_bytes,
    write_quoted_escaped_str_sink, write_tape_temporal, write_u64_bytes,
};

const JSON_FLUSH_THRESHOLD: usize = 16 * 1024;
const MAX_JSON_WRITE_DEPTH: usize = 10_000;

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
    ) -> Self {
        if !spaced && buf.capacity() < JSON_FLUSH_THRESHOLD {
            buf.reserve(JSON_FLUSH_THRESHOLD - buf.capacity());
        }
        Self::with_buffers_raw(out, opts, color, spaced, buf)
    }

    fn with_buffers_raw(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        color: Option<&'a ColorPalette>,
        spaced: bool,
        buf: Vec<u8>,
    ) -> Self {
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
    pub(crate) fn into_buffers(self) -> Vec<u8> {
        self.inner.into_buf()
    }
    pub(crate) fn new(
        out: &'a mut dyn ByteWrite,
        opts: &WriteOptions,
        color: Option<&'a ColorPalette>,
        spaced: bool,
    ) -> Self {
        Self::with_buffers(out, opts, color, spaced, Vec::new())
    }
    pub(crate) fn compact_to(out: &'a mut dyn ByteWrite, spaced: bool) -> Self {
        Self::with_buffers_raw(
            out,
            &WriteOptions {
                compact: true,
                ..WriteOptions::default()
            },
            None,
            spaced,
            Vec::new(),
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
        const CHUNK: usize = 4096;
        let ascii = self.ascii;
        if s.len() <= CHUNK {
            return self.emit_in_color(slot, |buf| {
                write_quoted_escaped_str_sink(s, b'"', ascii, buf)
            });
        }
        if let Some(pal) = self.color {
            self.inner.buf.extend_from_slice(b"\x1b[");
            self.inner.buf.extend_from_slice(pal.0[slot].as_bytes());
            self.inner.buf.push(b'm');
        }
        self.inner.buf.push(b'"');
        let mut pos = 0usize;
        while pos < s.len() {
            let mut end = (pos + CHUNK).min(s.len());
            if end < s.len() {
                let mut back = 0usize;
                while back < 3 && end > pos && (s[end] & 0xC0) == 0x80 {
                    end -= 1;
                    back += 1;
                }
                if end == pos {
                    end = (pos + CHUNK).min(s.len());
                }
            }
            write_escaped_str_body_sink(&s[pos..end], b'"', ascii, &mut self.inner.buf);
            pos = end;
            self.inner.flush_if_full()?;
        }
        self.inner.buf.push(b'"');
        if self.color.is_some() {
            self.inner.buf.extend_from_slice(b"\x1b[0m");
        }
        self.inner.flush_if_full()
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
            return if self.allow_non_finite {
                self.push_colored(
                    C_NUM,
                    if f.is_nan() {
                        b"NaN"
                    } else if f.is_sign_negative() {
                        b"-Infinity"
                    } else {
                        b"Infinity"
                    },
                )
            } else {
                self.push_colored(C_NULL, b"null")
            };
        }
        self.emit_in_color(C_NUM, |buf| write_f64_json_bytes(f, buf))
    }
    #[inline]
    pub(crate) fn push_binary(&mut self, raw: &[u8]) -> Result<(), WriteError> {
        const CHUNK: usize = 3072; // Multiple of 3 so intermediate base64 chunks emit zero padding.
        let fmt = self.binary_format;
        if raw.len() <= CHUNK {
            return self.emit_quoted_str(|buf| match fmt {
                BinaryFormat::Base64 => encode_base64_std_sink(raw, buf),
                BinaryFormat::Hex => encode_hex_lower_sink(raw, buf),
            });
        }
        if let Some(pal) = self.color {
            self.inner.buf.extend_from_slice(b"\x1b[");
            self.inner.buf.extend_from_slice(pal.0[C_STR].as_bytes());
            self.inner.buf.push(b'm');
        }
        self.inner.buf.push(b'"');
        for chunk in raw.chunks(CHUNK) {
            match fmt {
                BinaryFormat::Base64 => encode_base64_std_sink(chunk, &mut self.inner.buf),
                BinaryFormat::Hex => encode_hex_lower_sink(chunk, &mut self.inner.buf),
            }
            self.inner.flush_if_full()?;
        }
        self.inner.buf.push(b'"');
        if self.color.is_some() {
            self.inner.buf.extend_from_slice(b"\x1b[0m");
        }
        self.inner.flush_if_full()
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

fn emit_tape_str(
    tape: &TreeTape<'_>,
    node: Node,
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
pub(crate) type CommentEmitFn =
    fn(&TreeTape<'_>, &TreeFacts, usize, usize, &mut JsonSink<'_>, bool) -> Result<(), WriteError>;

/// Canonical [`TreeTape`] (JSON, YAML, XML) to JSON serializer shared by
/// `JsonWriter` (`strict = false`) and CST JSON export (`strict = true`).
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

#[inline]
fn tape_keys_eq(tape: &TreeTape<'_>, a: Node, b: Node, s1: &mut Vec<u8>, s2: &mut Vec<u8>) -> bool {
    if a.kind() == Some(NodeKind::String)
        && b.kind() == Some(NodeKind::String)
        && ((a.flags() | b.flags()) & node_flags::NEEDS_DECODE) == 0
    {
        tape.raw_bytes(a) == tape.raw_bytes(b)
    } else {
        tape.decode_key_bytes(a, s1) == tape.decode_key_bytes(b, s2)
    }
}

fn emit_strict_key(
    tape: &TreeTape<'_>,
    kn: Node,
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
struct KeyDedupTable {
    slots: Vec<(u32, u32)>,
    epoch: u32,
    seed: u64,
}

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
    fn hash_key(&self, tape: &TreeTape<'_>, kn: Node, s: &mut Vec<u8>) -> u64 {
        crate::model::columnar::hash::hash_bytes(tape.decode_key_bytes(kn, s), self.seed)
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
        kn: Node,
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
            sink.push_decimal128(i128::from(node.lo() as i64), node.decimal_scale())?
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
    sink.write_framed_record(false, opts, |sink| {
        if opts.emit_raw_strings()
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

/// Writes compact RFC 8259 JSON for `tape` starting at `root_idx` directly into `out` without
/// trailing newline framing or raw-string unquoting.
pub(crate) fn write_tape_json_compact_at(tape: &TreeTape<'_>, root_idx: usize, out: &mut Vec<u8>) {
    let mut sink = JsonSink::compact_direct(out);
    let mut scratch = Vec::new();
    let _ = write_tape_json_at_inner(tape, root_idx, &mut sink, &mut scratch, false, None, None);
    let _ = sink.flush_buf();
}

/// Canonical iterative [`TreeTape`] (JSON, YAML, XML) to JSON serializer shared by
/// `JsonWriter` (`strict = false`) and CST JSON export (`strict = true`).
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
                sink.push_json_str(tape.decode_key_bytes(nodes[ki], scratch), C_FIELD)?;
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
        let root_elem = if root.kind() == Some(NodeKind::Document) {
            match tape.doc_element_roots(root_idx) {
                DocElemRoots::Empty => return Err(WriteError::BadOption("target")),
                DocElemRoots::Single(el) => Some(el),
                DocElemRoots::Multi => {
                    stack.push(TapeAct::DocMulti(root_idx, start_depth));
                    None
                }
            }
        } else {
            Some(root_idx)
        };
        if let Some(el) = root_elem {
            let name = nodes
                .get(el + 1)
                .and_then(|n| tape.raw_bytes(*n))
                .ok_or(WriteError::BadOption("target"))?;
            sink.push_colored(C_OBJ, b"{")?;
            stack.extend([
                TapeAct::Close(C_OBJ, b"}", start_depth),
                TapeAct::Elem(el, start_depth + 1),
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

    let emit_obj_key_prefix = |ki: usize,
                               vi: usize,
                               depth: usize,
                               first: bool,
                               strict_key: bool,
                               sink: &mut JsonSink<'_>,
                               scratch: &mut Vec<u8>|
     -> Result<(), WriteError> {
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
        if strict_key {
            emit_strict_key(tape, nodes[ki], sink, scratch)?;
        } else {
            sink.push_json_str(tape.decode_key_bytes(nodes[ki], scratch), C_FIELD)?;
        }
        sink.push_colored(C_OBJ, sink.colon())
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
                emit_obj_key_prefix(ki, vi, depth, first, false, sink, scratch)?;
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
                emit_obj_key_prefix(ki, vi, depth, first, strict, sink, scratch)?;
                first = false;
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
                                        tape.decode_key_bytes(nodes[ka], scratch)
                                            .cmp(tape.decode_key_bytes(nodes[kb], scratch2))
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
                if nodes.get(idx).is_none() {
                    return Err(WriteError::BadOption("target"));
                }
                if !strict {
                    match tape
                        .collect_markup_fields(idx, is_doc, None, false, sink.sort_keys)
                        .0
                    {
                        Err(t) => sink.push_json_str(&t, C_STR)?,
                        Ok(fields) => {
                            sink.push_colored(C_OBJ, b"{")?;
                            stack.push(TapeAct::Close(C_OBJ, b"}", depth));
                            for (i, f) in fields.into_iter().enumerate().rev() {
                                let key = match f {
                                    MarkupField::Attr { key, raw, .. } => {
                                        stack.push(TapeAct::Str(Cow::Borrowed(raw)));
                                        Cow::Owned(key.into_bytes())
                                    }
                                    MarkupField::Text(t) => {
                                        stack.push(TapeAct::Str(Cow::Owned(t)));
                                        Cow::Borrowed(b"#text".as_slice())
                                    }
                                    MarkupField::Child(tag, ci) => {
                                        stack.push(TapeAct::Elem(ci, depth + 1));
                                        Cow::Borrowed(tag)
                                    }
                                    MarkupField::Children(tag, list) => {
                                        push_act_list(
                                            &mut stack,
                                            list.into_iter()
                                                .map(|ci| TapeAct::Elem(ci, depth + 2))
                                                .collect(),
                                            depth + 1,
                                        );
                                        Cow::Borrowed(tag)
                                    }
                                };
                                stack.push(TapeAct::Key(key, depth + 1, i == 0));
                            }
                        }
                    }
                    continue;
                }
                let m = tape.collect_markup_entries(idx, is_doc, None);
                let mut text_runs: Vec<Vec<u8>> = Vec::new();
                let mut text_at = None;
                let mut prev_ti: Option<usize> = None;
                for ti in m.text_nodes {
                    let n = nodes[ti];
                    if is_doc && n.is_ws_only() {
                        continue;
                    }
                    let raw = tape.raw_bytes(n).ok_or(WriteError::BadOption("target"))?;
                    let separated = prev_ti.is_none_or(|p| {
                        m.children
                            .iter()
                            .any(|(_, ls)| ls.iter().any(|&e| e > p && e < ti))
                    });
                    if separated {
                        if text_runs.is_empty() {
                            text_at = Some(
                                m.children
                                    .iter()
                                    .filter(|(_, ls)| ls.first().is_some_and(|&e| e < ti))
                                    .count(),
                            );
                        }
                        text_runs.push(Vec::new());
                    }
                    text_runs.last_mut().unwrap().extend_from_slice(raw);
                    prev_ti = Some(ti);
                }
                let mut children = m.children;
                if children.is_empty() {
                    match text_runs.first() {
                        Some(first) => emit_checked_str(first, C_STR, true, sink)?,
                        None => sink.push_colored(C_NULL, b"null")?,
                    }
                    continue;
                }
                sink.push_colored(C_OBJ, b"{")?;
                stack.push(TapeAct::Close(C_OBJ, b"}", depth));
                let mut rem = usize::from(text_at.is_some()) + children.len();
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
enum JsonVal<'a> {
    Variant(VariantRef<'a>),
    Scalar(&'a ScalarValue),
}

#[cfg(feature = "__columnar")]
enum JsonStackFrame<'a> {
    VariantArray {
        arr: VariantArrayRef<'a>,
        idx: usize,
        depth: usize,
    },
    VariantObject {
        iter: VariantObjIter<'a>,
        idx: usize,
        depth: usize,
        first: bool,
    },
    ScalarList {
        items: &'a [ScalarValue],
        idx: usize,
        depth: usize,
    },
    ScalarStruct {
        fields: &'a [(Box<str>, ScalarValue)],
        order: Option<Vec<usize>>,
        idx: usize,
        depth: usize,
    },
}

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
fn emit_or_push_json_val<'a>(
    val: JsonVal<'a>,
    depth: usize,
    sink: &mut JsonSink<'_>,
    stack: &mut Vec<JsonStackFrame<'a>>,
) -> Result<(), WriteError> {
    if depth > MAX_JSON_WRITE_DEPTH {
        return Err(WriteError::UnsupportedValue(
            "JSON nesting depth limit exceeded",
        ));
    }
    let vref = match val {
        JsonVal::Variant(vref) => vref,
        JsonVal::Scalar(sv) => {
            if emit_value_view_scalar(sv.as_view(), sink)? {
                return Ok(());
            }
            match sv {
                ScalarValue::Variant(raw) => {
                    match decode_variant_framed(raw).and_then(|(m, v)| VariantRef::decode(m, v)) {
                        Some(vref) => vref,
                        None => return sink.push_colored(C_NULL, b"null"),
                    }
                }
                ScalarValue::List(items) if items.is_empty() => {
                    return sink.push_colored(C_ARR, b"[]");
                }
                ScalarValue::List(items) => {
                    sink.push_colored(C_ARR, b"[")?;
                    stack.push(JsonStackFrame::ScalarList {
                        items,
                        idx: 0,
                        depth,
                    });
                    return Ok(());
                }
                ScalarValue::Struct(fields) if fields.is_empty() => {
                    return sink.push_colored(C_OBJ, b"{}");
                }
                ScalarValue::Struct(fields) => {
                    let order = sink.sort_keys.then(|| {
                        let mut ord: Vec<usize> = (0..fields.len()).collect();
                        ord.sort_by(|&a, &b| fields[a].0.as_bytes().cmp(fields[b].0.as_bytes()));
                        ord
                    });
                    sink.push_colored(C_OBJ, b"{")?;
                    stack.push(JsonStackFrame::ScalarStruct {
                        fields,
                        order,
                        idx: 0,
                        depth,
                    });
                    return Ok(());
                }
                _ => unreachable!(),
            }
        }
    };
    if let Some(view) = vref.as_value_view() {
        let _ = emit_value_view_scalar(view, sink)?;
        return Ok(());
    }
    match vref {
        VariantRef::Array(arr) if arr.is_empty() => sink.push_colored(C_ARR, b"[]"),
        VariantRef::Array(arr) => {
            sink.push_colored(C_ARR, b"[")?;
            stack.push(JsonStackFrame::VariantArray { arr, idx: 0, depth });
            Ok(())
        }
        VariantRef::Object(obj) if obj.is_empty() => sink.push_colored(C_OBJ, b"{}"),
        VariantRef::Object(obj) => {
            let iter = if sink.sort_keys {
                let mut pairs: Vec<(&'a [u8], VariantRef<'a>)> =
                    (0..obj.len()).filter_map(|i| obj.get_at(i)).collect();
                pairs.sort_by(|a, b| a.0.cmp(b.0));
                VariantObjIter::Sorted(pairs)
            } else {
                VariantObjIter::Raw(obj)
            };
            sink.push_colored(C_OBJ, b"{")?;
            stack.push(JsonStackFrame::VariantObject {
                iter,
                idx: 0,
                depth,
                first: true,
            });
            Ok(())
        }
        _ => unreachable!(),
    }
}

#[cfg(feature = "__columnar")]
fn write_json_val<'a>(
    root: JsonVal<'a>,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    let mut stack: Vec<JsonStackFrame<'a>> = Vec::new();
    emit_or_push_json_val(root, depth, sink, &mut stack)?;
    let colon = sink.colon();
    while let Some(frame) = stack.last_mut() {
        #[allow(clippy::type_complexity)]
        let next: Option<(Option<&'a [u8]>, Option<JsonVal<'a>>, usize, usize, bool)> = match frame
        {
            JsonStackFrame::VariantArray { arr, idx, depth } => (*idx < arr.len()).then(|| {
                let i = *idx;
                *idx += 1;
                (None, arr.get(i).map(JsonVal::Variant), *depth, C_ARR, i > 0)
            }),
            JsonStackFrame::VariantObject {
                iter,
                idx,
                depth,
                first,
            } => {
                let (mut found, len) = (None, iter.len());
                while *idx < len {
                    let i = *idx;
                    *idx += 1;
                    if let Some((k, v)) = iter.get_at(i) {
                        let sep = !*first;
                        *first = false;
                        found = Some((Some(k), Some(JsonVal::Variant(v)), *depth, C_OBJ, sep));
                        break;
                    }
                }
                found
            }
            JsonStackFrame::ScalarList { items, idx, depth } => (*idx < items.len()).then(|| {
                let i = *idx;
                *idx += 1;
                (None, Some(JsonVal::Scalar(&items[i])), *depth, C_ARR, i > 0)
            }),
            JsonStackFrame::ScalarStruct {
                fields,
                order,
                idx,
                depth,
            } => (*idx < fields.len()).then(|| {
                let i = *idx;
                *idx += 1;
                let fidx = order.as_ref().map_or(i, |o| o[i]);
                (
                    Some(fields[fidx].0.as_bytes()),
                    Some(JsonVal::Scalar(&fields[fidx].1)),
                    *depth,
                    C_OBJ,
                    i > 0,
                )
            }),
        };
        if let Some((key, val, d, slot, sep)) = next {
            if sep {
                sink.push_colored(slot, sink.comma())?;
            }
            sink.push_indent(d + 1)?;
            if let Some(k) = key {
                sink.push_json_str(k, C_FIELD)?;
                sink.push_colored(C_OBJ, colon)?;
            }
            match val {
                Some(v) => emit_or_push_json_val(v, d + 1, sink, &mut stack)?,
                None => sink.push_colored(C_NULL, b"null")?,
            }
        } else {
            let (slot, lit, indent) = match stack.pop().unwrap() {
                JsonStackFrame::VariantArray { depth, .. }
                | JsonStackFrame::ScalarList { depth, .. } => (C_ARR, b"]", Some(depth)),
                JsonStackFrame::VariantObject { depth, first, .. } => {
                    (C_OBJ, b"}", (!first).then_some(depth))
                }
                JsonStackFrame::ScalarStruct { depth, .. } => (C_OBJ, b"}", Some(depth)),
            };
            if let Some(d) = indent {
                sink.push_indent(d)?;
            }
            sink.push_colored(slot, lit)?;
        }
    }
    Ok(())
}

#[cfg(feature = "__columnar")]
pub(crate) fn write_variant_ref_json(
    vref: VariantRef<'_>,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    write_json_val(JsonVal::Variant(vref), depth, sink)
}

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
            return match decode_variant_framed(raw).and_then(|(m, v)| VariantRef::decode(m, v)) {
                Some(vref) => write_variant_ref_json(vref, depth, sink),
                None => sink.push_colored(C_NULL, b"null"),
            };
        }
    }
    if let Some(vref) = dec.row_variant_ref(row) {
        return write_variant_ref_json(vref, depth, sink);
    }
    write_scalar_json(&col.slice_row_typed_scalar(row), depth, sink)
}

#[cfg(feature = "__columnar")]
pub(crate) fn write_scalar_json(
    val: &ScalarValue,
    depth: usize,
    sink: &mut JsonSink<'_>,
) -> Result<(), WriteError> {
    write_json_val(JsonVal::Scalar(val), depth, sink)
}

/// Writes a [`ScalarValue`] as compact RFC 8259 JSON into `out` via a streaming `JsonSink`.
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub fn write_scalar_json_into(
    val: &ScalarValue,
    out: &mut dyn ByteWrite,
) -> Result<(), WriteError> {
    let mut sink = JsonSink::compact_to(out, false);
    write_scalar_json(val, 0, &mut sink)?;
    sink.flush_buf()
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
