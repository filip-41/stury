//! Streaming tree/batch writer construction, fact-refusal wrapper, and conversion write helpers.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
#[cfg(feature = "__columnar")]
use alloc::string::String;
use alloc::vec::Vec;

#[allow(unused_imports)]
use crate::formats as fmts;
use crate::host::ByteWrite;
use crate::model::TreeTape;
#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, ScalarValue, TimezoneTable, VectorBatch};
use crate::model::facts::{FactMask, TreeFacts};
use crate::model::format::{CapFlags as C, FormatId as F};
#[cfg(feature = "__columnar")]
use crate::model::write::FormatBatchWriter;
use crate::model::write::{FactsPolicy, FormatWriter, WriteError, WriteOptions, WriteReport};

#[allow(unused_macros)]
macro_rules! bx {
    ($e:expr) => {
        Ok(Box::new($e?))
    };
}

fn chk_w(fmt: F, cap: C, opts: &WriteOptions, msg: &'static str) -> Result<(), WriteError> {
    let fl = fmt.caps().flags;
    if !fl.contains(cap) {
        return Err(WriteError::BadOption(msg));
    }
    if opts.tab && !fl.contains(C::WRITE_PRETTY) {
        return Err(WriteError::BadOption("--tab unsupported"));
    }
    Ok(())
}

fn refuse_facts_msg(dropped: FactMask) -> &'static str {
    use FactMask as FM;
    const XML_ALL: FM = FM::XML_ATTR
        .union(FM::XML_NAMESPACE)
        .union(FM::XML_PI)
        .union(FM::XML_DOCTYPE)
        .union(FM::XML_CDATA)
        .union(FM::COMMENT);
    const YAML_ALL: FM = FM::YAML_TAG
        .union(FM::YAML_ANCHOR)
        .union(FM::YAML_ALIAS)
        .union(FM::STYLE)
        .union(FM::COMMENT);
    macro_rules! fm {
        ($($k:ident => $s:literal),* $(,)?) => {
            match dropped {
                $(FM::$k => concat!("conversion would drop semantic facts: ", $s),)*
                m if m == (FM::STYLE | FM::COMMENT) => "conversion would drop semantic facts: style, comment",
                m if (m - XML_ALL).is_empty() => "conversion would drop semantic facts: xml markup/comments",
                m if (m - YAML_ALL).is_empty() => "conversion would drop semantic facts: yaml tags/anchors/style/comments",
                _ => "conversion would drop semantic facts: multiple fact kinds",
            }
        };
    }
    fm! {
        XML_ATTR => "xml-attr", XML_NAMESPACE => "xml-namespace", XML_PI => "xml-pi",
        XML_DOCTYPE => "xml-doctype", XML_CDATA => "xml-cdata", YAML_TAG => "yaml-tag",
        YAML_ANCHOR => "yaml-anchor", YAML_ALIAS => "yaml-alias", STYLE => "style",
        COMMENT => "comment", CBOR_TAG => "cbor-tag", MSGPACK_EXT => "msgpack-ext",
        RAW_NUMERIC => "raw-numeric", TEMPLATE_EXPR => "template-expr",
        FRONTMATTER => "frontmatter",
    }
}

struct RefuseFactsWriter {
    inner: Box<dyn FormatWriter>,
    native_facts: FactMask,
}

impl RefuseFactsWriter {
    fn check(rep: WriteReport) -> Result<WriteReport, WriteError> {
        if !rep.dropped_facts.is_empty() {
            return Err(WriteError::UnsupportedValue(refuse_facts_msg(
                rep.dropped_facts,
            )));
        }
        Ok(rep)
    }
}

impl FormatWriter for RefuseFactsWriter {
    #[inline]
    fn format(&self) -> F {
        self.inner.format()
    }
    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let dropped = crate::model::write::present_facts(tape, facts) - self.native_facts;
        if !dropped.is_empty() {
            return Err(WriteError::UnsupportedValue(refuse_facts_msg(dropped)));
        }
        Self::check(self.inner.write_tree(tape, facts, out)?)
    }
    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        Self::check(self.inner.write_scalar(value, out)?)
    }
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        Self::check(self.inner.finish(out)?)
    }
}

