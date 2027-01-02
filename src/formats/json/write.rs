//! Streaming JSON / NDJSON / RFC 7464 writers implementing
//! [`crate::model::write::FormatWriter`] and `crate::model::write::FormatBatchWriter` directly
//! over [`crate::host::ByteWrite`] (`no_std + alloc`, zero global state).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::facts::{FactKind, FactMask, TreeFacts};
use crate::model::format::FormatId;
#[cfg(feature = "__columnar")]
use crate::model::format::RecordFraming;
use crate::model::write::{
    ColorPalette, FormatWriter, JsonSink, WriteError, WriteOptions, WriteReport,
    decode_tape_str_bytes, finish_report, present_facts_fast, validate_indent,
    write_tape_json_with_facts,
};
use crate::model::{NodeKind, TreeTape};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::write::{
    BatchColLayout, C_FIELD, C_OBJ, FormatBatchWriter, write_col_row_json, write_scalar_json,
};

fn init_json_opts(
    format: FormatId,
    mut opts: WriteOptions,
    allow_extended: bool,
) -> Result<(WriteOptions, Option<ColorPalette>), WriteError> {
    let ok = matches!(
        format,
        FormatId::Json | FormatId::Ndjson | FormatId::Rfc7464
    ) || (allow_extended && matches!(format, FormatId::Jsonc | FormatId::Json5));
    if !ok {
        return Err(WriteError::BadOption(
            "JSON writer supports only json, jsonc, json5, ndjson, or json-seq",
        ));
    }
    validate_indent(&opts)?;
    if matches!(format, FormatId::Ndjson | FormatId::Rfc7464) {
        if opts.tab {
            return Err(WriteError::BadOption(
                "--tab is not supported with ndjson/json-seq",
            ));
        }
        opts.compact = true;
    }
    let palette = opts
        .color
        .then(|| ColorPalette::from_opt(opts.jq_colors.as_deref()));
    Ok((opts, palette))
}

#[derive(Debug, Clone, Default)]
struct JsonWriterScratch {
    buf: Vec<u8>,
    scratch: Vec<u8>,
}

/// Streaming JSON / NDJSON / RFC 7464 document writer implementing [`FormatWriter`].
#[derive(Debug, Clone)]
pub struct JsonWriter {
    format: FormatId,
    opts: WriteOptions,
    palette: Option<ColorPalette>,
    bytes_written: u64,
    scratch: Option<Box<JsonWriterScratch>>,
}

impl JsonWriter {
    /// Creates a new [`JsonWriter`] targeting `format` (`Json`, `Jsonc`, `Json5`, `Ndjson`, or `Rfc7464`).
    pub fn new(format: FormatId, opts: WriteOptions) -> Result<Self, WriteError> {
        let (opts, palette) = init_json_opts(format, opts, true)?;
        Ok(Self {
            format,
            opts,
            palette,
            bytes_written: 0,
            scratch: None,
        })
    }

