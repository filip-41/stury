//! CommonMark / GitHub-Flavored Markdown parser (projecting into `MARKUP_TREE`
//! [`crate::model::TreeTape`] + [`crate::model::facts::TreeFacts`] or any
//! [`crate::model::DemandSink`]), zero-DOM streaming scanner/validator, columnar table reader,
//! and streaming Markdown writer (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

mod block;
pub(crate) mod chunk;
#[cfg(feature = "cst")]
pub(crate) mod cst;
pub(crate) mod frontmatter;
mod inline;
mod inline_fast;
mod parser;
#[doc(hidden)]
pub mod scan;
#[cfg(feature = "__columnar")]
pub(crate) mod table;
#[cfg(test)]
mod tests;
#[doc(hidden)]
pub mod write;

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{CancelToken, IoError, NeverCancel, SliceReadAt};
use crate::model::facts::TreeFacts;
use crate::model::format::FormatId;
use crate::model::{DemandSink, SourceError, SourceErrorKind, TreeTape};

#[doc(hidden)]
pub use chunk::{
    BM25F_FIELD_B, BM25F_FIELD_NAMES, BM25F_FIELD_WEIGHTS, BM25F_K1, DEFAULT_MAX_CHUNK_BYTES,
    FIELD_CODE_IDENTIFIERS, FIELD_DOC_TITLE, FIELD_FRONTMATTER_META, FIELD_FRONTMATTER_TAGS,
    FIELD_HEADING_BREADCRUMB, FIELD_LINK_ANCHORS, FIELD_PROSE_BODY, FIELD_SECTION_HEADING,
    FIELD_TABLE_HEADERS_CELLS, MarkdownSectionChunk, chunk_markdown_bytes,
    chunk_markdown_bytes_with_limit, chunk_markdown_with_index,
};
pub use scan::{
    CodeBlockSpan, FrontmatterSpan, HeadingEntry, HeadingStyle, MarkdownIndex, MarkdownStats,
    TableSpan, inspect_markdown_read_at, read_markdown_slice, scan_markdown_bytes,
    scan_markdown_read_at, validate_markdown_read_at,
};
#[cfg(feature = "__columnar")]
pub use table::{
    MarkdownMorselSource, MarkdownTableOptions, MarkdownTableResult, MarkdownView,
    read_markdown_table_batches, read_markdown_table_batches_with_index,
};
#[cfg(feature = "__columnar")]
pub use write::MarkdownBatchWriter;
pub use write::{
    MarkdownWriteOptions, MarkdownWriter, write_markdown, write_markdown_at,
    write_markdown_matches, write_markdown_matches_counted,
};

/// Default maximum block/inline nesting depth enforced by [`parse_markdown`].
pub const DEFAULT_MARKDOWN_MAX_DEPTH: usize = 128;

/// Default maximum emitted [`TreeTape`] node count enforced by [`parse_markdown`].
pub const DEFAULT_MARKDOWN_MAX_NODES: usize = 16_000_000;

/// Default maximum input byte length enforced by [`parse_markdown`] (`256 MiB`).
pub const DEFAULT_MARKDOWN_MAX_BYTES: usize = 256 * 1024 * 1024;

/// Error returned while parsing, scanning, or validating Markdown input.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum MarkdownError {
    /// Input exceeded [`MarkdownOptions::max_bytes`].
    ByteLimitExceeded,
    /// Block or inline nesting exceeded [`MarkdownOptions::max_depth`].
    DepthLimitExceeded,
    /// Emitted node count exceeded [`MarkdownOptions::max_nodes`].
    NodeLimitExceeded,
    /// Input bytes were not valid UTF-8.
    InvalidUtf8,
    /// A single scalar value exceeded `MAX_SCALAR_LEN` (`i32::MAX`).
    ScalarTooLong,
    /// Cooperative cancellation via [`CancelToken`].
    Cancelled,
    /// Heap allocation failed while building the tape or index.
    OutOfMemory,
    /// Underlying [`crate::host::ReadAt`] host I/O error.
    Io(IoError),
    /// Downstream [`DemandSink`] returned [`crate::model::SinkAction::Abort`].
    SinkAborted,
}

