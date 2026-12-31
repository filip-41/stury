//! Buffered stdout/file writer with lazy atomic `-o`, unified color policy,
//! `WriteOptions` construction, and compact scalar JSON formatting.

#![forbid(unsafe_code)]

use std::env;
use std::fs::{File, OpenOptions};
use std::io::{self, BufWriter, IsTerminal, Stdout, Write};
use std::path::Path;

use stury::formats::sheet::{SheetBatchWriter, SheetWriteOptions};
use stury::formats::yaml::{YamlBatchWriter, YamlWriteOptions, YamlWriter};
use stury::formats::{make_batch_writer, make_tree_writer};
use stury::host::{ByteWrite, IoError, StdWrite};
use stury::io::{CompressWriter, OutputCodec};
use stury::model::columnar::{LogicalType, ScalarValue, VectorBatch};
use stury::model::format::{CapFlags, FormatId, RecordFraming};
use stury::model::write::{
    FactsPolicy, FormatBatchWriter, FormatWriter, WriteError, WriteOptions, WriteReport,
};

use super::args::{CliDupsPolicy, CliFactsPolicy, CliOptions, ColorMode, OutputFormat};
use super::diag::{CliError, should_color_stdout};
use super::io::{AtomicFileWriter, is_binary_format, output_needs_atomic};
use super::table::TableStyle;

pub(crate) fn check_binary_stdout_tty(o: &CliOptions, out_f: FormatId) -> Result<(), CliError> {
    if is_binary_format(out_f)
        && o.output_file.is_none()
        && !o.in_place
        && !o.check
        && !o.diff_preview
        && !o.force
        && io::stdout().is_terminal()
    {
        return Err(CliError::usage(format!(
            "stury: refusing to write binary format '{}' directly to a terminal (use -o/--output FILE, pipe/redirect stdout, or pass --force)",
            out_f.name()
        )));
    }
    Ok(())
}

/// Resolves whether stdout document output should emit ANSI colors.
/// Always `false` for `--in-place`, `--check`, `--diff`, or `-o/--output FILE` (prevents TTY ANSI
/// corruption in rewritten files, false dirty status on `fmt --check`, and ANSI-corrupted diffs).
pub(crate) fn resolve_stdout_color(o: &CliOptions, raw: bool) -> bool {
    if o.in_place || o.check || o.diff_preview || o.output_file.is_some() {
        return false;
    }
    if raw && o.color == ColorMode::Auto {
        return false;
    }
    should_color_stdout(o.color)
}

/// Resolves whether unified diff preview lines (`+`/`-`/`@@`) on stdout should emit ANSI colors.
pub(crate) fn resolve_diff_color(o: &CliOptions) -> bool {
    o.output_file.is_none() && should_color_stdout(o.color)
}

enum ActiveFile {
    Direct(BufWriter<File>),
    Atomic(BufWriter<AtomicFileWriter>),
}

impl ActiveFile {
    fn write_bytes(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Direct(w) => w.write(buf),
            Self::Atomic(w) => w.write(buf),
        }
    }
    fn flush_inner(&mut self) -> io::Result<()> {
        match self {
            Self::Direct(w) => w.flush(),
            Self::Atomic(w) => w.flush(),
        }
    }
    fn finish(self) -> io::Result<()> {
        match self {
            Self::Direct(mut w) => w.flush(),
            Self::Atomic(mut w) => {
                w.flush()?;
                let mut inner = w
                    .into_inner()
                    .map_err(|e| io::Error::other(e.to_string()))?;
                inner.commit()
            }
        }
    }
}

struct LazyFile {
    path: String,
    atomic: bool,
    append: bool,
    active: Option<ActiveFile>,
}

impl LazyFile {
    fn ensure_open(&mut self) -> io::Result<&mut ActiveFile> {
        if self.active.is_none() {
            let af = if self.append {
                let f = OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&self.path)?;
                ActiveFile::Direct(BufWriter::with_capacity(256 * 1024, f))
            } else if self.atomic {
                let aw = AtomicFileWriter::create(&self.path, false, true)
                    .map_err(|e| io::Error::other(e.message))?;
                ActiveFile::Atomic(BufWriter::with_capacity(256 * 1024, aw))
            } else {
                let f = File::create(&self.path)?;
                ActiveFile::Direct(BufWriter::with_capacity(256 * 1024, f))
            };
            self.active = Some(af);
        }
        Ok(self.active.as_mut().unwrap())
    }
    fn commit(&mut self) -> io::Result<()> {
        if self.active.is_none() {
            let _ = self.ensure_open()?;
        }
        if let Some(af) = self.active.take() {
            af.finish()?;
        }
        Ok(())
    }
}

