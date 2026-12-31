//! Streaming columnar reader (`Sections`, `Tables`, `Code`, `Links`) for Markdown documents over
//! [`ReadAt`] + [`MarkdownIndex`] (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, ReadAt};
use crate::model::columnar::builders::{
    BytesColBuilder, F64_EXACT_INT_LIMIT, PackGrowth, PrimColBuilder,
};
use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
use crate::model::columnar::{
    BATCH_SIZE, ColumnData, ColumnVector, LogicalType, MorselSource, OwnedBatch, ScalarValue,
    VectorBatch, coerce_scalar_to_type, drain_morsel_source, widen_logical_type,
};
use crate::model::{SourceError, SourceErrorKind};

use super::MarkdownOptions;
use super::block::{
    BlockMachine, BlockSink, LineMeta, RefDefCollectSink, run_block_machine_read_at,
    split_table_row,
};
use super::chunk::{
    DEFAULT_MAX_CHUNK_BYTES, FIELD_CODE_IDENTIFIERS, FIELD_DOC_TITLE, FIELD_FRONTMATTER_META,
    FIELD_FRONTMATTER_TAGS, FIELD_HEADING_BREADCRUMB, FIELD_LINK_ANCHORS, FIELD_PROSE_BODY,
    FIELD_SECTION_HEADING, FIELD_TABLE_HEADERS_CELLS, MarkdownSectionChunk,
    chunk_markdown_with_index,
};
use super::frontmatter::summarize_frontmatter;
use super::inline::{RefLinkMap, sanitize_nul_cow};
use super::inline_fast::{
    InlineEmitSink, InlineScratch, extract_plain_text, push_normalized_code_span,
};
use super::scan::{
    MarkdownIndex, MdLines, SubReadAt, has_inline_markup, is_blank, read_markdown_slice,
    scan_markdown_read_at, strip_blockquote_prefix_at, strip_indent_cols,
    strip_indent_cols_counted,
};

const MAX_FRONTMATTER_COL_BYTES: usize = 1024 * 1024;
const STREAM_CHUNK_BYTES: usize = 64 * 1024;

/// Relational view projected from a Markdown document by [`MarkdownMorselSource`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum MarkdownView {
    /// One row per heading section (plus optional `level = 0` preamble row if content precedes the
    /// first heading or the document has no headings).
    #[default]
    Sections,
    /// Extracted GFM pipe table(s), selected by `--sheet <idx|heading_or_slug>` or `--all-sheets`.
    Tables,
    /// One row per fenced or indented code block.
    Code,
    /// One row per Markdown link, autolink, or image.
    Links,
    /// One row per GFM task list item (`- [ ]` / `- [x]`).
    Tasks,
    /// One row per document summarizing leading YAML/TOML/JSON frontmatter (0 rows if absent).
    Frontmatter,
    /// Leaf-scoped 9-field BM25F structural section chunks (from `chunk_markdown_with_index`).
    Chunks,
}

impl MarkdownView {
    /// Decodes a compact `u8` tag stored in `ReadOptions::md_view`.
    #[inline]
    #[must_use]
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::Sections),
            1 => Some(Self::Tables),
            2 => Some(Self::Code),
            3 => Some(Self::Links),
            4 => Some(Self::Tasks),
            5 => Some(Self::Frontmatter),
            6 => Some(Self::Chunks),
            _ => None,
        }
    }

    /// Encodes this view as a compact `u8` tag for `ReadOptions::md_view`.
    #[inline]
    #[must_use]
    pub const fn as_u8(self) -> u8 {
        match self {
            Self::Sections => 0,
            Self::Tables => 1,
            Self::Code => 2,
            Self::Links => 3,
            Self::Tasks => 4,
            Self::Frontmatter => 5,
            Self::Chunks => 6,
        }
    }

    /// Parses a CLI `--md-view` name (`sections`, `tables`, `code`, `links`, `tasks`,
    /// `frontmatter`, `chunks`).
    #[must_use]
    pub fn from_name(s: &str) -> Option<Self> {
        if s.eq_ignore_ascii_case("sections") || s.eq_ignore_ascii_case("section") {
            Some(Self::Sections)
        } else if s.eq_ignore_ascii_case("tables") || s.eq_ignore_ascii_case("table") {
            Some(Self::Tables)
        } else if s.eq_ignore_ascii_case("code") {
            Some(Self::Code)
        } else if s.eq_ignore_ascii_case("links") || s.eq_ignore_ascii_case("link") {
            Some(Self::Links)
        } else if s.eq_ignore_ascii_case("tasks") || s.eq_ignore_ascii_case("task") {
            Some(Self::Tasks)
        } else if s.eq_ignore_ascii_case("frontmatter") || s.eq_ignore_ascii_case("fm") {
            Some(Self::Frontmatter)
        } else if s.eq_ignore_ascii_case("chunks") || s.eq_ignore_ascii_case("chunk") {
            Some(Self::Chunks)
        } else {
            None
        }
    }

    /// Canonical lowercase name of this view.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Sections => "sections",
            Self::Tables => "tables",
            Self::Code => "code",
            Self::Links => "links",
            Self::Tasks => "tasks",
            Self::Frontmatter => "frontmatter",
            Self::Chunks => "chunks",
        }
    }
}

/// Options controlling [`MarkdownMorselSource`] and [`read_markdown_table_batches`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MarkdownTableOptions {
    /// Relational view to emit (`Sections`, `Tables`, `Code`, or `Links`).
    pub view: MarkdownView,
    /// For [`MarkdownView::Tables`]: table index (`"0"`, `"1"`) or section heading/slug selector.
    pub sheet: Option<String>,
    /// For [`MarkdownView::Tables`]: union all tables in the document with provenance columns.
    pub all_sheets: bool,
    /// Disable numeric/boolean type inference on [`MarkdownView::Tables`] (`--all-strings`).
    pub all_strings: bool,
    /// Optional soft byte cap for chunking very large sections in [`MarkdownView::Sections`].
    pub max_section_bytes: Option<usize>,
    /// Optional pre-parsed JSON string for `frontmatter` supplied by `formats::dispatch` or `ops`
    /// so `formats::markdown::table` never imports sibling format parsers (`yaml`/`toml`/`json`).
    pub frontmatter_override: Option<String>,
}

/// Materialized columnar result returned by [`read_markdown_table_batches`].
#[derive(Debug)]
pub struct MarkdownTableResult {
    /// Column names aligned with [`Self::schema`].
    pub names: Vec<String>,
    /// Column logical types aligned with [`Self::names`].
    pub schema: Vec<LogicalType>,
    /// Streamed 2,048-row columnar batches.
    pub batches: Vec<OwnedBatch>,
}

// ---------------------------------------------------------------------------
// Fixed view schemas
// ---------------------------------------------------------------------------

const SECTIONS_COLS: &[(&str, LogicalType)] = &[
    ("section_idx", LogicalType::Int64),
    ("level", LogicalType::Int32),
    ("slug", LogicalType::Utf8),
    ("heading", LogicalType::Utf8),
    ("heading_path", LogicalType::Utf8),
    ("body", LogicalType::Utf8),
    ("frontmatter", LogicalType::Utf8),
    ("byte_start", LogicalType::Int64),
    ("byte_end", LogicalType::Int64),
    ("line_start", LogicalType::Int64),
    ("line_end", LogicalType::Int64),
    ("code_blocks", LogicalType::Int32),
    ("tables", LogicalType::Int32),
    ("parent_slug", LogicalType::Utf8),
    ("pre", LogicalType::Int32),
    ("post", LogicalType::Int32),
    ("plain_text", LogicalType::Utf8),
    ("doc_title", LogicalType::Utf8),
    ("tags", LogicalType::Utf8),
    ("fm_format", LogicalType::Utf8),
    ("fm_keys", LogicalType::Utf8),
    ("task_open", LogicalType::Int32),
    ("task_done", LogicalType::Int32),
    ("link_count", LogicalType::Int32),
    ("content_hash", LogicalType::Utf8),
];

const COL_SEC_IDX: usize = 0;
const COL_SEC_LEVEL: usize = 1;
const COL_SEC_SLUG: usize = 2;
const COL_SEC_HEADING: usize = 3;
const COL_SEC_PATH: usize = 4;
const COL_SEC_BODY: usize = 5;
const COL_SEC_FRONTMATTER: usize = 6;
const COL_SEC_BYTE_START: usize = 7;
const COL_SEC_BYTE_END: usize = 8;
const COL_SEC_LINE_START: usize = 9;
const COL_SEC_LINE_END: usize = 10;
const COL_SEC_CODE_BLOCKS: usize = 11;
const COL_SEC_TABLES: usize = 12;
const COL_SEC_PARENT_SLUG: usize = 13;
const COL_SEC_PRE: usize = 14;
const COL_SEC_POST: usize = 15;
const COL_SEC_PLAIN_TEXT: usize = 16;
const COL_SEC_DOC_TITLE: usize = 17;
const COL_SEC_TAGS: usize = 18;
const COL_SEC_FM_FORMAT: usize = 19;
const COL_SEC_FM_KEYS: usize = 20;
const COL_SEC_TASK_OPEN: usize = 21;
const COL_SEC_TASK_DONE: usize = 22;
const COL_SEC_LINK_COUNT: usize = 23;
const COL_SEC_CONTENT_HASH: usize = 24;
const COL_CODE_IDX: usize = 0;
const COL_CODE_LANG: usize = 1;
const COL_CODE_INFO: usize = 2;
const COL_CODE_BODY: usize = 3;
const COL_CODE_SECTION_IDX: usize = 4;
const COL_CODE_SECTION_SLUG: usize = 5;
const COL_CODE_PATH: usize = 6;
const COL_CODE_BYTE_START: usize = 7;
const COL_CODE_BYTE_END: usize = 8;
const COL_CODE_LINE_START: usize = 9;
const COL_CODE_LINE_END: usize = 10;
const COL_CODE_PRE: usize = 11;
const COL_CODE_POST: usize = 12;
const COL_CODE_HASH: usize = 13;
const COL_LINK_IDX: usize = 0;
const COL_LINK_KIND: usize = 1;
const COL_LINK_TEXT: usize = 2;
const COL_LINK_HREF: usize = 3;
const COL_LINK_TITLE: usize = 4;
const COL_LINK_SECTION_IDX: usize = 5;
const COL_LINK_SECTION_SLUG: usize = 6;
const COL_LINK_LINE: usize = 7;
const COL_LINK_PRE: usize = 8;
const COL_LINK_POST: usize = 9;

const CODE_COLS: &[(&str, LogicalType)] = &[
    ("block_idx", LogicalType::Int64),
    ("lang", LogicalType::Utf8),
    ("info", LogicalType::Utf8),
    ("body", LogicalType::Utf8),
    ("section_idx", LogicalType::Int64),
    ("section_slug", LogicalType::Utf8),
    ("heading_path", LogicalType::Utf8),
    ("byte_start", LogicalType::Int64),
    ("byte_end", LogicalType::Int64),
    ("line_start", LogicalType::Int64),
    ("line_end", LogicalType::Int64),
    ("pre", LogicalType::Int32),
    ("post", LogicalType::Int32),
    ("content_hash", LogicalType::Utf8),
];

const LINKS_COLS: &[(&str, LogicalType)] = &[
    ("link_idx", LogicalType::Int64),
    ("kind", LogicalType::Utf8),
    ("text", LogicalType::Utf8),
    ("href", LogicalType::Utf8),
    ("title", LogicalType::Utf8),
    ("section_idx", LogicalType::Int64),
    ("section_slug", LogicalType::Utf8),
    ("line", LogicalType::Int64),
    ("pre", LogicalType::Int32),
    ("post", LogicalType::Int32),
];

const ALL_SHEETS_PROVENANCE_COLS: &[(&str, LogicalType)] = &[
    ("_table_idx", LogicalType::Int64),
    ("_section_slug", LogicalType::Utf8),
    ("_section_heading", LogicalType::Utf8),
];

const TASKS_COLS: &[(&str, LogicalType)] = &[
    ("task_idx", LogicalType::Int64),
    ("checked", LogicalType::Bool),
    ("text", LogicalType::Utf8),
    ("section_idx", LogicalType::Int64),
    ("section_slug", LogicalType::Utf8),
    ("heading_path", LogicalType::Utf8),
    ("line", LogicalType::Int64),
    ("depth", LogicalType::Int32),
];

const FRONTMATTER_COLS: &[(&str, LogicalType)] = &[
    ("format", LogicalType::Utf8),
    ("title", LogicalType::Utf8),
    ("tags", LogicalType::Utf8),
    ("keys", LogicalType::Utf8),
    ("json", LogicalType::Utf8),
    ("raw", LogicalType::Utf8),
    ("byte_start", LogicalType::Int64),
    ("byte_end", LogicalType::Int64),
    ("line_end", LogicalType::Int64),
];

const CHUNKS_COLS: &[(&str, LogicalType)] = &[
    ("chunk_idx", LogicalType::Int64),
    ("slug", LogicalType::Utf8),
    ("level", LogicalType::Int32),
    ("sub_chunk_idx", LogicalType::Int32),
    ("sub_chunk_count", LogicalType::Int32),
    ("doc_title", LogicalType::Utf8),
    ("frontmatter_tags", LogicalType::Utf8),
    ("section_heading", LogicalType::Utf8),
    ("heading_breadcrumb", LogicalType::Utf8),
    ("frontmatter_meta", LogicalType::Utf8),
    ("code_identifiers", LogicalType::Utf8),
    ("table_headers_cells", LogicalType::Utf8),
    ("link_anchors", LogicalType::Utf8),
    ("prose_body", LogicalType::Utf8),
    ("content", LogicalType::Utf8),
    ("byte_start", LogicalType::Int64),
    ("byte_end", LogicalType::Int64),
    ("line_start", LogicalType::Int64),
    ("line_end", LogicalType::Int64),
];

// ---------------------------------------------------------------------------
// Compact column builders backed by shared PrimColBuilder & BytesColBuilder
// ---------------------------------------------------------------------------

enum ColBuilder {
    I64(Vec<i64>),
    I32(Vec<i32>),
    OptI64(PrimColBuilder<i64>),
    Utf8(BytesColBuilder),
}

impl ColBuilder {
    fn new(ty: &LogicalType, nullable_i64: bool, cap: usize) -> Result<Self, SourceError> {
        Ok(match ty {
            LogicalType::Int64 if nullable_i64 => {
                Self::OptI64(PrimColBuilder::new(cap, None).map_err(|_| md_oom())?)
            }
            LogicalType::Int64 => Self::I64(Vec::with_capacity(cap)),
            LogicalType::Int32 => Self::I32(Vec::with_capacity(cap)),
            _ => Self::Utf8(
                BytesColBuilder::new(cap, PackGrowth::DEFAULT_FIXED_1M, None)
                    .map_err(|_| md_oom())?,
            ),
        })
    }