impl fmt::Display for MarkdownError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ByteLimitExceeded => f.write_str("markdown input exceeds byte limit"),
            Self::DepthLimitExceeded => f.write_str("markdown nesting depth limit exceeded"),
            Self::NodeLimitExceeded => f.write_str("markdown node limit exceeded"),
            Self::InvalidUtf8 => f.write_str("markdown input is not valid UTF-8"),
            Self::ScalarTooLong => f.write_str("markdown scalar exceeds maximum length"),
            Self::Cancelled => f.write_str("markdown parse cancelled"),
            Self::OutOfMemory => f.write_str("markdown allocation failed"),
            Self::Io(e) => write!(f, "markdown I/O error: {e}"),
            Self::SinkAborted => f.write_str("markdown parse aborted by sink"),
        }
    }
}

impl core::error::Error for MarkdownError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<MarkdownError> for SourceError {
    fn from(e: MarkdownError) -> Self {
        let kind = match e {
            MarkdownError::ByteLimitExceeded
            | MarkdownError::NodeLimitExceeded
            | MarkdownError::OutOfMemory => SourceErrorKind::OutOfMemory,
            MarkdownError::Cancelled => SourceErrorKind::Cancelled,
            MarkdownError::Io(io) => SourceErrorKind::Io(io),
            MarkdownError::DepthLimitExceeded
            | MarkdownError::InvalidUtf8
            | MarkdownError::ScalarTooLong
            | MarkdownError::SinkAborted => SourceErrorKind::Corrupt,
        };
        SourceError::new(FormatId::Markdown.name(), kind, alloc::format!("{e}"))
    }
}

/// Configuration options for parsing and scanning CommonMark / GFM documents.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MarkdownOptions {
    /// Maximum nesting depth for blockquotes, lists, and nested inline containers.
    pub max_depth: usize,
    /// Maximum total [`TreeTape`] nodes emitted before returning
    /// [`MarkdownError::NodeLimitExceeded`].
    pub max_nodes: usize,
    /// Maximum input byte length accepted before returning
    /// [`MarkdownError::ByteLimitExceeded`].
    pub max_bytes: usize,
    /// Parse leading frontmatter blocks (`---`, `+++`, `;;;`, `---json`) at byte offset 0 into
    /// `<frontmatter lang="...">` with raw unparsed body text.
    pub frontmatter: bool,
    /// Wrap top-level headings and their following body blocks in nested valid-HTML5
    /// `<section id="slug" data-level="L" data-title="...">` containers (default: `true`).
    pub group_sections: bool,
    /// Attach deduplicated GFM `id="slug"` attributes to `<h1>`..`<h6>` (default: `true`).
    pub heading_ids: bool,
    /// Record non-default Markdown spelling styles in [`TreeFacts`] (default: `true`).
    pub preserve_styles: bool,
    /// Optional explicit seed for keyed hash tables (`0` derives a deterministic per-input seed).
    pub hash_seed: u64,
}

impl Default for MarkdownOptions {
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MARKDOWN_MAX_DEPTH,
            max_nodes: DEFAULT_MARKDOWN_MAX_NODES,
            max_bytes: DEFAULT_MARKDOWN_MAX_BYTES,
            frontmatter: true,
            group_sections: true,
            heading_ids: true,
            preserve_styles: true,
            hash_seed: 0,
        }
    }
}

impl MarkdownOptions {
    /// Returns options matching flat CommonMark HTML5 output (`group_sections: false`,
    /// `heading_ids: false`).
    #[inline]
    #[must_use]
    pub fn flat() -> Self {
        Self {
            group_sections: false,
            heading_ids: false,
            ..Self::default()
        }
    }
}

