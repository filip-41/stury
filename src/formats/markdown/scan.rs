//! Zero-DOM streaming Markdown scanner, O(1)-RAM validator, and structural index backed by the
//! unified `BlockMachine` (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::ops::Range;

use crate::host::{CancelToken, ReadAt, SliceReadAt};
use crate::kern::markdown as kern_md;

pub(super) use super::block::is_blank;
use super::block::{
    BlockMachine, BlockSink, ContainerFrame, ContainerKind, FrontmatterKind, HtmlBlockType,
    LineMeta, MAX_FRONTMATTER_BYTES, SlugDedupTable, TAB_SIZE, ValidateBlockSink, derive_hash_seed,
    is_frontmatter_body_valid, parse_table_delim, run_block_machine_read_at, split_fence_info,
    split_table_row,
};
#[cfg(feature = "__columnar")]
pub(super) use super::block::{
    strip_blockquote_prefix_at, strip_indent_cols, strip_indent_cols_counted,
};
use super::inline::BacktickLastPos;
use super::inline_fast::{InlineScratch, extract_plain_text};
use super::{MarkdownError, MarkdownOptions, MarkdownSummary};

/// Heading syntax style detected by the streaming scanner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeadingStyle {
    /// ATX heading (`#`..`######`).
    Atx,
    /// Setext underlined heading (`===` / `---`).
    Setext,
}

/// Byte and line location of a leading frontmatter block (`---`, `+++`, `;;;`, `---json`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrontmatterSpan {
    /// Frontmatter flavor (`"yaml"`, `"toml"`, or `"json"`).
    pub lang: &'static str,
    /// Start byte offset of opening delimiter line in the source.
    pub byte_start: u64,
    /// Exclusive end byte offset immediately past the closing delimiter line.
    pub byte_end: u64,
    /// Start byte offset of inner frontmatter payload.
    pub body_start: u64,
    /// Exclusive end byte offset of inner frontmatter payload.
    pub body_end: u64,
    /// 1-based line number of opening delimiter.
    pub line_start: u32,
    /// 1-based line number of closing delimiter.
    pub line_end: u32,
}

/// Indexed top-level heading and its enclosing section span.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HeadingEntry {
    /// Heading level (`1..=6`).
    pub level: u8,
    /// Heading syntax (`Atx` or `Setext`).
    pub style: HeadingStyle,
    /// Zero-based start byte offset of the heading line.
    pub byte_start: u64,
    /// Exclusive end byte offset of the heading line (or Setext underline line).
    pub byte_end: u64,
    /// Exclusive end byte offset of the section (next heading with `level <= self.level`, or EOF).
    pub section_end: u64,
    /// 1-based start line number of the heading.
    pub line_start: u32,
    /// 1-based end line number of the heading (or Setext underline).
    pub line_end: u32,
    /// Start byte offset of raw heading text.
    pub title_start: u64,
    /// Exclusive end byte offset of raw heading text.
    pub title_end: u64,
    /// Plain-text heading title (inline formatting stripped).
    pub title: String,
    /// Deduplicated GFM anchor slug (`slug`, `slug-1`, `slug-2`, ...).
    pub slug: String,
    /// Index of enclosing parent heading in [`MarkdownIndex::headings`], if any.
    pub parent_idx: Option<usize>,
    /// Number of code blocks directly inside this section.
    pub code_block_count: u32,
    /// Number of GFM tables directly inside this section.
    pub table_count: u32,
    /// Number of checked GFM task list items (`- [x]`) directly inside this section.
    pub task_checked_count: u32,
    /// Number of unchecked GFM task list items (`- [ ]`) directly inside this section.
    pub task_unchecked_count: u32,
    /// Approximate count of inline links and images directly inside this section.
    pub link_count: u32,
}

/// Indexed fenced or indented code block span.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodeBlockSpan {
    /// Primary language token (split on whitespace and `,`, e.g. `"rust"` for `"rust,no_run"`).
    pub lang: String,
    /// Remainder of the info string after the primary language token (e.g. `"no_run"`).
    pub info: String,
    /// Opening delimiter character (`` b'`' ``, `b'~'`, or `b' '` for 4-space indented code).
    pub fence_char: u8,
    /// Start byte offset of the code block.
    pub byte_start: u64,
    /// Exclusive end byte offset of the code block.
    pub byte_end: u64,
    /// Start byte offset of inner code payload.
    pub body_start: u64,
    /// Exclusive end byte offset of inner code payload.
    pub body_end: u64,
    /// 1-based start line number.
    pub line_start: u32,
    /// 1-based end line number.
    pub line_end: u32,
    /// Active enclosing section index in [`MarkdownIndex::headings`], if any.
    pub section_idx: Option<usize>,
    /// Start offset into [`MarkdownIndex::code_prefix_ops`] (`0` when top-level).
    pub(crate) prefix_off: u32,
    /// Number of prefix-strip opcodes in [`MarkdownIndex::code_prefix_ops`] (`0` when top-level).
    pub(crate) prefix_len: u16,
    /// Leading indent columns stripped from top-level code body lines (`0..=3` for fenced code,
    /// `4` for top-level indented code; `0` when container-nested ops live in `code_prefix_ops`).
    pub strip_cols: u16,
    /// `true` when `body_start` was already advanced past line 1's container markers + 4-col code
    /// indent (so lines 2+ replay `code_prefix_ops` while line 1 is emitted verbatim).
    pub(crate) first_line_stripped: bool,
    /// Residual virtual spaces (`0..=3`) left over from a partially consumed `\t` on line 1 when
    /// `first_line_stripped` is `true`, prepended before `body_start` when rendering code bodies.
    pub(crate) first_line_lead_spaces: u8,
}