impl Write for LazyFile {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.ensure_open()?.write_bytes(buf)
    }
    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        match self.active.as_mut() {
            Some(af) => af.flush_inner(),
            None => Ok(()),
        }
    }
}

enum OutSink {
    Stdout(BufWriter<Stdout>),
    File(LazyFile),
    Vec(Vec<u8>),
    #[cfg(test)]
    Sink(io::Sink),
}

impl Write for OutSink {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Stdout(w) => w.write(buf),
            Self::File(w) => w.write(buf),
            Self::Vec(v) => Write::write(v, buf),
            #[cfg(test)]
            Self::Sink(w) => w.write(buf),
        }
    }
    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Stdout(w) => w.flush(),
            Self::File(w) => w.flush(),
            Self::Vec(_) => Ok(()),
            #[cfg(test)]
            Self::Sink(w) => w.flush(),
        }
    }
}

impl OutSink {
    fn finish_final(self) -> io::Result<()> {
        match self {
            Self::Stdout(mut w) => w.flush(),
            Self::File(mut lf) => lf.commit(),
            Self::Vec(_) => Ok(()),
            #[cfg(test)]
            Self::Sink(_) => Ok(()),
        }
    }
}

enum OutDest {
    Plain(OutSink),
    Compressed(CompressWriter<OutSink>),
}

impl Write for OutDest {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.write(buf),
            Self::Compressed(c) => c.write(buf),
        }
    }
    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Plain(s) => s.flush(),
            Self::Compressed(c) => c.flush(),
        }
    }
}

pub(crate) struct OutWriter {
    inner: Option<StdWrite<OutDest>>,
    flush_each: bool,
    line_prefix: Option<Vec<u8>>,
    at_line_start: bool,
}

impl OutWriter {
    pub(crate) fn to_vec(cap: usize) -> Self {
        Self {
            inner: Some(StdWrite::new(OutDest::Plain(OutSink::Vec(
                Vec::with_capacity(cap),
            )))),
            flush_each: false,
            line_prefix: None,
            at_line_start: true,
        }
    }
    pub(crate) fn swap_vec(&mut self, dst: &mut Vec<u8>) {
        if let Some(OutDest::Plain(OutSink::Vec(v))) = self.inner.as_mut().map(StdWrite::get_mut) {
            std::mem::swap(v, dst);
        } else {
            dst.clear();
        }
    }
    #[cfg(test)]
    pub(crate) fn sink() -> Self {
        Self {
            inner: Some(StdWrite::new(OutDest::Plain(OutSink::Sink(io::sink())))),
            flush_each: false,
            line_prefix: None,
            at_line_start: true,
        }
    }
    pub(crate) fn new(unbuffered: bool) -> Self {
        let tty = io::stdout().is_terminal();
        let inner = StdWrite::new(OutDest::Plain(OutSink::Stdout(BufWriter::with_capacity(
            256 * 1024,
            io::stdout(),
        ))));
        Self {
            inner: Some(inner),
            flush_each: unbuffered || tty,
            line_prefix: None,
            at_line_start: true,
        }
    }
    pub(crate) fn for_options(o: &CliOptions) -> Result<Self, CliError> {
        let line_prefix = o.each_line_prefix.as_ref().map(|p| p.as_bytes().to_vec());
        let (sink, flush_each) = match o.output_file.as_deref() {
            None | Some("-") => (
                OutSink::Stdout(BufWriter::with_capacity(256 * 1024, io::stdout())),
                o.unbuffered || io::stdout().is_terminal(),
            ),
            Some(path) => {
                if let Some(parent) = Path::new(path)
                    .parent()
                    .filter(|p| !p.as_os_str().is_empty())
                    && !parent.exists()
                {
                    return Err(CliError::usage(format!(
                        "stury: {path}: parent directory does not exist"
                    )));
                }
                let atomic = !o.each_append_output && output_needs_atomic(path);
                (
                    OutSink::File(LazyFile {
                        path: path.to_owned(),
                        atomic,
                        append: o.each_append_output,
                        active: None,
                    }),
                    o.unbuffered,
                )
            }
        };
        let dest = match o.compress.filter(|&c| c != OutputCodec::None) {
            Some(codec) if !o.writes_in_place() && !o.check && !o.diff_preview => {
                OutDest::Compressed(
                    CompressWriter::new(sink, codec, o.compress_level)
                        .map_err(|e| CliError::usage(format!("stury: --compress: {e}")))?,
                )
            }
            _ => OutDest::Plain(sink),
        };
        Ok(Self {
            inner: Some(StdWrite::new(dest)),
            flush_each,
            line_prefix,
            at_line_start: true,
        })
    }
    #[inline]
    pub(crate) fn maybe_flush(&mut self) -> Result<(), IoError> {
        match self.inner.as_mut() {
            Some(w) if self.flush_each => w.flush(),
            _ => Ok(()),
        }
    }
    #[inline]
    pub(crate) fn flush_final(&mut self) -> Result<(), IoError> {
        let Some(w) = self.inner.take() else {
            return Ok(());
        };
        let res = match w.into_inner() {
            OutDest::Plain(s) => s.finish_final(),
            OutDest::Compressed(cw) => cw.finish().and_then(OutSink::finish_final),
        };
        res.map_err(IoError::from)
    }
    fn write_prefixed(&mut self, buf: &[u8]) -> Result<(), IoError> {
        let Some(inner) = self.inner.as_mut() else {
            return Ok(());
        };
        let Some(ref pfx) = self.line_prefix else {
            return inner.write_all(buf);
        };
        let mut rest = buf;
        while !rest.is_empty() {
            if self.at_line_start {
                inner.write_all(pfx)?;
                self.at_line_start = false;
            }
            match memchr::memchr(b'\n', rest) {
                Some(nl) => {
                    inner.write_all(&rest[..=nl])?;
                    self.at_line_start = true;
                    rest = &rest[nl + 1..];
                }
                None => {
                    inner.write_all(rest)?;
                    break;
                }
            }
        }
        Ok(())
    }
}