/// Constructs a streaming [`FormatWriter`] for `fmt`, validating `opts` against `fmt.caps()`.
pub fn make_tree_writer(fmt: F, opts: WriteOptions) -> Result<Box<dyn FormatWriter>, WriteError> {
    make_tree_writer_for_src(None, fmt, opts)
}

/// Constructs a streaming [`FormatWriter`] for `fmt` with optional source-format context
/// (e.g., enabling multi-root XML `<document>` wrapping when converting from `Markdown`).
pub(crate) fn make_tree_writer_for_src(
    src_fmt: Option<F>,
    fmt: F,
    opts: WriteOptions,
) -> Result<Box<dyn FormatWriter>, WriteError> {
    chk_w(fmt, C::WRITE_TREE, &opts, "tree writer not implemented")?;
    let refuse = opts.facts_policy == FactsPolicy::Refuse;
    let show_tags = opts.show_tags;
    let _ = (&opts, src_fmt);
    let writer: Result<Box<dyn FormatWriter>, WriteError> = match fmt {
        #[cfg(feature = "fmt-json")]
        F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464 => {
            bx!(fmts::json::write::JsonWriter::new(fmt, opts))
        }
        #[cfg(feature = "fmt-config")]
        F::Toml => bx!(fmts::toml::write::TomlWriter::new(opts)),
        #[cfg(feature = "fmt-config")]
        F::Hcl => bx!(fmts::hcl::write::HclWriter::new(opts)),
        #[cfg(feature = "fmt-yaml")]
        F::Yaml => bx!(fmts::yaml::write::YamlWriter::new(opts)),
        #[cfg(feature = "fmt-xml")]
        F::Xml if src_fmt == Some(F::Markdown) => bx!(fmts::xml::write::XmlWriter::with_options(
            fmts::xml::write::XmlWriteOptions {
                base: opts,
                root_tag: alloc::string::String::from("document"),
                wrap_multi_root: true,
                ..Default::default()
            }
        )),
        #[cfg(feature = "fmt-xml")]
        F::Xml => bx!(fmts::xml::write::XmlWriter::new(opts)),
        #[cfg(feature = "fmt-html")]
        F::Html => bx!(fmts::html::write::HtmlWriter::new(opts)),
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => bx!(fmts::logfmt::write::LogfmtWriter::new(opts)),
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => bx!(fmts::markdown::write::MarkdownWriter::new(opts)),
        #[cfg(feature = "fmt-config")]
        F::Ini => bx!(fmts::ini::write::IniWriter::new(opts)),
        #[cfg(feature = "fmt-config")]
        F::Dotenv => bx!(fmts::dotenv::write::DotenvWriter::new(opts)),
        #[cfg(feature = "fmt-config")]
        F::Properties => bx!(fmts::properties::write::PropertiesWriter::new(opts)),
        #[cfg(feature = "fmt-config")]
        F::Lua => bx!(fmts::lua::write::LuaWriter::new(opts)),
        #[cfg(feature = "fmt-binary")]
        F::Cbor => bx!(fmts::cbor::CborWriter::from_write_options(opts)),
        #[cfg(feature = "fmt-binary")]
        F::MsgPack => bx!(fmts::msgpack::MsgPackWriter::from_write_options(opts)),
        #[cfg(feature = "fmt-protobuf")]
        F::Protobuf => Ok(Box::new(fmts::protobuf::ProtobufWriter::new(opts))),
        #[cfg(feature = "fmt-protobuf")]
        F::Textproto => Ok(Box::new(fmts::protobuf::TextprotoWriter::new(opts))),
        _ => Err(WriteError::BadOption("feature not enabled: tree writer")),
    };
    let writer = writer?;
    Ok(if refuse {
        let mut native_facts = fmt.caps().native_facts;
        if show_tags && matches!(fmt, F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464) {
            native_facts =
                native_facts | FactMask::YAML_TAG | FactMask::CBOR_TAG | FactMask::MSGPACK_EXT;
        }
        Box::new(RefuseFactsWriter {
            inner: writer,
            native_facts,
        })
    } else {
        writer
    })
}