/// Indexed GFM pipe table span.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableSpan {
    /// Number of columns declared by the table header/delimiter row.
    pub col_count: u16,
    /// Number of body rows (excluding header and delimiter rows).
    pub row_count: u32,
    /// Trimmed header cell text previews.
    pub headers: Vec<String>,
    /// Start byte offset of the header row.
    pub byte_start: u64,
    /// Exclusive end byte offset of the final table row.
    pub byte_end: u64,
    /// 1-based start line number.
    pub line_start: u32,
    /// 1-based end line number.
    pub line_end: u32,
    /// Active enclosing section index in [`MarkdownIndex::headings`], if any.
    pub section_idx: Option<usize>,
}

/// Document-level structural statistics gathered in a single streaming pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MarkdownStats {
    /// Total number of lines in the document.
    pub lines: u64,
    /// Total byte length of the document.
    pub bytes: u64,
    /// Total top-level structural blocks counted.
    pub blocks: u64,
    /// Checked GFM task list items (`- [x]`).
    pub tasks_checked: u64,
    /// Unchecked GFM task list items (`- [ ]`).
    pub tasks_unchecked: u64,
    /// Inline links and autolinks detected outside code/comment/raw-HTML exclusion zones.
    pub links: u64,
    /// Inline images detected outside code/comment/raw-HTML exclusion zones.
    pub images: u64,
    /// Maximum blockquote/list container nesting depth encountered.
    pub max_depth: usize,
}

/// Zero-DOM streaming structural index produced by [`scan_markdown_bytes`] /
/// [`scan_markdown_read_at`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MarkdownIndex {
    /// Optional leading frontmatter span.
    pub frontmatter: Option<FrontmatterSpan>,
    /// Top-level headings with hierarchical parent links and exact section byte spans.
    pub headings: Vec<HeadingEntry>,
    /// Fenced and indented code blocks in document order.
    pub code_blocks: Vec<CodeBlockSpan>,
    /// GFM pipe tables in document order.
    pub tables: Vec<TableSpan>,
    /// Aggregate document statistics.
    pub stats: MarkdownStats,
    /// Compact outer-to-inner container prefix-strip opcodes referenced by [`CodeBlockSpan`].
    /// Empty (`0` bytes) when all code blocks are top-level.
    /// Encoding: `0` = strip one blockquote `>` prefix; `1..=255` = strip that many indent columns.
    pub(crate) code_prefix_ops: Vec<u8>,
    /// Checked GFM task items before the first heading (preamble).
    pub(crate) preamble_tasks_checked: u32,
    /// Unchecked GFM task items before the first heading (preamble).
    pub(crate) preamble_tasks_unchecked: u32,
    /// Approximate inline links/images before the first heading (preamble).
    pub(crate) preamble_link_count: u32,
}

impl MarkdownIndex {
    /// Returns the outer-to-inner container prefix-strip opcodes for `cb` (empty for top-level).
    #[cfg(any(feature = "__columnar", test))]
    #[inline]
    pub(crate) fn code_prefix_ops(&self, cb: &CodeBlockSpan) -> &[u8] {
        let len = usize::from(cb.prefix_len);
        if len == 0 {
            return &[];
        }
        let off = cb.prefix_off as usize;
        self.code_prefix_ops.get(off..off + len).unwrap_or(&[])
    }
    /// Builds the full `" > "`-separated heading path for `heading_idx` (e.g.
    /// `"Guide > Install > Linux"`).
    #[must_use]
    pub fn heading_path(&self, heading_idx: usize) -> String {
        let mut chain = Vec::new();
        let mut cur = Some(heading_idx);
        let mut guard = 0usize;
        while let Some(idx) = cur {
            if guard >= 8 || idx >= self.headings.len() {
                break;
            }
            guard += 1;
            chain.push(self.headings[idx].title.as_str());
            cur = self.headings[idx].parent_idx;
        }
        chain.reverse();
        let mut out = String::new();
        for (i, part) in chain.iter().enumerate() {
            if i > 0 {
                out.push_str(" > ");
            }
            out.push_str(part);
        }
        out
    }

    /// Computes the inclusive 1-based ending line number of each heading's section subtree.
    #[must_use]
    pub fn section_line_ends(&self) -> Vec<u64> {
        let n = self.headings.len();
        let default_end = self.stats.lines.max(1);
        let mut line_ends = vec![default_end; n];
        let mut stack: Vec<usize> = Vec::with_capacity(6);
        for (i, h) in self.headings.iter().enumerate() {
            while let Some(&top) = stack.last() {
                if self.headings[top].level >= h.level {
                    stack.pop();
                    let end_l = u64::from(h.line_start)
                        .saturating_sub(1)
                        .max(u64::from(self.headings[top].line_end));
                    line_ends[top] = end_l;
                } else {
                    break;
                }
            }
            stack.push(i);
        }
        for top in stack {
            line_ends[top] = self.stats.lines.max(u64::from(self.headings[top].line_end));
        }
        line_ends
    }
}

/// Zero-copy CommonMark §2.2 line splitter recognizing `\r\n`, `\n`, and standalone `\r`.
#[cfg(feature = "__columnar")]
pub(super) struct MdLines<'a>(&'a str);

#[cfg(feature = "__columnar")]
impl<'a> MdLines<'a> {
    #[inline]
    pub(super) const fn new(s: &'a str) -> Self {
        Self(s)
    }
}

#[cfg(feature = "__columnar")]
impl<'a> Iterator for MdLines<'a> {
    type Item = &'a str;

