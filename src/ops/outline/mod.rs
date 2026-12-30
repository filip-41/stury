//! Budget-constrained structural summarizer for trees ([`crate::model::TreeTape`]) and
//! columnar tables (`VectorBatch`, `TableSource`), producing concise agent-readable text or
//! structured JSON outlines with exact copyable paths and hard byte/token budget guarantees.

#![forbid(unsafe_code)]

#[cfg(feature = "fmt-markdown")]
mod markdown;
mod render;
#[cfg(feature = "__columnar")]
mod table;
mod tree;

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::formats::dispatch::{ReadOptions, for_each_doc_tape};
use crate::model::SourceError;
use crate::model::format::{CapFlags, FormatId};

#[cfg(feature = "fmt-markdown")]
pub use markdown::{
    MarkdownOutline, MarkdownOutlineLine, outline_markdown_bytes, outline_markdown_index,
};
#[cfg(feature = "__columnar")]
pub use table::outline_batches;
#[cfg(feature = "query-core")]
pub use table::outline_table_source;
pub use tree::{outline_tape, outline_tapes};

/// Approximate UTF-8 bytes per token used when converting [`OutlineOptions::budget_tokens`].
pub const BYTES_PER_TOKEN: usize = 4;

/// Default output budget in bytes.
pub const DEFAULT_BUDGET_BYTES: usize = 4096;

/// Default maximum rows scanned when summarizing tabular sources.
pub const DEFAULT_MAX_SAMPLE_ROWS: usize = 2048;

/// Path notation emitted for copyable node paths.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum PathStyle {
    /// `jq`-style paths: `.`, `.foo`, `."foo.bar"`, `.items[0]`.
    #[default]
    Jq,
    /// `sq`-style paths rooted at `input`: `input`, `input.foo`, `input.items[0]`.
    Sq,
    /// RFC 6901 JSON Pointer paths: ``, `/foo`, `/foo~1bar`, `/items/0`.
    JsonPointer,
}

impl PathStyle {
    /// Parses a path style name (`jq`, `sq`, `pointer`/`json-pointer`).
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name.to_ascii_lowercase().as_str() {
            "jq" => Some(Self::Jq),
            "sq" => Some(Self::Sq),
            "pointer" | "json-pointer" | "jsonpointer" | "rfc6901" => Some(Self::JsonPointer),
            _ => None,
        }
    }

    /// Canonical display name.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Jq => "jq",
            Self::Sq => "sq",
            Self::JsonPointer => "json-pointer",
        }
    }
}

/// Configuration for structural outlining.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutlineOptions {
    /// Maximum rendered output size in bytes (default: [`DEFAULT_BUDGET_BYTES`]).
    pub budget_bytes: usize,
    /// Optional approximate token budget (`budget_tokens * BYTES_PER_TOKEN`).
    /// When set, the effective byte budget is `min(budget_bytes, budget_tokens * 4)`.
    pub budget_tokens: Option<usize>,
    /// Optional maximum container nesting depth to expand (`None` = budget-driven).
    pub max_depth: Option<usize>,
    /// Maximum sample scalar values collected per array or column (default: `3`).
    pub sample_values: usize,
    /// Maximum rows scanned for tabular/columnar summaries (default: [`DEFAULT_MAX_SAMPLE_ROWS`]).
    pub max_sample_rows: usize,
    /// Maximum preview length in bytes for any single scalar value (default: `48`).
    pub max_preview_bytes: usize,
    /// Copyable path notation (default: [`PathStyle::Jq`]).
    pub path_style: PathStyle,
    /// Emit structured JSON instead of concise text in [`OutlineReport::render`].
    pub json: bool,
}

impl Default for OutlineOptions {
    fn default() -> Self {
        Self {
            budget_bytes: DEFAULT_BUDGET_BYTES,
            budget_tokens: None,
            max_depth: None,
            sample_values: 3,
            max_preview_bytes: 48,
            max_sample_rows: DEFAULT_MAX_SAMPLE_ROWS,
            path_style: PathStyle::Jq,
            json: false,
        }
    }
}

impl OutlineOptions {
    /// Computes the effective byte budget after applying `budget_tokens` if present.
    #[must_use]
    pub const fn effective_budget_bytes(&self) -> usize {
        match self.budget_tokens {
            Some(tokens) => {
                let tok_bytes = tokens.saturating_mul(BYTES_PER_TOKEN);
                if tok_bytes < self.budget_bytes {
                    tok_bytes
                } else {
                    self.budget_bytes
                }
            }
            None => self.budget_bytes,
        }
    }
}

/// Top-level shape kind of an outlined source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum OutlineKind {
    /// Single tree/document format (JSON, YAML, TOML, XML, HTML, CBOR, ...).
    Tree,
    /// Multi-document stream (NDJSON, RFC 7464, multi-doc YAML/CBOR/MsgPack).
    Stream,
    /// Columnar/tabular source (CSV, TSV, Parquet, Arrow IPC, `.sty`, XLSX, ODS, `.dbsty/`).
    Table,
}

impl OutlineKind {
    /// Canonical lowercase label.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Tree => "tree",
            Self::Stream => "stream",
            Self::Table => "table",
        }
    }
}

/// One node summary in a tree or stream outline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutlineEntry {
    /// Copyable path formatted according to [`OutlineOptions::path_style`].
    pub path: String,
    /// Tree nesting depth (`0` = root).
    pub depth: usize,
    /// Inferred value type label (e.g. `"object"`, `"array"`, `"string"`, `"int"`, `"null"`).
    pub value_type: String,
    /// Direct child count for containers (`object` keys or `array` elements).
    pub count: Option<u64>,
    /// Concise scalar preview (already truncated to `max_preview_bytes`).
    pub preview: Option<String>,
    /// Bounded sample scalar previews for arrays or merged stream fields.
    pub samples: Vec<String>,
    /// Number of direct children omitted from expansion for this container.
    pub omitted_children: u64,
    /// Source [`crate::model::TreeTape`] node index for tree outlines (`0` when synthetic or stream-merged).
    pub node_idx: usize,
}

/// One column summary in a tabular/columnar outline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutlineColumn {
    /// Column name.
    pub name: String,
    /// Logical or inferred column type label.
    pub col_type: String,
    /// Observed null/missing count across scanned rows.
    pub null_count: u64,
    /// Sample non-null scalar previews (bounded by `sample_values`).
    pub samples: Vec<String>,
}

