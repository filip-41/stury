//! Streaming `logfmt` writer implementing [`FormatWriter`] and (with `__columnar`)
//! [`FormatBatchWriter`].
//!
//! Nested objects are flattened with dotted keys (e.g. `http.status=200`). Arrays and empty nested
//! objects are encoded as compact JSON strings (quoted when needed). Binary payloads honor
//! [`WriteOptions::binary_format`] uniformly across `write_tree`, `write_scalar`, and
//! `LogfmtBatchWriter`.

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use super::parse::{is_strict_json_number, is_valid_logfmt_key};
use crate::host::ByteWrite;
use crate::kern::utf8::scan_ascii_shufti;
#[cfg(feature = "__columnar")]
use crate::model::columnar::{ColumnData, LogicalType, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::facts::FactMask;
use crate::model::facts::TreeFacts;
use crate::model::format::FormatId;
#[cfg(feature = "__columnar")]
use crate::model::write::{
    BatchColLayout, FormatBatchWriter, format_scalar_json, write_date32_bytes,
    write_decimal128_bytes, write_i64_bytes, write_i128_bytes, write_timestamp64_bytes,
    write_u64_bytes,
};
use crate::model::write::{
    BinaryFormat, FormatWriter, WriteError, WriteOptions, WriteReport, decode_tape_str_bytes,
    encode_base64_std_sink, finish_report, present_facts_fast, write_f64_display_bytes,
    write_quoted_escaped_str, write_tape_num_bool, write_tape_temporal,
};
use crate::model::{DEFAULT_MAX_DEPTH, NodeKind, TreeTape};

// Shufti nibble LUTs matching safe bare `logfmt` value bytes:
// `0x21..=0x7E` excluding `b'"'` (0x22), `b'='` (0x3D), and `b'\\'` (0x5C),
// plus `0x80..=0xFF` when `!ascii`.
// bit 0: hi=2, lo in {0 (0x20), 2 (0x22)}
// bit 1: hi=3, lo = 13 (0x3D)
// bit 2: hi=5, lo = 12 (0x5C)
// bit 3: hi=7, lo = 15 (0x7F)
// bit 4: hi=0..=1 (0x00..=0x1F)
// bit 5: hi=8..=15 (0x80..=0xFF)
const LOGFMT_ALLOW_LO: [u8; 16] = [
    0b01110, 0b01111, 0b01110, 0b01111, 0b01111, 0b01111, 0b01111, 0b01111, 0b01111, 0b01111,
    0b01111, 0b01111, 0b01011, 0b01101, 0b01111, 0b00111,
];
// Note: when `!ascii`, hi=8..=15 allows all lo nibbles (`0b10000`).
const LOGFMT_ALLOW_LO_UTF8: [u8; 16] = [
    0b11110, 0b11111, 0b11110, 0b11111, 0b11111, 0b11111, 0b11111, 0b11111, 0b11111, 0b11111,
    0b11111, 0b11111, 0b11011, 0b11101, 0b11111, 0b10111,
];
const LOGFMT_ALLOW_HI_ASCII: [u8; 16] = [
    0b00000, 0b00000, 0b00001, 0b00010, 0b01111, 0b00100, 0b01111, 0b01000, 0b00000, 0b00000,
    0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000,
];
const LOGFMT_ALLOW_HI_UTF8: [u8; 16] = [
    0b00000, 0b00000, 0b00001, 0b00010, 0b01111, 0b00100, 0b01111, 0b01000, 0b10000, 0b10000,
    0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000,
];

/// Returns `true` when string/binary bytes `raw` must be double-quoted in `logfmt` output so
/// roundtripping with default `typed_scalars: true` preserves string identity.
#[inline]
#[must_use]
pub fn needs_quoting(raw: &[u8], ascii: bool) -> bool {
    if raw.is_empty() || matches!(raw, b"true" | b"false" | b"null") || is_strict_json_number(raw) {
        return true;
    }
    let (lo, hi) = if ascii {
        (&LOGFMT_ALLOW_LO, &LOGFMT_ALLOW_HI_ASCII)
    } else {
        (&LOGFMT_ALLOW_LO_UTF8, &LOGFMT_ALLOW_HI_UTF8)
    };
    if raw.len() >= 16 {
        scan_ascii_shufti(raw, lo, hi) < raw.len()
    } else {
        raw.iter().any(|&c| {
            c <= 0x20 || c == 0x7F || matches!(c, b'=' | b'"' | b'\\') || (ascii && c >= 0x80)
        })
    }
}

/// Writes `raw` as either a bare `logfmt` value or a strictly escaped double-quoted value.
pub fn write_logfmt_quoted(raw: &[u8], ascii: bool, out: &mut Vec<u8>) {
    if needs_quoting(raw, ascii) {
        write_quoted_escaped_str(raw, b'"', ascii, out);
    } else {
        out.extend_from_slice(raw);
    }
}

/// Encodes binary bytes uniformly according to `fmt` (`Base64` or lowercase `Hex`).
fn write_logfmt_binary(raw: &[u8], fmt: BinaryFormat, ascii: bool, out: &mut Vec<u8>) {
    let mut enc = Vec::new();
    match fmt {
        BinaryFormat::Base64 => encode_base64_std_sink(raw, &mut enc),
        BinaryFormat::Hex => {
            const HEX: &[u8; 16] = b"0123456789abcdef";
            enc.reserve(raw.len() * 2);
            for &b in raw {
                enc.push(HEX[(b >> 4) as usize]);
                enc.push(HEX[(b & 0xF) as usize]);
            }
        }
    }
    write_logfmt_quoted(&enc, ascii, out);
}

#[inline]
fn write_logfmt_f64(f: f64, out: &mut Vec<u8>) {
    if f.is_finite() {
        write_f64_display_bytes(f, out);
    } else {
        out.push(b'"');
        write_f64_display_bytes(f, out);
        out.push(b'"');
    }
}

enum OutSink<'a> {
    Sorted(&'a mut Vec<(String, Vec<u8>)>),
    Direct { buf: &'a mut Vec<u8>, count: usize },
}

impl OutSink<'_> {
    fn emit(&mut self, key: &str, val: &[u8]) -> Result<(), WriteError> {
        if !is_valid_logfmt_key(key.as_bytes()) {
            return Err(WriteError::UnsupportedValue("invalid logfmt key"));
        }
        match self {
            Self::Sorted(pairs) => pairs.push((String::from(key), val.to_vec())),
            Self::Direct { buf, count } => {
                if *count > 0 {
                    buf.push(b' ');
                }
                buf.extend_from_slice(key.as_bytes());
                buf.push(b'=');
                buf.extend_from_slice(val);
                *count += 1;
            }
        }
        Ok(())
    }
}

#[cfg(feature = "__columnar")]
fn encode_json_subtree(tape: &TreeTape<'_>, idx: usize, ascii: bool, out: &mut Vec<u8>) {
    let sv = tape.to_scalar(idx);
    let mut raw = String::new();
    format_scalar_json(&sv, &mut raw);
    write_logfmt_quoted(raw.as_bytes(), ascii, out);
}

#[cfg(not(feature = "__columnar"))]
fn encode_json_subtree(tape: &TreeTape<'_>, idx: usize, ascii: bool, out: &mut Vec<u8>) {
    let mut raw = Vec::new();
    write_tape_compact_json(tape, idx, 0, &mut raw);
    write_logfmt_quoted(&raw, ascii, out);
}

#[cfg(not(feature = "__columnar"))]
fn write_tape_compact_json(tape: &TreeTape<'_>, idx: usize, depth: usize, out: &mut Vec<u8>) {
    if depth > DEFAULT_MAX_DEPTH {
        return;
    }
    let nodes = tape.nodes();
    let Some(&n) = nodes.get(idx) else {
        return;
    };
    match n.kind() {
        Some(NodeKind::Null) => out.extend_from_slice(b"null"),
        Some(NodeKind::True) => out.extend_from_slice(b"true"),
        Some(NodeKind::False) => out.extend_from_slice(b"false"),
        Some(NodeKind::Number) => out.extend_from_slice(tape.raw_bytes(n).unwrap_or(b"0")),
        Some(NodeKind::Float) => write_f64_display_bytes(f64::from_bits(n.lo()), out),
        Some(NodeKind::String | NodeKind::Text) => {
            let mut sc = Vec::new();
            let raw = decode_tape_str_bytes(tape, n, &mut sc);
            write_quoted_escaped_str(raw, b'"', false, out);
        }
        Some(NodeKind::Bytes) => {
            let mut sc = Vec::new();
            let raw = decode_tape_str_bytes(tape, n, &mut sc);
            out.push(b'"');
            encode_base64_std_sink(raw, out);
            out.push(b'"');
        }
        Some(NodeKind::Array) => {
            out.push(b'[');
            let end = idx.saturating_add(n.n() as usize).min(nodes.len());
            let mut ci = idx + 1;
            let mut first = true;
            while ci < end {
                if !first {
                    out.push(b',');
                }
                first = false;
                write_tape_compact_json(tape, ci, depth + 1, out);
                ci = tape.next_sibling(ci);
            }
            out.push(b']');
        }
        Some(NodeKind::Object) => {
            out.push(b'{');
            let end = idx.saturating_add(n.n() as usize).min(nodes.len());
            let mut ki = idx + 1;
            let mut first = true;
            while ki < end {
                let vi = tape.next_sibling(ki);
                if vi >= end {
                    break;
                }
                if !first {
                    out.push(b',');
                }
                first = false;
                let mut sc = Vec::new();
                let kb = decode_tape_str_bytes(tape, nodes[ki], &mut sc);
                write_quoted_escaped_str(kb, b'"', false, out);
                out.push(b':');
                write_tape_compact_json(tape, vi, depth + 1, out);
                ki = tape.next_sibling(vi);
            }
            out.push(b'}');
        }
        _ => {
            if !write_tape_num_bool(n, true, out) && !write_tape_temporal(n, true, out) {
                out.extend_from_slice(b"null");
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_object_pairs(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    prefix: &str,
    depth: usize,
    ascii: bool,
    binary_format: BinaryFormat,
    key_scratch: &mut Vec<u8>,
    val_scratch: &mut Vec<u8>,
    val_buf: &mut Vec<u8>,
    sink: &mut OutSink<'_>,
) -> Result<(), WriteError> {
    if depth > DEFAULT_MAX_DEPTH {
        return Err(WriteError::UnsupportedValue(
            "logfmt nesting depth limit exceeded",
        ));
    }
    let nodes = tape.nodes();
    let end = (obj_idx + (nodes[obj_idx].n() as usize)).min(nodes.len());
    let mut ki = obj_idx + 1;
    let mut fk_buf = String::new();
    while ki < end {
        let vi = tape.next_sibling(ki);
        if vi >= end {
            break;
        }
        let kn = nodes[ki];
        let kb = decode_tape_str_bytes(tape, kn, key_scratch);
        let kstr = core::str::from_utf8(kb)
            .map_err(|_| WriteError::UnsupportedValue("non-UTF-8 logfmt key"))?;
        let full_key: &str = if prefix.is_empty() {
            kstr
        } else {
            fk_buf.clear();
            fk_buf.reserve(prefix.len() + 1 + kstr.len());
            fk_buf.push_str(prefix);
            fk_buf.push('.');
            fk_buf.push_str(kstr);
            &fk_buf
        };
        let vn = nodes[vi];
        val_buf.clear();
        match vn.kind() {
            Some(NodeKind::Object) if vn.n() > 1 => {
                // Save parent key bytes only when recursing into a child object.
                let nested_prefix = if prefix.is_empty() {
                    String::from(kstr)
                } else {
                    core::mem::take(&mut fk_buf)
                };
                emit_object_pairs(
                    tape,
                    vi,
                    &nested_prefix,
                    depth + 1,
                    ascii,
                    binary_format,
                    key_scratch,
                    val_scratch,
                    val_buf,
                    sink,
                )?;
                if !prefix.is_empty() {
                    fk_buf = nested_prefix;
                }
            }
            Some(NodeKind::Object) => sink.emit(full_key, b"{}")?,
            Some(NodeKind::Null) => sink.emit(full_key, b"null")?,
            Some(NodeKind::Number) => {
                let raw = tape.raw_bytes(vn).unwrap_or(b"0");
                sink.emit(full_key, raw)?;
            }
            Some(NodeKind::Float) => {
                write_logfmt_f64(f64::from_bits(vn.lo()), val_buf);
                sink.emit(full_key, val_buf)?;
            }
            Some(NodeKind::String | NodeKind::Text) => {
                let raw = decode_tape_str_bytes(tape, vn, val_scratch);
                write_logfmt_quoted(raw, ascii, val_buf);
                sink.emit(full_key, val_buf)?;
            }
            Some(NodeKind::Bytes) => {
                let raw = tape.raw_bytes(vn).unwrap_or(&[]);
                write_logfmt_binary(raw, binary_format, ascii, val_buf);
                sink.emit(full_key, val_buf)?;
            }
            _ => {
                if write_tape_num_bool(vn, true, val_buf) || write_tape_temporal(vn, true, val_buf)
                {
                    sink.emit(full_key, val_buf)?;
                } else {
                    encode_json_subtree(tape, vi, ascii, val_buf);
                    sink.emit(full_key, val_buf)?;
                }
            }
        }
        ki = tape.next_sibling(vi);
    }
    Ok(())
}

#[cfg(feature = "__columnar")]
fn emit_scalar_pairs(
    val: &ScalarValue,
    prefix: &str,
    depth: usize,
    ascii: bool,
    binary_format: BinaryFormat,
    val_buf: &mut Vec<u8>,
    sink: &mut OutSink<'_>,
) -> Result<(), WriteError> {
    if depth > DEFAULT_MAX_DEPTH {
        return Err(WriteError::UnsupportedValue(
            "logfmt nesting depth limit exceeded",
        ));
    }
    match val {
        ScalarValue::Struct(fields) if fields.is_empty() => Ok(()),
        ScalarValue::Struct(fields) => {
            let mut fk_buf = String::new();
            for (k, v) in fields {
                let fk: &str = if prefix.is_empty() {
                    k.as_ref()
                } else {
                    fk_buf.clear();
                    fk_buf.reserve(prefix.len() + 1 + k.len());
                    fk_buf.push_str(prefix);
                    fk_buf.push('.');
                    fk_buf.push_str(k.as_ref());
                    &fk_buf
                };
                if let ScalarValue::Struct(inner) = v
                    && !inner.is_empty()
                {
                    emit_scalar_pairs(v, fk, depth + 1, ascii, binary_format, val_buf, sink)?;
                } else {
                    val_buf.clear();
                    format_scalar_logfmt(v, ascii, binary_format, val_buf);
                    sink.emit(fk, val_buf)?;
                }
            }
            Ok(())
        }
        _ => Err(WriteError::UnsupportedValue(
            "logfmt writer requires object/struct records",
        )),
    }
}

#[cfg(feature = "__columnar")]
fn format_scalar_logfmt(
    val: &ScalarValue,
    ascii: bool,
    binary_format: BinaryFormat,
    out: &mut Vec<u8>,
) {
    match val {
        ScalarValue::Null => out.extend_from_slice(b"null"),
        ScalarValue::Bool(true) => out.extend_from_slice(b"true"),
        ScalarValue::Bool(false) => out.extend_from_slice(b"false"),
        ScalarValue::Int64(v) => write_i64_bytes(*v, out),
        ScalarValue::UInt64(v) => write_u64_bytes(*v, out),
        ScalarValue::Int128(v) => write_i128_bytes(*v, out),
        ScalarValue::Float64(f) => write_logfmt_f64(*f, out),
        ScalarValue::Date32(d) => write_date32_bytes(*d, out),
        ScalarValue::Timestamp64 { ticks, unit, tz_id } => {
            write_timestamp64_bytes(*ticks, *unit, *tz_id, out)
        }
        ScalarValue::Decimal128 { value, scale, .. } => {
            write_decimal128_bytes(*value, *scale, out);
        }
        ScalarValue::Utf8(s) => write_logfmt_quoted(s.as_bytes(), ascii, out),
        ScalarValue::Binary(b) => write_logfmt_binary(b, binary_format, ascii, out),
        other => {
            let mut j = String::new();
            format_scalar_json(other, &mut j);
            write_logfmt_quoted(j.as_bytes(), ascii, out);
        }
    }
}

fn flush_sorted_pairs(
    mut pairs: Vec<(String, Vec<u8>)>,
    out: &mut dyn ByteWrite,
    buf: &mut Vec<u8>,
) -> Result<u64, WriteError> {
    crate::model::sort_by_cold(&mut pairs, &mut |a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    buf.clear();
    for (i, (k, v)) in pairs.iter().enumerate() {
        if i > 0 {
            buf.push(b' ');
        }
        buf.extend_from_slice(k.as_bytes());
        buf.push(b'=');
        buf.extend_from_slice(v);
    }
    buf.push(b'\n');
    out.write_all(buf)?;
    Ok(buf.len() as u64)
}

/// Streaming `logfmt` document writer implementing [`FormatWriter`].
#[derive(Debug, Clone)]
pub struct LogfmtWriter {
    opts: WriteOptions,
    bytes_written: u64,
    key_scratch: Vec<u8>,
    val_scratch: Vec<u8>,
    val_buf: Vec<u8>,
    buf: Vec<u8>,
}

impl LogfmtWriter {
    /// Creates a new [`LogfmtWriter`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        if opts.tab {
            return Err(WriteError::BadOption("--tab is not supported with logfmt"));
        }
        Ok(Self {
            opts,
            bytes_written: 0,
            key_scratch: Vec::new(),
            val_scratch: Vec::new(),
            val_buf: Vec::new(),
            buf: Vec::new(),
        })
    }

    fn write_one_tree_obj(
        &mut self,
        tape: &TreeTape<'_>,
        obj_idx: usize,
        out: &mut dyn ByteWrite,
    ) -> Result<u64, WriteError> {
        if self.opts.sort_keys {
            let mut pairs = Vec::new();
            let mut sink = OutSink::Sorted(&mut pairs);
            emit_object_pairs(
                tape,
                obj_idx,
                "",
                0,
                self.opts.ascii,
                self.opts.binary_format,
                &mut self.key_scratch,
                &mut self.val_scratch,
                &mut self.val_buf,
                &mut sink,
            )?;
            flush_sorted_pairs(pairs, out, &mut self.buf)
        } else {
            self.buf.clear();
            let mut sink = OutSink::Direct {
                buf: &mut self.buf,
                count: 0,
            };
            emit_object_pairs(
                tape,
                obj_idx,
                "",
                0,
                self.opts.ascii,
                self.opts.binary_format,
                &mut self.key_scratch,
                &mut self.val_scratch,
                &mut self.val_buf,
                &mut sink,
            )?;
            self.buf.push(b'\n');
            out.write_all(&self.buf)?;
            Ok(self.buf.len() as u64)
        }
    }

    #[cfg(feature = "__columnar")]
    fn write_one_scalar_obj(
        &mut self,
        val: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<u64, WriteError> {
        if self.opts.sort_keys {
            let mut pairs = Vec::new();
            let mut sink = OutSink::Sorted(&mut pairs);
            emit_scalar_pairs(
                val,
                "",
                0,
                self.opts.ascii,
                self.opts.binary_format,
                &mut self.val_buf,
                &mut sink,
            )?;
            flush_sorted_pairs(pairs, out, &mut self.buf)
        } else {
            self.buf.clear();
            let mut sink = OutSink::Direct {
                buf: &mut self.buf,
                count: 0,
            };
            emit_scalar_pairs(
                val,
                "",
                0,
                self.opts.ascii,
                self.opts.binary_format,
                &mut self.val_buf,
                &mut sink,
            )?;
            self.buf.push(b'\n');
            out.write_all(&self.buf)?;
            Ok(self.buf.len() as u64)
        }
    }
}

impl FormatWriter for LogfmtWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Logfmt
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let dropped = present_facts_fast(tape, facts) - FormatId::Logfmt.caps().native_facts;
        let nodes = tape.nodes();
        if nodes.is_empty() {
            return Ok(WriteReport {
                bytes_written: 0,
                dropped_facts: dropped,
            });
        }
        let written = match nodes[0].kind() {
            Some(NodeKind::Object) => self.write_one_tree_obj(tape, 0, out)?,
            Some(NodeKind::Array) => {
                let mut total = 0u64;
                let end = (nodes[0].n() as usize).min(nodes.len());
                let mut idx = 1usize;
                while idx < end {
                    if nodes[idx].kind() != Some(NodeKind::Object) {
                        return Err(WriteError::UnsupportedValue(
                            "logfmt array elements must be objects",
                        ));
                    }
                    total += self.write_one_tree_obj(tape, idx, out)?;
                    idx = tape.next_sibling(idx);
                }
                total
            }
            _ => {
                return Err(WriteError::UnsupportedValue(
                    "logfmt writer requires object or array-of-objects root",
                ));
            }
        };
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
        let written = match value {
            ScalarValue::List(items) => {
                let mut total = 0u64;
                for item in items {
                    total += self.write_one_scalar_obj(item, out)?;
                }
                total
            }
            ScalarValue::Struct(_) => self.write_one_scalar_obj(value, out)?,
            _ => {
                return Err(WriteError::UnsupportedValue(
                    "logfmt writer requires object/struct records",
                ));
            }
        };
        self.bytes_written += written;
        Ok(WriteReport {
            bytes_written: written,
            dropped_facts: FactMask::NONE,
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

/// Streaming columnar `logfmt` writer implementing [`FormatBatchWriter`].
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone)]
pub struct LogfmtBatchWriter {
    opts: WriteOptions,
    cols: BatchColLayout,
    bytes_written: u64,
    buf: Vec<u8>,
}

#[cfg(feature = "__columnar")]
impl LogfmtBatchWriter {
    /// Creates a new [`LogfmtBatchWriter`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        if opts.tab {
            return Err(WriteError::BadOption("--tab is not supported with logfmt"));
        }
        Ok(Self {
            opts,
            cols: BatchColLayout::default(),
            bytes_written: 0,
            buf: Vec::with_capacity(16 * 1024),
        })
    }

    fn flush_buf(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if !self.buf.is_empty() {
            out.write_all(&self.buf)?;
            self.bytes_written += self.buf.len() as u64;
            self.buf.clear();
        }
        Ok(())
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for LogfmtBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Logfmt
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        _out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.cols.ensure_validated(
            column_names,
            column_names.len().max(schema.len()),
            self.opts.sort_keys,
            |name| {
                if !is_valid_logfmt_key(name.as_bytes()) {
                    return Err(WriteError::UnsupportedValue("invalid logfmt key"));
                }
                Ok(())
            },
        )?;
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = batch.columns.len();
        self.cols
            .ensure_validated(&[], ncols, self.opts.sort_keys, |name| {
                if !is_valid_logfmt_key(name.as_bytes()) {
                    return Err(WriteError::UnsupportedValue("invalid logfmt key"));
                }
                Ok(())
            })?;
        let sel = batch.sel.as_deref();
        let ascii = self.opts.ascii;
        let binary_format = self.opts.binary_format;
        for row in 0..batch.len() {
            let phys = sel.map_or(row, |s| s[row] as usize);
            let mut first = true;
            for &ci in &self.cols.order {
                if ci >= ncols {
                    continue;
                }
                if !first {
                    self.buf.push(b' ');
                }
                first = false;
                self.buf.extend_from_slice(self.cols.names[ci].as_bytes());
                self.buf.push(b'=');
                let col = &batch.columns[ci];
                if !col.is_valid(phys) {
                    self.buf.extend_from_slice(b"null");
                    continue;
                }
                match (&col.logical_type, &col.data) {
                    (LogicalType::Int32, ColumnData::FlatI32(v)) => {
                        write_i64_bytes(i64::from(v[phys]), &mut self.buf)
                    }
                    (LogicalType::Int64, ColumnData::FlatI64(v)) => {
                        write_i64_bytes(v[phys], &mut self.buf)
                    }
                    (LogicalType::UInt64, ColumnData::FlatU64(v)) => {
                        write_u64_bytes(v[phys], &mut self.buf)
                    }
                    (LogicalType::Float64, ColumnData::FlatF64(v)) => {
                        write_logfmt_f64(v[phys], &mut self.buf)
                    }
                    (LogicalType::Bool, ColumnData::FlatBool(bits)) => {
                        self.buf.extend_from_slice(if bits[phys] != 0 {
                            b"true"
                        } else {
                            b"false"
                        });
                    }
                    (LogicalType::Utf8, ColumnData::StringView { views, buffers }) => {
                        let bytes = views[phys].as_bytes(buffers.as_slice());
                        write_logfmt_quoted(bytes, ascii, &mut self.buf);
                    }
                    _ => {
                        let sv = col.slice_row_typed_scalar(phys);
                        format_scalar_logfmt(&sv, ascii, binary_format, &mut self.buf);
                    }
                }
            }
            self.buf.push(b'\n');
            if self.buf.len() >= 16 * 1024 {
                self.flush_buf(out)?;
            }
        }
        self.flush_buf(out)
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        self.flush_buf(out)?;
        finish_report(out, self.bytes_written)
    }
}