    #[inline]
    fn next(&mut self) -> Option<&'a str> {
        if self.0.is_empty() {
            return None;
        }
        let ls = kern_md::scan_line_end(self.0.as_bytes());
        let line = &self.0[..ls.content_len];
        self.0 = &self.0[ls.total_len..];
        Some(line)
    }
}

#[cfg(feature = "__columnar")]
#[inline]
pub(super) fn has_inline_markup(s: &str) -> bool {
    kern_md::scan_ascii_class_64(s.as_bytes(), &kern_md::LUT_INLINE_GFM) != 0 || s.len() > 64
}

fn extract_heading_plain_text(scratch: &mut Option<InlineScratch>, raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    if raw.len() <= 64
        && kern_md::scan_ascii_class_64(raw.as_bytes(), &kern_md::LUT_INLINE_GFM) == 0
    {
        return String::from(raw);
    }
    let sc = scratch.get_or_insert_with(InlineScratch::new);
    let mut out = String::with_capacity(raw.len());
    extract_plain_text(sc, raw, None, None, &mut out);
    out
}

// ---------------------------------------------------------------------------
// IndexBlockSink driven by unified BlockMachine
// ---------------------------------------------------------------------------

struct OpenCode {
    span: CodeBlockSpan,
    saw_body: bool,
    last_nonblank_end: u64,
    last_nonblank_line: u32,
}

struct OpenTable {
    span: TableSpan,
    saw_header: bool,
}

struct IndexBlockSink {
    index: MarkdownIndex,
    slugs: SlugDedupTable,
    section_stack: Vec<usize>,
    cur_depth: usize,
    open_code: Option<OpenCode>,
    open_table: Option<OpenTable>,
    /// Bounded preview of the current paragraph lines for Setext title & table header promotion.
    para_lines: Vec<(String, LineMeta)>,
    para_bytes: usize,
    para_line_count: u32,
    para_link_delta: u32,
    para_link_sec: Option<usize>,
    max_lines_seen: u32,
    inline_scratch: Option<InlineScratch>,
}

impl IndexBlockSink {
    fn new(hash_seed: u64) -> Self {
        Self {
            index: MarkdownIndex::default(),
            slugs: SlugDedupTable::new(32, hash_seed),
            section_stack: Vec::with_capacity(6),
            cur_depth: 0,
            open_code: None,
            open_table: None,
            para_lines: Vec::new(),
            para_bytes: 0,
            para_line_count: 0,
            para_link_delta: 0,
            para_link_sec: None,
            max_lines_seen: 0,
            inline_scratch: None,
        }
    }

    #[inline]
    fn active_section(&self) -> Option<usize> {
        self.section_stack.last().copied()
    }

    #[inline]
    fn record_link_delta(&mut self, delta: u32) {
        if delta > 0 {
            if let Some(si) = self.active_section() {
                self.index.headings[si].link_count =
                    self.index.headings[si].link_count.saturating_add(delta);
            } else {
                self.index.preamble_link_count =
                    self.index.preamble_link_count.saturating_add(delta);
            }
        }
    }

    fn count_and_record_links(&mut self, text: &str) -> u32 {
        let before = self
            .index
            .stats
            .links
            .saturating_add(self.index.stats.images);
        count_line_links_images(text, &mut self.index.stats);
        let delta = u32::try_from(
            self.index
                .stats
                .links
                .saturating_add(self.index.stats.images)
                .saturating_sub(before),
        )
        .unwrap_or(u32::MAX);
        self.record_link_delta(delta);
        delta
    }

    #[allow(clippy::too_many_arguments)]
    fn push_heading(
        &mut self,
        level: u8,
        style: HeadingStyle,
        raw_title: &str,
        byte_start: u64,
        byte_end: u64,
        line_start: u32,
        line_end: u32,
        title_start: u64,
        title_end: u64,
    ) {
        while let Some(&top_idx) = self.section_stack.last() {
            if self.index.headings[top_idx].level < level {
                break;
            }
            self.section_stack.pop();
            self.index.headings[top_idx].section_end = byte_start;
        }
        let parent_idx = self.section_stack.last().copied();
        let title = extract_heading_plain_text(&mut self.inline_scratch, raw_title);
        let (so, sl) = self.slugs.intern_title(&title);
        let slug = String::from(self.slugs.get_str(so, sl));
        let idx = self.index.headings.len();
        self.index.headings.push(HeadingEntry {
            level,
            style,
            byte_start,
            byte_end,
            section_end: byte_end,
            line_start,
            line_end,
            title_start,
            title_end,
            title,
            slug,
            parent_idx,
            code_block_count: 0,
            table_count: 0,
            task_checked_count: 0,
            task_unchecked_count: 0,
            link_count: 0,
        });
        self.section_stack.push(idx);
    }

    fn finalize(&mut self, total_len: u64) {
        while let Some(top_idx) = self.section_stack.pop() {
            self.index.headings[top_idx].section_end = total_len;
        }
        self.index.stats.bytes = total_len;
        self.index.stats.lines = u64::from(self.max_lines_seen);
    }
}