/// Constructs a streaming columnar [`FormatBatchWriter`] for `fmt`.
#[cfg(feature = "__columnar")]
pub fn make_batch_writer(
    fmt: F,
    opts: WriteOptions,
) -> Result<Box<dyn FormatBatchWriter>, WriteError> {
    chk_w(fmt, C::WRITE_BATCH, &opts, "batch writer not implemented")?;
    let _ = &opts;
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Json | F::Ndjson | F::Rfc7464 => bx!(fmts::json::write::JsonBatchWriter::new(fmt, opts)),
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => bx!(fmts::logfmt::write::LogfmtBatchWriter::new(opts)),
        #[cfg(feature = "fmt-csv")]
        F::Csv | F::Tsv => bx!(fmts::csv::write::CsvBatchWriter::new(fmt, opts)),
        #[cfg(feature = "fmt-yaml")]
        F::Yaml => bx!(fmts::yaml::write::YamlBatchWriter::new(opts)),
        #[cfg(feature = "fmt-xml")]
        F::Xml => bx!(fmts::xml::write::XmlBatchWriter::new(opts)),
        #[cfg(feature = "fmt-html")]
        F::Html => bx!(fmts::html::write::HtmlBatchWriter::new(opts)),
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => bx!(fmts::markdown::write::MarkdownBatchWriter::new(opts)),
        #[cfg(feature = "fmt-parquet")]
        F::Parquet => bx!(fmts::parquet::write::ParquetBatchWriter::new(opts)),
        #[cfg(feature = "fmt-orc")]
        F::Orc => bx!(fmts::orc::write::OrcBatchWriter::new(opts)),
        #[cfg(feature = "fmt-arrow")]
        F::ArrowIpc => bx!(fmts::arrow::ArrowBatchWriter::from_write_options(opts)),
        #[cfg(feature = "fmt-avro")]
        F::Avro => bx!(fmts::avro::AvroBatchWriter::from_write_options(opts)),
        #[cfg(feature = "fmt-sty")]
        F::Sty => bx!(fmts::sty::StyWriter::from_write_options(opts)),
        #[cfg(feature = "fmt-sheet")]
        F::Xlsx | F::Ods => bx!(fmts::sheet::SheetBatchWriter::new(fmt, opts)),
        #[cfg(feature = "fmt-sqlite")]
        F::Sqlite => bx!(fmts::sqlite::SqliteBatchWriter::new(opts)),
        _ => Err(WriteError::BadOption("feature not enabled: batch writer")),
    }
}

pub(super) fn write_json_array_elem(
    body: &[u8],
    compact: bool,
    step: &[u8],
    out: &mut dyn ByteWrite,
) -> Result<(), crate::host::IoError> {
    let body = body.strip_suffix(b"\n").unwrap_or(body);
    if compact {
        return out.write_all(body);
    }
    for (li, line) in body.split(|&b| b == b'\n').enumerate() {
        if li > 0 {
            out.write_all(b"\n")?;
        }
        out.write_all(step)?;
        out.write_all(line)?;
    }
    Ok(())
}

pub(super) fn json_indent_step(opts: &WriteOptions) -> Vec<u8> {
    if opts.tab {
        alloc::vec![b'\t']
    } else {
        alloc::vec![b' '; opts.indent as usize]
    }
}

/// Wraps multiple serialized JSON documents into a JSON array, returning single/empty docs as-is.
pub(crate) fn wrap_json_docs_array(docs: Vec<Vec<u8>>, opts: &WriteOptions) -> Vec<u8> {
    if docs.len() <= 1 {
        return docs.into_iter().next().unwrap_or_default();
    }
    let step = json_indent_step(opts);
    let mut out = Vec::with_capacity(docs.iter().map(Vec::len).sum::<usize>() + docs.len() * 4 + 8);
    let _ = out.write_all(if opts.compact { b"[" } else { b"[\n" });
    for (i, d) in docs.iter().enumerate() {
        if i > 0 {
            let _ = out.write_all(if opts.compact { b"," } else { b",\n" });
        }
        let _ = write_json_array_elem(d, opts.compact, &step, &mut out);
    }
    let _ = out.write_all(if opts.compact { b"]\n" } else { b"\n]\n" });
    out
}