    fn finish(self) -> Result<ColumnVector<'static>, SourceError> {
        Ok(match self {
            Self::I64(v) => ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v)),
            Self::I32(v) => ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(v)),
            Self::OptI64(b) => b.finish(LogicalType::Int64, ColumnData::FlatI64),
            Self::Utf8(b) => b.finish(LogicalType::Utf8).map_err(|_| md_oom())?,
        })
    }
}

struct ProjectedCols<const N: usize> {
    slots: [Option<ColBuilder>; N],
}

impl<const N: usize> ProjectedCols<N> {
    fn new(
        cols: &[(&str, LogicalType)],
        nullable_i64_mask: u32,
        projection: &[usize],
        cap: usize,
    ) -> Result<Self, SourceError> {
        let mut slots = [const { None }; N];
        for &ci in projection {
            if ci < N && slots[ci].is_none() {
                slots[ci] = Some(ColBuilder::new(
                    &cols[ci].1,
                    (nullable_i64_mask & (1u32 << ci)) != 0,
                    cap,
                )?);
            }
        }
        Ok(Self { slots })
    }

    #[inline]
    fn has(&self, col: usize) -> bool {
        self.slots[col].is_some()
    }

    #[inline]
    fn i64(&mut self, col: usize, v: i64) {
        if let Some(ColBuilder::I64(vec)) = &mut self.slots[col] {
            vec.push(v);
        }
    }

    #[inline]
    fn i32(&mut self, col: usize, v: i32) {
        if let Some(ColBuilder::I32(vec)) = &mut self.slots[col] {
            vec.push(v);
        }
    }

    #[inline]
    fn opt_i64(&mut self, col: usize, v: Option<i64>) {
        if let Some(ColBuilder::OptI64(b)) = &mut self.slots[col] {
            match v {
                Some(x) => b.push(x),
                None => b.push_null(),
            }
        }
    }

    #[inline]
    fn str(&mut self, col: usize, s: &str) -> Result<(), SourceError> {
        if let Some(ColBuilder::Utf8(b)) = &mut self.slots[col] {
            b.push_bytes(s.as_bytes()).map_err(|_| md_oom())?;
        }
        Ok(())
    }

    #[inline]
    fn opt_str(&mut self, col: usize, s: Option<&str>) -> Result<(), SourceError> {
        if let Some(ColBuilder::Utf8(b)) = &mut self.slots[col] {
            match s {
                Some(v) => b.push_bytes(v.as_bytes()).map_err(|_| md_oom())?,
                None => b.push_null(),
            }
        }
        Ok(())
    }

    fn finish_into(
        self,
        projection: &[usize],
        out: &mut VectorBatch<'static>,
        nrows: usize,
        batch_seq: u64,
        batch_sub_seq: u32,
    ) -> Result<(), SourceError> {
        let mut built: [Option<ColumnVector<'static>>; N] = [const { None }; N];
        for (slot, dst) in self.slots.into_iter().zip(built.iter_mut()) {
            if let Some(cb) = slot {
                *dst = Some(cb.finish()?);
            }
        }
        let columns = take_projected_columns(&mut built, projection);
        set_batch(out, columns, nrows, batch_seq, batch_sub_seq);
        Ok(())
    }
}

#[inline]
fn md_oom() -> SourceError {
    SourceError::new(
        "markdown",
        SourceErrorKind::OutOfMemory,
        "markdown table builder out of memory",
    )
}

#[inline]
fn md_cancelled() -> SourceError {
    SourceError::new(
        "markdown",
        SourceErrorKind::Cancelled,
        "markdown table scan cancelled",
    )
}

// ---------------------------------------------------------------------------
// Per-view internal plans
// ---------------------------------------------------------------------------

struct SectionMeta {
    section_idx: i64,
    level: i32,
    slug: String,
    parent_slug: Option<String>,
    heading: String,
    heading_path: String,
    byte_start: u64,
    byte_end: u64,
    direct_body_start: u64,
    direct_body_end: u64,
    line_start: i64,
    line_end: i64,
    code_blocks: i32,
    tables: i32,
    pre: i32,
    post: i32,
    task_open: i32,
    task_done: i32,
    link_count: i32,
}

struct SectionsPlan {
    items: Vec<SectionMeta>,
    frontmatter: Option<String>,
    doc_title: String,
    tags_json: String,
    fm_format: Option<&'static str>,
    fm_keys_json: String,
    max_section_bytes: Option<usize>,
    need_body: bool,
    need_direct_body: bool,
}

struct CodePlan {
    has_preamble: bool,
    heading_paths: Vec<String>,
    preamble_slot: Option<(i32, i32)>,
    heading_slots: Vec<(i32, i32)>,
}

struct ParsedTableRow {
    table_idx: i64,
    section_slug: Option<String>,
    section_heading: Option<String>,
    /// Cell text per column (mapped into the unified table column layout; `None` = absent/empty).
    cells: Vec<Option<String>>,
}

struct TablesPlan {
    all_sheets: bool,
    rows: Vec<ParsedTableRow>,
}

struct LinkSliceRange {
    byte_start: u64,
    byte_end: u64,
    line_start: i64,
    section_idx: Option<i64>,
    section_slug: Option<String>,
    pre: i32,
    post: i32,
}

struct LinksPlan {
    slices: Vec<LinkSliceRange>,
    refs: RefLinkMap,
}

struct TasksPlan {
    has_preamble: bool,
    heading_paths: Vec<String>,
}

struct FrontmatterRow {
    format: &'static str,
    title: String,
    tags_json: String,
    keys_json: String,
    json: Option<String>,
    raw: String,
    byte_start: i64,
    byte_end: i64,
    line_end: i64,
}

struct FrontmatterPlan {
    row: Option<FrontmatterRow>,
}

struct ChunksPlan {
    chunks: Vec<MarkdownSectionChunk>,
}

enum ViewPlan {
    Sections(SectionsPlan),
    Tables(TablesPlan),
    Code(CodePlan),
    Links(LinksPlan),
    Tasks(TasksPlan),
    Frontmatter(FrontmatterPlan),
    Chunks(ChunksPlan),
}

// ---------------------------------------------------------------------------
// MorselSource implementation
// ---------------------------------------------------------------------------

/// Streaming lock-free [`MorselSource`] over a Markdown document backed by [`ReadAt`] and
/// [`MarkdownIndex`].
pub struct MarkdownMorselSource {
    ra: Arc<dyn ReadAt>,
    index: Arc<MarkdownIndex>,
    md_opts: MarkdownOptions,
    full_names: Vec<String>,
    full_schema: Vec<LogicalType>,
    projection: Vec<usize>,
    projected_schema: Vec<LogicalType>,
    plan: ViewPlan,
    next_morsel: AtomicUsize,
}

/// Work unit claimed lock-free by a worker scanning [`MarkdownMorselSource`].
pub struct MarkdownMorsel {
    kind: MarkdownMorselKind,
    batch_seq: u64,
    batch_sub_seq: u32,
}

enum MarkdownMorselKind {
    Sections {
        cursor: usize,
        end: usize,
        /// Byte offset inside the currently chunked section (when `max_section_bytes` is set).
        sub_byte_off: usize,
        /// 1-based line offset for the next chunk of the current section.
        sub_line: i64,
        /// Loaded UTF-8 text of the currently chunked section.
        active_buf: Option<String>,
        /// Cached `(plain_text, content_hash)` for the currently chunked section.
        cached_direct: Option<(Option<String>, Option<String>)>,
    },
    Tables {
        cursor: usize,
        end: usize,
    },
    Code {
        cursor: usize,
        end: usize,
    },
    Links {
        slice_idx: usize,
        next_link_idx: i64,
        ref_expand_remaining: usize,
        pending: Vec<ExtractedLink>,
        pending_pos: usize,
    },
    Tasks {
        cursor: usize,
        end: usize,
    },
    Frontmatter {
        emitted: bool,
    },
    Chunks {
        cursor: usize,
        end: usize,
    },
}

struct ExtractedLink {
    link_idx: i64,
    kind: &'static str,
    text: String,
    href: String,
    title: Option<String>,
    section_idx: Option<i64>,
    section_slug: Option<String>,
    line: i64,
    pre: i32,
    post: i32,
}

/// Reusable worker-local scratch state for [`MarkdownMorselSource`].
#[derive(Default)]
pub struct MarkdownWorkerState {
    read_buf: Vec<u8>,
    hex_buf: String,
    plain_scratch: Option<InlineScratch>,
    plain_buf: String,
}

impl MarkdownMorselSource {
    /// Opens a streaming [`MarkdownMorselSource`] from an existing [`MarkdownIndex`] and [`ReadAt`].
    pub fn open(
        ra: Arc<dyn ReadAt>,
        index: Arc<MarkdownIndex>,
        md_opts: MarkdownOptions,
        opts: MarkdownTableOptions,
        projection: Option<Vec<usize>>,
        cancel: &dyn CancelToken,
    ) -> Result<Self, SourceError> {
        if cancel.is_cancelled() {
            return Err(md_cancelled());
        }
        let heading_paths = matches!(
            opts.view,
            MarkdownView::Sections | MarkdownView::Code | MarkdownView::Tasks
        )
        .then(|| build_heading_paths(&index))
        .unwrap_or_default();
        let section_line_ends = matches!(opts.view, MarkdownView::Sections)
            .then(|| index.section_line_ends())
            .unwrap_or_default();
        let (preamble_range, has_preamble) = detect_preamble(ra.as_ref(), &index, cancel)?;
        let intervals = matches!(
            opts.view,
            MarkdownView::Sections | MarkdownView::Code | MarkdownView::Links
        )
        .then(|| build_nested_set_intervals(&index, has_preamble));

        let (full_names, full_schema, plan) = match opts.view {
            MarkdownView::Sections => {
                let intervals = intervals.as_ref().expect("intervals built for Sections");
                let (names, schema) = fixed_cols_schema(SECTIONS_COLS);
                let mut items =
                    Vec::with_capacity(index.headings.len() + usize::from(has_preamble));
                if has_preamble && let Some((ps, pe)) = preamble_range {
                    let line_start = index
                        .frontmatter
                        .as_ref()
                        .map_or(1i64, |fm| i64::from(fm.line_end) + 1);
                    let line_end = index.headings.first().map_or(
                        i64::try_from(index.stats.lines.max(1)).unwrap_or(i64::MAX),
                        |h| i64::from(h.line_start).saturating_sub(1).max(line_start),
                    );
                    let cb_count = i32::try_from(
                        index
                            .code_blocks
                            .iter()
                            .filter(|c| c.section_idx.is_none())
                            .count(),
                    )
                    .unwrap_or(i32::MAX);
                    let tbl_count = i32::try_from(
                        index
                            .tables
                            .iter()
                            .filter(|t| t.section_idx.is_none())
                            .count(),
                    )
                    .unwrap_or(i32::MAX);
                    let (pre, post) = intervals.preamble.map_or((0, 0), |iv| (iv.pre, iv.post));
                    items.push(SectionMeta {
                        section_idx: 0,
                        level: 0,
                        slug: String::new(),
                        parent_slug: None,
                        heading: String::new(),
                        heading_path: String::new(),
                        byte_start: ps,
                        byte_end: pe,
                        direct_body_start: ps,
                        direct_body_end: pe,
                        line_start,
                        line_end,
                        code_blocks: cb_count,
                        tables: tbl_count,
                        pre,
                        post,
                        task_open: i32::try_from(index.preamble_tasks_unchecked)
                            .unwrap_or(i32::MAX),
                        task_done: i32::try_from(index.preamble_tasks_checked).unwrap_or(i32::MAX),
                        link_count: i32::try_from(index.preamble_link_count).unwrap_or(i32::MAX),
                    });
                }
                for (hi, h) in index.headings.iter().enumerate() {
                    let parent_slug = h
                        .parent_idx
                        .and_then(|pi| index.headings.get(pi))
                        .map(|ph| ph.slug.clone());
                    let direct_end = index
                        .headings
                        .get(hi + 1)
                        .map_or(h.section_end, |nh| nh.byte_start.min(h.section_end));
                    let iv = intervals.headings[hi];
                    items.push(SectionMeta {
                        section_idx: (hi + usize::from(has_preamble)) as i64,
                        level: i32::from(h.level),
                        slug: h.slug.clone(),
                        parent_slug,
                        heading: h.title.clone(),
                        heading_path: heading_paths[hi].clone(),
                        byte_start: h.byte_start,
                        byte_end: h.section_end,
                        direct_body_start: h.byte_end.min(direct_end),
                        direct_body_end: direct_end,
                        line_start: i64::from(h.line_start),
                        line_end: i64::try_from(section_line_ends[hi]).unwrap_or(i64::MAX),
                        code_blocks: i32::try_from(h.code_block_count).unwrap_or(i32::MAX),
                        tables: i32::try_from(h.table_count).unwrap_or(i32::MAX),
                        pre: iv.pre,
                        post: iv.post,
                        task_open: i32::try_from(h.task_unchecked_count).unwrap_or(i32::MAX),
                        task_done: i32::try_from(h.task_checked_count).unwrap_or(i32::MAX),
                        link_count: i32::try_from(h.link_count).unwrap_or(i32::MAX),
                    });
                }
                let (frontmatter, doc_title, tags_json, fm_format, fm_keys_json) =
                    load_doc_fm_fields(ra.as_ref(), &index, &md_opts, opts.frontmatter_override)?;
                let max_section_bytes = opts.max_section_bytes.filter(|&b| b > 0);
                (
                    names,
                    schema,
                    ViewPlan::Sections(SectionsPlan {
                        items,
                        frontmatter,
                        doc_title,
                        tags_json,
                        fm_format,
                        fm_keys_json,
                        max_section_bytes,
                        need_body: true, // refined after projection validation below
                        need_direct_body: true, // refined after projection validation below
                    }),
                )
            }
            MarkdownView::Code => {
                let intervals = intervals.as_ref().expect("intervals built for Code");
                let (names, schema) = fixed_cols_schema(CODE_COLS);
                let preamble_slot = intervals.preamble.map(|iv| (iv.direct_pre, iv.direct_post));
                let heading_slots = intervals
                    .headings
                    .iter()
                    .map(|iv| (iv.direct_pre, iv.direct_post))
                    .collect();
                (
                    names,
                    schema,
                    ViewPlan::Code(CodePlan {
                        has_preamble,
                        heading_paths,
                        preamble_slot,
                        heading_slots,
                    }),
                )
            }
            MarkdownView::Tables => {
                build_tables_plan(ra.as_ref(), &index, &md_opts, &opts, has_preamble, cancel)?
            }
            MarkdownView::Links => {
                let intervals = intervals.as_ref().expect("intervals built for Links");
                let (names, schema) = fixed_cols_schema(LINKS_COLS);
                let mut slices =
                    Vec::with_capacity(index.headings.len() + usize::from(has_preamble));
                if has_preamble && let Some((ps, pe)) = preamble_range {
                    let line_start = index
                        .frontmatter
                        .as_ref()
                        .map_or(1i64, |fm| i64::from(fm.line_end) + 1);
                    let (pre, post) = intervals
                        .preamble
                        .map_or((0, 0), |iv| (iv.direct_pre, iv.direct_post));
                    slices.push(LinkSliceRange {
                        byte_start: ps,
                        byte_end: pe,
                        line_start,
                        section_idx: Some(0),
                        section_slug: Some(String::new()),
                        pre,
                        post,
                    });
                }
                for (hi, h) in index.headings.iter().enumerate() {
                    let end = index
                        .headings
                        .get(hi + 1)
                        .map_or(index.stats.bytes, |nh| nh.byte_start);
                    let iv = intervals.headings[hi];
                    slices.push(LinkSliceRange {
                        byte_start: h.byte_start,
                        byte_end: end,
                        line_start: i64::from(h.line_start),
                        section_idx: Some((hi + usize::from(has_preamble)) as i64),
                        section_slug: Some(h.slug.clone()),
                        pre: iv.direct_pre,
                        post: iv.direct_post,
                    });
                }
                let refs = collect_streaming_ref_defs(ra.as_ref(), &index, &md_opts, cancel)?;
                (names, schema, ViewPlan::Links(LinksPlan { slices, refs }))
            }
            MarkdownView::Tasks => {
                let (names, schema) = fixed_cols_schema(TASKS_COLS);
                (
                    names,
                    schema,
                    ViewPlan::Tasks(TasksPlan {
                        has_preamble,
                        heading_paths,
                    }),
                )
            }
            MarkdownView::Frontmatter => {
                let (names, schema) = fixed_cols_schema(FRONTMATTER_COLS);
                let row = if let Some(ref fm) = index.frontmatter {
                    let fm_end = fm.body_end.min(
                        fm.body_start
                            .saturating_add(MAX_FRONTMATTER_COL_BYTES as u64),
                    );
                    let raw_bytes =
                        read_markdown_slice(ra.as_ref(), fm.body_start..fm_end, &md_opts)
                            .map_err(SourceError::from)?;
                    let raw = String::from_utf8_lossy(&raw_bytes).into_owned();
                    let json_ov = opts.frontmatter_override.clone();
                    let (_, title, tags_json, _, keys_json) = load_doc_fm_fields(
                        ra.as_ref(),
                        &index,
                        &md_opts,
                        opts.frontmatter_override,
                    )?;
                    Some(FrontmatterRow {
                        format: fm.lang,
                        title,
                        tags_json,
                        keys_json,
                        json: json_ov,
                        raw,
                        byte_start: i64::try_from(fm.byte_start).unwrap_or(i64::MAX),
                        byte_end: i64::try_from(fm.byte_end).unwrap_or(i64::MAX),
                        line_end: i64::from(fm.line_end),
                    })
                } else {
                    None
                };
                (
                    names,
                    schema,
                    ViewPlan::Frontmatter(FrontmatterPlan { row }),
                )
            }
            MarkdownView::Chunks => {
                let (names, schema) = fixed_cols_schema(CHUNKS_COLS);
                let total_len = ra.len();
                let doc_bytes = read_markdown_slice(ra.as_ref(), 0..total_len, &md_opts)
                    .map_err(SourceError::from)?;
                let max_bytes = opts.max_section_bytes.unwrap_or(DEFAULT_MAX_CHUNK_BYTES);
                let chunks = chunk_markdown_with_index(&doc_bytes, &index, max_bytes);
                (names, schema, ViewPlan::Chunks(ChunksPlan { chunks }))
            }
        };

        let proj = match projection {
            Some(p) => {
                for &ci in &p {
                    if ci >= full_schema.len() {
                        return Err(SourceError::new(
                            "markdown",
                            SourceErrorKind::Corrupt,
                            format!(
                                "markdown projection index {ci} out of bounds (cols={})",
                                full_schema.len()
                            ),
                        ));
                    }
                }
                p
            }
            None => (0..full_schema.len()).collect(),
        };
        let projected_schema: Vec<LogicalType> =
            proj.iter().map(|&ci| full_schema[ci].clone()).collect();

        let mut plan = plan;
        if let ViewPlan::Sections(sp) = &mut plan {
            sp.need_body = proj.contains(&COL_SEC_BODY) || sp.max_section_bytes.is_some();
            sp.need_direct_body =
                proj.contains(&COL_SEC_PLAIN_TEXT) || proj.contains(&COL_SEC_CONTENT_HASH);
        }

        Ok(Self {
            ra,
            index,
            md_opts,
            full_names,
            full_schema,
            projection: proj,
            projected_schema,
            plan,
            next_morsel: AtomicUsize::new(0),
        })
    }