fn push_code_prefix_ops(
    ops: &mut Vec<u8>,
    containers: &[ContainerFrame],
    trailing_indent: usize,
) -> Result<(u32, u16), MarkdownError> {
    if containers.is_empty() {
        return Ok((0, 0));
    }
    let off = u32::try_from(ops.len()).map_err(|_| MarkdownError::DepthLimitExceeded)?;
    let start = ops.len();
    for frame in containers {
        match frame.kind {
            ContainerKind::BlockQuote => ops.push(0),
            ContainerKind::List { .. } => {}
            ContainerKind::ListItem {
                required_indent, ..
            } => {
                let mut rem = usize::from(required_indent);
                while rem > 0 {
                    let step = rem.min(255);
                    ops.push(step as u8);
                    rem -= step;
                }
            }
            ContainerKind::FootnoteDef => ops.push(TAB_SIZE as u8),
        }
    }
    let mut rem = trailing_indent;
    while rem > 0 {
        let step = rem.min(255);
        ops.push(step as u8);
        rem -= step;
    }
    let len = u16::try_from(ops.len() - start).map_err(|_| MarkdownError::DepthLimitExceeded)?;
    Ok((off, len))
}

impl BlockSink for IndexBlockSink {
    #[inline]
    fn wants_ref_defs(&self) -> bool {
        true
    }

    #[inline]
    fn on_line_count(&mut self, lines: u32) {
        self.max_lines_seen = self.max_lines_seen.max(lines);
    }