/// Writes materialized columnar batches directly into `out` via `make_batch_writer`.
#[cfg(feature = "__columnar")]
pub(crate) fn emit_batches_to(
    to: F,
    opts: &WriteOptions,
    names: &[String],
    schema: &[LogicalType],
    batches: &[VectorBatch<'_>],
    out: &mut dyn ByteWrite,
) -> Result<(), WriteError> {
    let mut w = make_batch_writer(to, opts.clone())?;
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    w.begin(&refs, schema, out)?;
    for b in batches {
        w.write_batch(b, out)?;
    }
    w.finish(out).map(|_| ())
}

/// Serializes columnar `(names, schema, batches)` into any supported output format (`to`),
/// uniting `emit_batches_to`, `write_batches_to_tree`, and [`crate::model::format::FormatId::ArrowIpc`] timezone
/// propagation.
#[cfg(feature = "__columnar")]
pub fn serialize_batches(
    names: &[String],
    schema: &[LogicalType],
    batches: &[VectorBatch<'_>],
    to: F,
    opts: WriteOptions,
    tz_table: Option<TimezoneTable>,
    out: &mut dyn ByteWrite,
) -> Result<(), WriteError> {
    let flags = to.caps().flags;
    if flags.contains(C::WRITE_BATCH) && to != F::Json {
        #[cfg(feature = "fmt-arrow")]
        if to == F::ArrowIpc
            && let Some(tz) = tz_table
        {
            chk_w(to, C::WRITE_BATCH, &opts, "batch writer not implemented")?;
            let format = match opts.framing {
                Some(
                    crate::model::format::RecordFraming::Newline
                    | crate::model::format::RecordFraming::RecordSeparator,
                ) => fmts::arrow::ArrowFormat::Stream,
                None => fmts::arrow::ArrowFormat::File,
            };
            let mut w = fmts::arrow::ArrowBatchWriter::new(fmts::arrow::ArrowWriteOptions {
                format,
                timezones: tz,
                ..fmts::arrow::ArrowWriteOptions::default()
            });
            let refs: Vec<&str> = names.iter().map(String::as_str).collect();
            w.begin(&refs, schema, out)?;
            for b in batches {
                w.write_batch(b, out)?;
            }
            return w.finish(out).map(|_| ());
        }
        let _ = tz_table;
        return emit_batches_to(to, &opts, names, schema, batches, out);
    }
    let _ = tz_table;
    let mut w = make_tree_writer(to, opts)?;
    let multi = flags.contains(C::MULTI_DOC);
    write_batches_to_tree(names, batches, multi, w.as_mut(), out)?;
    w.finish(out).map(|_| ())
}

#[cfg(feature = "__columnar")]
pub(crate) fn table_batches_to_scalar_list(
    names: &[String],
    batches: &[VectorBatch<'_>],
) -> ScalarValue {
    let rows = batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |i| {
                let p = b.sel.as_ref().map_or(i, |s| s[i] as usize);
                ScalarValue::Struct(
                    names
                        .iter()
                        .enumerate()
                        .map(|(c, n)| (n.as_str().into(), b.columns[c].slice_row_typed_scalar(p)))
                        .collect(),
                )
            })
        })
        .collect();
    ScalarValue::List(rows)
}

/// Streams columnar rows from `batches` into a tree [`FormatWriter`].
#[cfg(feature = "__columnar")]
pub(crate) fn write_batches_to_tree(
    names: &[String],
    batches: &[VectorBatch<'_>],
    multi_doc: bool,
    w: &mut dyn FormatWriter,
    out: &mut dyn ByteWrite,
) -> Result<(), WriteError> {
    if !multi_doc {
        return w
            .write_scalar(&table_batches_to_scalar_list(names, batches), out)
            .map(|_| ());
    }
    for b in batches {
        for i in 0..b.len() {
            let p = b.sel.as_ref().map_or(i, |s| s[i] as usize);
            let row = ScalarValue::Struct(
                names
                    .iter()
                    .enumerate()
                    .map(|(c, n)| (n.as_str().into(), b.columns[c].slice_row_typed_scalar(p)))
                    .collect(),
            );
            w.write_scalar(&row, out)?;
        }
    }
    Ok(())
}