    /// Returns the static `(column_names, logical_schema)` for fixed-schema views
    /// (`Sections`, `Code`, `Links`, `Tasks`, `Frontmatter`, `Chunks`), or `None` for dynamic
    /// [`MarkdownView::Tables`].
    #[must_use]
    pub fn fixed_view_schema(view: MarkdownView) -> Option<(Vec<String>, Vec<LogicalType>)> {
        let spec = match view {
            MarkdownView::Sections => SECTIONS_COLS,
            MarkdownView::Code => CODE_COLS,
            MarkdownView::Links => LINKS_COLS,
            MarkdownView::Tasks => TASKS_COLS,
            MarkdownView::Frontmatter => FRONTMATTER_COLS,
            MarkdownView::Chunks => CHUNKS_COLS,
            MarkdownView::Tables => return None,
        };
        Some(fixed_cols_schema(spec))
    }

    /// Scans `ra` with [`scan_markdown_read_at`] and opens a streaming [`MarkdownMorselSource`].
    pub fn open_read_at(
        ra: Arc<dyn ReadAt>,
        md_opts: &MarkdownOptions,
        opts: MarkdownTableOptions,
        projection: Option<Vec<usize>>,
        cancel: &dyn CancelToken,
    ) -> Result<Self, SourceError> {
        let index = Arc::new(
            scan_markdown_read_at(ra.as_ref(), md_opts, cancel).map_err(SourceError::from)?,
        );
        Self::open(ra, index, *md_opts, opts, projection, cancel)
    }

    /// Full (unprojected) column names for the active view.
    #[inline]
    #[must_use]
    pub fn column_names(&self) -> &[String] {
        &self.full_names
    }

    /// Full (unprojected) column logical types for the active view.
    #[inline]
    #[must_use]
    pub fn full_schema(&self) -> &[LogicalType] {
        &self.full_schema
    }

    /// Projected column names matching [`MorselSource::schema`].
    #[must_use]
    pub fn projected_column_names(&self) -> Vec<String> {
        self.projection
            .iter()
            .map(|&ci| self.full_names[ci].clone())
            .collect()
    }

    /// Underlying [`MarkdownIndex`].
    #[inline]
    #[must_use]
    pub fn index(&self) -> &Arc<MarkdownIndex> {
        &self.index
    }

    /// Exact or estimated row count when known without scanning slice bodies.
    #[must_use]
    pub fn row_count_hint(&self) -> Option<usize> {
        match &self.plan {
            ViewPlan::Sections(sp) if sp.max_section_bytes.is_none() => Some(sp.items.len()),
            ViewPlan::Sections(_) => None,
            ViewPlan::Tables(tp) => Some(tp.rows.len()),
            ViewPlan::Code(_) => Some(self.index.code_blocks.len()),
            ViewPlan::Links(_) => usize::try_from(
                self.index
                    .stats
                    .links
                    .saturating_add(self.index.stats.images),
            )
            .ok(),
            ViewPlan::Tasks(_) => Some(self.index.tasks.len()),
            ViewPlan::Frontmatter(fp) => Some(usize::from(fp.row.is_some())),
            ViewPlan::Chunks(cp) => Some(cp.chunks.len()),
        }
    }

    fn total_morsels(&self) -> usize {
        match &self.plan {
            ViewPlan::Sections(sp) => sp.items.len().div_ceil(BATCH_SIZE),
            ViewPlan::Tables(tp) => tp.rows.len().div_ceil(BATCH_SIZE),
            ViewPlan::Code(_) => self.index.code_blocks.len().div_ceil(BATCH_SIZE),
            ViewPlan::Links(lp) => usize::from(!lp.slices.is_empty()),
            ViewPlan::Tasks(_) => self.index.tasks.len().div_ceil(BATCH_SIZE),
            ViewPlan::Frontmatter(fp) => usize::from(fp.row.is_some()),
            ViewPlan::Chunks(cp) => cp.chunks.len().div_ceil(BATCH_SIZE),
        }
    }
}

impl MorselSource<'static> for MarkdownMorselSource {
    type Morsel = MarkdownMorsel;
    type WorkerState = MarkdownWorkerState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.projected_schema
    }

    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.total_morsels().clamp(1, 16)
    }

    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_morsel.fetch_add(1, Ordering::Relaxed);
        let total = self.total_morsels();
        if idx >= total {
            return None;
        }
        let kind = match &self.plan {
            ViewPlan::Sections(sp) => {
                let start = idx * BATCH_SIZE;
                let end = (start + BATCH_SIZE).min(sp.items.len());
                MarkdownMorselKind::Sections {
                    cursor: start,
                    end,
                    sub_byte_off: 0,
                    sub_line: 0,
                    active_buf: None,
                    cached_direct: None,
                }
            }
            ViewPlan::Tables(tp) => {
                let start = idx * BATCH_SIZE;
                let end = (start + BATCH_SIZE).min(tp.rows.len());
                MarkdownMorselKind::Tables { cursor: start, end }
            }
            ViewPlan::Code(_) => {
                let start = idx * BATCH_SIZE;
                let end = (start + BATCH_SIZE).min(self.index.code_blocks.len());
                MarkdownMorselKind::Code { cursor: start, end }
            }
            ViewPlan::Links(_) => {
                let doc_bytes = usize::try_from(self.ra.len()).unwrap_or(usize::MAX);
                let ref_budget = doc_bytes
                    .saturating_mul(10)
                    .max(64 * 1024)
                    .min(self.md_opts.max_bytes);
                MarkdownMorselKind::Links {
                    slice_idx: 0,
                    next_link_idx: 0,
                    ref_expand_remaining: ref_budget,
                    pending: Vec::new(),
                    pending_pos: 0,
                }
            }
            ViewPlan::Tasks(_) => {
                let start = idx * BATCH_SIZE;
                let end = (start + BATCH_SIZE).min(self.index.tasks.len());
                MarkdownMorselKind::Tasks { cursor: start, end }
            }
            ViewPlan::Frontmatter(_) => MarkdownMorselKind::Frontmatter { emitted: false },
            ViewPlan::Chunks(cp) => {
                let start = idx * BATCH_SIZE;
                let end = (start + BATCH_SIZE).min(cp.chunks.len());
                MarkdownMorselKind::Chunks { cursor: start, end }
            }
        };
        Some(MarkdownMorsel {
            kind,
            batch_seq: idx as u64,
            batch_sub_seq: 0,
        })
    }

    fn new_worker_state(&self) -> Self::WorkerState {
        MarkdownWorkerState::default()
    }

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(md_cancelled());
        }
        match (&self.plan, &mut morsel.kind) {
            (
                ViewPlan::Sections(sp),
                MarkdownMorselKind::Sections {
                    cursor,
                    end,
                    sub_byte_off,
                    sub_line,
                    active_buf,
                    cached_direct,
                },
            ) => {
                if *cursor >= *end {
                    return Ok(false);
                }
                let batch_sub_seq = morsel.batch_sub_seq;
                morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                let nrows = self.fill_sections_batch(
                    sp,
                    cursor,
                    *end,
                    sub_byte_off,
                    sub_line,
                    active_buf,
                    cached_direct,
                    state,
                    out,
                    morsel.batch_seq,
                    batch_sub_seq,
                    cancel,
                )?;
                Ok(nrows > 0)
            }
            (ViewPlan::Tables(tp), MarkdownMorselKind::Tables { cursor, end }) => {
                if *cursor >= *end {
                    return Ok(false);
                }
                let row_end = (*cursor + BATCH_SIZE).min(*end);
                let nrows = self.fill_tables_batch(
                    tp,
                    *cursor,
                    row_end,
                    out,
                    morsel.batch_seq,
                    morsel.batch_sub_seq,
                )?;
                *cursor = row_end;
                morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                Ok(nrows > 0)
            }
            (ViewPlan::Code(cp), MarkdownMorselKind::Code { cursor, end }) => {
                if *cursor >= *end {
                    return Ok(false);
                }
                let row_end = (*cursor + BATCH_SIZE).min(*end);
                let nrows = self.fill_code_batch(
                    cp,
                    *cursor,
                    row_end,
                    state,
                    out,
                    morsel.batch_seq,
                    morsel.batch_sub_seq,
                    cancel,
                )?;
                *cursor = row_end;
                morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                Ok(nrows > 0)
            }
            (
                ViewPlan::Links(lp),
                MarkdownMorselKind::Links {
                    slice_idx,
                    next_link_idx,
                    ref_expand_remaining,
                    pending,
                    pending_pos,
                },
            ) => {
                let batch_sub_seq = morsel.batch_sub_seq;
                let nrows = self.fill_links_batch(
                    lp,
                    slice_idx,
                    next_link_idx,
                    ref_expand_remaining,
                    pending,
                    pending_pos,
                    out,
                    morsel.batch_seq,
                    batch_sub_seq,
                    cancel,
                )?;
                if nrows > 0 {
                    morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                    Ok(true)
                } else {
                    Ok(false)
                }
            }
            (ViewPlan::Tasks(tp), MarkdownMorselKind::Tasks { cursor, end }) => {
                if *cursor >= *end {
                    return Ok(false);
                }
                let row_end = (*cursor + BATCH_SIZE).min(*end);
                let nrows = self.fill_tasks_batch(
                    tp,
                    *cursor,
                    row_end,
                    out,
                    morsel.batch_seq,
                    morsel.batch_sub_seq,
                    cancel,
                )?;
                *cursor = row_end;
                morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                Ok(nrows > 0)
            }
            (ViewPlan::Frontmatter(fp), MarkdownMorselKind::Frontmatter { emitted }) => {
                if *emitted {
                    return Ok(false);
                }
                *emitted = true;
                let Some(ref row) = fp.row else {
                    return Ok(false);
                };
                self.fill_frontmatter_batch(row, out, morsel.batch_seq, morsel.batch_sub_seq)?;
                Ok(true)
            }
            (ViewPlan::Chunks(cp), MarkdownMorselKind::Chunks { cursor, end }) => {
                if *cursor >= *end {
                    return Ok(false);
                }
                let row_end = (*cursor + BATCH_SIZE).min(*end);
                let nrows = self.fill_chunks_batch(
                    cp,
                    *cursor,
                    row_end,
                    out,
                    morsel.batch_seq,
                    morsel.batch_sub_seq,
                )?;
                *cursor = row_end;
                morsel.batch_sub_seq = morsel.batch_sub_seq.saturating_add(1);
                Ok(nrows > 0)
            }
            _ => unreachable!(),
        }
    }
}