    fn on_container_open(
        &mut self,
        kind: ContainerKind,
        _label: &str,
        meta: LineMeta,
    ) -> Result<u32, MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        if !matches!(kind, ContainerKind::ListItem { .. }) {
            self.cur_depth += 1;
            self.index.stats.max_depth = self.index.stats.max_depth.max(self.cur_depth);
            if self.cur_depth == 1 {
                self.index.stats.blocks += 1;
            }
        }
        Ok(0)
    }

    fn on_container_close(
        &mut self,
        _id: u32,
        kind: ContainerKind,
        _end_byte: u64,
    ) -> Result<(), MarkdownError> {
        if !matches!(kind, ContainerKind::ListItem { .. }) {
            self.cur_depth = self.cur_depth.saturating_sub(1);
        }
        Ok(())
    }

    fn on_task_item(&mut self, _item_id: u32, checked: bool, meta: LineMeta) {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        let sec = self.active_section();
        if checked {
            self.index.stats.tasks_checked += 1;
            if let Some(si) = sec {
                self.index.headings[si].task_checked_count =
                    self.index.headings[si].task_checked_count.saturating_add(1);
            } else {
                self.index.preamble_tasks_checked =
                    self.index.preamble_tasks_checked.saturating_add(1);
            }
        } else {
            self.index.stats.tasks_unchecked += 1;
            if let Some(si) = sec {
                self.index.headings[si].task_unchecked_count = self.index.headings[si]
                    .task_unchecked_count
                    .saturating_add(1);
            } else {
                self.index.preamble_tasks_unchecked =
                    self.index.preamble_tasks_unchecked.saturating_add(1);
            }
        }
    }

    fn on_atx_heading(
        &mut self,
        depth: usize,
        level: u8,
        content: &str,
        title_off: usize,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 {
            self.index.stats.blocks += 1;
            let ts = (meta.byte_start + title_off as u64).min(meta.byte_end);
            let te = (ts + content.len() as u64).min(meta.byte_end);
            self.push_heading(
                level,
                HeadingStyle::Atx,
                content,
                meta.byte_start,
                meta.next_byte,
                meta.line_num,
                meta.line_num,
                ts,
                te,
            );
        }
        let _ = self.count_and_record_links(content);
        Ok(())
    }

    fn on_thematic_break(&mut self, depth: usize, meta: LineMeta) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 {
            self.index.stats.blocks += 1;
        }
        Ok(())
    }

    fn on_fence_open(
        &mut self,
        depth: usize,
        containers: &[ContainerFrame],
        findent: usize,
        fence_char: u8,
        _fence_len: usize,
        info: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 {
            self.index.stats.blocks += 1;
        }
        let (lang, extra) = split_fence_info(info);
        let section_idx = self.active_section();
        if let Some(si) = section_idx {
            self.index.headings[si].code_block_count += 1;
        }
        let (prefix_off, prefix_len) =
            push_code_prefix_ops(&mut self.index.code_prefix_ops, containers, findent)?;
        let strip_cols = if prefix_len == 0 { findent as u16 } else { 0 };
        self.open_code = Some(OpenCode {
            span: CodeBlockSpan {
                lang,
                info: extra,
                fence_char,
                byte_start: meta.byte_start,
                byte_end: meta.next_byte,
                body_start: meta.next_byte,
                body_end: meta.next_byte,
                line_start: meta.line_num,
                line_end: meta.line_num,
                section_idx,
                prefix_off,
                prefix_len,
                strip_cols,
                first_line_stripped: false,
                first_line_lead_spaces: 0,
            },
            saw_body: false,
            last_nonblank_end: meta.next_byte,
            last_nonblank_line: meta.line_num,
        });
        Ok(())
    }

    fn on_fence_line(&mut self, _text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        if let Some(ref mut oc) = self.open_code {
            oc.saw_body = true;
            oc.span.body_end = meta.next_byte;
            oc.span.byte_end = meta.next_byte;
            oc.span.line_end = meta.line_num;
        }
        Ok(())
    }

    fn on_fence_close(&mut self, end_byte: u64, end_line: u32) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(end_line);
        if let Some(mut oc) = self.open_code.take() {
            if !oc.saw_body {
                oc.span.body_end = oc.span.body_start;
            }
            oc.span.byte_end = oc.span.byte_end.max(end_byte);
            oc.span.line_end = oc.span.line_end.max(end_line);
            self.index.code_blocks.push(oc.span);
        }
        Ok(())
    }

    fn on_indented_code_open(
        &mut self,
        depth: usize,
        containers: &[ContainerFrame],
        first_line_body_off: usize,
        first_line_lead_spaces: u8,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 {
            self.index.stats.blocks += 1;
        }
        let section_idx = self.active_section();
        if let Some(si) = section_idx {
            self.index.headings[si].code_block_count += 1;
        }
        let (prefix_off, prefix_len) =
            push_code_prefix_ops(&mut self.index.code_prefix_ops, containers, 4)?;
        let (body_start, strip_cols, first_line_stripped, lead_spaces) = if prefix_len == 0 {
            (meta.byte_start, 4u16, false, 0u8)
        } else {
            (
                meta.byte_start.saturating_add(first_line_body_off as u64),
                0u16,
                true,
                first_line_lead_spaces,
            )
        };
        self.open_code = Some(OpenCode {
            span: CodeBlockSpan {
                lang: String::new(),
                info: String::new(),
                fence_char: b' ',
                byte_start: meta.byte_start,
                byte_end: meta.next_byte,
                body_start,
                body_end: meta.next_byte,
                line_start: meta.line_num,
                line_end: meta.line_num,
                section_idx,
                prefix_off,
                prefix_len,
                strip_cols,
                first_line_stripped,
                first_line_lead_spaces: lead_spaces,
            },
            saw_body: false,
            last_nonblank_end: meta.next_byte,
            last_nonblank_line: meta.line_num,
        });
        Ok(())
    }

    fn on_indented_code_line(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        if let Some(ref mut oc) = self.open_code {
            oc.saw_body = true;
            if !is_blank(text) {
                oc.last_nonblank_end = meta.next_byte;
                oc.last_nonblank_line = meta.line_num;
            }
        }
        Ok(())
    }

    fn on_indented_code_close(
        &mut self,
        _end_byte: u64,
        _end_line: u32,
    ) -> Result<(), MarkdownError> {
        if let Some(mut oc) = self.open_code.take() {
            oc.span.body_end = oc.last_nonblank_end;
            oc.span.byte_end = oc.last_nonblank_end;
            oc.span.line_end = oc.last_nonblank_line;
            self.index.code_blocks.push(oc.span);
        }
        Ok(())
    }

    fn on_html_block_open(
        &mut self,
        depth: usize,
        _kind: HtmlBlockType,
        _first_line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 {
            self.index.stats.blocks += 1;
        }
        Ok(())
    }

    fn on_paragraph_line(
        &mut self,
        depth: usize,
        text: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if self.para_line_count == 0 {
            if depth == 0 {
                self.index.stats.blocks += 1;
            }
            self.para_link_sec = self.active_section();
            self.para_link_delta = 0;
        }
        self.para_line_count = self.para_line_count.saturating_add(1);
        let delta = self.count_and_record_links(text);
        self.para_link_delta = self.para_link_delta.saturating_add(delta);
        const MAX_SETEXT_PREVIEW: usize = 4 * 1024;
        if self.para_bytes < MAX_SETEXT_PREVIEW {
            self.para_bytes += text.len();
            self.para_lines.push((String::from(text), meta));
        }
        Ok(())
    }

    fn on_paragraph_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        self.para_lines.clear();
        self.para_bytes = 0;
        self.para_line_count = 0;
        self.para_link_delta = 0;
        self.para_link_sec = None;
        Ok(())
    }

    fn on_setext_heading(
        &mut self,
        depth: usize,
        level: u8,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        let saved_delta = self.para_link_delta;
        let saved_sec = self.para_link_sec;
        if depth == 0 && !self.para_lines.is_empty() {
            if saved_delta > 0 {
                if let Some(si) = saved_sec {
                    self.index.headings[si].link_count = self.index.headings[si]
                        .link_count
                        .saturating_sub(saved_delta);
                } else {
                    self.index.preamble_link_count =
                        self.index.preamble_link_count.saturating_sub(saved_delta);
                }
            }
            let first = &self.para_lines[0].1;
            let last = &self.para_lines[self.para_lines.len() - 1].1;
            let mut joined = String::new();
            for (i, (s, _)) in self.para_lines.iter().enumerate() {
                if i > 0 {
                    joined.push('\n');
                }
                joined.push_str(s.trim_matches([' ', '\t']));
            }
            self.push_heading(
                level,
                HeadingStyle::Setext,
                &joined,
                first.byte_start,
                meta.next_byte,
                first.line_num,
                meta.line_num,
                first.byte_start,
                last.byte_end,
            );
            self.record_link_delta(saved_delta);
        }
        self.para_lines.clear();
        self.para_bytes = 0;
        self.para_line_count = 0;
        self.para_link_delta = 0;
        self.para_link_sec = None;
        Ok(())
    }

    fn on_table_open(
        &mut self,
        depth: usize,
        delim_line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        self.index.stats.max_depth = self.index.stats.max_depth.max(depth);
        if depth == 0 && self.para_line_count > 1 {
            self.index.stats.blocks += 1;
        }
        self.para_lines.clear();
        self.para_bytes = 0;
        self.para_line_count = 0;
        self.para_link_delta = 0;
        self.para_link_sec = None;
        if depth != 0 {
            self.open_table = None;
            return Ok(());
        }
        let col_count =
            parse_table_delim(delim_line).map_or(0, |a| a.len().min(u16::MAX as usize) as u16);
        let section_idx = self.active_section();
        if let Some(si) = section_idx {
            self.index.headings[si].table_count += 1;
        }
        self.open_table = Some(OpenTable {
            span: TableSpan {
                col_count,
                row_count: 0,
                headers: Vec::new(),
                byte_start: meta.byte_start,
                byte_end: meta.byte_end,
                line_start: meta.line_num,
                line_end: meta.line_num,
                section_idx,
            },
            saw_header: false,
        });
        Ok(())
    }

    fn on_table_row(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.max_lines_seen = self.max_lines_seen.max(meta.line_num);
        let Some(mut ot) = self.open_table.take() else {
            return Ok(());
        };
        if !ot.saw_header {
            ot.saw_header = true;
            let cells = split_table_row(text);
            ot.span.headers = cells.into_iter().map(|c| c.into_owned()).collect();
            ot.span.byte_start = ot.span.byte_start.min(meta.byte_start);
            ot.span.line_start = ot.span.line_start.min(meta.line_num);
        } else {
            let _ = self.count_and_record_links(text);
            ot.span.row_count += 1;
            ot.span.byte_end = meta.byte_end;
            ot.span.line_end = meta.line_num;
        }
        self.open_table = Some(ot);
        Ok(())
    }

    fn on_table_close(&mut self, end_byte: u64, end_line: u32) -> Result<(), MarkdownError> {
        if let Some(mut ot) = self.open_table.take() {
            ot.span.byte_end = ot.span.byte_end.max(end_byte);
            ot.span.line_end = ot.span.line_end.max(end_line);
            self.index.tables.push(ot.span);
        }
        Ok(())
    }
}