impl ByteWrite for OutWriter {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        if self.line_prefix.is_some() {
            self.write_prefixed(buf)?;
            return Ok(buf.len());
        }
        self.inner.as_mut().map_or(Ok(buf.len()), |w| w.write(buf))
    }
    #[inline]
    fn write_all(&mut self, buf: &[u8]) -> Result<(), IoError> {
        if self.line_prefix.is_some() {
            return self.write_prefixed(buf);
        }
        self.inner.as_mut().map_or(Ok(()), |w| w.write_all(buf))
    }
    #[inline]
    fn flush(&mut self) -> Result<(), IoError> {
        self.inner.as_mut().map_or(Ok(()), ByteWrite::flush)
    }
}

pub(crate) fn build_write_options_for(o: &CliOptions, fmt: FormatId) -> WriteOptions {
    let raw = o.raw_output || matches!(o.to, Some(OutputFormat::Raw));
    let want_color = resolve_stdout_color(o, raw);
    // Keep `opts.color = false` for JSONC/JSON5 so `try_format_json_cst` stays active on TTY;
    // the CLI highlights those formats post-write via `highlight::maybe_highlight_output`.
    let color = want_color && !matches!(fmt, FormatId::Jsonc | FormatId::Json5);
    let framing = if o.arrow_stream && fmt == FormatId::ArrowIpc {
        Some(RecordFraming::Newline)
    } else {
        fmt.caps().default_framing
    };
    let mut wo = WriteOptions::default();
    wo.indent = o.explicit_indent.filter(|&n| n >= 0).map_or(2, |n| n as u8);
    wo.tab = o.tab;
    wo.compact = o.compact || matches!(fmt, FormatId::Ndjson | FormatId::Rfc7464);
    wo.sort_keys = o.sort_keys;
    wo.ascii = o.ascii_output;
    wo.raw_output = raw;
    wo.join_output = o.join_output;
    wo.nul_terminated = o.raw_output0;
    wo.color = color;
    wo.jq_colors = color.then(|| env::var("JQ_COLORS").ok()).flatten();
    wo.framing = framing;
    wo.delimiter = o.out_delimiter.or(o.delimiter);
    wo.write_header = !o.out_no_header && !o.no_header;
    wo.facts_policy = match o.facts_policy {
        CliFactsPolicy::Strict => FactsPolicy::Refuse,
        CliFactsPolicy::Preserve | CliFactsPolicy::Drop | CliFactsPolicy::Warn => FactsPolicy::Drop,
    };
    wo.binary_format = o.binary_format;
    wo.show_tags = o.show_tags;
    wo
}

