//! CommonMark / GitHub-Flavored Markdown parser (projecting into `MARKUP_TREE`
//! [`crate::model::TreeTape`] + [`crate::model::facts::TreeFacts`]) and streaming Markdown writer
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

mod inline;
mod parser;
#[cfg(test)]
mod tests;
pub mod write;

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{CancelToken, NeverCancel};
use crate::model::facts::TreeFacts;
use crate::model::format::FormatId;
use crate::model::{NodeKind, NodeRole, SourceError, SourceErrorKind, TreeTape};

#[cfg(feature = "__columnar")]
pub use write::MarkdownBatchWriter;
pub use write::{MarkdownWriteOptions, MarkdownWriter, write_markdown};

/// Default maximum block/inline nesting depth enforced by [`parse_markdown`].
pub const DEFAULT_MARKDOWN_MAX_DEPTH: usize = 128;

/// Default maximum emitted [`TreeTape`] node count enforced by [`parse_markdown`].
pub const DEFAULT_MARKDOWN_MAX_NODES: usize = 1_000_000;

/// Default maximum input byte length enforced by [`parse_markdown`] (`256 MiB`).
pub const DEFAULT_MARKDOWN_MAX_BYTES: usize = 256 * 1024 * 1024;

/// Error returned while parsing or validating Markdown input.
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
    /// Heap allocation failed while building the tape.
    OutOfMemory,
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
        }
    }
}

impl core::error::Error for MarkdownError {}

impl From<MarkdownError> for SourceError {
    fn from(e: MarkdownError) -> Self {
        let kind = match e {
            MarkdownError::ByteLimitExceeded
            | MarkdownError::NodeLimitExceeded
            | MarkdownError::OutOfMemory => SourceErrorKind::OutOfMemory,
            MarkdownError::Cancelled => SourceErrorKind::Cancelled,
            MarkdownError::DepthLimitExceeded
            | MarkdownError::InvalidUtf8
            | MarkdownError::ScalarTooLong => SourceErrorKind::Corrupt,
        };
        SourceError::new(FormatId::Markdown.name(), kind, alloc::format!("{e}"))
    }
}

/// Configuration options for parsing CommonMark / GFM documents.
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
}

impl Default for MarkdownOptions {
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MARKDOWN_MAX_DEPTH,
            max_nodes: DEFAULT_MARKDOWN_MAX_NODES,
            max_bytes: DEFAULT_MARKDOWN_MAX_BYTES,
            frontmatter: true,
        }
    }
}

/// Structural summary extracted from a Markdown document by [`inspect_markdown`].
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

/// Validates CommonMark / GFM bytes against [`MarkdownOptions`] and [`CancelToken`].
pub fn validate_markdown(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(), MarkdownError> {
    parse_markdown_with_options(src, opts, cancel).map(|_| ())
}

/// Inspects a Markdown document and returns its structural [`MarkdownSummary`].
pub fn inspect_markdown(src: &[u8]) -> Result<MarkdownSummary, MarkdownError> {
    let (tape, _) = parse_markdown(src)?;
    Ok(summarize_tape(&tape))
}

fn summarize_tape(tape: &TreeTape<'_>) -> MarkdownSummary {
    let mut sum = MarkdownSummary::default();
    let mut seen_langs: alloc::collections::BTreeSet<String> = alloc::collections::BTreeSet::new();
    let nodes = tape.nodes();
    let mut i = 0usize;
    while i < nodes.len() {
        let n = nodes[i];
        if n.kind() != Some(NodeKind::Element) {
            i += 1;
            continue;
        }
        let attr_count = (n.lo() & 0xFFFF) as usize;
        let tag_idx = i + 1;
        let Some(tag_node) = nodes.get(tag_idx) else {
            break;
        };
        let tag = tape.raw_bytes(*tag_node).unwrap_or(&[]);
        let mut cursor = tag_idx + 1;
        let mut lang_attr: Option<&[u8]> = None;
        let mut class_attr: Option<&[u8]> = None;
        let mut input_type: Option<&[u8]> = None;
        let mut is_checked = false;
        for _ in 0..attr_count {
            let (Some(kn), Some(vn)) = (nodes.get(cursor), nodes.get(cursor + 1)) else {
                break;
            };
            if kn.role() == Some(NodeRole::Key) && vn.kind() == Some(NodeKind::Attr) {
                let k = tape.raw_bytes(*kn).unwrap_or(&[]);
                let v = tape.raw_bytes(*vn).unwrap_or(&[]);
                match k {
                    b"lang" => lang_attr = Some(v),
                    b"class" => class_attr = Some(v),
                    b"type" => input_type = Some(v),
                    b"checked" => is_checked = true,
                    _ => {}
                }
            }
            cursor += 2;
        }
        match tag {
            b"frontmatter" => {
                if sum.frontmatter_lang.is_none()
                    && let Some(l) = lang_attr
                    && let Ok(s) = core::str::from_utf8(l)
                {
                    sum.frontmatter_lang = Some(String::from(s));
                }
            }
            b"h1" => sum.headings[0] += 1,
            b"h2" => sum.headings[1] += 1,
            b"h3" => sum.headings[2] += 1,
            b"h4" => sum.headings[3] += 1,
            b"h5" => sum.headings[4] += 1,
            b"h6" => sum.headings[5] += 1,
            b"table" => sum.tables += 1,
            b"pre" => sum.code_blocks += 1,
            b"code" => {
                if let Some(cls) = class_attr
                    && let Some(rest) = cls.strip_prefix(b"language-")
                    && !rest.is_empty()
                    && let Ok(s) = core::str::from_utf8(rest)
                    && seen_langs.insert(String::from(s))
                {
                    sum.code_langs.push(String::from(s));
                }
            }
            b"input" if input_type == Some(b"checkbox") => {
                if is_checked {
                    sum.tasks_checked += 1;
                } else {
                    sum.tasks_unchecked += 1;
                }
            }
            _ => {}
        }
        i = cursor;
    }
    sum
}