/// Fast single-pass approximate link/image counter over one prose line (skipping backtick code
/// spans), keeping `scan_markdown_read_at` well above 250 MiB/s with zero heap allocations.
fn count_line_links_images(line: &str, stats: &mut MarkdownStats) {
    let bytes = line.as_bytes();
    if kern_md::memchr3_byte(b'[', b'<', b':', bytes).is_none() {
        return;
    }
    let mut i = 0usize;
    let n = bytes.len();
    let mut cached_rbracket: usize = 0;
    let mut no_more_gt = false;
    let mut no_more_rparen = false;
    let mut bt_last: Option<Box<BacktickLastPos>> = None;
    let find_rbracket = |from: usize, cache: &mut usize| -> Option<usize> {
        if *cache == usize::MAX {
            return None;
        }
        if *cache > 0 && *cache > from {
            return Some(*cache - 1);
        }
        match kern_md::memchr_byte(b']', &bytes[from..]) {
            Some(rel) => {
                let pos = from + rel;
                *cache = pos + 1;
                Some(pos)
            }
            None => {
                *cache = usize::MAX;
                None
            }
        }
    };
    while i < n {
        match bytes[i] {
            b'\\' if i + 1 < n => i += 2,
            b'`' => {
                let run = kern_md::count_byte_run(&bytes[i..], b'`');
                i += run;
                if let Some(ref bt) = bt_last
                    && !bt.has_closing(i, run)
                {
                    continue;
                }
                let mut j = i;
                let mut found = None;
                while let Some(rel) = kern_md::memchr_byte(b'`', &bytes[j..]) {
                    let p = j + rel;
                    let k = p + kern_md::count_byte_run(&bytes[p..], b'`');
                    if k - p == run {
                        found = Some(k);
                        break;
                    }
                    j = k;
                }
                if let Some(end) = found {
                    i = end;
                } else if bt_last.is_none() {
                    bt_last = Some(Box::new(BacktickLastPos::build_from(bytes, i)));
                }
            }
            b'!' if bytes.get(i + 1) == Some(&b'[') => {
                if let Some(close) = find_rbracket(i + 2, &mut cached_rbracket)
                    && bytes
                        .get(close + 1)
                        .is_some_and(|&c| c == b'(' || c == b'[')
                {
                    stats.images += 1;
                    if bytes[close + 1] == b'(' && !no_more_rparen {
                        if let Some(p_end) = kern_md::memchr_byte(b')', &bytes[close + 2..]) {
                            i = close + 2 + p_end + 1;
                            continue;
                        }
                        no_more_rparen = true;
                    }
                }
                i += 2;
            }
            b'[' => {
                if let Some(close) = find_rbracket(i + 1, &mut cached_rbracket)
                    && bytes.get(close + 1) == Some(&b'(')
                {
                    stats.links += 1;
                    if !no_more_rparen {
                        if let Some(p_end) = kern_md::memchr_byte(b')', &bytes[close + 2..]) {
                            i = close + 2 + p_end + 1;
                            continue;
                        }
                        no_more_rparen = true;
                    }
                }
                i += 1;
            }
            b'<' => {
                if !no_more_gt {
                    if let Some(rel) = kern_md::memchr_byte(b'>', &bytes[i + 1..]) {
                        let body = &bytes[i + 1..i + 1 + rel];
                        if !body.is_empty()
                            && !body.iter().any(|&c| c <= 0x20 || c == b'<')
                            && (body.contains(&b':') || body.contains(&b'@'))
                        {
                            stats.links += 1;
                        }
                        i = i + 1 + rel + 1;
                        continue;
                    }
                    no_more_gt = true;
                }
                i += 1;
            }
            b'h' if bytes[i..].starts_with(b"http://") || bytes[i..].starts_with(b"https://") => {
                let prev_ok =
                    i == 0 || matches!(bytes[i - 1], b' ' | b'\t' | b'(' | b'*' | b'_' | b'~');
                if prev_ok {
                    stats.links += 1;
                    while i < n && !matches!(bytes[i], b' ' | b'\t' | b')' | b'>' | b'<') {
                        i += 1;
                    }
                    continue;
                }
                i += 1;
            }
            _ => i += 1,
        }
    }
}

// ---------------------------------------------------------------------------
// Public streaming entry points
// ---------------------------------------------------------------------------