/// Structured outline result renderable to concise text or strict JSON.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct OutlineReport {
    /// Detected or declared format name (e.g. `"json"`, `"csv"`, `"parquet"`).
    pub format: String,
    /// Overall outline kind.
    pub kind: OutlineKind,
    /// Input byte length when known.
    pub byte_len: Option<u64>,
    /// Number of documents (for streams/trees) or rows (for tables) when known.
    pub record_count: Option<u64>,
    /// True if `record_count` is only a partial sample (e.g. stopped early on budget).
    pub record_count_partial: bool,
    /// Number of rows actually scanned for tabular null counts/samples when different from
    /// `record_count` (e.g. exact metadata row count known while sampling a bounded prefix).
    pub sampled_rows: Option<u64>,
    /// Root type label for tree/stream outlines.
    pub root_type: Option<String>,
    /// Column count for tabular outlines.
    pub column_count: Option<u64>,
    /// Tree/stream outline entries in breadth-first order.
    pub entries: Vec<OutlineEntry>,
    /// Columnar outline entries in schema order.
    pub columns: Vec<OutlineColumn>,
    /// Total entries/columns/children omitted by budget or depth caps.
    pub omitted: u64,
    /// Whether any truncation occurred during collection.
    pub truncated: bool,
    /// Dedicated 4-stage Markdown outline payload when produced for `FormatId::Markdown`.
    #[cfg(feature = "fmt-markdown")]
    pub md_outline: Option<MarkdownOutline>,
}

impl OutlineReport {
    /// Renders this report as concise agent-readable text obeying `opts.effective_budget_bytes()`.
    #[must_use]
    pub fn render_text(&self, opts: &OutlineOptions) -> String {
        render::render_text_with_meta(self, opts.effective_budget_bytes()).0
    }

    /// Renders this report as valid JSON (when budget permits) obeying `opts.effective_budget_bytes()`.
    #[must_use]
    pub fn render_json(&self, opts: &OutlineOptions) -> String {
        render::render_json_with_meta(self, opts.effective_budget_bytes()).0
    }

    /// Renders according to `opts.json` and `opts.effective_budget_bytes()`, returning
    /// `(rendered, truncated)` where `truncated` is `true` if collection OR render-time budget
    /// shrinking omitted any entries, columns, samples, or previews.
    #[must_use]
    pub fn render_with_meta(&self, opts: &OutlineOptions) -> (String, bool) {
        if opts.json {
            render::render_json_with_meta(self, opts.effective_budget_bytes())
        } else {
            render::render_text_with_meta(self, opts.effective_budget_bytes())
        }
    }

    /// Renders according to `opts.json` and `opts.effective_budget_bytes()`.
    #[must_use]
    pub fn render(&self, opts: &OutlineOptions) -> String {
        self.render_with_meta(opts).0
    }
}

/// Errors produced while outlining an input document or table.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum OutlineError {
    /// Source parsing or scanning failed.
    Source(SourceError),
    /// Requested format cannot be outlined in this build.
    UnsupportedFormat(FormatId),
}

impl fmt::Display for OutlineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Source(e) => fmt::Display::fmt(e, f),
            Self::UnsupportedFormat(fmt_id) => {
                write!(f, "outline is not supported for format '{}'", fmt_id.name())
            }
        }
    }
}

impl core::error::Error for OutlineError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Source(e) => Some(e),
            Self::UnsupportedFormat(_) => None,
        }
    }
}

impl From<SourceError> for OutlineError {
    fn from(e: SourceError) -> Self {
        Self::Source(e)
    }
}

pub(super) fn push_json_str(out: &mut String, s: &str) {
    crate::model::write::write_json_escaped_str_sink(s.as_bytes(), false, out);
}

/// Truncates `s` to at most `budget` bytes on a valid UTF-8 char boundary.
#[doc(hidden)]
#[must_use]
pub fn truncate_to_utf8_budget(s: &str, budget: usize) -> String {
    if s.len() <= budget {
        return String::from(s);
    }
    let mut end = budget;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    String::from(&s[..end])
}

/// Truncates `s` to at most `max_bytes` UTF-8 bytes on a valid char boundary, appending `...`
/// when truncated (if `max_bytes > 3`).
pub(crate) fn truncate_utf8_preview(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return String::from(s);
    }
    if max_bytes <= 3 {
        return truncate_to_utf8_budget(s, max_bytes);
    }
    let mut out = truncate_to_utf8_budget(s, max_bytes - 3);
    out.push_str("...");
    out
}

/// Truncates a preview string and escapes control characters so single-line text outlines stay clean.
pub(crate) fn sanitize_preview(s: &str, max_bytes: usize) -> String {
    let mut cleaned = String::with_capacity(s.len().min(max_bytes.saturating_add(4)));
    for ch in s.chars() {
        match ch {
            '\n' => cleaned.push_str("\\n"),
            '\r' => cleaned.push_str("\\r"),
            '\t' => cleaned.push_str("\\t"),
            c if c.is_control() => cleaned.push(' '),
            c => cleaned.push(c),
        }
        if cleaned.len() > max_bytes.saturating_add(4) {
            break;
        }
    }
    truncate_utf8_preview(&cleaned, max_bytes)
}

enum WalkStop {
    Limit,
    Real(OutlineError),
}

impl From<SourceError> for WalkStop {
    fn from(e: SourceError) -> Self {
        Self::Real(OutlineError::Source(e))
    }
}

#[cfg(all(
    feature = "query-core",
    any(
        feature = "fmt-csv",
        feature = "fmt-parquet",
        feature = "fmt-orc",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-sty",
        feature = "fmt-sqlite"
    )
))]
fn outline_table_read_at_inner(
    ra: alloc::sync::Arc<dyn crate::host::ReadAt>,
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
) -> Option<Result<OutlineReport, OutlineError>> {
    use crate::ops::query::TableSource;
    let map_err = |e: crate::engine::EngineError| {
        OutlineError::Source(SourceError::new(
            format.name(),
            crate::model::SourceErrorKind::Corrupt,
            alloc::format!("{e}"),
        ))
    };
    let byte_len = ra.len();
    fn box_src<S: TableSource + 'static>(
        r: Result<S, crate::engine::EngineError>,
        map_err: &impl Fn(crate::engine::EngineError) -> OutlineError,
    ) -> Result<alloc::boxed::Box<dyn TableSource>, OutlineError> {
        r.map(|s| alloc::boxed::Box::new(s) as alloc::boxed::Box<dyn TableSource>)
            .map_err(map_err)
    }
    let src_res: Result<alloc::boxed::Box<dyn TableSource>, OutlineError> = match format {
        #[cfg(feature = "fmt-csv")]
        FormatId::Csv | FormatId::Tsv => {
            let co = crate::formats::csv::CsvOptions {
                delimiter: read_opts
                    .delimiter
                    .or((format == FormatId::Tsv).then_some(b'\t')),
                quote: read_opts.csv_quote.unwrap_or(b'"'),
                has_header: read_opts.csv_header,
                all_strings: read_opts.csv_all_strings,
                comment: read_opts.csv_comment,
                ..Default::default()
            };
            box_src(
                crate::ops::query::CsvTableSource::from_read_at_with_options(ra, co),
                &map_err,
            )
        }
        #[cfg(feature = "fmt-parquet")]
        FormatId::Parquet => box_src(
            crate::ops::query::ParquetTableSource::from_read_at(ra),
            &map_err,
        ),
        #[cfg(feature = "fmt-orc")]
        FormatId::Orc => box_src(
            crate::ops::query::OrcTableSource::from_read_at(ra),
            &map_err,
        ),
        #[cfg(feature = "fmt-arrow")]
        FormatId::ArrowIpc => box_src(
            crate::ops::query::ArrowTableSource::from_read_at(ra),
            &map_err,
        ),
        #[cfg(feature = "fmt-avro")]
        FormatId::Avro => box_src(
            crate::ops::query::AvroTableSource::from_read_at(ra),
            &map_err,
        ),
        #[cfg(feature = "fmt-sty")]
        FormatId::Sty => box_src(
            crate::ops::query::StyTableSource::from_read_at(ra),
            &map_err,
        ),
        #[cfg(feature = "fmt-sqlite")]
        FormatId::Sqlite => box_src(
            crate::ops::query::SqliteTableSource::from_read_at_with_table(
                ra,
                read_opts.sheet.as_deref(),
            ),
            &map_err,
        ),
        _ => return None,
    };
    let res = src_res
        .and_then(|src| outline_table_source(format.name(), src.as_ref(), opts).map_err(map_err));
    Some(res.map(|mut rep| {
        rep.byte_len = Some(byte_len);
        rep
    }))
}