pub(crate) fn build_write_options(o: &CliOptions) -> (FormatId, WriteOptions) {
    let fmt = match o.to {
        Some(OutputFormat::Format(f)) => f,
        None if !o.raw_output
            && !o.join_output
            && !o.raw_output0
            && o.explicit_indent.is_none()
            && !o.tab =>
        {
            match super::io::detect_format_from_path(o.output_file.as_deref()) {
                Some(f @ (FormatId::Ndjson | FormatId::Rfc7464)) => f,
                _ => FormatId::Json,
            }
        }
        _ => FormatId::Json,
    };
    (fmt, build_write_options_for(o, fmt))
}

#[inline]
pub(crate) fn is_table_output(o: &CliOptions) -> bool {
    matches!(o.to, Some(OutputFormat::Table | OutputFormat::Markdown))
}

#[inline]
pub(crate) fn table_style(o: &CliOptions) -> TableStyle {
    match o.to {
        Some(OutputFormat::Markdown) => TableStyle::Markdown,
        _ => TableStyle::Box,
    }
}

pub(crate) fn has_sheet_write_opts(o: &CliOptions) -> bool {
    o.out_sheet.is_some()
        || o.xlsx_auto_width
        || o.xlsx_autofilter
        || o.xlsx_freeze_header
        || o.xlsx_shared_strings
}

fn jcs_options_from_cli(o: &CliOptions) -> stury::formats::json::jcs::JcsOptions {
    use stury::formats::json::jcs::{DuplicateKeyPolicy as DK, JcsOptions};
    JcsOptions {
        duplicate_keys: match o.dups {
            CliDupsPolicy::First => DK::FirstWins,
            CliDupsPolicy::Refuse => DK::Reject,
            _ => DK::LastWins,
        },
    }
}

/// Constructs a streaming tree writer honoring CLI-only overrides (`--root`, `--canonical-jcs`,
/// `--yaml-schema`/`--out-yaml-schema`, `--proto`).
pub(crate) fn make_cli_tree_writer(
    fmt: FormatId,
    wo: WriteOptions,
    o: &CliOptions,
) -> Result<Box<dyn FormatWriter>, WriteError> {
    let ro = (fmt == FormatId::Protobuf && o.proto_file.is_some())
        .then(|| super::input::read_opts_from_cli(o))
        .transpose()
        .map_err(|_| WriteError::BadOption("invalid --proto schema bundle"))?;
    make_cli_tree_writer_with_ro_inner(fmt, wo, o, ro.as_ref(), o.from == Some(FormatId::Textproto))
        .map_err(|_| WriteError::BadOption("invalid --proto schema or missing --proto-message"))
}

/// Constructs a streaming tree writer reusing preloaded [`stury::ReadOptions`] protobuf state
/// so `.proto` bundles are only read and parsed once.
pub(crate) fn make_cli_tree_writer_with_ro(
    fmt: FormatId,
    wo: WriteOptions,
    o: &CliOptions,
    ro: &stury::ReadOptions,
) -> Result<Box<dyn FormatWriter>, super::diag::CliError> {
    make_cli_tree_writer_with_ro_inner(fmt, wo, o, Some(ro), o.from == Some(FormatId::Textproto))
}

pub(crate) fn make_cli_tree_writer_for_input(
    fmt: FormatId,
    in_f: FormatId,
    wo: WriteOptions,
    o: &CliOptions,
    ro: &stury::ReadOptions,
) -> Result<Box<dyn FormatWriter>, super::diag::CliError> {
    make_cli_tree_writer_with_ro_inner(fmt, wo, o, Some(ro), in_f == FormatId::Textproto)
}