/// Scans a Markdown byte slice into a zero-DOM [`MarkdownIndex`].
pub fn scan_markdown_bytes(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<MarkdownIndex, MarkdownError> {
    let ra = SliceReadAt::new(src);
    scan_markdown_read_at(&ra, opts, cancel)
}

/// Streams a Markdown document from `ra` in bounded 64 KiB windows into a zero-DOM
/// [`MarkdownIndex`].
pub fn scan_markdown_read_at(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<MarkdownIndex, MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    let total_len = ra.len();
    if total_len > opts.max_bytes as u64 {
        return Err(MarkdownError::ByteLimitExceeded);
    }

    let hash_seed = if opts.hash_seed != 0 {
        derive_hash_seed(opts.hash_seed, total_len as usize, &[])
    } else if let Some(all) = ra.as_slice() {
        derive_hash_seed(0, all.len(), all)
    } else {
        derive_hash_seed(0, total_len as usize, &[])
    };
    let mut sink = IndexBlockSink::new(hash_seed);
    let mut start_off = 0u64;
    let mut start_line = 1u32;

    if let Some((fm, body_off, body_line)) = probe_frontmatter_read_at(ra, opts, total_len)? {
        sink.index.frontmatter = Some(fm);
        start_off = body_off;
        start_line = body_line;
        // Leave `sink.max_lines_seen = 0` so `line_shift` is not double-counted below!
    }

    let machine = BlockMachine::new(sink, opts.max_depth);
    let mut finished_sink = if start_off == 0 {
        run_block_machine_read_at(ra, opts, cancel, machine, true)?
    } else {
        let sub = SubReadAt::from_offset(ra, start_off);
        let mut s = run_block_machine_read_at(&sub, opts, cancel, machine, false)?;
        // Shift line numbers & byte offsets past frontmatter.
        let line_shift = start_line - 1;
        for h in &mut s.index.headings {
            h.byte_start += start_off;
            h.byte_end += start_off;
            h.section_end += start_off;
            h.title_start += start_off;
            h.title_end += start_off;
            h.line_start += line_shift;
            h.line_end += line_shift;
        }
        for cb in &mut s.index.code_blocks {
            cb.byte_start += start_off;
            cb.byte_end += start_off;
            cb.body_start += start_off;
            cb.body_end += start_off;
            cb.line_start += line_shift;
            cb.line_end += line_shift;
        }
        for tb in &mut s.index.tables {
            tb.byte_start += start_off;
            tb.byte_end += start_off;
            tb.line_start += line_shift;
            tb.line_end += line_shift;
        }
        s.max_lines_seen = s.max_lines_seen.saturating_add(line_shift);
        s
    };

    finished_sink.finalize(total_len);
    Ok(finished_sink.index)
}

pub(super) fn probe_frontmatter_read_at(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    total_len: u64,
) -> Result<Option<(FrontmatterSpan, u64, u32)>, MarkdownError> {
    if !opts.frontmatter || total_len == 0 {
        return Ok(None);
    }
    let init_len = total_len.min(MAX_FRONTMATTER_BYTES as u64) as usize;
    let mut owned_probe = Vec::new();
    let (probe, bom_off, fk, body_start, search_end): (
        &[u8],
        usize,
        FrontmatterKind,
        usize,
        usize,
    ) = if let Some(all) = ra.as_slice() {
        let bom_off = if all.starts_with(b"\xEF\xBB\xBF") {
            3
        } else {
            0
        };
        if bom_off >= init_len {
            return Ok(None);
        }
        let ls0 = kern_md::scan_line_end(&all[bom_off..init_len]);
        if ls0.end == kern_md::LineEnd::Eof
            || (ls0.end == kern_md::LineEnd::Cr
                && bom_off + ls0.total_len == init_len
                && (init_len as u64) < total_len)
        {
            return Ok(None);
        }
        let Ok(first_line) = core::str::from_utf8(&all[bom_off..bom_off + ls0.content_len]) else {
            return Ok(None);
        };
        let Some(fk) = FrontmatterKind::open_match(first_line) else {
            return Ok(None);
        };
        let body_start = bom_off + ls0.total_len;
        let search_end = body_start
            .saturating_add(MAX_FRONTMATTER_BYTES)
            .min(all.len());
        (all, bom_off, fk, body_start, search_end)
    } else {
        owned_probe
            .try_reserve_exact(init_len)
            .map_err(|_| MarkdownError::OutOfMemory)?;
        owned_probe.resize(init_len, 0);
        ra.read_exact_at(0, &mut owned_probe)
            .map_err(MarkdownError::Io)?;
        let bom_off = if owned_probe.starts_with(b"\xEF\xBB\xBF") {
            3
        } else {
            0
        };
        if bom_off >= owned_probe.len() {
            return Ok(None);
        }
        let ls0 = kern_md::scan_line_end(&owned_probe[bom_off..]);
        if ls0.end == kern_md::LineEnd::Eof
            || (ls0.end == kern_md::LineEnd::Cr
                && bom_off + ls0.total_len == init_len
                && (init_len as u64) < total_len)
        {
            return Ok(None);
        }
        let Ok(first_line) = core::str::from_utf8(&owned_probe[bom_off..bom_off + ls0.content_len])
        else {
            return Ok(None);
        };
        let Some(fk) = FrontmatterKind::open_match(first_line) else {
            return Ok(None);
        };
        let body_start = bom_off + ls0.total_len;
        let search_end = (body_start as u64)
            .saturating_add(MAX_FRONTMATTER_BYTES as u64)
            .min(total_len) as usize;
        if search_end > owned_probe.len() {
            let old_len = owned_probe.len();
            owned_probe
                .try_reserve_exact(search_end - old_len)
                .map_err(|_| MarkdownError::OutOfMemory)?;
            owned_probe.resize(search_end, 0);
            ra.read_exact_at(old_len as u64, &mut owned_probe[old_len..search_end])
                .map_err(MarkdownError::Io)?;
        }
        (&owned_probe, bom_off, fk, body_start, search_end)
    };
    let (close_a, close_b) = fk.close_delims();
    let mut scan = body_start;
    let mut body_lines: Vec<&str> = Vec::new();
    while scan < search_end {
        let ls = kern_md::scan_line_end(&probe[scan..search_end]);
        if (search_end as u64) < total_len && ls.end == kern_md::LineEnd::Eof {
            break;
        }
        let Ok(s) = core::str::from_utf8(&probe[scan..scan + ls.content_len]) else {
            break;
        };
        let t = s.trim_end_matches([' ', '\t']);
        let truncated_at_limit = (search_end as u64) < total_len
            && ls.end == kern_md::LineEnd::Cr
            && scan + ls.total_len == search_end;
        if !truncated_at_limit && (t == close_a || t == close_b) {
            if is_frontmatter_body_valid(fk.lang(), &body_lines) {
                let line_end = (body_lines.len() as u32) + 2;
                let byte_end = (scan + ls.total_len) as u64;
                let mut body_end = scan;
                if body_end > body_start && probe[body_end - 1] == b'\n' {
                    body_end -= 1;
                }
                if body_end > body_start && probe[body_end - 1] == b'\r' {
                    body_end -= 1;
                }
                return Ok(Some((
                    FrontmatterSpan {
                        lang: fk.lang(),
                        byte_start: bom_off as u64,
                        byte_end,
                        body_start: body_start as u64,
                        body_end: body_end as u64,
                        line_start: 1,
                        line_end,
                    },
                    byte_end,
                    line_end + 1,
                )));
            }
            break;
        }
        body_lines.push(s);
        scan += ls.total_len;
        if ls.end == kern_md::LineEnd::Eof {
            break;
        }
    }
    Ok(None)
}

pub(super) struct SubReadAt<'a> {
    inner: &'a dyn ReadAt,
    offset: u64,
    len: u64,
}