impl MarkdownMorselSource {
    #[allow(clippy::too_many_arguments)]
    fn fill_sections_batch(
        &self,
        sp: &SectionsPlan,
        cursor: &mut usize,
        end: usize,
        sub_byte_off: &mut usize,
        sub_line: &mut i64,
        active_buf: &mut Option<String>,
        cached_direct: &mut Option<(Option<String>, Option<String>)>,
        state: &mut MarkdownWorkerState,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let mut cols = ProjectedCols::<25>::new(SECTIONS_COLS, 0, &self.projection, 64)?;

        let mut nrows = 0usize;
        while *cursor < end && nrows < BATCH_SIZE {
            if (nrows & 63) == 0 && cancel.is_cancelled() {
                return Err(md_cancelled());
            }
            let item = &sp.items[*cursor];
            let (row_body, row_bstart, row_bend, row_lstart, row_lend, advance_item) =
                if let Some(cap) = sp.max_section_bytes {
                    if active_buf.is_none() {
                        let raw = read_range_into(
                            self.ra.as_ref(),
                            item.byte_start,
                            item.byte_end,
                            &mut state.read_buf,
                        )?;
                        let text = String::from_utf8_lossy(raw).into_owned();
                        *sub_byte_off = 0;
                        *sub_line = item.line_start;
                        *active_buf = Some(text);
                    }
                    let full = active_buf.as_deref().unwrap_or("");
                    let rem = &full[*sub_byte_off..];
                    if rem.len() <= cap {
                        let bs = item.byte_start.saturating_add(*sub_byte_off as u64) as i64;
                        let be = item.byte_end as i64;
                        let ls = *sub_line;
                        let le = item.line_end;
                        let chunk = String::from(rem);
                        *active_buf = None;
                        *sub_byte_off = 0;
                        (Some(chunk), bs, be, ls, le, true)
                    } else {
                        let split = find_section_split(rem, cap);
                        let piece = &rem[..split];
                        let nl = count_line_breaks(piece);
                        let bs = item.byte_start.saturating_add(*sub_byte_off as u64) as i64;
                        let be = bs.saturating_add(split as i64);
                        let ls = *sub_line;
                        let ends_with_break = piece.ends_with('\n') || piece.ends_with('\r');
                        let le = if ends_with_break && nl > 0 {
                            ls.saturating_add(nl - 1)
                        } else {
                            ls.saturating_add(nl)
                        };
                        let chunk = String::from(piece);
                        *sub_byte_off += split;
                        *sub_line = ls.saturating_add(nl);
                        let done = *sub_byte_off >= full.len();
                        if done {
                            *active_buf = None;
                            *sub_byte_off = 0;
                        }
                        (Some(chunk), bs, be, ls, le, done)
                    }
                } else {
                    let body = if sp.need_body {
                        let raw = read_range_into(
                            self.ra.as_ref(),
                            item.byte_start,
                            item.byte_end,
                            &mut state.read_buf,
                        )?;
                        Some(core::str::from_utf8(raw).map_or_else(
                            |_| String::from_utf8_lossy(raw).into_owned(),
                            String::from,
                        ))
                    } else {
                        None
                    };
                    (
                        body,
                        item.byte_start as i64,
                        item.byte_end as i64,
                        item.line_start,
                        item.line_end,
                        true,
                    )
                };

            cols.i64(COL_SEC_IDX, item.section_idx);
            cols.i32(COL_SEC_LEVEL, item.level);
            cols.str(COL_SEC_SLUG, &item.slug)?;
            cols.str(COL_SEC_HEADING, &item.heading)?;
            cols.str(COL_SEC_PATH, &item.heading_path)?;
            cols.str(COL_SEC_BODY, row_body.as_deref().unwrap_or(""))?;
            cols.opt_str(COL_SEC_FRONTMATTER, sp.frontmatter.as_deref())?;
            cols.i64(COL_SEC_BYTE_START, row_bstart);
            cols.i64(COL_SEC_BYTE_END, row_bend);
            cols.i64(COL_SEC_LINE_START, row_lstart);
            cols.i64(COL_SEC_LINE_END, row_lend);
            cols.i32(COL_SEC_CODE_BLOCKS, item.code_blocks);
            cols.i32(COL_SEC_TABLES, item.tables);
            cols.opt_str(COL_SEC_PARENT_SLUG, item.parent_slug.as_deref())?;
            cols.i32(COL_SEC_PRE, item.pre);
            cols.i32(COL_SEC_POST, item.post);
            if sp.need_direct_body {
                if let Some((p_opt, h_opt)) = cached_direct.as_ref() {
                    cols.str(COL_SEC_PLAIN_TEXT, p_opt.as_deref().unwrap_or(""))?;
                    cols.str(COL_SEC_CONTENT_HASH, h_opt.as_deref().unwrap_or(""))?;
                } else {
                    let slice_cand = active_buf
                        .as_deref()
                        .map(|full| (full, item.byte_start, item.byte_end))
                        .or_else(|| {
                            row_body
                                .as_deref()
                                .map(|rb| (rb, row_bstart as u64, row_bend as u64))
                        });
                    let borrowed_direct = slice_cand.and_then(|(src, s_start, s_end)| {
                        if item.direct_body_start >= s_start
                            && item.direct_body_end <= s_end
                            && (src.len() as u64) == (s_end - s_start)
                        {
                            let rel_s = (item.direct_body_start - s_start) as usize;
                            let rel_e = (item.direct_body_end - s_start) as usize;
                            if rel_e <= src.len()
                                && src.is_char_boundary(rel_s)
                                && src.is_char_boundary(rel_e)
                            {
                                return Some(&src[rel_s..rel_e]);
                            }
                        }
                        None
                    });
                    let direct_str: Cow<'_, str> = match borrowed_direct {
                        Some(slice) => Cow::Borrowed(slice),
                        None => {
                            let raw_direct = read_range_into(
                                self.ra.as_ref(),
                                item.direct_body_start,
                                item.direct_body_end,
                                &mut state.read_buf,
                            )?;
                            core::str::from_utf8(raw_direct)
                                .map_or_else(|_| String::from_utf8_lossy(raw_direct), Cow::Borrowed)
                        }
                    };
                    if cols.has(COL_SEC_PLAIN_TEXT) {
                        state.plain_buf.clear();
                        let sc = state.plain_scratch.get_or_insert_with(InlineScratch::new);
                        extract_plain_text(sc, &direct_str, None, None, &mut state.plain_buf);
                        cols.str(COL_SEC_PLAIN_TEXT, state.plain_buf.trim())?;
                    }
                    if cols.has(COL_SEC_CONTENT_HASH) {
                        let norm = normalize_direct_body(&direct_str);
                        write_sha256_hex(norm.as_bytes(), &mut state.hex_buf);
                        cols.str(COL_SEC_CONTENT_HASH, &state.hex_buf)?;
                    }
                    if !advance_item {
                        let plain_val = cols
                            .has(COL_SEC_PLAIN_TEXT)
                            .then(|| String::from(state.plain_buf.trim()));
                        let hash_val = cols
                            .has(COL_SEC_CONTENT_HASH)
                            .then(|| state.hex_buf.clone());
                        *cached_direct = Some((plain_val, hash_val));
                    }
                }
            }
            cols.str(COL_SEC_DOC_TITLE, &sp.doc_title)?;
            cols.str(COL_SEC_TAGS, &sp.tags_json)?;
            cols.opt_str(COL_SEC_FM_FORMAT, sp.fm_format)?;
            cols.str(COL_SEC_FM_KEYS, &sp.fm_keys_json)?;
            cols.i32(COL_SEC_TASK_OPEN, item.task_open);
            cols.i32(COL_SEC_TASK_DONE, item.task_done);
            cols.i32(COL_SEC_LINK_COUNT, item.link_count);
            nrows += 1;
            if advance_item {
                *cached_direct = None;
                *cursor += 1;
            }
        }

        if nrows == 0 {
            return Ok(0);
        }