fn make_cli_tree_writer_with_ro_inner(
    fmt: FormatId,
    wo: WriteOptions,
    o: &CliOptions,
    ro: Option<&stury::ReadOptions>,
    raw_proto_bytes: bool,
) -> Result<Box<dyn FormatWriter>, super::diag::CliError> {
    use super::diag::CliError as E;
    if fmt == FormatId::Json && o.canonical_jcs {
        return Ok(Box::new(stury::formats::json::jcs::JcsWriter::new(
            jcs_options_from_cli(o),
        )));
    }
    if fmt == FormatId::Yaml
        && let Some(schema) = o.out_yaml_schema.or(o.yaml_schema)
    {
        let yopts = YamlWriteOptions {
            facts_policy: wo.facts_policy,
            base: wo,
            schema,
            ..Default::default()
        };
        return YamlWriter::with_options(yopts)
            .map(|w| Box::new(w) as Box<dyn FormatWriter>)
            .map_err(|err| E::usage(format!("stury: {err}")));
    }
    if fmt == FormatId::Markdown
        && let Some(max_width) = o.max_width
    {
        let mopts = stury::formats::markdown::MarkdownWriteOptions {
            base: wo,
            preserve_styles: true,
            max_width: Some(max_width),
        };
        return stury::formats::markdown::MarkdownWriter::with_options(mopts)
            .map(|w| Box::new(w) as Box<dyn FormatWriter>)
            .map_err(|err| E::usage(format!("stury: {err}")));
    }
    if fmt == FormatId::Xml
        && let Some(ref root) = o.xml_root
    {
        let xopts = stury::formats::xml::XmlWriteOptions {
            base: wo,
            root_tag: root.clone(),
            ..Default::default()
        };
        return stury::formats::xml::XmlWriter::with_options(xopts)
            .map(|w| Box::new(w) as Box<dyn FormatWriter>)
            .map_err(|err| E::usage(format!("stury: {err}")));
    }
    if fmt == FormatId::Protobuf
        && let Some(proto) = ro.and_then(|r| r.proto.as_ref())
    {
        let schema = proto
            .resolve_schema()
            .map_err(|err| E::usage(format!("stury: --proto: {err}")))?;
        let msg = proto
            .message
            .clone()
            .ok_or_else(|| E::usage("stury: --proto requires --proto-message <NAME>"))?;
        let mut pw =
            stury::formats::protobuf::ProtobufWriter::with_schema((*schema).clone(), msg, wo);
        if raw_proto_bytes {
            pw = pw.with_raw_string_bytes(true);
        }
        return Ok(Box::new(pw));
    }
    make_tree_writer(fmt, wo).map_err(|err| E::usage(format!("stury: {err}")))
}

struct CsvCrlfAdapter<'a> {
    inner: &'a mut dyn ByteWrite,
    in_quotes: &'a mut bool,
    last_cr: &'a mut bool,
}

impl ByteWrite for CsvCrlfAdapter<'_> {
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        self.write_all(buf)?;
        Ok(buf.len())
    }
    fn write_all(&mut self, buf: &[u8]) -> Result<(), IoError> {
        let mut start = 0usize;
        for (i, &b) in buf.iter().enumerate() {
            if b == b'"' {
                *self.in_quotes = !*self.in_quotes;
                *self.last_cr = false;
            } else if b == b'\n' && !*self.in_quotes && !*self.last_cr {
                if i > start {
                    self.inner.write_all(&buf[start..i])?;
                }
                self.inner.write_all(b"\r\n")?;
                start = i + 1;
                *self.last_cr = false;
            } else {
                *self.last_cr = b == b'\r';
            }
        }
        if start < buf.len() {
            self.inner.write_all(&buf[start..])?;
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<(), IoError> {
        self.inner.flush()
    }
}

struct CrlfBatchWriter {
    inner: Box<dyn FormatBatchWriter>,
    in_quotes: bool,
    last_cr: bool,
}

impl CrlfBatchWriter {
    fn with_adapter<R>(
        &mut self,
        out: &mut dyn ByteWrite,
        f: impl FnOnce(&mut dyn FormatBatchWriter, &mut dyn ByteWrite) -> R,
    ) -> R {
        let mut ad = CsvCrlfAdapter {
            inner: out,
            in_quotes: &mut self.in_quotes,
            last_cr: &mut self.last_cr,
        };
        f(self.inner.as_mut(), &mut ad)
    }
}

impl FormatBatchWriter for CrlfBatchWriter {
    fn format(&self) -> FormatId {
        self.inner.format()
    }
    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.with_adapter(out, |w, ad| w.begin(column_names, schema, ad))
    }
    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.with_adapter(out, |w, ad| w.write_batch(batch, ad))
    }
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        self.with_adapter(out, |w, ad| w.finish(ad))
    }
}