    fn emit_doc(
        &mut self,
        out: &mut dyn ByteWrite,
        dropped_facts: FactMask,
        body: impl FnOnce(&WriteOptions, &mut JsonSink<'_>, &mut Vec<u8>) -> Result<(), WriteError>,
    ) -> Result<WriteReport, WriteError> {
        let sc = self
            .scratch
            .get_or_insert_with(|| Box::new(JsonWriterScratch::default()));
        let buf = core::mem::take(&mut sc.buf);
        let mut sink = JsonSink::with_buffers(out, &self.opts, self.palette.as_ref(), false, buf);
        let res = sink.write_framed_record(self.format == FormatId::Rfc7464, &self.opts, |s| {
            body(&self.opts, s, &mut sc.scratch)
        });
        let written = sink.written;
        sc.buf = sink.into_buffers();
        res?;
        self.bytes_written += written;
        Ok(WriteReport {
            bytes_written: written,
            dropped_facts,
        })
    }
}

impl FormatWriter for JsonWriter {
    #[inline]
    fn format(&self) -> FormatId {
        self.format
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let present = present_facts_fast(tape, facts);
        let mut dropped = present - self.format.caps().native_facts;
        let is_ext = matches!(self.format, FormatId::Jsonc | FormatId::Json5);
        let emit_comments = is_ext
            && !self.opts.compact
            && facts.is_some_and(|f| f.mask().contains(FactMask::COMMENT));
        if is_ext && present.contains(FactMask::COMMENT) && !emit_comments {
            dropped.insert(FactMask::COMMENT);
        }
        if self.format == FormatId::Json5 && present.contains(FactMask::STYLE) {
            dropped.insert(FactMask::STYLE);
        }
        let tag_mask = FactMask::CBOR_TAG | FactMask::YAML_TAG | FactMask::MSGPACK_EXT;
        let emit_tags = self.opts.show_tags && facts.is_some_and(|f| f.mask().intersects(tag_mask));
        if emit_tags {
            dropped = dropped - tag_mask;
        }
        let allow_non_finite = self.format == FormatId::Json5 || self.opts.allow_non_finite;
        self.emit_doc(out, dropped, |opts, sink, scratch| {
            scratch.clear();
            sink.set_allow_non_finite(allow_non_finite);
            if opts.emit_raw_strings()
                && let Some(&node) = tape.nodes().first()
                && node.kind() == Some(NodeKind::String)
            {
                sink.write_raw_str(decode_tape_str_bytes(tape, node, scratch), opts)
            } else {
                write_tape_json_with_facts(
                    tape,
                    if emit_comments || emit_tags {
                        facts
                    } else {
                        None
                    },
                    emit_comments.then_some(emit_jsonc_comments),
                    sink,
                    scratch,
                )
            }
        })
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        self.emit_doc(out, FactMask::NONE, |opts, sink, _| {
            if opts.emit_raw_strings()
                && let ScalarValue::Utf8(s) = value
            {
                sink.write_raw_str(s.as_bytes(), opts)
            } else {
                write_scalar_json(value, 0, sink)
            }
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

fn emit_jsonc_comments(
    tape: &TreeTape<'_>,
    facts: &TreeFacts,
    node_idx: usize,
    depth: usize,
    sink: &mut JsonSink<'_>,
    indent_first: bool,
) -> Result<(), WriteError> {
    let mut emitted = false;
    for e in facts.facts_for(node_idx as u32) {
        let FactKind::Comment(sp) = e.kind else {
            continue;
        };
        let Some(raw) = facts
            .resolve_span(sp, tape.src())
            .map(<[u8]>::trim_ascii)
            .filter(|r| !r.is_empty())
        else {
            continue;
        };
        if emitted || indent_first {
            sink.push_indent(depth)?;
        }
        if raw.starts_with(b"/*") && raw.ends_with(b"*/") && raw.len() >= 4 {
            sink.push_bytes(raw)?;
        } else if let Some(rest) = raw.strip_prefix(b"//") {
            let line = rest
                .split(|&b| matches!(b, b'\n' | b'\r'))
                .next()
                .unwrap_or(rest);
            sink.push_wrapped(b"//", line, b"")?;
        } else {
            let body = raw
                .strip_prefix(b"<!--")
                .and_then(|s| s.strip_suffix(b"-->"))
                .unwrap_or(raw);
            for (li, line) in body.split(|&b| b == b'\n').enumerate() {
                if li > 0 {
                    if !indent_first {
                        sink.push_byte(b'\n')?;
                    }
                    sink.push_indent(depth)?;
                }
                let line = line.strip_suffix(b"\r").unwrap_or(line);
                let line = line.strip_prefix(b"#").unwrap_or(line);
                let pfx = if !line.is_empty() && !line.starts_with(b" ") {
                    b"// ".as_slice()
                } else {
                    b"//"
                };
                sink.push_wrapped(pfx, line, b"")?;
            }
        }
        if !indent_first {
            sink.push_byte(b'\n')?;
        }
        emitted = true;
    }
    Ok(())
}

/// Streaming columnar JSON / NDJSON / RFC 7464 batch writer implementing [`FormatBatchWriter`].
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone)]
pub struct JsonBatchWriter {
    format: FormatId,
    opts: WriteOptions,
    palette: Option<ColorPalette>,
    cols: BatchColLayout,
    col_prefixes: Vec<Vec<u8>>,
    buf: Vec<u8>,
    bytes_written: u64,
}

#[cfg(feature = "__columnar")]
impl JsonBatchWriter {
    /// Creates a new [`JsonBatchWriter`] targeting `format` (`Json`, `Ndjson`, or `Rfc7464`).
    pub fn new(format: FormatId, opts: WriteOptions) -> Result<Self, WriteError> {
        let (opts, palette) = init_json_opts(format, opts, false)?;
        Ok(Self {
            format,
            opts,
            palette,
            cols: BatchColLayout::default(),
            col_prefixes: Vec::new(),
            buf: Vec::new(),
            bytes_written: 0,
        })
    }

    fn ensure_cols(&mut self, column_names: &[&str], ncols: usize) {
        let rebuilt = self
            .cols
            .ensure_validated(column_names, ncols, self.opts.sort_keys, |_| Ok(()))
            .unwrap_or(false);
        if rebuilt {
            self.col_prefixes.clear();
            self.col_prefixes.reserve(self.cols.order.len());
            for (pos, &ci) in self.cols.order.iter().enumerate() {
                let mut bytes = Vec::new();
                {
                    let mut tmp =
                        JsonSink::new(&mut bytes, &self.opts, self.palette.as_ref(), false);
                    let colon = tmp.colon();
                    let _ = tmp.push_colored(C_OBJ, if pos == 0 { b"{" } else { b"," });
                    let _ = tmp.push_indent(1);
                    let _ = tmp.push_json_str(self.cols.names[ci].as_bytes(), C_FIELD);
                    let _ = tmp.push_colored(C_OBJ, colon);
                    let _ = tmp.flush_buf();
                }
                self.col_prefixes.push(bytes);
            }
        }
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for JsonBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        self.format
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        _out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.ensure_cols(column_names, column_names.len().max(schema.len()));
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = batch.columns.len();
        self.ensure_cols(&[], ncols);
        let buf = core::mem::take(&mut self.buf);
        let mut sink = JsonSink::with_buffers(out, &self.opts, self.palette.as_ref(), false, buf);
        let res = (|| -> Result<(), WriteError> {
            let colon = sink.colon();
            let rs = self.format == FormatId::Rfc7464
                || self.opts.framing == Some(RecordFraming::RecordSeparator);
            let sel = batch.sel.as_deref();
            for row in 0..batch.len() {
                let phys = sel.map_or(row, |s| s[row] as usize);
                if rs {
                    sink.push_byte(0x1E)?;
                }
                if ncols == 0 {
                    sink.push_colored(C_OBJ, b"{}")?;
                } else if self.cols.order.len() == ncols {
                    for (pos, &ci) in self.cols.order.iter().enumerate() {
                        sink.push_bytes(&self.col_prefixes[pos])?;
                        write_col_row_json(&batch.columns[ci], phys, 1, &mut sink)?;
                    }
                    sink.push_indent(0)?;
                    sink.push_colored(C_OBJ, b"}")?;
                } else {
                    sink.push_colored(C_OBJ, b"{")?;
                    let mut first = true;
                    for &ci in &self.cols.order {
                        if ci >= ncols {
                            continue;
                        }
                        if !first {
                            sink.push_colored(C_OBJ, b",")?;
                        }
                        first = false;
                        sink.push_indent(1)?;
                        sink.push_json_str(self.cols.names[ci].as_bytes(), C_FIELD)?;
                        sink.push_colored(C_OBJ, colon)?;
                        write_col_row_json(&batch.columns[ci], phys, 1, &mut sink)?;
                    }
                    sink.push_indent(0)?;
                    sink.push_colored(C_OBJ, b"}")?;
                }
                sink.push_record_end(&self.opts)?;
            }
            sink.flush_buf()
        })();
        let written = sink.written;
        self.buf = sink.into_buffers();
        self.bytes_written += written;
        res
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

#[cfg(test)]
mod tests {
    use alloc::string::String;

    use super::*;

    fn write_compact(src: &[u8], sort_keys: bool) -> String {
        let tape = crate::formats::json::build(src, crate::formats::json::ParseOptions::default())
            .unwrap();
        let mut out = Vec::new();
        let mut w = JsonWriter::new(
            FormatId::Json,
            WriteOptions {
                compact: true,
                sort_keys,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        w.write_tree(&tape, None, &mut out).unwrap();
        String::from_utf8(out).unwrap()
    }

    #[test]
    fn wide_object_unique_duplicate_and_sorted_key_parity() {
        // 1,000-key unique object preserves exact key order.
        let mut s = String::from("{");
        for i in 0..1000usize {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&alloc::format!("\"k{i:04}\":{i}"));
        }
        s.push('}');
        let got = write_compact(s.as_bytes(), false);
        assert_eq!(got, alloc::format!("{s}\n"));

        // Wide object with duplicate keys (first-key order, last-value wins) + escaped duplicate.
        let mut dup = String::from(r#"{"\u0061":1,"b":2,"a":3"#);
        for i in 0..32usize {
            dup.push_str(&alloc::format!(",\"k{i:02}\":{i}"));
        }
        dup.push_str(r#","k05":555,"k30":3030}"#);
        let got_dup = write_compact(dup.as_bytes(), false);
        assert!(got_dup.starts_with(r#"{"a":3,"b":2,"k00":0,"#));
        assert!(got_dup.contains(r#""k05":555"#));
        assert!(got_dup.contains(r#""k30":3030,"k31":31}"#));
        assert!(!got_dup.contains(r#""k05":5,"#));

        // Sorted keys with duplicates.
        let got_sorted = write_compact(br#"{"z":1,"a":2,"m":3,"a":4}"#, true);
        assert_eq!(got_sorted, "{\"a\":4,\"m\":3,\"z\":1}\n");
    }

    #[test]
    fn binary_format_hex_show_tags_and_non_finite() {
        use crate::model::facts::{FactKind, FactSpan, TreeFacts};
        use crate::model::write::BinaryFormat;
        use crate::model::{Node, NodeKind, NodeRole, TreeTape};

        // BinaryFormat::Hex + show_tags on CborTag
        let raw = [0xDEu8, 0xAD, 0xBE, 0xEF];
        let tape = TreeTape::from_parallel_parts(
            &raw,
            alloc::vec![Node::new_raw(0, 4, NodeKind::Bytes, NodeRole::Value, 0)],
            Vec::new(),
            Vec::new(),
            0,
        );
        let mut facts = TreeFacts::new();
        facts.push(0, FactKind::CborTag(24));
        let mut out = Vec::new();
        let mut w = JsonWriter::new(
            FormatId::Json,
            WriteOptions {
                compact: true,
                binary_format: BinaryFormat::Hex,
                show_tags: true,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        w.write_tree(&tape, Some(&facts), &mut out).unwrap();
        assert_eq!(
            String::from_utf8(out).unwrap(),
            "{\"$tag\":24,\"$value\":\"deadbeef\"}\n"
        );

        // YamlTag + allow_non_finite on Float
        let tape2 = TreeTape::from_parallel_parts(
            b"!custom",
            alloc::vec![Node::new_raw(
                f64::INFINITY.to_bits(),
                0,
                NodeKind::Float,
                NodeRole::Value,
                0,
            )],
            Vec::new(),
            Vec::new(),
            0,
        );
        let mut facts2 = TreeFacts::new();
        facts2.push(0, FactKind::YamlTag(FactSpan::source(0, 7)));
        let mut out2 = Vec::new();
        let mut w2 = JsonWriter::new(
            FormatId::Json5,
            WriteOptions {
                compact: true,
                allow_non_finite: true,
                show_tags: true,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        w2.write_tree(&tape2, Some(&facts2), &mut out2).unwrap();
        assert_eq!(
            String::from_utf8(out2).unwrap(),
            "{\"$tag\":\"!custom\",\"$value\":Infinity}\n"
        );
    }

    #[test]
    fn ascii_output_overrides_raw_string_unquoting_while_keeping_terminators() {
        let tape =
            crate::formats::json::build("\"caf\u{00e9}\u{1f600}\"".as_bytes(), Default::default())
                .unwrap();
        let cases: &[(bool, bool, bool, &[u8])] = &[
            (true, false, false, b"\"caf\\u00e9\\ud83d\\ude00\"\n"),
            (false, true, false, b"\"caf\\u00e9\\ud83d\\ude00\""),
            (false, false, true, b"\"caf\\u00e9\\ud83d\\ude00\"\0"),
        ];
        for &(raw_output, join_output, nul_terminated, want) in cases {
            let opts = WriteOptions {
                raw_output,
                join_output,
                nul_terminated,
                ascii: true,
                ..WriteOptions::default()
            };
            let mut out = Vec::new();
            JsonWriter::new(FormatId::Json, opts.clone())
                .unwrap()
                .write_tree(&tape, None, &mut out)
                .unwrap();
            assert_eq!(out, want);
            #[cfg(feature = "__columnar")]
            {
                let mut out_sc = Vec::new();
                JsonWriter::new(FormatId::Json, opts)
                    .unwrap()
                    .write_scalar(
                        &ScalarValue::Utf8("caf\u{00e9}\u{1f600}".into()),
                        &mut out_sc,
                    )
                    .unwrap();
                assert_eq!(out_sc, want);
            }
        }

        // Embedded NUL under --raw-output0 -a escapes as \u0000 instead of erroring.
        let nul_tape = crate::formats::json::build(br#""a\u0000b""#, Default::default()).unwrap();
        let mut out_nul = Vec::new();
        JsonWriter::new(
            FormatId::Json,
            WriteOptions {
                nul_terminated: true,
                ascii: true,
                ..WriteOptions::default()
            },
        )
        .unwrap()
        .write_tree(&nul_tape, None, &mut out_nul)
        .unwrap();
        assert_eq!(out_nul, b"\"a\\u0000b\"\0");

        // Non-root tape node (`write_tape_json_at`).
        let obj_tape = crate::formats::json::build(
            "{\"s\":\"caf\u{00e9}\u{1f600}\"}".as_bytes(),
            Default::default(),
        )
        .unwrap();
        let mut out_at = Vec::new();
        crate::model::write::write_tape_json_at(
            &obj_tape,
            2,
            &WriteOptions {
                raw_output: true,
                ascii: true,
                ..WriteOptions::default()
            },
            &mut out_at,
        )
        .unwrap();
        assert_eq!(out_at, b"\"caf\\u00e9\\ud83d\\ude00\"\n");
    }
}