        cols.finish_into(&self.projection, out, nrows, batch_seq, batch_sub_seq)?;
        Ok(nrows)
    }

    #[allow(clippy::too_many_arguments)]
    fn fill_code_batch(
        &self,
        cp: &CodePlan,
        start: usize,
        end: usize,
        state: &mut MarkdownWorkerState,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let nrows = end.saturating_sub(start);
        if nrows == 0 {
            return Ok(0);
        }
        let mut cols = ProjectedCols::<14>::new(
            CODE_COLS,
            1 << COL_CODE_SECTION_IDX,
            &self.projection,
            nrows,
        )?;
        let need_code_body = cols.has(COL_CODE_BODY) || cols.has(COL_CODE_HASH);

        for i in start..end {
            if ((i - start) & 63) == 0 && cancel.is_cancelled() {
                return Err(md_cancelled());
            }
            let cb = &self.index.code_blocks[i];
            cols.i64(COL_CODE_IDX, i as i64);
            cols.str(COL_CODE_LANG, &cb.lang)?;
            cols.str(COL_CODE_INFO, &cb.info)?;
            if need_code_body {
                let raw = read_range_into(
                    self.ra.as_ref(),
                    cb.body_start,
                    cb.body_end,
                    &mut state.read_buf,
                )?;
                let raw_cow = match core::str::from_utf8(raw) {
                    Ok(s) => Cow::Borrowed(s),
                    Err(_) => String::from_utf8_lossy(raw),
                };
                let ops = self.index.code_prefix_ops(cb);
                let needs_trailing_nl = !raw_cow.is_empty() && !raw_cow.ends_with('\n');
                let body = if !ops.is_empty()
                    || cb.strip_cols > 0
                    || cb.first_line_lead_spaces > 0
                    || memchr::memchr(b'\r', raw_cow.as_bytes()).is_some()
                {
                    Cow::Owned(strip_code_block_body(
                        &raw_cow,
                        ops,
                        usize::from(cb.strip_cols),
                        cb.first_line_stripped,
                        cb.first_line_lead_spaces,
                    ))
                } else if needs_trailing_nl {
                    let mut owned = String::with_capacity(raw_cow.len() + 1);
                    owned.push_str(&raw_cow);
                    owned.push('\n');
                    Cow::Owned(owned)
                } else {
                    raw_cow
                };
                let sanitized = sanitize_nul_cow(body);
                cols.str(COL_CODE_BODY, &sanitized)?;
                if cols.has(COL_CODE_HASH) {
                    write_sha256_hex(sanitized.as_bytes(), &mut state.hex_buf);
                    cols.str(COL_CODE_HASH, &state.hex_buf)?;
                }
            }
            let sec_meta = match cb.section_idx {
                Some(si) => self.index.headings.get(si).map(|h| {
                    (
                        (si + usize::from(cp.has_preamble)) as i64,
                        h.slug.as_str(),
                        cp.heading_paths[si].as_str(),
                    )
                }),
                None if cp.has_preamble => Some((0, "", "")),
                None => None,
            };
            cols.opt_i64(COL_CODE_SECTION_IDX, sec_meta.map(|(idx, _, _)| idx));
            cols.opt_str(COL_CODE_SECTION_SLUG, sec_meta.map(|(_, s, _)| s))?;
            cols.opt_str(COL_CODE_PATH, sec_meta.map(|(_, _, p)| p))?;
            cols.i64(COL_CODE_BYTE_START, cb.byte_start as i64);
            cols.i64(COL_CODE_BYTE_END, cb.byte_end as i64);
            cols.i64(COL_CODE_LINE_START, i64::from(cb.line_start));
            cols.i64(COL_CODE_LINE_END, i64::from(cb.line_end));
            let (pre, post) = match cb.section_idx {
                Some(si) => cp.heading_slots.get(si).copied().unwrap_or((0, 0)),
                None => cp.preamble_slot.unwrap_or((0, 0)),
            };
            cols.i32(COL_CODE_PRE, pre);
            cols.i32(COL_CODE_POST, post);
        }

        cols.finish_into(&self.projection, out, nrows, batch_seq, batch_sub_seq)?;
        Ok(nrows)
    }

    fn fill_tables_batch(
        &self,
        tp: &TablesPlan,
        start: usize,
        end: usize,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
    ) -> Result<usize, SourceError> {
        let nrows = end.saturating_sub(start);
        if nrows == 0 {
            return Ok(0);
        }
        let rows = &tp.rows[start..end];
        let data_offset = if tp.all_sheets {
            ALL_SHEETS_PROVENANCE_COLS.len()
        } else {
            0
        };
        let mut columns = Vec::with_capacity(self.projection.len());

        for &ci in &self.projection {
            if tp.all_sheets && ci == 0 {
                let vals: Vec<i64> = rows.iter().map(|r| r.table_idx).collect();
                columns.push(ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vals),
                ));
                continue;
            }
            if tp.all_sheets && matches!(ci, 1 | 2) {
                let mut b = BytesColBuilder::new(nrows, PackGrowth::DEFAULT_FIXED_1M, None)
                    .map_err(|_| md_oom())?;
                for r in rows {
                    let s = if ci == 1 {
                        r.section_slug.as_deref()
                    } else {
                        r.section_heading.as_deref()
                    };
                    match s {
                        Some(v) => b.push_bytes(v.as_bytes()).map_err(|_| md_oom())?,
                        None => b.push_null(),
                    }
                }
                columns.push(b.finish(LogicalType::Utf8).map_err(|_| md_oom())?);
                continue;
            }
            let data_ci = ci - data_offset;
            let ty = &self.full_schema[ci];
            let cv = build_table_data_column(rows, data_ci, ty)?;
            columns.push(cv);
        }

        set_batch(out, columns, nrows, batch_seq, batch_sub_seq);
        Ok(nrows)
    }

    #[allow(clippy::too_many_arguments)]
    fn fill_tasks_batch(
        &self,
        tp: &TasksPlan,
        start: usize,
        end: usize,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let nrows = end.saturating_sub(start);
        if nrows == 0 {
            return Ok(0);
        }
        let tasks = &self.index.tasks[start..end];
        let need_text = self.projection.contains(&2);
        let mut texts: Vec<String> = Vec::new();
        if need_text {
            texts.reserve(nrows);
            let mut scratch = InlineScratch::new();
            for t in tasks {
                if cancel.is_cancelled() {
                    return Err(md_cancelled());
                }
                let raw =
                    read_markdown_slice(self.ra.as_ref(), t.byte_start..t.byte_end, &self.md_opts)
                        .map_err(SourceError::from)?;
                let line = core::str::from_utf8(&raw).unwrap_or("");
                let stripped = strip_task_line_prefix(line);
                let mut plain = String::with_capacity(stripped.len());
                extract_plain_text(&mut scratch, stripped, None, None, &mut plain);
                texts.push(plain);
            }
        }
        let mut columns = Vec::with_capacity(self.projection.len());
        for &ci in &self.projection {
            let cv = match ci {
                0 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((start..end).map(|i| i as i64).collect()),
                ),
                1 => ColumnVector::new(
                    LogicalType::Bool,
                    ColumnData::FlatBool(tasks.iter().map(|t| u8::from(t.checked)).collect()),
                ),
                2 => {
                    let mut b = BytesColBuilder::new(nrows, PackGrowth::DEFAULT_FIXED_1M, None)
                        .map_err(|_| md_oom())?;
                    for s in &texts {
                        b.push_bytes(s.as_bytes()).map_err(|_| md_oom())?;
                    }
                    b.finish(LogicalType::Utf8).map_err(|_| md_oom())?
                }
                3 => {
                    let mut b = PrimColBuilder::<i64>::new(nrows, None).map_err(|_| md_oom())?;
                    for t in tasks {
                        match t.section_idx {
                            Some(si) => b.push(si as i64 + i64::from(tp.has_preamble)),
                            None if tp.has_preamble => b.push(0),
                            None => b.push_null(),
                        }
                    }
                    b.finish(LogicalType::Int64, ColumnData::FlatI64)
                }
                4 => {
                    let mut b = BytesColBuilder::new(nrows, PackGrowth::DEFAULT_FIXED_1M, None)
                        .map_err(|_| md_oom())?;
                    for t in tasks {
                        match t.section_idx.and_then(|si| self.index.headings.get(si)) {
                            Some(h) => b.push_bytes(h.slug.as_bytes()).map_err(|_| md_oom())?,
                            None if tp.has_preamble => b.push_bytes(b"").map_err(|_| md_oom())?,
                            None => b.push_null(),
                        }
                    }
                    b.finish(LogicalType::Utf8).map_err(|_| md_oom())?
                }
                5 => {
                    let mut b = BytesColBuilder::new(nrows, PackGrowth::DEFAULT_FIXED_1M, None)
                        .map_err(|_| md_oom())?;
                    for t in tasks {
                        match t.section_idx.and_then(|si| tp.heading_paths.get(si)) {
                            Some(hp) => b.push_bytes(hp.as_bytes()).map_err(|_| md_oom())?,
                            None if tp.has_preamble => b.push_bytes(b"").map_err(|_| md_oom())?,
                            None => b.push_null(),
                        }
                    }
                    b.finish(LogicalType::Utf8).map_err(|_| md_oom())?
                }
                6 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(tasks.iter().map(|t| i64::from(t.line)).collect()),
                ),
                7 => ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(tasks.iter().map(|t| i32::from(t.depth)).collect()),
                ),
                _ => unreachable!(),
            };
            columns.push(cv);
        }
        set_batch(out, columns, nrows, batch_seq, batch_sub_seq);
        Ok(nrows)
    }

    fn fill_frontmatter_batch(
        &self,
        row: &FrontmatterRow,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
    ) -> Result<(), SourceError> {
        let mut columns = Vec::with_capacity(self.projection.len());
        let push_str = |s: Option<&str>| -> Result<ColumnVector<'static>, SourceError> {
            let mut b = BytesColBuilder::new(1, PackGrowth::DEFAULT_FIXED_1M, None)
                .map_err(|_| md_oom())?;
            match s {
                Some(v) => b.push_bytes(v.as_bytes()).map_err(|_| md_oom())?,
                None => b.push_null(),
            }
            b.finish(LogicalType::Utf8).map_err(|_| md_oom())
        };
        for &ci in &self.projection {
            let cv = match ci {
                0 => push_str(Some(row.format))?,
                1 => push_str(Some(&row.title))?,
                2 => push_str(Some(&row.tags_json))?,
                3 => push_str(Some(&row.keys_json))?,
                4 => push_str(row.json.as_deref())?,
                5 => push_str(Some(&row.raw))?,
                6 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![row.byte_start]),
                ),
                7 => ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![row.byte_end])),
                8 => ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![row.line_end])),
                _ => unreachable!(),
            };
            columns.push(cv);
        }
        set_batch(out, columns, 1, batch_seq, batch_sub_seq);
        Ok(())
    }

    fn fill_chunks_batch(
        &self,
        cp: &ChunksPlan,
        start: usize,
        end: usize,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
    ) -> Result<usize, SourceError> {
        let nrows = end.saturating_sub(start);
        if nrows == 0 {
            return Ok(0);
        }
        let chunks = &cp.chunks[start..end];
        let mut columns = Vec::with_capacity(self.projection.len());
        let push_strs =
            |f: fn(&MarkdownSectionChunk) -> &str| -> Result<ColumnVector<'static>, SourceError> {
                let mut b = BytesColBuilder::new(nrows, PackGrowth::DEFAULT_FIXED_1M, None)
                    .map_err(|_| md_oom())?;
                for c in chunks {
                    b.push_bytes(f(c).as_bytes()).map_err(|_| md_oom())?;
                }
                b.finish(LogicalType::Utf8).map_err(|_| md_oom())
            };
        for &ci in &self.projection {
            let cv = match ci {
                0 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((start..end).map(|i| i as i64).collect()),
                ),
                1 => push_strs(|c| c.slug.as_str())?,
                2 => ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(chunks.iter().map(|c| i32::from(c.level)).collect()),
                ),
                3 => ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(chunks.iter().map(|c| c.chunk_index as i32).collect()),
                ),
                4 => ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(chunks.iter().map(|c| c.chunk_count as i32).collect()),
                ),
                5 => push_strs(|c| c.fields[FIELD_DOC_TITLE].as_str())?,
                6 => push_strs(|c| c.fields[FIELD_FRONTMATTER_TAGS].as_str())?,
                7 => push_strs(|c| c.fields[FIELD_SECTION_HEADING].as_str())?,
                8 => push_strs(|c| c.fields[FIELD_HEADING_BREADCRUMB].as_str())?,
                9 => push_strs(|c| c.fields[FIELD_FRONTMATTER_META].as_str())?,
                10 => push_strs(|c| c.fields[FIELD_CODE_IDENTIFIERS].as_str())?,
                11 => push_strs(|c| c.fields[FIELD_TABLE_HEADERS_CELLS].as_str())?,
                12 => push_strs(|c| c.fields[FIELD_LINK_ANCHORS].as_str())?,
                13 => push_strs(|c| c.fields[FIELD_PROSE_BODY].as_str())?,
                14 => push_strs(|c| c.content.as_str())?,
                15 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(chunks.iter().map(|c| c.chunk_byte_start as i64).collect()),
                ),
                16 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(chunks.iter().map(|c| c.chunk_byte_end as i64).collect()),
                ),
                17 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(
                        chunks
                            .iter()
                            .map(|c| i64::from(c.chunk_line_start))
                            .collect(),
                    ),
                ),
                18 => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(
                        chunks.iter().map(|c| i64::from(c.chunk_line_end)).collect(),
                    ),
                ),
                _ => unreachable!(),
            };
            columns.push(cv);
        }
        set_batch(out, columns, nrows, batch_seq, batch_sub_seq);
        Ok(nrows)
    }

    #[allow(clippy::too_many_arguments)]
    fn fill_links_batch(
        &self,
        lp: &LinksPlan,
        slice_idx: &mut usize,
        next_link_idx: &mut i64,
        ref_expand_remaining: &mut usize,
        pending: &mut Vec<ExtractedLink>,
        pending_pos: &mut usize,
        out: &mut VectorBatch<'static>,
        batch_seq: u64,
        batch_sub_seq: u32,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        // Compact consumed prefix and fill up to `BATCH_SIZE` rows across sections to avoid tiny
        // per-section batches while keeping memory bounded to O(BATCH_SIZE + active_section).
        if *pending_pos >= pending.len() {
            pending.clear();
            *pending_pos = 0;
        } else if *pending_pos > 0 && pending.len() - *pending_pos < BATCH_SIZE {
            pending.drain(..*pending_pos);
            *pending_pos = 0;
        }
        while pending.len().saturating_sub(*pending_pos) < BATCH_SIZE
            && *slice_idx < lp.slices.len()
        {
            if cancel.is_cancelled() {
                return Err(md_cancelled());
            }
            let sl = &lp.slices[*slice_idx];
            *slice_idx += 1;
            extract_links_in_slice(
                self.ra.as_ref(),
                sl,
                &lp.refs,
                &self.md_opts,
                next_link_idx,
                ref_expand_remaining,
                pending,
                cancel,
            )?;
        }

        let avail = pending.len().saturating_sub(*pending_pos);
        if avail == 0 {
            return Ok(0);
        }
        let take = avail.min(BATCH_SIZE);
        let chunk = &pending[*pending_pos..*pending_pos + take];
        *pending_pos += take;

        let mut cols = ProjectedCols::<10>::new(
            LINKS_COLS,
            1 << COL_LINK_SECTION_IDX,
            &self.projection,
            take,
        )?;

        for l in chunk {
            cols.i64(COL_LINK_IDX, l.link_idx);
            cols.str(COL_LINK_KIND, l.kind)?;
            cols.str(COL_LINK_TEXT, &l.text)?;
            cols.str(COL_LINK_HREF, &l.href)?;
            cols.opt_str(COL_LINK_TITLE, l.title.as_deref())?;
            cols.opt_i64(COL_LINK_SECTION_IDX, l.section_idx);
            cols.opt_str(COL_LINK_SECTION_SLUG, l.section_slug.as_deref())?;
            cols.i64(COL_LINK_LINE, l.line);
            cols.i32(COL_LINK_PRE, l.pre);
            cols.i32(COL_LINK_POST, l.post);
        }

        cols.finish_into(&self.projection, out, take, batch_seq, batch_sub_seq)?;
        Ok(take)
    }
}

fn take_projected_columns(
    built: &mut [Option<ColumnVector<'static>>],
    projection: &[usize],
) -> Vec<ColumnVector<'static>> {
    let mut columns = Vec::with_capacity(projection.len());
    for (pos, &ci) in projection.iter().enumerate() {
        let last_use = !projection[pos + 1..].contains(&ci);
        let cv = if last_use {
            built[ci].take().expect("projected column was built")
        } else {
            built[ci]
                .as_ref()
                .expect("projected column was built")
                .clone()
        };
        columns.push(cv);
    }
    columns
}

