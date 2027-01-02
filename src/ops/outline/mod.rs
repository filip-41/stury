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

/// Returns the largest UTF-8 character boundary index `<= max_bytes.min(s.len())`.
///
/// MSRV 1.89 helper (mirrors `str::floor_char_boundary` stabilized in Rust 1.91).
#[doc(hidden)]
#[inline]
#[must_use]
pub fn floor_char_boundary(s: &str, max_bytes: usize) -> usize {
    let mut end = s.len().min(max_bytes);
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    end
}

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
    /// Parses a canonical path style name (`jq`, `sq`, `json-pointer`).
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "jq" => Some(Self::Jq),
            "sq" => Some(Self::Sq),
            "json-pointer" => Some(Self::JsonPointer),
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
    /// Emit structured JSON instead of concise text in [`OutlineReport::render_with_meta`].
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
    /// Creates an empty report with all optional metadata cleared and `entries`/`columns` empty.
    pub(crate) fn empty(format: &str, kind: OutlineKind) -> Self {
        Self {
            format: String::from(format),
            kind,
            byte_len: None,
            record_count: None,
            record_count_partial: false,
            sampled_rows: None,
            root_type: None,
            column_count: None,
            entries: Vec::new(),
            columns: Vec::new(),
            omitted: 0,
            truncated: false,
            #[cfg(feature = "fmt-markdown")]
            md_outline: None,
        }
    }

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