#[cfg(all(
    feature = "query-core",
    not(any(
        feature = "fmt-csv",
        feature = "fmt-parquet",
        feature = "fmt-orc",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-sty",
        feature = "fmt-sqlite"
    ))
))]
fn outline_table_read_at_inner(
    _ra: alloc::sync::Arc<dyn crate::host::ReadAt>,
    _format: FormatId,
    _read_opts: &ReadOptions,
    _opts: &OutlineOptions,
) -> Option<Result<OutlineReport, OutlineError>> {
    None
}

/// Outlines a random-access columnar source (`Csv`, `Tsv`, `Parquet`, `Orc`, `ArrowIpc`, `Avro`,
/// `Sty`, `Sqlite`) directly via [`ReadAt`](crate::host::ReadAt) without copying the full file
/// into memory.
#[cfg(feature = "query-core")]
pub fn outline_read_at(
    ra: alloc::sync::Arc<dyn crate::host::ReadAt>,
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
) -> Result<OutlineReport, OutlineError> {
    outline_table_read_at_inner(ra, format, read_opts, opts)
        .unwrap_or(Err(OutlineError::UnsupportedFormat(format)))
}

#[cfg(all(feature = "query-core", feature = "fmt-csv"))]
fn csv_prefix_slice<'a>(
    bytes: &'a [u8],
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
) -> (&'a [u8], bool) {
    if read_opts.csv_comment.is_some() {
        return (bytes, false);
    }
    let bom_len = if bytes.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let body = &bytes[bom_len..];
    let quote = read_opts.csv_quote.unwrap_or(b'"');
    let auto_delim = read_opts.delimiter.is_none() && format != FormatId::Tsv;
    let delim = match read_opts.delimiter {
        Some(d) => d,
        None if format == FormatId::Tsv => b'\t',
        None => b',',
    };
    if quote == delim || matches!(quote, b'\n' | b'\r') || matches!(delim, b'\n' | b'\r') {
        return (bytes, false);
    }
    let need_lines = opts
        .max_sample_rows
        .saturating_add(usize::from(read_opts.csv_header.unwrap_or(true)) + 1);
    let (mut in_quote, mut at_field_start, mut line_has_content, mut lines, mut cut) =
        (false, true, false, 0usize, None);
    let mut i = 0usize;
    while i < body.len() {
        let b = body[i];
        if b == quote && (in_quote || at_field_start) {
            line_has_content = true;
            if in_quote && body.get(i + 1) == Some(&quote) {
                i += 2;
                continue;
            }
            in_quote = !in_quote;
            at_field_start = false;
        } else if in_quote {
            line_has_content = true;
        } else {
            // Avoid mis-tracking quoted fields if an auto-sniffed delimiter (;, |, \t) appears.
            if auto_delim && matches!(b, b';' | b'|' | b'\t') {
                return (bytes, false);
            }
            if b == b'\n' {
                if line_has_content {
                    lines += 1;
                    line_has_content = false;
                    if lines >= need_lines {
                        cut = Some(bom_len + i + 1);
                        break;
                    }
                }
                at_field_start = true;
            } else {
                if b != b'\r' {
                    line_has_content = true;
                }
                at_field_start = b == delim;
            }
        }
        i += 1;
    }
    match cut {
        Some(end) if bytes[end..].iter().any(|&b| !matches!(b, b'\r' | b'\n')) => {
            (&bytes[..end], true)
        }
        _ => (bytes, false),
    }
}

#[cfg(feature = "query-core")]
fn try_outline_table_fast(
    bytes: &[u8],
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
) -> Option<Result<OutlineReport, OutlineError>> {
    #[cfg(feature = "fmt-sheet")]
    if matches!(format, FormatId::Xlsx | FormatId::Ods) {
        let map_err = |e: crate::engine::EngineError| {
            OutlineError::Source(SourceError::new(
                format.name(),
                crate::model::SourceErrorKind::Corrupt,
                alloc::format!("{e}"),
            ))
        };
        let mut sro = crate::formats::sheet::SheetReadOptions {
            evaluate_formulas: read_opts.eval_formulas,
            ..Default::default()
        };
        if let Some(ref name) = read_opts.sheet {
            sro.sheet = if let Ok(idx) = name.parse::<usize>() {
                crate::formats::sheet::SheetSelector::Index(idx)
            } else {
                crate::formats::sheet::SheetSelector::Name(name.clone())
            };
        }
        let res = crate::ops::query::SheetTableSource::from_bytes_with_options(bytes, sro)
            .and_then(|src| outline_table_source(format.name(), &src, opts))
            .map_err(map_err)
            .map(|mut rep| {
                rep.byte_len = Some(bytes.len() as u64);
                rep
            });
        return Some(res);
    }
    #[cfg(feature = "fmt-csv")]
    if matches!(format, FormatId::Csv | FormatId::Tsv) {
        let (slice, partial) = csv_prefix_slice(bytes, format, read_opts, opts);
        let ra = alloc::sync::Arc::new(crate::host::OwnedReadAt::from_vec(slice.to_vec()));
        return outline_table_read_at_inner(ra, format, read_opts, opts).map(|r| {
            r.map(|mut rep| {
                rep.byte_len = Some(bytes.len() as u64);
                if partial {
                    rep.record_count_partial = true;
                    rep.sampled_rows = rep.sampled_rows.or(rep.record_count);
                    rep.truncated = true;
                }
                rep
            })
        });
    }
    let ra = alloc::sync::Arc::new(crate::host::OwnedReadAt::from_vec(bytes.to_vec()));
    outline_table_read_at_inner(ra, format, read_opts, opts)
}