/// Reads a Markdown [`ReadAt`] source into columnar [`OwnedBatch`]es using [`MarkdownMorselSource`].
pub fn read_markdown_table_batches(
    ra: Arc<dyn ReadAt>,
    md_opts: &MarkdownOptions,
    opts: &MarkdownTableOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<MarkdownTableResult, SourceError> {
    let index =
        Arc::new(scan_markdown_read_at(ra.as_ref(), md_opts, cancel).map_err(SourceError::from)?);
    read_markdown_table_batches_with_index(ra, index, md_opts, opts, exec, cancel)
}

/// Reads a Markdown [`ReadAt`] source into columnar [`OwnedBatch`]es reusing a pre-scanned
/// [`MarkdownIndex`].
pub fn read_markdown_table_batches_with_index(
    ra: Arc<dyn ReadAt>,
    index: Arc<MarkdownIndex>,
    md_opts: &MarkdownOptions,
    opts: &MarkdownTableOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<MarkdownTableResult, SourceError> {
    let src = MarkdownMorselSource::open(ra, index, *md_opts, opts.clone(), None, cancel)?;
    let names = src.column_names().to_vec();
    let schema = src.full_schema().to_vec();
    let total_morsels = src.total_morsels();
    if total_morsels == 0 {
        return Ok(MarkdownTableResult {
            names,
            schema,
            batches: Vec::new(),
        });
    }
    let batches = drain_morsel_source(&src, exec, cancel)?;
    Ok(MarkdownTableResult {
        names,
        schema,
        batches,
    })
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn set_batch(
    out: &mut VectorBatch<'static>,
    columns: Vec<ColumnVector<'static>>,
    nrows: usize,
    batch_seq: u64,
    batch_sub_seq: u32,
) {
    out.columns = columns;
    out.sel = None;
    out.raw_len = nrows;
    out.batch_seq = batch_seq;
    out.batch_sub_seq = batch_sub_seq;
    out.outlier_mask = None;
    out.outlier_rows = None;
}

fn fixed_cols_schema(spec: &[(&str, LogicalType)]) -> (Vec<String>, Vec<LogicalType>) {
    let mut names = Vec::with_capacity(spec.len());
    let mut types = Vec::with_capacity(spec.len());
    for (n, t) in spec {
        names.push(String::from(*n));
        types.push(t.clone());
    }
    (names, types)
}

fn build_heading_paths(index: &MarkdownIndex) -> Vec<String> {
    let mut paths: Vec<String> = Vec::with_capacity(index.headings.len());
    for h in &index.headings {
        if let Some(pidx) = h.parent_idx
            && let Some(parent_path) = paths.get(pidx)
        {
            let mut full = String::with_capacity(parent_path.len() + 3 + h.title.len());
            full.push_str(parent_path);
            full.push_str(" > ");
            full.push_str(&h.title);
            paths.push(full);
        } else {
            paths.push(h.title.clone());
        }
    }
    paths
}

#[derive(Clone, Copy)]
struct NestedInterval {
    pre: i32,
    direct_pre: i32,
    direct_post: i32,
    post: i32,
}

struct NestedSetIntervals {
    preamble: Option<NestedInterval>,
    headings: Vec<NestedInterval>,
}

/// Assigns per-document DFS Nested-Set `(pre, post)` intervals with a reserved inner leaf slot
/// `(direct_pre, direct_post)` for every section's direct code blocks and links so
/// `under(c.pre, c.post, s.pre, s.post)` holds strictly (`anc_pre < pre && post < anc_post`)
/// for direct items and all descendants alike.
fn build_nested_set_intervals(index: &MarkdownIndex, has_preamble: bool) -> NestedSetIntervals {
    let mut timer: i32 = 1;
    let alloc_node_open = |t: &mut i32| -> (i32, i32, i32) {
        let pre = *t;
        *t = t.saturating_add(1);
        let direct_pre = *t;
        *t = t.saturating_add(1);
        let direct_post = *t;
        *t = t.saturating_add(1);
        (pre, direct_pre, direct_post)
    };
    let alloc_node_close = |t: &mut i32| -> i32 {
        let post = *t;
        *t = t.saturating_add(1);
        post
    };

    let preamble = has_preamble.then(|| {
        let (pre, direct_pre, direct_post) = alloc_node_open(&mut timer);
        let post = alloc_node_close(&mut timer);
        NestedInterval {
            pre,
            direct_pre,
            direct_post,
            post,
        }
    });

    let n = index.headings.len();
    let mut headings = vec![
        NestedInterval {
            pre: 0,
            direct_pre: 0,
            direct_post: 0,
            post: 0,
        };
        n
    ];
    let mut stack: Vec<usize> = Vec::with_capacity(6);
    for (i, h) in index.headings.iter().enumerate() {
        while let Some(&top) = stack.last() {
            if index.headings[top].level >= h.level {
                stack.pop();
                headings[top].post = alloc_node_close(&mut timer);
            } else {
                break;
            }
        }
        let (pre, direct_pre, direct_post) = alloc_node_open(&mut timer);
        headings[i] = NestedInterval {
            pre,
            direct_pre,
            direct_post,
            post: 0,
        };
        stack.push(i);
    }
    while let Some(top) = stack.pop() {
        headings[top].post = alloc_node_close(&mut timer);
    }
    NestedSetIntervals { preamble, headings }
}

fn write_sha256_hex(bytes: &[u8], out: &mut String) {
    let digest = crate::io::checksum::sha256(bytes);
    out.clear();
    crate::model::write::encode_hex_lower_sink(&digest, out);
}

fn normalize_direct_body(raw: &str) -> Cow<'_, str> {
    let bytes = raw.as_bytes();
    let Some(first_cr) = memchr::memchr(b'\r', bytes) else {
        return Cow::Borrowed(raw.trim_end());
    };
    let mut out = String::with_capacity(raw.len());
    out.push_str(&raw[..first_cr]);
    let mut i = first_cr;
    loop {
        out.push('\n');
        i += if bytes.get(i + 1) == Some(&b'\n') {
            2
        } else {
            1
        };
        match memchr::memchr(b'\r', &bytes[i..]) {
            Some(rel) => {
                out.push_str(&raw[i..i + rel]);
                i += rel;
            }
            None => {
                out.push_str(&raw[i..]);
                break;
            }
        }
    }
    let trimmed_len = out.trim_end().len();
    out.truncate(trimmed_len);
    Cow::Owned(out)
}

fn format_json_str_array(items: &[String]) -> String {
    let mut out = String::from("[");
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        crate::model::write::write_quoted_escaped_str_sink(item.as_bytes(), b'"', false, &mut out);
    }
    out.push(']');
    out
}

fn push_unique_tag(tags: &mut Vec<String>, seen_tags: &mut BTreeSet<String>, raw: &str) {
    let t = raw.trim();
    if t.is_empty() || seen_tags.contains(t) {
        return;
    }
    let owned = String::from(t);
    seen_tags.insert(owned.clone());
    tags.push(owned);
}

/// Extracts `(doc_title, tags_json, fm_keys_json)` without importing sibling format parsers
/// (YAML/TOML/JSON) so `formats::markdown` stays strictly DAG-clean.
fn extract_doc_fm_metadata(
    fm_text: Option<&str>,
    fm_format: Option<&'static str>,
    first_h1: Option<&str>,
) -> (String, String, String) {
    let mut sum = fm_text
        .map(|t| summarize_frontmatter(t, fm_format))
        .unwrap_or_default();
    let mut tags: Vec<String> = Vec::new();
    let mut seen_tags: BTreeSet<String> = BTreeSet::new();
    for t in &sum.tags {
        push_unique_tag(&mut tags, &mut seen_tags, t);
    }
    sum.keys.sort();
    let doc_title = sum
        .title
        .filter(|t| !t.is_empty())
        .or_else(|| first_h1.map(String::from))
        .unwrap_or_default();
    (
        doc_title,
        format_json_str_array(&tags),
        format_json_str_array(&sum.keys),
    )
}

/// Returns `3` when `ra` starts with a UTF-8 BOM (`\xEF\xBB\xBF`), else `0`.
fn strip_bom_start(ra: &dyn ReadAt) -> Result<u64, SourceError> {
    if ra.len() >= 3 {
        let mut bom = [0u8; 3];
        ra.read_exact_at(0, &mut bom)
            .map_err(|e| SourceError::new("markdown", SourceErrorKind::Io(e), format!("{e}")))?;
        if bom == [0xEF, 0xBB, 0xBF] {
            return Ok(3);
        }
    }
    Ok(0)
}

/// Checks if non-whitespace content exists before the first heading (after frontmatter / BOM) in
/// bounded O(1) RAM.
fn detect_preamble(
    ra: &dyn ReadAt,
    index: &MarkdownIndex,
    cancel: &dyn CancelToken,
) -> Result<(Option<(u64, u64)>, bool), SourceError> {
    let start = match &index.frontmatter {
        Some(fm) => fm.byte_end,
        None => strip_bom_start(ra)?,
    };
    let end = index
        .headings
        .first()
        .map_or(index.stats.bytes, |h| h.byte_start);
    if start >= end {
        return Ok((None, false));
    }
    if let Some(all) = ra.as_slice() {
        let s = (start as usize).min(all.len());
        let e = (end as usize).min(all.len());
        let has_non_ws = all[s..e].iter().any(|b| !b.is_ascii_whitespace());
        return Ok((has_non_ws.then_some((start, end)), has_non_ws));
    }
    let mut pos = start;
    let mut buf = vec![0u8; ((end - start).min(STREAM_CHUNK_BYTES as u64)) as usize];
    while pos < end {
        if cancel.is_cancelled() {
            return Err(md_cancelled());
        }
        let to_read = ((end - pos).min(buf.len() as u64)) as usize;
        ra.read_exact_at(pos, &mut buf[..to_read])
            .map_err(|e| SourceError::new("markdown", SourceErrorKind::Io(e), format!("{e}")))?;
        if buf[..to_read].iter().any(|b| !b.is_ascii_whitespace()) {
            return Ok((Some((start, end)), true));
        }
        pos += to_read as u64;
    }
    Ok((None, false))
}

fn read_range_into<'a>(
    ra: &dyn ReadAt,
    start: u64,
    end: u64,
    scratch: &'a mut Vec<u8>,
) -> Result<&'a [u8], SourceError> {
    let len = usize::try_from(end.saturating_sub(start)).map_err(|_| md_oom())?;
    scratch.clear();
    if len == 0 {
        return Ok(&[]);
    }
    scratch.try_reserve(len).map_err(|_| md_oom())?;
    scratch.resize(len, 0);
    ra.read_exact_at(start, scratch)
        .map_err(|e| SourceError::new("markdown", SourceErrorKind::Io(e), format!("{e}")))?;
    Ok(scratch.as_slice())
}

/// Counts line breaks (`\r\n`, `\n`, or standalone `\r`) in `s`.
fn count_line_breaks(s: &str) -> i64 {
    let b = s.as_bytes();
    let mut n = 0i64;
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b'\n' {
            n += 1;
            i += 1;
        } else if b[i] == b'\r' {
            n += 1;
            i += if b.get(i + 1) == Some(&b'\n') { 2 } else { 1 };
        } else {
            i += 1;
        }
    }
    n
}

fn find_section_split(s: &str, cap: usize) -> usize {
    if s.len() <= cap {
        return s.len();
    }
    let mut limit = cap;
    while limit > 0 && !s.is_char_boundary(limit) {
        limit -= 1;
    }
    let bytes = s.as_bytes();
    // Never split a `\r\n` pair in half.
    if limit == 1 && bytes[0] == b'\r' && bytes.get(1) == Some(&b'\n') {
        return 2;
    }
    if limit > 1 && bytes[limit - 1] == b'\r' && bytes.get(limit) == Some(&b'\n') {
        limit -= 1;
    }
    let prefix = &s[..limit];
    // Prefer paragraph boundary (`\n\n`, `\r\n\r\n`, or `\r\r`).
    let mut best_para: Option<usize> = None;
    for (pat, len) in [("\r\n\r\n", 4usize), ("\n\n", 2), ("\r\r", 2)] {
        if let Some(pos) = prefix.rfind(pat)
            && pos > 0
        {
            let end = pos + len;
            if best_para.is_none_or(|b| end > b) {
                best_para = Some(end);
            }
        }
    }
    if let Some(end) = best_para {
        return end;
    }
    // Fall back to line boundary (`\n` or standalone `\r`).
    let mut search_end = limit;
    while search_end > 0 {
        let Some(pos) = memchr::memrchr2(b'\n', b'\r', &bytes[..search_end]) else {
            break;
        };
        if pos == 0 {
            break;
        }
        if bytes[pos] == b'\r' && bytes.get(pos + 1) == Some(&b'\n') {
            if pos + 2 <= limit {
                return pos + 2;
            }
            search_end = pos;
            continue;
        }
        return pos + 1;
    }
    // Fall back to char boundary (guaranteeing forward progress).
    if limit > 0 {
        limit
    } else {
        s.chars().next().map_or(s.len(), char::len_utf8)
    }
}

fn replay_prefix_ops<'a>(line: &'a str, ops: &[u8]) -> Cow<'a, str> {
    let mut cur = Cow::Borrowed(line);
    let mut col = 0usize;
    for &op in ops {
        if op == 0 {
            cur = match cur {
                Cow::Borrowed(s) => match strip_blockquote_prefix_at(s, col) {
                    Some((sub, next_col)) => {
                        col = next_col;
                        sub
                    }
                    None => Cow::Borrowed(s),
                },
                Cow::Owned(s) => match strip_blockquote_prefix_at(&s, col) {
                    Some((sub, next_col)) => {
                        col = next_col;
                        Cow::Owned(sub.into_owned())
                    }
                    None => Cow::Owned(s),
                },
            };
        } else {
            let cols = usize::from(op);
            cur = match cur {
                Cow::Borrowed(s) => {
                    let (sub, consumed) = strip_indent_cols_counted(s, col, cols);
                    col += consumed;
                    sub
                }
                Cow::Owned(s) => {
                    let (sub, consumed) = strip_indent_cols_counted(&s, col, cols);
                    col += consumed;
                    match sub {
                        Cow::Borrowed(b) if b.len() == s.len() => Cow::Owned(s),
                        other => Cow::Owned(other.into_owned()),
                    }
                }
            };
        }
    }
    cur
}

fn strip_code_block_body(
    s: &str,
    prefix_ops: &[u8],
    strip_cols: usize,
    first_line_stripped: bool,
    first_line_lead_spaces: u8,
) -> String {
    let mut out = String::with_capacity(s.len() + usize::from(first_line_lead_spaces) + 1);
    let bytes = s.as_bytes();
    let mut pos = 0usize;
    let mut is_first_line = true;
    while pos < bytes.len() {
        let (line, next_pos) = match memchr::memchr2(b'\n', b'\r', &bytes[pos..]) {
            Some(rel) => {
                let end = pos + rel;
                let next = if bytes[end] == b'\r' && bytes.get(end + 1) == Some(&b'\n') {
                    end + 2
                } else {
                    end + 1
                };
                (&s[pos..end], next)
            }
            None => (&s[pos..], bytes.len()),
        };
        if is_first_line && first_line_stripped {
            for _ in 0..first_line_lead_spaces {
                out.push(' ');
            }
            out.push_str(line);
        } else if !prefix_ops.is_empty() {
            out.push_str(&replay_prefix_ops(line, prefix_ops));
        } else if strip_cols > 0 {
            out.push_str(&strip_indent_cols(line, 0, strip_cols));
        } else {
            out.push_str(line);
        }
        out.push('\n');
        is_first_line = false;
        pos = next_pos;
    }
    out
}

#[inline]
fn is_ascii_decimal_int(b: &[u8]) -> bool {
    let digits = match b.first() {
        Some(b'+' | b'-') => &b[1..],
        _ => b,
    };
    !digits.is_empty() && digits.iter().all(u8::is_ascii_digit)
}

type DocFmFields = (Option<String>, String, String, Option<&'static str>, String);

#[inline]
fn load_doc_fm_fields(
    ra: &dyn ReadAt,
    index: &MarkdownIndex,
    md_opts: &MarkdownOptions,
    override_json: Option<String>,
) -> Result<DocFmFields, SourceError> {
    let fm_format = index.frontmatter.as_ref().map(|fm| fm.lang);
    let has_override = override_json.is_some();
    let frontmatter = if let Some(ov) = override_json {
        Some(ov)
    } else if let Some(fm) = &index.frontmatter {
        if fm.body_end.saturating_sub(fm.body_start) <= MAX_FRONTMATTER_COL_BYTES as u64 {
            let raw = read_markdown_slice(ra, fm.body_start..fm.body_end, md_opts)
                .map_err(SourceError::from)?;
            core::str::from_utf8(&raw).ok().map(String::from)
        } else {
            None
        }
    } else {
        None
    };
    let first_h1 = index
        .headings
        .iter()
        .find(|h| h.level == 1)
        .map(|h| h.title.as_str());
    let (doc_title, tags_json, fm_keys_json) = extract_doc_fm_metadata(
        frontmatter.as_deref(),
        if has_override {
            Some("json")
        } else {
            fm_format
        },
        first_h1,
    );
    Ok((frontmatter, doc_title, tags_json, fm_format, fm_keys_json))
}

fn strip_task_line_prefix(line: &str) -> &str {
    let mut s = line.trim_end_matches(['\r', '\n']);
    loop {
        let t = s.trim_start_matches([' ', '\t']);
        if let Some(rest) = t.strip_prefix('>') {
            s = rest;
            continue;
        }
        let b = t.as_bytes();
        if b.len() >= 2 && matches!(b[0], b'-' | b'*' | b'+') && matches!(b[1], b' ' | b'\t') {
            s = &t[2..];
            continue;
        }
        if let Some(pos) = t.find(|c: char| !c.is_ascii_digit())
            && pos > 0
            && pos + 1 < b.len()
            && matches!(b[pos], b'.' | b')')
            && matches!(b[pos + 1], b' ' | b'\t')
        {
            s = &t[pos + 2..];
            continue;
        }
        s = t;
        break;
    }
    let b = s.as_bytes();
    if b.len() >= 3 && b[0] == b'[' && matches!(b[1], b' ' | b'x' | b'X') && b[2] == b']' {
        s = s[3..].trim_start_matches([' ', '\t']);
    }
    s
}

fn strip_nested_table_prefix(line: &str) -> &str {
    let mut s = line;
    loop {
        let t = s.trim_start_matches([' ', '\t']);
        if let Some(rest) = t.strip_prefix('>') {
            s = rest;
        } else {
            return t;
        }
    }
}

fn parse_bool_cell(s: &str) -> Option<bool> {
    if s.eq_ignore_ascii_case("true") {
        Some(true)
    } else if s.eq_ignore_ascii_case("false") {
        Some(false)
    } else {
        None
    }
}

// ---------------------------------------------------------------------------
// Tables view builder (O(table) I/O per selected table + type inference)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct ColInfer {
    seen_non_null: bool,
    all_bool: bool,
    all_i64: bool,
    all_f64: bool,
    has_gt_2p53: bool,
}