use super::push_json_str;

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
fn truncate_utf8_preview(s: &str, max_bytes: usize) -> String {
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

#[cfg(feature = "query-core")]
fn is_outline_table_format_enabled(format: FormatId, allow_sheet: bool) -> bool {
    match format {
        #[cfg(feature = "fmt-csv")]
        FormatId::Csv | FormatId::Tsv => true,
        #[cfg(feature = "fmt-parquet")]
        FormatId::Parquet => true,
        #[cfg(feature = "fmt-orc")]
        FormatId::Orc => true,
        #[cfg(feature = "fmt-arrow")]
        FormatId::ArrowIpc => true,
        #[cfg(feature = "fmt-avro")]
        FormatId::Avro => true,
        #[cfg(feature = "fmt-sty")]
        FormatId::Sty => true,
        #[cfg(feature = "fmt-sqlite")]
        FormatId::Sqlite => true,
        #[cfg(feature = "fmt-logfmt")]
        FormatId::Logfmt => true,
        #[cfg(feature = "fmt-sheet")]
        FormatId::Xlsx | FormatId::Ods => allow_sheet,
        _ => {
            let _ = allow_sheet;
            false
        }
    }
}

#[cfg(feature = "query-core")]
fn outline_table_read_at_inner(
    ra: alloc::sync::Arc<dyn crate::host::ReadAt>,
    format: FormatId,
    read_opts: &ReadOptions,
    opts: &OutlineOptions,
    allow_sheet: bool,
) -> Option<Result<OutlineReport, OutlineError>> {
    if !is_outline_table_format_enabled(format, allow_sheet) {
        return None;
    }
    let map_err = |e: crate::engine::EngineError| {
        OutlineError::Source(SourceError::new(
            format.name(),
            crate::model::SourceErrorKind::Corrupt,
            alloc::format!("{e}"),
        ))
    };
    let byte_len = ra.len();
    let res = crate::ops::query::table_source_from_read_at(ra, format, read_opts)
        .and_then(|src| outline_table_source(format.name(), src.as_ref(), opts))
        .map_err(map_err)
        .map(|mut rep| {
            rep.byte_len = Some(byte_len);
            rep
        });
    Some(res)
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
    outline_table_read_at_inner(ra, format, read_opts, opts, false)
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
    #[cfg(feature = "fmt-csv")]
    if matches!(format, FormatId::Csv | FormatId::Tsv) {
        let (slice, partial) = csv_prefix_slice(bytes, format, read_opts, opts);
        let ra = alloc::sync::Arc::new(crate::host::OwnedReadAt::from_vec(slice.to_vec()));
        return outline_table_read_at_inner(ra, format, read_opts, opts, false).map(|r| {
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
    outline_table_read_at_inner(ra, format, read_opts, opts, true)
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
        && format.is_columnar_table_format()
        && let Some(res) = try_outline_table_fast(bytes, format, read_opts, opts)
    {
        return res;
    }

    #[cfg(all(feature = "__columnar", not(feature = "query-core")))]
    if flags.contains(CapFlags::READ_TABLE) && format.is_columnar_table_format() {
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

    let mut rep = first_report.unwrap_or_else(|| {
        let kind = if flags.contains(CapFlags::MULTI_DOC) {
            OutlineKind::Stream
        } else {
            OutlineKind::Tree
        };
        OutlineReport {
            byte_len: Some(bytes.len() as u64),
            record_count: Some(0),
            root_type: Some(String::from("empty")),
            ..OutlineReport::empty(format.name(), kind)
        }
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

    #[cfg(any(
        feature = "fmt-yaml",
        feature = "fmt-json",
        feature = "fmt-csv",
        feature = "fmt-xml",
        feature = "fmt-html"
    ))]
    fn out_bytes(bytes: &[u8], fmt: FormatId, opts: &OutlineOptions) -> OutlineReport {
        outline_bytes(bytes, fmt, &ReadOptions::default(), opts).unwrap()
    }

    #[cfg(all(feature = "query-core", feature = "fmt-csv"))]
    fn check_csv_prefix(
        input: &[u8],
        fmt: FormatId,
        ro: &ReadOptions,
        opts: &OutlineOptions,
        want_partial: bool,
        want_slice: &[u8],
    ) {
        let (slice, partial) = csv_prefix_slice(input, fmt, ro, opts);
        assert_eq!(
            partial,
            want_partial,
            "input={:?}",
            core::str::from_utf8(input)
        );
        assert_eq!(slice, want_slice);
    }

    fn build_doc_tape(
        emit: impl FnOnce(
            &mut crate::model::TapeSink<'static>,
            &mut <crate::model::TapeSink<'static> as crate::model::DemandSink>::Regs,
        ),
    ) -> crate::model::TreeTape<'static> {
        use crate::model::{DemandSink, NodeKind, NodeRole, TapeSink};
        let mut sink = TapeSink::with_capacity(b"", 64);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        emit(&mut sink, &mut regs);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        sink.finish(0).unwrap()
    }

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
        let tape = json::build(
            wide.as_bytes(),
            crate::formats::json::ParseOptions::default(),
        )
        .expect("valid json");

        for budget in [128usize, 200, 512, 4096] {
            let opts = OutlineOptions {
                budget_bytes: budget,
                ..Default::default()
            };
            let rep = outline_tape("json", &tape, &opts);
            let (txt, js) = (rep.render_text(&opts), rep.render_json(&opts));
            assert!(
                txt.len() <= budget,
                "text len {} > budget {budget}:\n{txt}",
                txt.len()
            );
            assert!(
                js.len() <= budget,
                "json len {} > budget {budget}:\n{js}",
                js.len()
            );
            json::validate(js.as_bytes(), crate::formats::json::ParseOptions::default())
                .expect("outline JSON output must be valid JSON");
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn copyable_paths_all_styles_and_special_keys() {
        let src = br#"{"a.b":[1,{"c/d~e":42}],"with space":"x","0lead":true,"q\"k":2,"b[0]":3}"#;
        let tape = json::build(src, crate::formats::json::ParseOptions::default()).unwrap();
        let cases: &[(PathStyle, &[&str])] = &[
            (
                PathStyle::Jq,
                &[
                    ".\"a.b\"",
                    ".\"a.b\"[1].\"c/d~e\"",
                    ".\"with space\"",
                    ".\"0lead\"",
                    ".\"q\\\"k\"",
                    ".\"b[0]\"",
                ],
            ),
            (PathStyle::Sq, &["input.\"a.b\"[1].\"c/d~e\""]),
            (PathStyle::JsonPointer, &["/a.b/1/c~1d~0e"]),
        ];
        for &(style, expected) in cases {
            let rep = outline_tape(
                "json",
                &tape,
                &OutlineOptions {
                    path_style: style,
                    ..Default::default()
                },
            );
            for &path in expected {
                assert!(
                    rep.entries.iter().any(|e| e.path == path),
                    "missing {path} in {rep:?}"
                );
            }
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn utf8_and_tiny_budgets_never_overflow() {
        let tape = json::build(
            "{\"🚀ключ\":\"привет мир 日本語 😀\"}".as_bytes(),
            crate::formats::json::ParseOptions::default(),
        )
        .unwrap();
        for budget in [1usize, 2, 10, 50, 200] {
            let opts = OutlineOptions {
                budget_bytes: budget,
                ..Default::default()
            };
            let rep = outline_tape("json", &tape, &opts);
            let (txt, js) = (rep.render_text(&opts), rep.render_json(&opts));
            assert!(txt.len() <= budget && js.len() <= budget);
            if budget >= 2 {
                json::validate(js.as_bytes(), crate::formats::json::ParseOptions::default())
                    .expect("valid json for budget >= 2");
            }
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn scalar_only_array_truncation_marks_truncated() {
        let tape = json::build(
            br#"[1,2,3,4,5,6]"#,
            crate::formats::json::ParseOptions::default(),
        )
        .unwrap();
        let rep = outline_tape(
            "json",
            &tape,
            &OutlineOptions {
                sample_values: 2,
                ..Default::default()
            },
        );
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
        let txt = out_bytes(yaml, FormatId::Yaml, &opts).render_text(&opts);
        assert!(
            txt.contains("yaml") && txt.contains(".service") && txt.len() <= 1024,
            "{txt}"
        );
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn ndjson_stream_outline_merges_fields_and_bounds_docs() {
        let nd = b"{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bob\",\"extra\":true}\n";
        let opts = OutlineOptions::default();
        let rep = out_bytes(nd, FormatId::Ndjson, &opts);
        assert_eq!(
            (rep.kind, rep.record_count, rep.record_count_partial),
            (OutlineKind::Stream, Some(2), false)
        );
        assert!(rep.entries.iter().any(|e| e.path == ".extra"), "{rep:?}");

        let mut many = String::new();
        for i in 0..80 {
            use core::fmt::Write as _;
            let _ = writeln!(many, "{{\"i\":{i}}}");
        }
        let rep2 = out_bytes(many.as_bytes(), FormatId::Ndjson, &opts);
        assert_eq!(
            (rep2.record_count, rep2.record_count_partial, rep2.truncated),
            (Some(64), true, true)
        );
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
        let rep = out_bytes(csv, FormatId::Csv, &opts);
        assert_eq!(
            (rep.kind, rep.record_count, rep.column_count),
            (OutlineKind::Table, Some(3), Some(3))
        );
        let (txt, js) = (rep.render_text(&opts), rep.render_json(&opts));
        assert!(
            txt.contains("name") && txt.contains("null=") && txt.len() <= 512,
            "{txt}"
        );
        json::validate(js.as_bytes(), crate::formats::json::ParseOptions::default())
            .expect("valid csv outline json");
        assert!(js.len() <= 512, "{js}");
    }

    #[cfg(feature = "fmt-markdown")]
    #[test]
    fn markdown_multi_root_single_root_and_empty_document_outlines() {
        use crate::formats::markdown::parse_markdown;
        let md_rep = |src: &[u8], opts: &OutlineOptions| {
            let (tape, _) = parse_markdown(
                src,
                &crate::formats::markdown::MarkdownOptions::default(),
                &crate::host::NeverCancel,
            )
            .unwrap();
            outline_tape("markdown", &tape, opts)
        };
        let def = OutlineOptions::default();

        let rep = md_rep(
            b"---\ntitle: Demo\n---\n\n# Alpha\nBody A\n\n# Beta\nBody B\n",
            &def,
        );
        assert_eq!(rep.root_type.as_deref(), Some("document"));
        for p in [".frontmatter", ".section[0]", ".section[1]"] {
            assert!(
                rep.entries.iter().any(|e| e.path == p),
                "missing {p} in {rep:?}"
            );
        }

        let rep_single = md_rep(b"# Only\nBody\n", &def);
        assert_eq!(rep_single.root_type.as_deref(), Some("element"));
        assert!(
            rep_single
                .entries
                .first()
                .is_some_and(|e| e.value_type == "element<section>")
        );

        let rep_empty = md_rep(b"<!-- comment only -->\n", &def);
        assert_eq!(rep_empty.root_type.as_deref(), Some("empty"));
        assert!(rep_empty.entries.is_empty());

        // Text-only raw-HTML `NodeKind::Document` stays rooted at `document` with text preview.
        let rep_raw = md_rep(b"<div>hello</div>\n", &def);
        assert_eq!(rep_raw.root_type.as_deref(), Some("document"));
        assert_eq!(rep_raw.entries.len(), 1);
        assert_eq!(
            (
                rep_raw.entries[0].value_type.as_str(),
                rep_raw.entries[0].count
            ),
            ("document", Some(0))
        );
        assert_eq!(
            rep_raw.entries[0].preview.as_deref(),
            Some("\"<div>hello</div>\"")
        );

        // Multi-root `Document` respects tight byte budgets in both text and JSON renderers.
        let big = b"---\ntitle: Demo\n---\n\n# One\nBody 1\n\n# Two\nBody 2\n\n# Three\nBody 3\n\n# Four\nBody 4\n\n# Five\nBody 5\n";
        let tight = OutlineOptions {
            budget_bytes: 200,
            ..Default::default()
        };
        let rep_tight = md_rep(big, &tight);
        assert_eq!(rep_tight.root_type.as_deref(), Some("document"));
        let (txt, js) = (rep_tight.render_text(&tight), rep_tight.render_json(&tight));
        assert!(txt.len() <= 200 && txt.contains("document"), "{txt:?}");
        assert!(js.len() <= 200, "{js:?}");
        #[cfg(feature = "fmt-json")]
        json::validate(js.as_bytes(), crate::formats::json::ParseOptions::default())
            .expect("valid tight multi-root outline json");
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
        assert_eq!(
            (
                rep.column_count,
                rep.columns[0].name.as_str(),
                rep.columns[1].name.as_str(),
                rep.sampled_rows
            ),
            (Some(2), "id", "desc", Some(2))
        );
        assert_eq!(
            (rep.record_count, rep.record_count_partial),
            if cfg!(feature = "query-core") {
                (Some(2), true)
            } else {
                (Some(4), false)
            }
        );
        #[cfg(feature = "query-core")]
        check_csv_prefix(
            csv_comments,
            FormatId::Csv,
            &read_opts,
            &opts,
            false,
            csv_comments,
        );

        let csv_midquote = b"id,label\n1,6\" pipe\n2,ok\n3,ok\n4,ok\n";
        #[cfg(feature = "query-core")]
        check_csv_prefix(
            csv_midquote,
            FormatId::Csv,
            &ReadOptions::default(),
            &opts,
            true,
            b"id,label\n1,6\" pipe\n2,ok\n3,ok\n",
        );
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
        let bom_hdr = b"\xEF\xBB\xBF\"h1\nline2\",h2\n1,a\n2,b\n3,c\n4,d\n";
        #[cfg(feature = "query-core")]
        {
            check_csv_prefix(
                semi,
                FormatId::Csv,
                &ReadOptions::default(),
                &opts,
                false,
                semi,
            );
            check_csv_prefix(
                bom_hdr,
                FormatId::Csv,
                &ReadOptions::default(),
                &opts,
                true,
                b"\xEF\xBB\xBF\"h1\nline2\",h2\n1,a\n2,b\n",
            );
        }
        for (input, c0, c1) in [
            (semi.as_slice(), "id", "note"),
            (bom_hdr.as_slice(), "h1\nline2", "h2"),
        ] {
            let rep = out_bytes(input, FormatId::Csv, &opts);
            assert_eq!(
                (
                    rep.column_count,
                    rep.columns[0].name.as_str(),
                    rep.columns[1].name.as_str()
                ),
                (Some(2), c0, c1)
            );
        }
    }

    #[cfg(feature = "fmt-csv")]
    #[test]
    fn csv_outline_ignores_blank_lines_and_handles_zero_sample_rows() {
        let opts = OutlineOptions {
            max_sample_rows: 1,
            ..Default::default()
        };
        let (leading, interleaved, trailing) = (
            b"\n\n\nid,name\n1,a\n",
            b"id,val\n\n\n1,42\n",
            b"id,name\n1,a\n\n\n",
        );

        #[cfg(feature = "query-core")]
        {
            let def_ro = ReadOptions::default();
            for input in [
                leading.as_slice(),
                interleaved.as_slice(),
                trailing.as_slice(),
            ] {
                check_csv_prefix(input, FormatId::Csv, &def_ro, &opts, false, input);
            }
            let zero_opts = OutlineOptions {
                max_sample_rows: 0,
                ..Default::default()
            };
            check_csv_prefix(
                trailing,
                FormatId::Csv,
                &def_ro,
                &zero_opts,
                false,
                trailing,
            );

            let multi = b"id,name\n1,a\n2,b\n";
            check_csv_prefix(
                multi,
                FormatId::Csv,
                &def_ro,
                &zero_opts,
                true,
                b"id,name\n1,a\n",
            );
            let m_rep = out_bytes(multi, FormatId::Csv, &zero_opts);
            assert!(
                m_rep.record_count_partial
                    && m_rep.truncated
                    && m_rep.sampled_rows == m_rep.record_count
            );
            assert_eq!(
                (
                    m_rep.columns[0].name.as_str(),
                    m_rep.columns[1].name.as_str()
                ),
                ("id", "name")
            );

            // Auto-delim bailout when a multiline quoted header exceeds the prefix-scan window.
            let late_semi = alloc::format!("\"{}\";\"h2\"\n1;2\n3;4\n5;6\n", "a".repeat(5000));
            check_csv_prefix(
                late_semi.as_bytes(),
                FormatId::Csv,
                &def_ro,
                &opts,
                false,
                late_semi.as_bytes(),
            );
        }

        for (input, c1) in [
            (leading.as_slice(), "name"),
            (interleaved.as_slice(), "val"),
        ] {
            let rep = out_bytes(input, FormatId::Csv, &opts);
            assert_eq!(
                (
                    rep.columns[0].name.as_str(),
                    rep.columns[1].name.as_str(),
                    rep.record_count
                ),
                ("id", c1, Some(1))
            );
        }
        // Trailing blank lines after data rows are not truncated by `csv_prefix_slice`; strict CSV rejects them.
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

        // Bailout when `quote == delim` or either is `\n`/`\r`.
        for (bytes, format, delim, quote) in [
            (csv.as_slice(), FormatId::Csv, Some(b'"'), None),
            (csv.as_slice(), FormatId::Csv, None, Some(b',')),
            (csv.as_slice(), FormatId::Csv, Some(b'|'), Some(b'|')),
            (tsv.as_slice(), FormatId::Tsv, None, Some(b'\t')),
            (csv.as_slice(), FormatId::Csv, None, Some(b'\n')),
            (csv.as_slice(), FormatId::Csv, None, Some(b'\r')),
            (csv.as_slice(), FormatId::Csv, Some(b'\n'), None),
            (csv.as_slice(), FormatId::Csv, Some(b'\r'), None),
        ] {
            let ro = ReadOptions {
                delimiter: delim,
                csv_quote: quote,
                ..Default::default()
            };
            check_csv_prefix(bytes, format, &ro, &opts, false, bytes);
        }

        // `FormatId::Tsv` defaults to `\t` without CSV auto-delimiter bailout on `;`/`|`/`\t`.
        let def_ro = ReadOptions::default();
        check_csv_prefix(
            tsv,
            FormatId::Tsv,
            &def_ro,
            &opts,
            true,
            b"id\tnote\n1\t\"line1\nline2;a|b\"\n2\tok\n",
        );
        let rep = out_bytes(tsv, FormatId::Tsv, &opts);
        assert_eq!(
            (
                rep.column_count,
                rep.columns[0].name.as_str(),
                rep.columns[1].name.as_str(),
                rep.record_count_partial,
                rep.sampled_rows,
                rep.truncated
            ),
            (Some(2), "id", "note", true, Some(1), true)
        );
        // Short TSV fitting within `need_lines` is not marked partial.
        let short_tsv = b"id\tnote\n1\ta\n2\tb\n";
        check_csv_prefix(short_tsv, FormatId::Tsv, &def_ro, &opts, false, short_tsv);
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xml_single_element_document_root_type_is_element() {
        let opts = OutlineOptions::default();
        for xml in [
            b"<root><a>1</a></root>".as_slice(),
            b"<!-- hdr --><root><a>1</a></root>".as_slice(),
            b"<?xml version=\"1.0\"?><?pi data?><!-- hdr --><root><a>1</a></root>".as_slice(),
        ] {
            let rep = out_bytes(xml, FormatId::Xml, &opts);
            assert_eq!(
                (rep.root_type.as_deref(), rep.entries[0].value_type.as_str()),
                (Some("element"), "element<root>")
            );
        }
    }

    #[cfg(feature = "fmt-html")]
    #[test]
    fn html5_doctype_single_element_document_unwraps_to_element() {
        let rep = out_bytes(
            b"<!DOCTYPE html><html><body><p>hi</p></body></html>",
            FormatId::Html,
            &OutlineOptions::default(),
        );
        assert_eq!(
            (rep.root_type.as_deref(), rep.entries[0].value_type.as_str()),
            (Some("element"), "element<html>")
        );
    }

    #[test]
    fn multi_child_document_stays_document_and_truncates() {
        use crate::model::{DemandSink, NodeKind, NodeRole};
        let tape = build_doc_tape(|sink, regs| {
            for i in 0..20 {
                let name = alloc::format!("e{i}");
                (*regs, _) = sink.on_open(*regs, 0, NodeKind::Element, NodeRole::Value);
                (*regs, _) = sink.on_scalar_bytes(
                    *regs,
                    name.as_bytes(),
                    NodeKind::String,
                    NodeRole::Key,
                    0,
                );
                (*regs, _) = sink.on_scalar_bytes(*regs, b"x", NodeKind::Text, NodeRole::Value, 0);
                (*regs, _) = sink.on_close(*regs, 0, NodeKind::Element);
            }
        });
        let d0 = outline_tape(
            "markdown",
            &tape,
            &OutlineOptions {
                max_depth: Some(0),
                ..Default::default()
            },
        );
        assert_eq!(
            (
                d0.root_type.as_deref(),
                d0.entries.len(),
                d0.entries[0].value_type.as_str(),
                d0.entries[0].count,
                d0.entries[0].omitted_children,
                d0.omitted,
                d0.truncated
            ),
            (Some("document"), 1, "document", Some(20), 20, 20, true)
        );

        // With tiny budget, max_entries == 16 so at most 15 children are pushed before capping.
        let capped = outline_tape(
            "markdown",
            &tape,
            &OutlineOptions {
                budget_bytes: 128,
                ..Default::default()
            },
        );
        assert_eq!(
            (
                capped.root_type.as_deref(),
                capped.entries[0].value_type.as_str(),
                capped.omitted,
                capped.truncated
            ),
            (
                Some("document"),
                "document",
                capped.entries[0].omitted_children,
                true
            )
        );
        assert!(capped.entries[0].omitted_children > 0);
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn stream_merger_duplicate_keys_cap_count_and_collect_mixed_types_and_root_samples() {
        let opts = OutlineOptions::default();
        let rep = out_bytes(
            b"{\"a\":1,\"a\":\"two\",\"a\":true}\n{\"a\":null}\n",
            FormatId::Ndjson,
            &opts,
        );
        let entry_a = rep.entries.iter().find(|e| e.path == ".a").unwrap();
        assert_eq!(
            (entry_a.count, entry_a.value_type.as_str()),
            (Some(2), "number|string|bool|null")
        );
        for s in ["1", "\"two\"", "true"] {
            assert!(entry_a.samples.iter().any(|x| x == s));
        }

        let srep = out_bytes(b"1\n\"hi\"\n1\ntrue\n", FormatId::Ndjson, &opts);
        assert_eq!(
            (srep.root_type.as_deref(), srep.record_count),
            (Some("number|string|bool"), Some(4))
        );
        assert_eq!(
            srep.entries[0].samples,
            alloc::vec![
                String::from("1"),
                String::from("\"hi\""),
                String::from("true")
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
        let rep = out_bytes(nd.as_bytes(), FormatId::Ndjson, &opts);
        assert!(rep.truncated);
        assert_eq!(rep.omitted, (max_fields + 1) as u64);
    }

    #[test]
    fn document_mixed_text_and_pi_pair_stay_consistent() {
        use crate::model::{DemandSink, NodeKind, NodeRole};
        let make_mixed = || {
            build_doc_tape(|sink, regs| {
                (*regs, _) =
                    sink.on_scalar_bytes(*regs, b"hello", NodeKind::Text, NodeRole::Value, 0);
                (*regs, _) = sink.on_open(*regs, 0, NodeKind::Element, NodeRole::Value);
                (*regs, _) = sink.on_scalar_bytes(*regs, b"p", NodeKind::String, NodeRole::Key, 0);
                (*regs, _) =
                    sink.on_scalar_bytes(*regs, b"world", NodeKind::Text, NodeRole::Value, 0);
                (*regs, _) = sink.on_close(*regs, 0, NodeKind::Element);
            })
        };
        let mixed = make_mixed();
        let rep = outline_tape("xml", &mixed, &OutlineOptions::default());
        assert_eq!(
            (
                rep.root_type.as_deref(),
                rep.entries[0].value_type.as_str(),
                rep.entries[0].count
            ),
            (Some("document"), "document", Some(2))
        );
        assert!(rep.entries.iter().any(|e| e.value_type == "string"
            && e.preview.as_deref().is_some_and(|p| p.contains("hello"))));

        let stream_rep = outline_tapes("xml", &[mixed, make_mixed()], &OutlineOptions::default());
        assert_eq!(stream_rep.root_type.as_deref(), Some("document"));

        let pi_tape = build_doc_tape(|sink, regs| {
            (*regs, _) = sink.on_scalar_bytes(*regs, b"pi", NodeKind::String, NodeRole::Key, 0);
            (*regs, _) = sink.on_scalar_bytes(*regs, b"data", NodeKind::Pi, NodeRole::Value, 0);
            for tag in [b"a".as_slice(), b"b".as_slice()] {
                (*regs, _) = sink.on_open(*regs, 0, NodeKind::Element, NodeRole::Value);
                (*regs, _) = sink.on_scalar_bytes(*regs, tag, NodeKind::String, NodeRole::Key, 0);
                (*regs, _) = sink.on_close(*regs, 0, NodeKind::Element);
            }
        });
        let pi_rep = outline_tape("xml", &pi_tape, &OutlineOptions::default());
        assert_eq!(
            (pi_rep.root_type.as_deref(), pi_rep.entries[0].count),
            (Some("document"), Some(3))
        );
        assert_eq!(
            (
                pi_rep.entries[1].value_type.as_str(),
                pi_rep.entries[2].value_type.as_str(),
                pi_rep.entries[3].value_type.as_str()
            ),
            ("pi", "element<a>", "element<b>")
        );
    }

    #[test]
    fn render_text_with_meta_emits_truncated_marker_when_empty_under_tight_budget() {
        let mut rep = OutlineReport {
            byte_len: Some(123_456),
            record_count: Some(1),
            root_type: Some(String::from("object")),
            ..OutlineReport::empty("json", OutlineKind::Tree)
        };
        assert!(rep.entries.is_empty() && rep.omitted == 0);
        assert_eq!(
            render::render_text_with_meta(&rep, 16),
            (String::from("... truncated"), true)
        );
        assert_eq!(
            render::render_text_with_meta(&rep, 5),
            (String::from("..."), true)
        );

        rep.truncated = true;
        let (full, full_trunc) = render::render_text_with_meta(&rep, 128);
        assert!(full.ends_with("\n... truncated") && full_trunc, "{full:?}");
        assert_eq!(
            render::render_text_with_meta(&rep, 16),
            (String::from("... truncated"), true)
        );
    }
}