/// Constructs a streaming batch writer honoring CLI-only overrides (`--root` for XML, `--crlf`
/// for CSV/TSV).
pub(crate) fn make_cli_batch_writer(
    fmt: FormatId,
    wo: WriteOptions,
    o: &CliOptions,
) -> Result<Box<dyn FormatBatchWriter>, WriteError> {
    let w: Box<dyn FormatBatchWriter> = if fmt == FormatId::Xml
        && let Some(ref root) = o.xml_root
    {
        let xopts = stury::formats::xml::XmlWriteOptions {
            base: wo,
            root_tag: root.clone(),
            ..Default::default()
        };
        Box::new(stury::formats::xml::XmlBatchWriter::with_options(xopts)?)
    } else if fmt == FormatId::Yaml
        && let Some(schema) = o.out_yaml_schema.or(o.yaml_schema)
    {
        let yopts = YamlWriteOptions {
            facts_policy: wo.facts_policy,
            base: wo,
            schema,
            ..Default::default()
        };
        Box::new(YamlBatchWriter::with_options(yopts)?)
    } else if matches!(fmt, FormatId::Xlsx | FormatId::Ods) && has_sheet_write_opts(o) {
        let sopts = SheetWriteOptions {
            sheet_name: o.out_sheet.clone(),
            auto_width: o.xlsx_auto_width,
            autofilter: o.xlsx_autofilter,
            freeze_header: o.xlsx_freeze_header,
            shared_strings: o.xlsx_shared_strings,
        };
        Box::new(SheetBatchWriter::with_sheet_options(fmt, wo, sopts)?)
    } else if fmt == FormatId::Sqlite
        && let Some(ref tbl) = o.out_sheet
    {
        let sopts = stury::formats::sqlite::SqliteWriteOptions {
            table_name: tbl.clone(),
            base: wo,
            ..Default::default()
        };
        Box::new(stury::formats::sqlite::SqliteBatchWriter::with_options(
            sopts,
        )?)
    } else {
        make_batch_writer(fmt, wo)?
    };
    if o.crlf && matches!(fmt, FormatId::Csv | FormatId::Tsv) {
        return Ok(Box::new(CrlfBatchWriter {
            inner: w,
            in_quotes: false,
            last_cr: false,
        }));
    }
    Ok(w)
}

#[inline]
pub(crate) fn is_batch_only(f: FormatId) -> bool {
    let fl = f.caps().flags;
    fl.contains(CapFlags::WRITE_BATCH) && !fl.contains(CapFlags::WRITE_TREE)
}

/// Appends an RFC 4180 CSV/TSV-escaped field using `delim` into `out`.
pub(super) fn push_csv_field(s: &str, delim: u8, out: &mut Vec<u8>) {
    let needs_quote = s
        .bytes()
        .any(|b| b == delim || b == b'"' || b == b'\n' || b == b'\r');
    if !needs_quote {
        out.extend_from_slice(s.as_bytes());
        return;
    }
    out.push(b'"');
    for b in s.bytes() {
        if b == b'"' {
            out.push(b'"');
        }
        out.push(b);
    }
    out.push(b'"');
}

/// Serializes any [`ScalarValue`] as compact single-line JSON (without trailing newline).
pub(crate) fn compact_json_scalar(v: &ScalarValue) -> String {
    let mut buf = Vec::new();
    let mut wo = WriteOptions::default();
    wo.compact = true;
    if let Ok(mut w) = make_tree_writer(FormatId::Json, wo) {
        let _ = w.write_scalar(v, &mut buf);
    }
    String::from_utf8(buf)
        .unwrap_or_default()
        .trim_end_matches('\n')
        .to_owned()
}

/// Serializes any [`ScalarValue`] as pretty 2-space indented JSON ending with `\n`.
pub(crate) fn pretty_json_scalar(v: &ScalarValue) -> String {
    let mut buf = Vec::new();
    let mut wo = WriteOptions::default();
    wo.indent = 2;
    wo.compact = false;
    if let Ok(mut w) = make_tree_writer(FormatId::Json, wo) {
        let _ = w.write_scalar(v, &mut buf);
    }
    let mut s = String::from_utf8(buf).unwrap_or_default();
    if !s.ends_with('\n') {
        s.push('\n');
    }
    s
}