impl<'a> SubReadAt<'a> {
    #[inline]
    pub(super) fn from_offset(inner: &'a dyn ReadAt, offset: u64) -> Self {
        let start = offset.min(inner.len());
        Self {
            inner,
            offset: start,
            len: inner.len() - start,
        }
    }

    #[cfg(feature = "__columnar")]
    #[inline]
    pub(super) fn range(inner: &'a dyn ReadAt, start: u64, end: u64) -> Self {
        let clamped_end = end.min(inner.len());
        let clamped_start = start.min(clamped_end);
        Self {
            inner,
            offset: clamped_start,
            len: clamped_end - clamped_start,
        }
    }
}

impl ReadAt for SubReadAt<'_> {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
        let end = offset
            .checked_add(dst.len() as u64)
            .ok_or(crate::host::IoError::UnexpectedEof)?;
        if end > self.len {
            return Err(crate::host::IoError::UnexpectedEof);
        }
        self.inner.read_exact_at(self.offset + offset, dst)
    }

    fn as_slice(&self) -> Option<&[u8]> {
        let s = usize::try_from(self.offset).ok()?;
        let e = usize::try_from(self.offset.checked_add(self.len)?).ok()?;
        self.inner.as_slice()?.get(s..e)
    }
}

/// Validates a Markdown document from `ra` in strict O(1) RAM using the unified `BlockMachine`.
pub fn validate_markdown_read_at(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(), MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    let total_len = ra.len();
    if total_len > opts.max_bytes as u64 {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    let machine = BlockMachine::new(ValidateBlockSink, opts.max_depth);
    if let Some((_, body_off, _)) = probe_frontmatter_read_at(ra, opts, total_len)? {
        let sub = SubReadAt::from_offset(ra, body_off);
        let _ = run_block_machine_read_at(&sub, opts, cancel, machine, false)?;
    } else {
        let _ = run_block_machine_read_at(ra, opts, cancel, machine, true)?;
    }
    Ok(())
}

/// Inspects a Markdown document directly from `ra` in bounded memory via [`scan_markdown_read_at`].
pub fn inspect_markdown_read_at(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<MarkdownSummary, MarkdownError> {
    let idx = scan_markdown_read_at(ra, opts, cancel)?;
    Ok(MarkdownSummary::from_index(&idx))
}

/// Reads byte range `range` from `ra` into a bounded owned buffer for O(section) jumping via
/// [`MarkdownIndex::headings`].
pub fn read_markdown_slice(
    ra: &dyn ReadAt,
    range: Range<u64>,
    opts: &MarkdownOptions,
) -> Result<Vec<u8>, MarkdownError> {
    let total = ra.len();
    if range.start > range.end || range.end > total {
        return Err(MarkdownError::Io(crate::host::IoError::InvalidInput));
    }
    let len_u64 = range.end - range.start;
    if len_u64 > opts.max_bytes as u64 {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    let len = usize::try_from(len_u64).map_err(|_| MarkdownError::ByteLimitExceeded)?;
    let mut buf = Vec::new();
    buf.try_reserve_exact(len)
        .map_err(|_| MarkdownError::OutOfMemory)?;
    buf.resize(len, 0);
    if len > 0 {
        ra.read_exact_at(range.start, &mut buf)
            .map_err(MarkdownError::Io)?;
    }
    Ok(buf)
}