impl Default for ColInfer {
    fn default() -> Self {
        Self {
            seen_non_null: false,
            all_bool: true,
            all_i64: true,
            all_f64: true,
            has_gt_2p53: false,
        }
    }
}

impl ColInfer {
    fn observe(&mut self, s: &str) {
        let t = s.trim();
        if t.is_empty() {
            return;
        }
        self.seen_non_null = true;
        let tb = t.as_bytes();
        self.all_bool &= parse_bool_cell(t).is_some();
        if self.all_i64 || self.all_f64 {
            if let Some(v) = parse_i64_fast(tb) {
                self.has_gt_2p53 |= v.unsigned_abs() > F64_EXACT_INT_LIMIT;
            } else {
                self.all_i64 = false;
                // Pure ASCII decimal integer that overflowed i64 is strictly > 2^53.
                self.has_gt_2p53 |= is_ascii_decimal_int(tb);
            }
        }
        self.all_f64 &= parse_f64_fast(tb).is_some_and(f64::is_finite);
    }

    fn finish(self, all_strings: bool) -> (LogicalType, bool) {
        if all_strings {
            (LogicalType::Utf8, false)
        } else if !self.seen_non_null {
            (LogicalType::Null, false)
        } else if self.all_bool {
            (LogicalType::Bool, false)
        } else if self.all_i64 {
            (LogicalType::Int64, self.has_gt_2p53)
        } else if self.all_f64 {
            if self.has_gt_2p53 {
                (LogicalType::Variant, true)
            } else {
                (LogicalType::Float64, false)
            }
        } else {
            (LogicalType::Utf8, false)
        }
    }
}

fn clean_table_cell_text(scratch: &mut InlineScratch, raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if !has_inline_markup(trimmed) {
        return String::from(trimmed);
    }
    let mut out = String::with_capacity(trimmed.len());
    extract_plain_text(scratch, trimmed, None, None, &mut out);
    out
}

fn build_tables_plan(
    ra: &dyn ReadAt,
    index: &MarkdownIndex,
    md_opts: &MarkdownOptions,
    opts: &MarkdownTableOptions,
    has_preamble: bool,
    cancel: &dyn CancelToken,
) -> Result<(Vec<String>, Vec<LogicalType>, ViewPlan), SourceError> {
    let selected: Vec<usize> = if opts.all_sheets {
        (0..index.tables.len()).collect()
    } else if let Some(sel) = opts.sheet.as_deref() {
        if let Ok(ti) = sel.parse::<usize>()
            && ti < index.tables.len()
        {
            vec![ti]
        } else if let Some(ti) = index.tables.iter().position(|t| {
            t.section_idx
                .and_then(|si| index.headings.get(si))
                .is_some_and(|h| h.slug == sel || h.title.eq_ignore_ascii_case(sel))
        }) {
            vec![ti]
        } else {
            return Err(SourceError::new(
                "markdown",
                SourceErrorKind::Corrupt,
                format!("markdown table not found: '{sel}'"),
            ));
        }
    } else if index.tables.is_empty() {
        Vec::new()
    } else {
        vec![0]
    };

    if selected.is_empty() {
        let (names, schema) = if opts.all_sheets {
            fixed_cols_schema(ALL_SHEETS_PROVENANCE_COLS)
        } else {
            (Vec::new(), Vec::new())
        };
        return Ok((
            names,
            schema,
            ViewPlan::Tables(TablesPlan {
                all_sheets: opts.all_sheets,
                rows: Vec::new(),
            }),
        ));
    }

    let mut data_names: Vec<String> = Vec::new();
    let mut name_map: BTreeMap<String, usize> = BTreeMap::new();
    let mut col_types: Vec<LogicalType> = Vec::new();
    let mut col_gt_2p53: Vec<bool> = Vec::new();
    let mut all_rows: Vec<ParsedTableRow> = Vec::new();
    let mut inline_scratch = InlineScratch::new();

    for &ti in &selected {
        if cancel.is_cancelled() {
            return Err(md_cancelled());
        }
        let tbl = &index.tables[ti];
        let raw = read_markdown_slice(ra, tbl.byte_start..tbl.byte_end, md_opts)
            .map_err(SourceError::from)?;
        let text = core::str::from_utf8(&raw).map_err(|_| {
            SourceError::new(
                "markdown",
                SourceErrorKind::Corrupt,
                "invalid UTF-8 in markdown table",
            )
        })?;
        let mut lines = MdLines::new(text);
        let Some(raw_hdr_line) = lines.next() else {
            continue;
        };
        let _delim_line = lines.next();
        let hdr_cells: Vec<Cow<'_, str>> = if tbl.nested && !tbl.headers.is_empty() {
            tbl.headers
                .iter()
                .map(|s| Cow::Borrowed(s.as_str()))
                .collect()
        } else {
            split_table_row(if tbl.nested {
                strip_nested_table_prefix(raw_hdr_line)
            } else {
                raw_hdr_line
            })
        };
        let ncols = hdr_cells.len();
        if ncols == 0 {
            continue;
        }
        let mut local_seen: BTreeMap<String, usize> = BTreeMap::new();
        let mut local_col_map: Vec<usize> = Vec::with_capacity(ncols);
        for (ci, raw_h) in hdr_cells.iter().enumerate() {
            let base = clean_table_cell_text(&mut inline_scratch, raw_h.as_ref());
            let base = if base.trim().is_empty() {
                format!("col_{}", ci + 1)
            } else {
                String::from(base.trim())
            };
            let unique = if !local_seen.contains_key(&base) {
                local_seen.insert(base.clone(), 1);
                base
            } else {
                let mut count = *local_seen.get(&base).unwrap_or(&1);
                let cand = loop {
                    count += 1;
                    let c = format!("{base}_{count}");
                    if !local_seen.contains_key(&c) {
                        break c;
                    }
                };
                if let Some(slot) = local_seen.get_mut(&base) {
                    *slot = count;
                }
                local_seen.insert(cand.clone(), 1);
                cand
            };
            let global_ci = if let Some(&gi) = name_map.get(&unique) {
                gi
            } else {
                let gi = data_names.len();
                name_map.insert(unique.clone(), gi);
                data_names.push(unique);
                col_types.push(LogicalType::Null);
                col_gt_2p53.push(false);
                gi
            };
            local_col_map.push(global_ci);
        }

        let mut local_infers = vec![ColInfer::default(); ncols];
        let mut local_rows: Vec<Vec<Option<String>>> = Vec::new();
        for raw_body_line in lines {
            let body_line = if tbl.nested {
                strip_nested_table_prefix(raw_body_line)
            } else {
                raw_body_line
            };
            if is_blank(body_line) {
                break;
            }
            let body_cells = split_table_row(body_line);
            let mut row = Vec::with_capacity(ncols);
            for (ci, infer) in local_infers.iter_mut().enumerate().take(ncols) {
                let txt = body_cells
                    .get(ci)
                    .map(|c| clean_table_cell_text(&mut inline_scratch, c.as_ref()))
                    .unwrap_or_default();
                let trimmed = txt.trim();
                if trimmed.is_empty() {
                    row.push(None);
                } else {
                    infer.observe(trimmed);
                    row.push(Some(String::from(trimmed)));
                }
            }
            local_rows.push(row);
        }

        for (ci, infer) in local_infers.into_iter().enumerate() {
            let gi = local_col_map[ci];
            let (lty, gt) = infer.finish(opts.all_strings);
            col_gt_2p53[gi] |= gt;
            let widened = widen_logical_type(&col_types[gi], &lty);
            col_types[gi] = if widened == LogicalType::Float64 && col_gt_2p53[gi] {
                LogicalType::Variant
            } else {
                widened
            };
        }

        let (sec_slug, sec_heading) = match tbl.section_idx.and_then(|si| index.headings.get(si)) {
            Some(h) => (Some(h.slug.clone()), Some(h.title.clone())),
            None if has_preamble => (Some(String::new()), Some(String::new())),
            None => (None, None),
        };

        for lrow in local_rows {
            let mut mapped = vec![None; data_names.len()];
            for (ci, cell) in lrow.into_iter().enumerate() {
                mapped[local_col_map[ci]] = cell;
            }
            all_rows.push(ParsedTableRow {
                table_idx: ti as i64,
                section_slug: sec_slug.clone(),
                section_heading: sec_heading.clone(),
                cells: mapped,
            });
        }
    }

    // Pad earlier rows if later `--all-sheets` tables introduced new columns.
    let total_data_cols = data_names.len();
    for r in &mut all_rows {
        if r.cells.len() < total_data_cols {
            r.cells.resize(total_data_cols, None);
        }
    }
    for ty in &mut col_types {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }

    let (names, schema) = if opts.all_sheets {
        let (mut n, mut s) = fixed_cols_schema(ALL_SHEETS_PROVENANCE_COLS);
        n.extend(data_names);
        s.extend(col_types);
        (n, s)
    } else {
        (data_names, col_types)
    };

    Ok((
        names,
        schema,
        ViewPlan::Tables(TablesPlan {
            all_sheets: opts.all_sheets,
            rows: all_rows,
        }),
    ))
}

fn build_opt_flat_col<T: Default>(
    rows: &[ParsedTableRow],
    data_ci: usize,
    ty: LogicalType,
    wrap: impl FnOnce(Vec<T>) -> ColumnData<'static>,
    parse: impl Fn(&str) -> Option<T>,
) -> Result<ColumnVector<'static>, SourceError> {
    let mut b = PrimColBuilder::<T>::new(rows.len(), None).map_err(|_| md_oom())?;
    for r in rows {
        match r
            .cells
            .get(data_ci)
            .and_then(|c| c.as_deref())
            .and_then(&parse)
        {
            Some(v) => b.push(v),
            None => b.push_null(),
        }
    }
    Ok(b.finish(ty, wrap))
}

fn build_table_data_column(
    rows: &[ParsedTableRow],
    data_ci: usize,
    ty: &LogicalType,
) -> Result<ColumnVector<'static>, SourceError> {
    match ty {
        LogicalType::Utf8 => {
            let mut b = BytesColBuilder::new(rows.len(), PackGrowth::DEFAULT_FIXED_1M, None)
                .map_err(|_| md_oom())?;
            for r in rows {
                match r.cells.get(data_ci).and_then(|c| c.as_deref()) {
                    Some(s) => b.push_bytes(s.as_bytes()).map_err(|_| md_oom())?,
                    None => b.push_null(),
                }
            }
            b.finish(LogicalType::Utf8).map_err(|_| md_oom())
        }
        LogicalType::Int64 => build_opt_flat_col(
            rows,
            data_ci,
            LogicalType::Int64,
            ColumnData::FlatI64,
            |s| parse_i64_fast(s.as_bytes()),
        ),
        LogicalType::Float64 => build_opt_flat_col(
            rows,
            data_ci,
            LogicalType::Float64,
            ColumnData::FlatF64,
            |s| parse_f64_fast(s.as_bytes()).filter(|f| f.is_finite()),
        ),
        LogicalType::Bool => build_opt_flat_col(
            rows,
            data_ci,
            LogicalType::Bool,
            ColumnData::FlatBool,
            |s| parse_bool_cell(s).map(u8::from),
        ),
        other => {
            let scalars: Vec<ScalarValue> = rows
                .iter()
                .map(|r| match r.cells.get(data_ci).and_then(|c| c.as_deref()) {
                    None => ScalarValue::Null,
                    Some(s) => {
                        let parsed = if let Some(b) = parse_bool_cell(s) {
                            ScalarValue::Bool(b)
                        } else if let Some(v) = parse_i64_fast(s.as_bytes()) {
                            ScalarValue::Int64(v)
                        } else if is_ascii_decimal_int(s.as_bytes()) {
                            s.parse::<i128>().map_or_else(
                                |_| ScalarValue::Utf8(String::from(s)),
                                ScalarValue::Int128,
                            )
                        } else {
                            parse_f64_fast(s.as_bytes())
                                .filter(|f| f.is_finite())
                                .map_or_else(
                                    || ScalarValue::Utf8(String::from(s)),
                                    ScalarValue::Float64,
                                )
                        };
                        coerce_scalar_to_type(other, parsed)
                    }
                })
                .collect();
            ColumnVector::try_from_scalars(other.clone(), &scalars).ok_or_else(md_oom)
        }
    }
}

// ---------------------------------------------------------------------------
// Links view helpers (streaming ref-def pass + exclusion-zone-aware extraction)
// ---------------------------------------------------------------------------