/// Structural summary extracted from a Markdown document by [`inspect_markdown`] or
/// [`inspect_markdown_read_at`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MarkdownSummary {
    /// Raw frontmatter flavor (`"yaml"`, `"toml"`, or `"json"`), if present at offset 0.
    pub frontmatter_lang: Option<String>,
    /// Heading counts indexed by `level - 1` (`h1` through `h6`).
    pub headings: [usize; 6],
    /// Number of GFM pipe tables (`<table>`).
    pub tables: usize,
    /// Total number of code blocks (`<pre>`).
    pub code_blocks: usize,
    /// Distinct code-block language tags in order of first appearance.
    pub code_langs: Vec<String>,
    /// Number of checked GFM task list items.
    pub tasks_checked: usize,
    /// Number of unchecked GFM task list items.
    pub tasks_unchecked: usize,
    /// Total number of lines in the document.
    pub lines: u64,
    /// Total number of indexed top-level heading sections.
    pub sections: usize,
    /// Total inline links and autolinks detected outside exclusion zones.
    pub links: u64,
    /// Total inline images detected outside exclusion zones.
    pub images: u64,
}

impl MarkdownSummary {
    /// Constructs a [`MarkdownSummary`] from a zero-DOM [`MarkdownIndex`].
    #[must_use]
    pub fn from_index(idx: &MarkdownIndex) -> Self {
        let mut sum = Self {
            frontmatter_lang: idx.frontmatter.as_ref().map(|fm| String::from(fm.lang)),
            headings: [0; 6],
            tables: idx.tables.len(),
            code_blocks: idx.code_blocks.len(),
            code_langs: Vec::new(),
            tasks_checked: usize::try_from(idx.stats.tasks_checked).unwrap_or(usize::MAX),
            tasks_unchecked: usize::try_from(idx.stats.tasks_unchecked).unwrap_or(usize::MAX),
            lines: idx.stats.lines,
            sections: idx.headings.len(),
            links: idx.stats.links,
            images: idx.stats.images,
        };
        for h in &idx.headings {
            if (1..=6).contains(&h.level) {
                sum.headings[(h.level - 1) as usize] += 1;
            }
        }
        let mut seen: BTreeSet<&str> = BTreeSet::new();
        for cb in &idx.code_blocks {
            if !cb.lang.is_empty() && seen.insert(cb.lang.as_str()) {
                sum.code_langs.push(cb.lang.clone());
            }
        }
        sum
    }
}

/// Parses CommonMark / GFM bytes into a `MARKUP_TREE` [`TreeTape`] and optional [`TreeFacts`].
pub fn parse_markdown(src: &[u8]) -> Result<(TreeTape<'_>, Option<TreeFacts>), MarkdownError> {
    parse_markdown_with_options(src, &MarkdownOptions::default(), &NeverCancel)
}

/// Parses CommonMark / GFM bytes using explicit [`MarkdownOptions`] and [`CancelToken`].
pub fn parse_markdown_with_options<'src>(
    src: &'src [u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(TreeTape<'src>, Option<TreeFacts>), MarkdownError> {
    parser::parse_markdown_tape(src, opts, cancel)
}

/// Streams CommonMark / GFM parse events directly into any [`DemandSink`], honoring `CAN_SKIP`,
/// `SkipSubtree`, `SkipRestOfContainer`, `Stop`, and `Abort`.
pub fn parse_markdown_with_sink<S: DemandSink>(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    sink: &mut S,
) -> Result<usize, MarkdownError> {
    parser::parse_markdown_into_sink(src, opts, cancel, sink)
}

/// Validates CommonMark / GFM bytes in O(1) RAM without allocating a [`TreeTape`].
pub fn validate_markdown(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(), MarkdownError> {
    validate_markdown_read_at(&SliceReadAt::new(src), opts, cancel)
}

/// Inspects a Markdown document via zero-DOM streaming scan and returns its [`MarkdownSummary`].
pub fn inspect_markdown(src: &[u8]) -> Result<MarkdownSummary, MarkdownError> {
    let idx = scan_markdown_bytes(src, &MarkdownOptions::default(), &NeverCancel)?;
    Ok(MarkdownSummary::from_index(&idx))
}