/// Computes an outline directly from raw bytes in the given `format`.
///
/// Columnar-only formats (`Parquet`, `ArrowIpc`, `Sty`, `Csv`, `Tsv`, `Xlsx`, `Ods`) are summarized
/// as bounded-sample tables when columnar support is compiled in; tree and multi-doc stream formats
/// are summarized via [`TreeTape`](crate::model::TreeTape).
pub fn outline_bytes(
    bytes: &[u8],
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
) -> Result<OutlineReport, OutlineError> {
    let flags = format.caps().flags;
    #[cfg(feature = "fmt-markdown")]
    if format == FormatId::Markdown {
        return markdown::outline_markdown_bytes(bytes, opts);
    }
    #[cfg(feature = "query-core")]
    if flags.contains(CapFlags::READ_TABLE)
        && matches!(
            format,
            FormatId::Csv
                | FormatId::Tsv
                | FormatId::Parquet
                | FormatId::Orc
                | FormatId::ArrowIpc
                | FormatId::Avro
                | FormatId::Sty
                | FormatId::Sqlite
                | FormatId::Xlsx
                | FormatId::Ods
        )
        && let Some(res) = try_outline_table_fast(bytes, format, read_opts, opts)
    {
        return res;
    }

    #[cfg(all(feature = "__columnar", not(feature = "query-core")))]
    if flags.contains(CapFlags::READ_TABLE)
        && matches!(
            format,
            FormatId::Csv
                | FormatId::Tsv
                | FormatId::Parquet
                | FormatId::Orc
                | FormatId::ArrowIpc
                | FormatId::Avro
                | FormatId::Sty
                | FormatId::Sqlite
                | FormatId::Xlsx
                | FormatId::Ods
        )
    {
        let tbl = crate::formats::dispatch::read_table_batches(
            bytes,
            format,
            read_opts,
            &crate::host::InlineExecutor,
            &crate::host::NeverCancel,
        )?;
        let mut rep = outline_batches(format.name(), &tbl.names, &tbl.schema, &tbl.batches, opts);
        rep.byte_len = Some(bytes.len() as u64);
        return Ok(rep);
    }

    if !flags.contains(CapFlags::READ_TREE) {
        return Err(OutlineError::UnsupportedFormat(format));
    }

    let max_sample_docs = if flags.contains(CapFlags::MULTI_DOC) {
        64usize
    } else {
        1usize
    };
    let mut doc_count = 0u64;
    let mut stopped_early = false;
    let mut first_report: Option<OutlineReport> = None;
    let mut stream_stats = tree::StreamMerger::new(opts);

    let res = for_each_doc_tape::<WalkStop>(bytes, format, read_opts, |tape, _| {
        if flags.contains(CapFlags::MULTI_DOC) {
            if doc_count as usize >= max_sample_docs {
                stopped_early = true;
                return Err(WalkStop::Limit);
            }
            doc_count += 1;
            if doc_count == 1 {
                first_report = Some(outline_tape(format.name(), tape, opts));
            }
            stream_stats.observe(tape, opts);
            Ok(())
        } else {
            doc_count += 1;
            first_report = Some(outline_tape(format.name(), tape, opts));
            Ok(())
        }
    });

    match res {
        Ok(()) | Err(WalkStop::Limit) => {}
        Err(WalkStop::Real(e)) => return Err(e),
    }

    if flags.contains(CapFlags::MULTI_DOC) && doc_count > 1 {
        let mut rep = stream_stats.finish(format.name(), doc_count, stopped_early, opts);
        rep.byte_len = Some(bytes.len() as u64);
        if stopped_early {
            rep.record_count_partial = true;
            rep.truncated = true;
        }
        return Ok(rep);
    }

    let mut rep = first_report.unwrap_or_else(|| OutlineReport {
        format: String::from(format.name()),
        kind: if flags.contains(CapFlags::MULTI_DOC) {
            OutlineKind::Stream
        } else {
            OutlineKind::Tree
        },
        byte_len: Some(bytes.len() as u64),
        record_count: Some(0),
        record_count_partial: false,
        sampled_rows: None,
        root_type: Some(String::from("empty")),
        column_count: None,
        entries: Vec::new(),
        columns: Vec::new(),
        omitted: 0,
        truncated: false,
        #[cfg(feature = "fmt-markdown")]
        md_outline: None,
    });
    rep.byte_len = Some(bytes.len() as u64);
    if flags.contains(CapFlags::MULTI_DOC) {
        rep.kind = OutlineKind::Stream;
        rep.record_count = Some(doc_count);
    }
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "fmt-json")]
    use crate::formats::json;

    #[cfg(feature = "fmt-json")]
    #[test]
    fn json_nested_and_wide_respect_strict_budgets() {
        let mut wide = String::from("{\"meta\":{\"version\":2,\"tags\":[\"a\",\"b\",\"c\"]},");
        for i in 0..100 {
            if i > 0 {
                wide.push(',');
            }
            use core::fmt::Write as _;
            let _ = write!(wide, "\"field_{i:03}\":\"value_{i}_padding_text\"");
        }
        wide.push('}');
        let tape = json::build(wide.as_bytes()).expect("valid json");

        for budget in [128usize, 200, 512, 4096] {
            let opts = OutlineOptions {
                budget_bytes: budget,
                ..Default::default()
            };
            let rep = outline_tape("json", &tape, &opts);
            let txt = rep.render_text(&opts);
            assert!(
                txt.len() <= budget,
                "text len {} > budget {budget}:\n{txt}",
                txt.len()
            );
            let js = rep.render_json(&opts);
            assert!(
                js.len() <= budget,
                "json len {} > budget {budget}:\n{js}",
                js.len()
            );
            json::validate(js.as_bytes()).expect("outline JSON output must be valid JSON");
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn copyable_paths_all_styles_and_special_keys() {
        let src = br#"{"a.b":[1,{"c/d~e":42}],"with space":"x","0lead":true,"q\"k":2,"b[0]":3}"#;
        let tape = json::build(src).unwrap();

        let jq = outline_tape(
            "json",
            &tape,
            &OutlineOptions {
                path_style: PathStyle::Jq,
                ..Default::default()
            },
        );
        assert!(jq.entries.iter().any(|e| e.path == ".\"a.b\""), "{jq:?}");
        // Array element 1 (NOT 0!) is the object {"c/d~e": 42}.
        assert!(
            jq.entries.iter().any(|e| e.path == ".\"a.b\"[1].\"c/d~e\""),
            "{jq:?}"
        );
        assert!(
            jq.entries.iter().any(|e| e.path == ".\"with space\""),
            "{jq:?}"
        );
        assert!(jq.entries.iter().any(|e| e.path == ".\"0lead\""), "{jq:?}");
        assert!(jq.entries.iter().any(|e| e.path == ".\"q\\\"k\""), "{jq:?}");
        assert!(jq.entries.iter().any(|e| e.path == ".\"b[0]\""), "{jq:?}");

        let sq = outline_tape(
            "json",
            &tape,
            &OutlineOptions {
                path_style: PathStyle::Sq,
                ..Default::default()
            },
        );
        assert!(
            sq.entries
                .iter()
                .any(|e| e.path == "input.\"a.b\"[1].\"c/d~e\""),
            "{sq:?}"
        );

        let ptr = outline_tape(
            "json",
            &tape,
            &OutlineOptions {
                path_style: PathStyle::JsonPointer,
                ..Default::default()
            },
        );
        assert!(
            ptr.entries.iter().any(|e| e.path == "/a.b/1/c~1d~0e"),
            "{ptr:?}"
        );
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn utf8_and_tiny_budgets_never_overflow() {
        let tape = json::build("{\"🚀ключ\":\"привет мир 日本語 😀\"}".as_bytes()).unwrap();
        for budget in [1usize, 2, 10, 50, 200] {
            let opts = OutlineOptions {
                budget_bytes: budget,
                ..Default::default()
            };
            let rep = outline_tape("json", &tape, &opts);
            let txt = rep.render_text(&opts);
            assert!(txt.len() <= budget, "text len {} > {budget}", txt.len());
            let js = rep.render_json(&opts);
            assert!(js.len() <= budget, "json len {} > {budget}", js.len());
            if budget >= 2 {
                json::validate(js.as_bytes()).expect("valid json for budget >= 2");
            }
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn scalar_only_array_truncation_marks_truncated() {
        let tape = json::build(br#"[1,2,3,4,5,6]"#).unwrap();
        let opts = OutlineOptions {
            sample_values: 2,
            ..Default::default()
        };
        let rep = outline_tape("json", &tape, &opts);
        assert!(rep.truncated, "{rep:?}");
        assert_eq!(rep.entries[0].omitted_children, 4);
    }

    #[test]
    fn token_budget_maps_conservatively() {
        let opts = OutlineOptions {
            budget_bytes: 10_000,
            budget_tokens: Some(100),
            ..Default::default()
        };
        assert_eq!(opts.effective_budget_bytes(), 400);
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn yaml_outline_works() {
        let yaml = b"service:\n  name: api\n  ports:\n    - 8080\n    - 8443\n";
        let opts = OutlineOptions {
            budget_bytes: 1024,
            ..Default::default()
        };
        let rep = outline_bytes(yaml, FormatId::Yaml, &ReadOptions::default(), &opts).unwrap();
        let txt = rep.render_text(&opts);
        assert!(txt.contains("yaml"), "{txt}");
        assert!(txt.contains(".service"), "{txt}");
        assert!(txt.len() <= 1024);
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn ndjson_stream_outline_merges_fields_and_bounds_docs() {
        let nd = b"{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bob\",\"extra\":true}\n";
        let opts = OutlineOptions::default();
        let rep = outline_bytes(nd, FormatId::Ndjson, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(rep.kind, OutlineKind::Stream);
        assert_eq!(rep.record_count, Some(2));
        assert!(!rep.record_count_partial);
        assert!(rep.entries.iter().any(|e| e.path == ".extra"), "{rep:?}");

        let mut many = String::new();
        for i in 0..80 {
            use core::fmt::Write as _;
            let _ = writeln!(many, "{{\"i\":{i}}}");
        }
        let rep2 = outline_bytes(
            many.as_bytes(),
            FormatId::Ndjson,
            &ReadOptions::default(),
            &opts,
        )
        .unwrap();
        assert_eq!(rep2.record_count, Some(64));
        assert!(rep2.record_count_partial);
        assert!(rep2.truncated);
    }

    #[cfg(all(feature = "fmt-csv", feature = "fmt-json"))]
    #[test]
    fn csv_outline_reports_schema_nulls_and_samples() {
        let csv = b"id,name,score\n1,ada,95\n2,,80\n3,grace,99\n";
        let opts = OutlineOptions {
            budget_bytes: 512,
            sample_values: 2,
            ..Default::default()
        };
        let rep = outline_bytes(csv, FormatId::Csv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(rep.kind, OutlineKind::Table);
        assert_eq!(rep.record_count, Some(3));
        assert_eq!(rep.column_count, Some(3));
        let txt = rep.render_text(&opts);
        assert!(txt.contains("name"), "{txt}");
        assert!(txt.contains("null="), "{txt}");
        assert!(txt.len() <= 512, "{txt}");
        let js = rep.render_json(&opts);
        json::validate(js.as_bytes()).expect("valid csv outline json");
        assert!(js.len() <= 512, "{js}");
    }

    #[cfg(feature = "fmt-markdown")]
    #[test]
    fn markdown_multi_root_single_root_and_empty_document_outlines() {
        use crate::formats::markdown::parse_markdown;

        let multi = b"---\ntitle: Demo\n---\n\n# Alpha\nBody A\n\n# Beta\nBody B\n";
        let (tape_multi, _) = parse_markdown(multi).unwrap();
        let rep = outline_tape("markdown", &tape_multi, &OutlineOptions::default());
        assert_eq!(rep.root_type.as_deref(), Some("document"));
        assert!(
            rep.entries.iter().any(|e| e.path == ".frontmatter"),
            "{rep:?}"
        );
        assert!(
            rep.entries.iter().any(|e| e.path == ".section[0]"),
            "{rep:?}"
        );
        assert!(
            rep.entries.iter().any(|e| e.path == ".section[1]"),
            "{rep:?}"
        );

        let single = b"# Only\nBody\n";
        let (tape_single, _) = parse_markdown(single).unwrap();
        let rep_single = outline_tape("markdown", &tape_single, &OutlineOptions::default());
        assert_eq!(rep_single.root_type.as_deref(), Some("element"));
        assert!(
            rep_single
                .entries
                .first()
                .is_some_and(|e| e.value_type == "element<section>"),
            "{rep_single:?}"
        );

        let (tape_empty, _) = parse_markdown(b"<!-- comment only -->\n").unwrap();
        let rep_empty = outline_tape("markdown", &tape_empty, &OutlineOptions::default());
        assert_eq!(rep_empty.root_type.as_deref(), Some("empty"));
        assert!(rep_empty.entries.is_empty(), "{rep_empty:?}");

        // Text-only raw-HTML `NodeKind::Document` stays rooted at `document` with text preview.
        let (tape_raw_html, _) = parse_markdown(b"<div>hello</div>\n").unwrap();
        let rep_raw = outline_tape("markdown", &tape_raw_html, &OutlineOptions::default());
        assert_eq!(
            rep_raw.root_type.as_deref(),
            Some("document"),
            "{rep_raw:?}"
        );
        assert_eq!(rep_raw.entries.len(), 1, "{rep_raw:?}");
        assert_eq!(rep_raw.entries[0].value_type, "document");
        assert_eq!(rep_raw.entries[0].count, Some(0));
        assert_eq!(
            rep_raw.entries[0].preview.as_deref(),
            Some("\"<div>hello</div>\""),
            "{rep_raw:?}"
        );

        // Multi-root `Document` respects tight byte budgets in both text and JSON renderers.
        let big_multi = b"---\ntitle: Demo\n---\n\n# One\nBody 1\n\n# Two\nBody 2\n\n# Three\nBody 3\n\n# Four\nBody 4\n\n# Five\nBody 5\n";
        let (tape_big, _) = parse_markdown(big_multi).unwrap();
        let tight = OutlineOptions {
            budget_bytes: 200,
            ..Default::default()
        };
        let rep_tight = outline_tape("markdown", &tape_big, &tight);
        assert_eq!(rep_tight.root_type.as_deref(), Some("document"));
        let txt = rep_tight.render_text(&tight);
        assert!(
            txt.len() <= 200,
            "text exceeded budget: len={} {txt:?}",
            txt.len()
        );
        assert!(txt.contains("document"), "{txt}");
        let js = rep_tight.render_json(&tight);
        assert!(
            js.len() <= 200,
            "json exceeded budget: len={} {js:?}",
            js.len()
        );
        #[cfg(feature = "fmt-json")]
        json::validate(js.as_bytes()).expect("valid tight multi-root outline json");
    }

    #[cfg(feature = "fmt-csv")]
    #[test]
    fn csv_outline_handles_comments_comment_quotes_and_midfield_quotes() {
        let csv_comments =
            b"# leading \"comment with quote\n# second comment\nid,desc\n1,a\n2,b\n3,c\n4,d\n";
        let read_opts = ReadOptions {
            csv_comment: Some(b'#'),
            ..Default::default()
        };
        let opts = OutlineOptions {
            max_sample_rows: 2,
            ..Default::default()
        };
        let rep = outline_bytes(csv_comments, FormatId::Csv, &read_opts, &opts).unwrap();
        assert_eq!(rep.column_count, Some(2));
        assert_eq!(rep.columns[0].name, "id");
        assert_eq!(rep.columns[1].name, "desc");
        assert_eq!(rep.sampled_rows, Some(2));
        if cfg!(feature = "query-core") {
            assert_eq!(rep.record_count, Some(2));
            assert!(rep.record_count_partial, "{rep:?}");
        } else {
            assert_eq!(rep.record_count, Some(4));
            assert!(!rep.record_count_partial, "{rep:?}");
        }

        #[cfg(feature = "query-core")]
        {
            let (slice, partial) = csv_prefix_slice(csv_comments, FormatId::Csv, &read_opts, &opts);
            assert!(!partial);
            assert_eq!(slice, csv_comments);
        }

        let csv_midquote = b"id,label\n1,6\" pipe\n2,ok\n3,ok\n4,ok\n";
        #[cfg(feature = "query-core")]
        {
            let (prefix, partial) =
                csv_prefix_slice(csv_midquote, FormatId::Csv, &ReadOptions::default(), &opts);
            assert!(partial);
            assert_eq!(prefix, b"id,label\n1,6\" pipe\n2,ok\n3,ok\n");
        }
        assert!(
            outline_bytes(csv_midquote, FormatId::Csv, &ReadOptions::default(), &opts).is_err()
        );
    }

    #[cfg(feature = "fmt-csv")]
    #[test]
    fn csv_outline_handles_semicolon_multiline_and_bom_quoted_header() {
        let opts = OutlineOptions {
            max_sample_rows: 1,
            ..Default::default()
        };

        let semi = b"id;note\n1;\"line1\nline2\"\n2;\"ok\"\n3;\"extra\"\n";
        #[cfg(feature = "query-core")]
        {
            let (slice, partial) =
                csv_prefix_slice(semi, FormatId::Csv, &ReadOptions::default(), &opts);
            assert!(!partial);
            assert_eq!(slice, semi);
        }
        let semi_rep = outline_bytes(semi, FormatId::Csv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(semi_rep.column_count, Some(2));
        assert_eq!(semi_rep.columns[0].name, "id");
        assert_eq!(semi_rep.columns[1].name, "note");

        let bom_hdr = b"\xEF\xBB\xBF\"h1\nline2\",h2\n1,a\n2,b\n3,c\n4,d\n";
        #[cfg(feature = "query-core")]
        {
            let (slice, partial) =
                csv_prefix_slice(bom_hdr, FormatId::Csv, &ReadOptions::default(), &opts);
            assert!(partial);
            assert_eq!(slice, b"\xEF\xBB\xBF\"h1\nline2\",h2\n1,a\n2,b\n");
        }
        let bom_rep =
            outline_bytes(bom_hdr, FormatId::Csv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(bom_rep.column_count, Some(2));
        assert_eq!(bom_rep.columns[0].name, "h1\nline2");
        assert_eq!(bom_rep.columns[1].name, "h2");
    }

    #[cfg(feature = "fmt-csv")]
    #[test]
    fn csv_outline_ignores_blank_lines_and_handles_zero_sample_rows() {
        let opts = OutlineOptions {
            max_sample_rows: 1,
            ..Default::default()
        };

        let leading = b"\n\n\nid,name\n1,a\n";
        let interleaved = b"id,val\n\n\n1,42\n";
        let trailing = b"id,name\n1,a\n\n\n";

        #[cfg(feature = "query-core")]
        {
            for input in [
                leading.as_slice(),
                interleaved.as_slice(),
                trailing.as_slice(),
            ] {
                let (slice, partial) =
                    csv_prefix_slice(input, FormatId::Csv, &ReadOptions::default(), &opts);
                assert!(!partial, "input={:?}", core::str::from_utf8(input));
                assert_eq!(slice, input);
            }
            let zero_opts = OutlineOptions {
                max_sample_rows: 0,
                ..Default::default()
            };
            let (tr_slice, tr_partial) =
                csv_prefix_slice(trailing, FormatId::Csv, &ReadOptions::default(), &zero_opts);
            assert!(!tr_partial);
            assert_eq!(tr_slice, trailing);

            let multi = b"id,name\n1,a\n2,b\n";
            let (m_slice, m_partial) =
                csv_prefix_slice(multi, FormatId::Csv, &ReadOptions::default(), &zero_opts);
            assert!(m_partial);
            assert_eq!(m_slice, b"id,name\n1,a\n");
            let m_rep =
                outline_bytes(multi, FormatId::Csv, &ReadOptions::default(), &zero_opts).unwrap();
            assert!(m_rep.record_count_partial);
            assert_eq!(m_rep.sampled_rows, m_rep.record_count);
            assert!(m_rep.truncated);
            assert_eq!(m_rep.columns[0].name, "id");
            assert_eq!(m_rep.columns[1].name, "name");

            // Auto-delim bailout when a multiline quoted header exceeds the prefix-scan window.
            let mut late_semi = String::from("\"");
            late_semi.push_str(&"a".repeat(5000));
            late_semi.push_str("\";\"h2\"\n1;2\n3;4\n5;6\n");
            let (ls_slice, ls_partial) = csv_prefix_slice(
                late_semi.as_bytes(),
                FormatId::Csv,
                &ReadOptions::default(),
                &opts,
            );
            assert!(!ls_partial);
            assert_eq!(ls_slice, late_semi.as_bytes());
        }

        let lead_rep =
            outline_bytes(leading, FormatId::Csv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(lead_rep.columns[0].name, "id");
        assert_eq!(lead_rep.columns[1].name, "name");
        assert_eq!(lead_rep.record_count, Some(1));

        let inter_rep =
            outline_bytes(interleaved, FormatId::Csv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(inter_rep.columns[0].name, "id");
        assert_eq!(inter_rep.columns[1].name, "val");
        assert_eq!(inter_rep.record_count, Some(1));

        // Trailing blank lines after data rows are not truncated by `csv_prefix_slice`; the
        // strict CSV reader rejects the trailing empty rows as a column-count mismatch.
        assert!(outline_bytes(trailing, FormatId::Csv, &ReadOptions::default(), &opts).is_err());
    }

    #[cfg(all(feature = "query-core", feature = "fmt-csv"))]
    #[test]
    fn csv_prefix_slice_bailouts_and_tsv_prefix() {
        let opts = OutlineOptions {
            max_sample_rows: 1,
            ..Default::default()
        };
        let csv = b"id,name\n1,a\n2,b\n3,c\n4,d\n";
        let tsv = b"id\tnote\n1\t\"line1\nline2;a|b\"\n2\tok\n3\textra\n";

        // Bailout when `quote == delim` (explicit or format-default).
        for (bytes, format, read_opts) in [
            (
                csv.as_slice(),
                FormatId::Csv,
                ReadOptions {
                    delimiter: Some(b'"'),
                    ..Default::default()
                },
            ),
            (
                csv.as_slice(),
                FormatId::Csv,
                ReadOptions {
                    csv_quote: Some(b','),
                    ..Default::default()
                },
            ),
            (
                csv.as_slice(),
                FormatId::Csv,
                ReadOptions {
                    delimiter: Some(b'|'),
                    csv_quote: Some(b'|'),
                    ..Default::default()
                },
            ),
            (
                tsv.as_slice(),
                FormatId::Tsv,
                ReadOptions {
                    csv_quote: Some(b'\t'),
                    ..Default::default()
                },
            ),
        ] {
            let (slice, partial) = csv_prefix_slice(bytes, format, &read_opts, &opts);
            assert!(!partial, "expected bailout for quote == delim ({format:?})");
            assert_eq!(slice, bytes);
        }

        // Bailout on `\n`/`\r` quote or delimiter bytes.
        for b in *b"\n\r" {
            let quote_opts = ReadOptions {
                csv_quote: Some(b),
                ..Default::default()
            };
            let (q_slice, q_partial) = csv_prefix_slice(csv, FormatId::Csv, &quote_opts, &opts);
            assert!(!q_partial, "expected bailout for quote={b:?}");
            assert_eq!(q_slice, csv);

            let delim_opts = ReadOptions {
                delimiter: Some(b),
                ..Default::default()
            };
            let (d_slice, d_partial) = csv_prefix_slice(csv, FormatId::Csv, &delim_opts, &opts);
            assert!(!d_partial, "expected bailout for delimiter={b:?}");
            assert_eq!(d_slice, csv);
        }

        // `FormatId::Tsv` defaults to `\t` without CSV auto-delimiter bailout on `;`/`|`/`\t`.
        let (tsv_slice, tsv_partial) =
            csv_prefix_slice(tsv, FormatId::Tsv, &ReadOptions::default(), &opts);
        assert!(tsv_partial);
        assert_eq!(tsv_slice, b"id\tnote\n1\t\"line1\nline2;a|b\"\n2\tok\n");

        let rep = outline_bytes(tsv, FormatId::Tsv, &ReadOptions::default(), &opts).unwrap();
        assert_eq!(rep.column_count, Some(2));
        assert_eq!(rep.columns[0].name, "id");
        assert_eq!(rep.columns[1].name, "note");
        assert!(rep.record_count_partial);
        assert_eq!(rep.sampled_rows, Some(1));
        assert!(rep.truncated);

        // Short TSV fitting within `need_lines` is not marked partial.
        let short_tsv = b"id\tnote\n1\ta\n2\tb\n";
        let (short_slice, short_partial) =
            csv_prefix_slice(short_tsv, FormatId::Tsv, &ReadOptions::default(), &opts);
        assert!(!short_partial);
        assert_eq!(short_slice, short_tsv);
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xml_single_element_document_root_type_is_element() {
        for xml in [
            b"<root><a>1</a></root>".as_slice(),
            b"<!-- hdr --><root><a>1</a></root>".as_slice(),
            b"<?xml version=\"1.0\"?><?pi data?><!-- hdr --><root><a>1</a></root>".as_slice(),
        ] {
            let rep = outline_bytes(
                xml,
                FormatId::Xml,
                &ReadOptions::default(),
                &OutlineOptions::default(),
            )
            .unwrap();
            assert_eq!(rep.root_type.as_deref(), Some("element"));
            assert_eq!(rep.entries[0].value_type, "element<root>");
        }
    }

    #[cfg(feature = "fmt-html")]
    #[test]
    fn html5_doctype_single_element_document_unwraps_to_element() {
        let html = b"<!DOCTYPE html><html><body><p>hi</p></body></html>";
        let rep = outline_bytes(
            html,
            FormatId::Html,
            &ReadOptions::default(),
            &OutlineOptions::default(),
        )
        .unwrap();
        assert_eq!(rep.root_type.as_deref(), Some("element"));
        assert_eq!(rep.entries[0].value_type, "element<html>");
    }

    #[test]
    fn multi_child_document_stays_document_and_truncates() {
        use crate::model::{DemandSink, NodeKind, NodeRole, TapeSink};

        let mut sink = TapeSink::with_capacity(b"", 64);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        for i in 0..20 {
            let name = alloc::format!("e{i}");
            (regs, _) = sink.on_open(regs, 0, NodeKind::Element, NodeRole::Value);
            (regs, _) =
                sink.on_scalar_bytes(regs, name.as_bytes(), NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_scalar_bytes(regs, b"x", NodeKind::Text, NodeRole::Value, 0);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let tape = sink.finish(0).unwrap();

        let d0 = outline_tape(
            "markdown",
            &tape,
            &OutlineOptions {
                max_depth: Some(0),
                ..Default::default()
            },
        );
        assert_eq!(d0.root_type.as_deref(), Some("document"));
        assert_eq!(d0.entries.len(), 1);
        assert_eq!(d0.entries[0].value_type, "document");
        assert_eq!(d0.entries[0].count, Some(20));
        assert_eq!(d0.entries[0].omitted_children, 20);
        assert_eq!(d0.omitted, 20);
        assert!(d0.truncated);

        // With tiny budget, max_entries == 16 so at most 15 children are pushed before capping.
        let capped = outline_tape(
            "markdown",
            &tape,
            &OutlineOptions {
                budget_bytes: 128,
                ..Default::default()
            },
        );
        assert_eq!(capped.root_type.as_deref(), Some("document"));
        assert_eq!(capped.entries[0].value_type, "document");
        assert!(capped.entries[0].omitted_children > 0);
        assert_eq!(capped.omitted, capped.entries[0].omitted_children);
        assert!(capped.truncated);
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn stream_merger_duplicate_keys_cap_count_and_collect_mixed_types_and_root_samples() {
        let nd = b"{\"a\":1,\"a\":\"two\",\"a\":true}\n{\"a\":null}\n";
        let rep = outline_bytes(
            nd,
            FormatId::Ndjson,
            &ReadOptions::default(),
            &OutlineOptions::default(),
        )
        .unwrap();
        let entry_a = rep.entries.iter().find(|e| e.path == ".a").unwrap();
        assert_eq!(entry_a.count, Some(2));
        assert_eq!(entry_a.value_type, "number|string|bool|null");
        assert!(entry_a.samples.contains(&String::from("1")));
        assert!(entry_a.samples.contains(&String::from("\"two\"")));
        assert!(entry_a.samples.contains(&String::from("true")));

        let scalars = b"1\n\"hi\"\n1\ntrue\n";
        let srep = outline_bytes(
            scalars,
            FormatId::Ndjson,
            &ReadOptions::default(),
            &OutlineOptions::default(),
        )
        .unwrap();
        assert_eq!(srep.root_type.as_deref(), Some("number|string|bool"));
        assert_eq!(srep.record_count, Some(4));
        assert_eq!(
            srep.entries[0].samples,
            alloc::vec![
                String::from("1"),
                String::from("\"hi\""),
                String::from("true"),
            ]
        );
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn stream_merger_overflow_does_not_double_count_duplicate_keys() {
        let opts = OutlineOptions {
            budget_bytes: 128,
            ..Default::default()
        };
        let max_fields = (opts.effective_budget_bytes() / 24).clamp(12, 256);
        let mut doc = String::from("{");
        for i in 0..(max_fields * 2 + 1) {
            if i > 0 {
                doc.push(',');
            }
            use core::fmt::Write as _;
            let _ = write!(doc, "\"k{i}\":{i}");
        }
        doc.push('}');
        let nd = alloc::format!("{doc}\n{doc}\n{doc}\n");
        let rep = outline_bytes(
            nd.as_bytes(),
            FormatId::Ndjson,
            &ReadOptions::default(),
            &opts,
        )
        .unwrap();
        assert!(rep.truncated);
        // Exactly `max_fields` omitted keys tracked + 1 overflow sentinel (not 3).
        assert_eq!(rep.omitted, (max_fields + 1) as u64);
    }

    #[test]
    fn document_mixed_text_and_pi_pair_stay_consistent() {
        use crate::model::{DemandSink, NodeKind, NodeRole, TapeSink};

        let make_mixed = || {
            let mut sink = TapeSink::with_capacity(b"", 16);
            let mut regs = sink.init_regs();
            (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
            (regs, _) = sink.on_scalar_bytes(regs, b"hello", NodeKind::Text, NodeRole::Value, 0);
            (regs, _) = sink.on_open(regs, 0, NodeKind::Element, NodeRole::Value);
            (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_scalar_bytes(regs, b"world", NodeKind::Text, NodeRole::Value, 0);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
            sink.finish_regs(regs);
            sink.finish(0).unwrap()
        };

        let mixed = make_mixed();
        let rep = outline_tape("xml", &mixed, &OutlineOptions::default());
        assert_eq!(rep.root_type.as_deref(), Some("document"));
        assert_eq!(rep.entries[0].value_type, "document");
        assert_eq!(rep.entries[0].count, Some(2));
        assert!(
            rep.entries.iter().any(|e| {
                e.value_type == "string"
                    && e.preview.as_deref().is_some_and(|p| p.contains("hello"))
            }),
            "expected text child preserved: {:?}",
            rep.entries
        );

        let stream_rep = outline_tapes("xml", &[mixed, make_mixed()], &OutlineOptions::default());
        assert_eq!(stream_rep.root_type.as_deref(), Some("document"));

        // Key+PI pair followed by two elements: count is 3 (not 4), and first child is `pi`.
        let mut sink = TapeSink::with_capacity(b"", 16);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_scalar_bytes(regs, b"pi", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"data", NodeKind::Pi, NodeRole::Value, 0);
        for tag in [b"a".as_slice(), b"b".as_slice()] {
            (regs, _) = sink.on_open(regs, 0, NodeKind::Element, NodeRole::Value);
            (regs, _) = sink.on_scalar_bytes(regs, tag, NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let pi_tape = sink.finish(0).unwrap();

        let pi_rep = outline_tape("xml", &pi_tape, &OutlineOptions::default());
        assert_eq!(pi_rep.root_type.as_deref(), Some("document"));
        assert_eq!(pi_rep.entries[0].count, Some(3));
        assert_eq!(pi_rep.entries[1].value_type, "pi");
        assert_eq!(pi_rep.entries[2].value_type, "element<a>");
        assert_eq!(pi_rep.entries[3].value_type, "element<b>");
    }

    #[test]
    fn render_text_with_meta_emits_truncated_marker_when_empty_under_tight_budget() {
        let rep = OutlineReport {
            format: String::from("json"),
            kind: OutlineKind::Tree,
            byte_len: Some(123_456),
            record_count: Some(1),
            record_count_partial: false,
            sampled_rows: None,
            root_type: Some(String::from("object")),
            column_count: None,
            entries: Vec::new(),
            columns: Vec::new(),
            omitted: 0,
            truncated: false,
            #[cfg(feature = "fmt-markdown")]
            md_outline: None,
        };
        assert!(rep.entries.is_empty() && rep.omitted == 0);

        // Header is `"json (123456 B, object)"` (23 bytes); tight budget 16 fits `"... truncated"` (13 bytes).
        let (out, trunc) = render::render_text_with_meta(&rep, 16);
        assert_eq!(out, "... truncated");
        assert!(trunc);

        // Ultra-tight budget smaller than `"... truncated"` falls back to truncated ellipsis.
        let (tiny, tiny_trunc) = render::render_text_with_meta(&rep, 5);
        assert_eq!(tiny, "...");
        assert!(tiny_trunc);

        // When `rep.truncated` is already true with `entries.is_empty() && rep.omitted == 0`,
        // a fitting budget appends `"... truncated"` after the header, and a tight budget emits it alone.
        let mut trunc_rep = rep;
        trunc_rep.truncated = true;
        let (full, full_trunc) = render::render_text_with_meta(&trunc_rep, 128);
        assert!(full.ends_with("\n... truncated"), "{full:?}");
        assert!(full_trunc);

        let (tight, tight_trunc) = render::render_text_with_meta(&trunc_rep, 16);
        assert_eq!(tight, "... truncated");
        assert!(tight_trunc);
    }
}