fn collect_streaming_ref_defs(
    ra: &dyn ReadAt,
    index: &MarkdownIndex,
    md_opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<RefLinkMap, SourceError> {
    let total = index.stats.bytes;
    let (start, strip_bom) = match &index.frontmatter {
        Some(fm) => (fm.byte_end, false),
        None => (0, true),
    };
    if start >= total {
        return Ok(RefLinkMap::new());
    }

    let sub = SubReadAt::range(ra, start, total);
    let machine = BlockMachine::new(RefDefCollectSink::new(), md_opts.max_depth);
    let sink = run_block_machine_read_at(&sub, md_opts, cancel, machine, strip_bom)
        .map_err(SourceError::from)?;
    Ok(sink.refs)
}

#[inline]
fn line_may_have_link(line: &str) -> bool {
    let b = line.as_bytes();
    memchr::memchr3(b'[', b'<', b'@', b).is_some()
        || line.contains("://")
        || (memchr::memchr(b'.', b).is_some()
            && b.windows(4).any(|w| w.eq_ignore_ascii_case(b"www.")))
}

#[allow(clippy::too_many_arguments)]
fn extract_links_in_slice(
    ra: &dyn ReadAt,
    sl: &LinkSliceRange,
    refs: &RefLinkMap,
    md_opts: &MarkdownOptions,
    next_link_idx: &mut i64,
    ref_expand_remaining: &mut usize,
    out: &mut Vec<ExtractedLink>,
    cancel: &dyn CancelToken,
) -> Result<(), SourceError> {
    if sl.byte_start >= sl.byte_end {
        return Ok(());
    }
    struct LinkEmitSink<'a> {
        sl: &'a LinkSliceRange,
        input: &'a [u8],
        base_line: i64,
        has_newlines: bool,
        scanned_off: usize,
        cur_line: i64,
        next_link_idx: &'a mut i64,
        out: &'a mut Vec<ExtractedLink>,
        active_link_out_idx: Option<usize>,
    }
    impl LinkEmitSink<'_> {
        fn push_link(
            &mut self,
            kind: &'static str,
            text: String,
            href: &str,
            title: Option<&str>,
        ) -> usize {
            let idx = *self.next_link_idx;
            *self.next_link_idx += 1;
            let out_idx = self.out.len();
            self.out.push(ExtractedLink {
                link_idx: idx,
                kind,
                text,
                href: sanitize_nul_cow(Cow::Borrowed(href)).into_owned(),
                title: title.map(|t| sanitize_nul_cow(Cow::Borrowed(t)).into_owned()),
                section_idx: self.sl.section_idx,
                section_slug: self.sl.section_slug.clone(),
                line: self.cur_line,
                pre: self.sl.pre,
                post: self.sl.post,
            });
            out_idx
        }
    }
    impl<'b> InlineEmitSink<'b> for LinkEmitSink<'_> {
        #[inline]
        fn on_link_offset(&mut self, byte_off: usize) {
            if !self.has_newlines {
                return;
            }
            let target = byte_off.min(self.input.len());
            if target >= self.scanned_off {
                let nl = memchr::memchr_iter(b'\n', &self.input[self.scanned_off..target]).count();
                self.cur_line += nl as i64;
            } else {
                let nl = memchr::memchr_iter(b'\n', &self.input[..target]).count();
                self.cur_line = self.base_line + nl as i64;
            }
            self.scanned_off = target;
        }
        #[inline]
        fn on_text(&mut self, s: &'b str) {
            if let Some(i) = self.active_link_out_idx {
                self.out[i].text.push_str(s);
            }
        }
        #[inline]
        fn on_text_bytes(&mut self, b: &[u8]) {
            if let Some(i) = self.active_link_out_idx
                && let Ok(s) = core::str::from_utf8(b)
            {
                self.out[i].text.push_str(s);
            }
        }
        fn on_hard_break(&mut self) {
            if let Some(i) = self.active_link_out_idx {
                self.out[i].text.push('\n');
            }
        }
        fn on_code_span(&mut self, raw: &'b str, space_trimmed: bool) {
            if let Some(i) = self.active_link_out_idx {
                push_normalized_code_span(&mut self.out[i].text, raw, space_trimmed);
            }
        }
        fn on_open_link(&mut self, href: &str, title: Option<&str>, is_autolink: bool) {
            let kind = if is_autolink { "autolink" } else { "link" };
            self.active_link_out_idx = Some(self.push_link(kind, String::new(), href, title));
        }
        fn on_close_link(&mut self) {
            self.active_link_out_idx = None;
        }
        fn on_image(&mut self, src: &str, alt: &str, title: Option<&str>) {
            if let Some(i) = self.active_link_out_idx {
                self.out[i].text.push_str(alt);
            }
            self.push_link("image", String::from(alt), src, title);
        }
        fn on_footnote_ref(&mut self, label: &'b str, _: &str) {
            if let Some(i) = self.active_link_out_idx {
                self.out[i].text.push_str("[^");
                self.out[i].text.push_str(label);
                self.out[i].text.push(']');
            }
        }
    }
    struct LinkLineSink<'a> {
        sl: &'a LinkSliceRange,
        refs: &'a RefLinkMap,
        scratch: InlineScratch,
        next_link_idx: &'a mut i64,
        out: &'a mut Vec<ExtractedLink>,
        /// Buffered lines of the active paragraph (separated by `\n`) so multi-line links and
        /// multi-line code spans resolve accurately; `para_last_line_start` keeps the final line
        /// separable when promoted to a GFM table header on `on_table_open`.
        para_buf: String,
        para_last_line_start: usize,
        para_start_line: i64,
        para_line_count: usize,
    }
    impl LinkLineSink<'_> {
        #[inline]
        fn abs_line(&self, rel_line: u32) -> i64 {
            self.sl.line_start + i64::from(rel_line) - 1
        }

        fn collect_links(
            &mut self,
            input: &str,
            line_num: i64,
        ) -> Result<(), super::MarkdownError> {
            let input_bytes = input.as_bytes();
            let has_newlines = memchr::memchr(b'\n', input_bytes).is_some();
            let mut sink = LinkEmitSink {
                sl: self.sl,
                input: input_bytes,
                base_line: line_num,
                has_newlines,
                scanned_off: 0,
                cur_line: line_num,
                next_link_idx: self.next_link_idx,
                out: self.out,
                active_link_out_idx: None,
            };
            self.scratch
                .parse_and_emit(input, Some(self.refs), None, &mut sink);
            if self.scratch.ref_expand_exceeded() {
                return Err(super::MarkdownError::ByteLimitExceeded);
            }
            Ok(())
        }

        fn flush_pending_para(&mut self) -> Result<(), super::MarkdownError> {
            if self.para_line_count > 0 {
                let buf = core::mem::take(&mut self.para_buf);
                let line_num = self.para_start_line;
                self.para_last_line_start = 0;
                self.para_start_line = 0;
                self.para_line_count = 0;
                let trimmed = buf.trim_end_matches([' ', '\t']);
                if line_may_have_link(trimmed) {
                    self.collect_links(trimmed, line_num)?;
                }
                self.para_buf = buf;
                self.para_buf.clear();
            }
            Ok(())
        }
    }
    impl BlockSink for LinkLineSink<'_> {
        #[inline]
        fn wants_ref_defs(&self) -> bool {
            true
        }

        fn on_atx_heading(
            &mut self,
            _depth: usize,
            _level: u8,
            content: &str,
            _title_off: usize,
            meta: LineMeta,
        ) -> Result<(), super::MarkdownError> {
            self.flush_pending_para()?;
            if line_may_have_link(content) {
                let line_num = self.abs_line(meta.line_num);
                self.collect_links(content, line_num)?;
            }
            Ok(())
        }
        fn on_paragraph_line(
            &mut self,
            _depth: usize,
            text: &str,
            meta: LineMeta,
        ) -> Result<(), super::MarkdownError> {
            let t = text.trim_start_matches([' ', '\t']);
            if self.para_line_count == 0 {
                self.para_start_line = self.abs_line(meta.line_num);
                self.para_last_line_start = 0;
                self.para_buf
                    .try_reserve(t.len())
                    .map_err(|_| super::MarkdownError::OutOfMemory)?;
                self.para_buf.push_str(t);
            } else {
                self.para_buf
                    .try_reserve(t.len() + 1)
                    .map_err(|_| super::MarkdownError::OutOfMemory)?;
                self.para_buf.push('\n');
                self.para_last_line_start = self.para_buf.len();
                self.para_buf.push_str(t);
            }
            self.para_line_count += 1;
            Ok(())
        }
        fn on_paragraph_close(
            &mut self,
            _end_byte: u64,
            _end_line: u32,
        ) -> Result<(), super::MarkdownError> {
            self.flush_pending_para()
        }
        fn on_setext_heading(
            &mut self,
            _depth: usize,
            _level: u8,
            _meta: LineMeta,
        ) -> Result<(), super::MarkdownError> {
            self.flush_pending_para()
        }
        fn on_table_open(
            &mut self,
            _depth: usize,
            _delim_line: &str,
            _meta: LineMeta,
        ) -> Result<(), super::MarkdownError> {
            // Header row will be emitted by `on_table_row`; flush any preceding paragraph lines.
            if self.para_line_count > 1 {
                self.para_buf
                    .truncate(self.para_last_line_start.saturating_sub(1));
                self.para_line_count -= 1;
                self.flush_pending_para()?;
            } else {
                self.para_buf.clear();
                self.para_last_line_start = 0;
                self.para_start_line = 0;
                self.para_line_count = 0;
            }
            Ok(())
        }
        fn on_table_row(&mut self, text: &str, meta: LineMeta) -> Result<(), super::MarkdownError> {
            if line_may_have_link(text) {
                let line_num = self.abs_line(meta.line_num);
                for cell in split_table_row(text) {
                    self.collect_links(&cell, line_num)?;
                }
            }
            Ok(())
        }
    }
    let mut scratch = InlineScratch::new();
    scratch.set_ref_expand_budget(*ref_expand_remaining);
    let sub = SubReadAt::range(ra, sl.byte_start, sl.byte_end);
    let machine = BlockMachine::new(
        LinkLineSink {
            sl,
            refs,
            scratch,
            next_link_idx,
            out,
            para_buf: String::new(),
            para_last_line_start: 0,
            para_start_line: 0,
            para_line_count: 0,
        },
        md_opts.max_depth,
    );
    let mut sink = run_block_machine_read_at(&sub, md_opts, cancel, machine, sl.byte_start == 0)
        .map_err(SourceError::from)?;
    sink.flush_pending_para().map_err(SourceError::from)?;
    *ref_expand_remaining = ref_expand_remaining.saturating_sub(sink.scratch.ref_expand_used());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{InlineExecutor, NeverCancel, OwnedReadAt};

    #[test]
    fn extract_doc_fm_metadata_dedups_large_tag_list() {
        let mut yaml = String::from("title: Doc\ntags:\n");
        let mut expected = Vec::new();
        for i in 0..256 {
            let tag = format!("tag-{i}");
            yaml.push_str("  - ");
            yaml.push_str(&tag);
            yaml.push('\n');
            if i % 2 == 0 {
                yaml.push_str("  - ");
                yaml.push_str(&tag);
                yaml.push('\n');
            }
            expected.push(tag);
        }
        yaml.push_str("  -   \n");
        yaml.push_str("Tags:\n  - tag-0\n  - extra\n");
        expected.push(String::from("extra"));

        let (title, tags_json, keys_json) =
            extract_doc_fm_metadata(Some(&yaml), Some("yaml"), None);
        assert_eq!(title, "Doc");
        assert_eq!(tags_json, format_json_str_array(&expected));
        assert_eq!(keys_json, r#"["Tags","tags","title"]"#);
    }

    #[test]
    fn normalize_direct_body_handles_mixed_cr_and_utf8() {
        let raw = "café\r\nline2\rline3\r\n\r";
        assert_eq!(normalize_direct_body(raw).as_ref(), "café\nline2\nline3");
        let lf = "no cr here  \n";
        assert!(matches!(
            normalize_direct_body(lf),
            Cow::Borrowed("no cr here")
        ));
    }

    #[test]
    fn table_and_links_views_open_and_read_cleanly() {
        let doc = b"# Intro\n\nSee [home](https://example.com).\n\n| a | b |\n|---|---|\n| 1 | x |\n| 2 | y |\n";
        let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(doc.to_vec()));
        let md_opts = MarkdownOptions::default();

        let tbl_res = read_markdown_table_batches(
            Arc::clone(&ra),
            &md_opts,
            &MarkdownTableOptions {
                view: MarkdownView::Tables,
                ..MarkdownTableOptions::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(tbl_res.names, vec!["a", "b"]);
        assert_eq!(tbl_res.batches.iter().map(|b| b.len()).sum::<usize>(), 2);

        let link_res = read_markdown_table_batches(
            ra,
            &md_opts,
            &MarkdownTableOptions {
                view: MarkdownView::Links,
                ..MarkdownTableOptions::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(link_res.batches.iter().map(|b| b.len()).sum::<usize>(), 1);
    }

    #[test]
    fn reused_worker_state_does_not_leak_cached_direct_across_sources() {
        fn first_row_str(batch: &VectorBatch<'static>, col_idx: usize) -> String {
            let ColumnData::StringView { views, buffers } = &batch.columns[col_idx].data else {
                panic!("expected StringView column at index {col_idx}");
            };
            String::from_utf8(views[0].as_bytes(buffers.as_slice()).to_vec()).unwrap()
        }

        let md_opts = MarkdownOptions::default();
        let proj = vec![COL_SEC_PLAIN_TEXT, COL_SEC_CONTENT_HASH];
        let opts = MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(1),
            ..MarkdownTableOptions::default()
        };

        let mut doc1 = String::from("# First\n\n");
        doc1.push_str(&"a".repeat(BATCH_SIZE + 64));
        doc1.push('\n');
        let mut doc2 = String::from("# Second\n\n");
        doc2.push_str(&"b".repeat(BATCH_SIZE + 64));
        doc2.push('\n');

        let src1 = MarkdownMorselSource::open_read_at(
            Arc::new(OwnedReadAt::from_vec(doc1.into_bytes())),
            &md_opts,
            opts.clone(),
            Some(proj.clone()),
            &NeverCancel,
        )
        .unwrap();
        let src2 = MarkdownMorselSource::open_read_at(
            Arc::new(OwnedReadAt::from_vec(doc2.into_bytes())),
            &md_opts,
            opts,
            Some(proj),
            &NeverCancel,
        )
        .unwrap();

        let mut state = src1.new_worker_state();
        let mut morsel1 = src1.claim_morsel().unwrap();
        let mut out1 = VectorBatch::dense(Vec::new(), 0, 0);
        assert!(
            src1.next_batch(&mut morsel1, &mut state, &mut out1, &NeverCancel)
                .unwrap()
        );
        assert_eq!(out1.len(), BATCH_SIZE);
        match &morsel1.kind {
            MarkdownMorselKind::Sections {
                active_buf,
                cached_direct,
                ..
            } => {
                assert!(active_buf.is_some(), "source 1 should stop mid-section");
                assert!(
                    cached_direct.is_some(),
                    "source 1 morsel should hold cached_direct mid-section"
                );
            }
            _ => panic!("expected Sections morsel"),
        }
        let plain1 = first_row_str(&out1, 0);
        let hash1 = first_row_str(&out1, 1);

        // Abandon morsel1 mid-split-section and reuse `state` on a distinct source.
        let mut morsel2 = src2.claim_morsel().unwrap();
        let mut out2 = VectorBatch::dense(Vec::new(), 0, 0);
        assert!(
            src2.next_batch(&mut morsel2, &mut state, &mut out2, &NeverCancel)
                .unwrap()
        );
        let plain2 = first_row_str(&out2, 0);
        let hash2 = first_row_str(&out2, 1);

        assert_ne!(plain1, plain2);
        assert_ne!(hash1, hash2);
        assert!(plain2.contains('b') && !plain2.contains('a'));
    }
}
