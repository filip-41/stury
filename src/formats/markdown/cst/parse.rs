//! Lossless Markdown CST construction (`parse_markdown_cst`), $O(N)$ inline link scanning,
//! and `TreeTape` projection / provenance alignment (`#![forbid(unsafe_code)]`, `no_std + alloc`).

use alloc::vec;
use alloc::vec::Vec;

use crate::host::{NeverCancel, SliceReadAt};
use crate::kern::markdown as kern_md;
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::layout::EditError;
use crate::model::cst::source::{SourceBuf, SpanRef};
use crate::model::cst::tree::{ChildId, CstBuilder, CstTree, NodeId};
use crate::model::cst::{CstLimitError, FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;
use crate::model::{DemandSink, NodeKind as NK, NodeRole, SinkAction, TapeSink, TreeTape};

use super::super::block::{
    BlockMachine, BlockSink, ContainerFrame, ContainerKind, HtmlBlockType, LineMeta, TAB_SIZE,
    parse_table_delim, run_block_machine_read_at, split_fence_info,
};
use super::super::inline_fast::try_angle_autolink;
use super::super::scan::{FrontmatterSpan, HeadingStyle, probe_frontmatter_read_at};
use super::super::{MarkdownError, MarkdownOptions, parse_markdown, parse_markdown_with_sink};
use super::{
    ITEM_PLAIN, ITEM_TASK_CHECKED, ITEM_TASK_UNCHECKED, LIST_OL, LIST_UL, SK_CODE_BLOCK,
    SK_CODE_BODY, SK_CODE_LANG, SK_FM_BODY, SK_FRONTMATTER, SK_HEADING, SK_HEADING_TEXT, SK_LINK,
    SK_LINK_HREF, SK_LINK_TEXT, SK_LINK_TITLE, SK_LIST, SK_LIST_ITEM, SK_MD_DOC, SK_PARAGRAPH,
    SK_SECTION, SK_SECTION_BODY, SK_TABLE, SK_TABLE_BODY, SK_TABLE_CELL, SK_TABLE_HEAD,
    SK_TABLE_ROW, SK_TASK_CHECK, doc_node, fm_lang_to_meta, map_md_err,
};

#[inline]
fn push_src_tok(b: &mut CstBuilder, k: TK, fl: u8, lo: usize, hi: usize) -> Result<(), EditError> {
    b.push_token(k, fl, SpanRef::source(lo, hi - lo)?, &[], &[])?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Pass-1 Span Collector over BlockMachine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct HeadingRec {
    level: u8,
    style: HeadingStyle,
    byte_start: usize,
    byte_end: usize,
    section_end: usize,
    title_start: usize,
    title_end: usize,
    parent_idx: Option<usize>,
}

#[derive(Debug, Clone)]
struct TableRowRec {
    byte_start: usize,
    byte_end: usize,
}

#[derive(Debug, Clone)]
enum BlockData {
    Table {
        header: TableRowRec,
        delim_end: usize,
        body_rows: Vec<TableRowRec>,
    },
    List {
        ordered: bool,
    },
    ListItem {
        /// Byte offset of `' '` / `'x'` / `'X'` inside `[ ]` if this is a task list item.
        check_byte: Option<usize>,
        checked: bool,
        /// Byte offset where item text starts (after marker & optional `[ ] `).
        text_start: usize,
    },
    Paragraph,
    CodeBlock {
        fence_char: u8,
        lang_start: usize,
        lang_end: usize,
        body_start: usize,
        body_end: usize,
    },
}

#[derive(Debug, Clone)]
struct BlockRec {
    start: usize,
    end: usize,
    parent_block: Option<usize>,
    data: BlockData,
}

struct OpenTableRec {
    byte_start: usize,
    delim_end: usize,
    header: Option<TableRowRec>,
    body_rows: Vec<TableRowRec>,
    byte_end: usize,
}

struct OpenCodeRec {
    fence_char: u8,
    byte_start: usize,
    byte_end: usize,
    lang_start: usize,
    lang_end: usize,
    body_start: usize,
    body_end: usize,
    saw_body: bool,
    last_nonblank_end: usize,
}

#[derive(Clone, Copy)]
enum TrackKind {
    BlockQuote,
    List,
    ListItem { required_indent: usize },
    FootnoteDef,
}

#[derive(Clone, Copy)]
struct ContainerTrack {
    block_idx: Option<usize>,
    kind: TrackKind,
    /// Physical line number when this container opened (for same-line nested containers).
    open_line: u32,
    /// Byte offset on `open_line` immediately after this container's marker/prefix.
    open_next_byte: usize,
    /// Virtual column on `open_line` immediately after this container's marker/prefix.
    open_next_col: usize,
}

struct CstSpanSink<'a> {
    src: &'a [u8],
    offset: usize,
    headings: Vec<HeadingRec>,
    section_stack: Vec<usize>,
    blocks: Vec<BlockRec>,
    container_stack: Vec<ContainerTrack>,
    open_table: Option<OpenTableRec>,
    open_code: Option<OpenCodeRec>,
    /// Current paragraph line bounds `(start, end, next_byte)`.
    para_lines: Vec<(usize, usize, usize)>,
}

impl<'a> CstSpanSink<'a> {
    fn new(src: &'a [u8], offset: usize) -> Self {
        Self {
            src,
            offset,
            headings: Vec::new(),
            section_stack: Vec::with_capacity(6),
            blocks: Vec::new(),
            container_stack: Vec::new(),
            open_table: None,
            open_code: None,
            para_lines: Vec::new(),
        }
    }

    #[inline]
    fn abs(&self, rel: u64) -> usize {
        (rel as usize)
            .saturating_add(self.offset)
            .min(self.src.len())
    }

    #[inline]
    fn active_parent_block(&self) -> Option<usize> {
        self.container_stack.iter().rev().find_map(|c| c.block_idx)
    }

    /// Computes `(block_start, marker_byte, marker_col)` for a new block/container opening on `meta`.
    /// - Same line as the top open container: all three start right after the top container's prefix.
    /// - New line: `block_start` is the line start (`abs(meta.byte_start)`), while `(marker_byte, marker_col)`
    ///   skips continuation prefixes (`>`, list-item indent, footnote indent) of open containers.
    fn opening_cursor(&self, meta: LineMeta) -> (usize, usize, usize) {
        let line_start = self.abs(meta.byte_start);
        let line_end = self.abs(meta.byte_end);
        if let Some(top) = self.container_stack.last()
            && top.open_line == meta.line_num
        {
            let same_line_block_start = if matches!(top.kind, TrackKind::List)
                && self.container_stack.len() >= 2
                && self.container_stack[self.container_stack.len() - 2].open_line != meta.line_num
            {
                line_start
            } else {
                top.open_next_byte
            };
            return (same_line_block_start, top.open_next_byte, top.open_next_col);
        }
        let mut p = line_start;
        let mut col = 0usize;
        for frame in &self.container_stack {
            match frame.kind {
                TrackKind::BlockQuote => {
                    (p, col) = skip_blockquote_marker(self.src, p, line_end, col)
                }
                TrackKind::List => {}
                TrackKind::ListItem { required_indent } => {
                    (p, col) = advance_indent_cols(self.src, p, line_end, col, required_indent);
                }
                TrackKind::FootnoteDef => {
                    (p, col) = advance_indent_cols(self.src, p, line_end, col, TAB_SIZE as usize);
                }
            }
        }
        (line_start, p, col)
    }

    fn push_heading(
        &mut self,
        level: u8,
        style: HeadingStyle,
        byte_start: usize,
        byte_end: usize,
        title_start: usize,
        title_end: usize,
    ) {
        while let Some(&top) = self.section_stack.last() {
            if self.headings[top].level < level {
                break;
            }
            self.section_stack.pop();
            self.headings[top].section_end = byte_start;
        }
        let parent_idx = self.section_stack.last().copied();
        let idx = self.headings.len();
        self.headings.push(HeadingRec {
            level,
            style,
            byte_start,
            byte_end,
            section_end: byte_end,
            title_start,
            title_end,
            parent_idx,
        });
        self.section_stack.push(idx);
    }

    fn finalize(&mut self, total_len: usize) {
        while let Some(top) = self.section_stack.pop() {
            self.headings[top].section_end = total_len;
        }
    }
}

#[inline]
fn advance_indent_cols(
    src: &[u8],
    mut p: usize,
    end: usize,
    mut col: usize,
    max_cols: usize,
) -> (usize, usize) {
    let target = col.saturating_add(max_cols);
    while p < end && col < target {
        match src[p] {
            b' ' => {
                p += 1;
                col += 1;
            }
            b'\t' => {
                let next_col = col + (4 - (col & 3));
                if next_col <= target {
                    p += 1;
                    col = next_col;
                } else {
                    break;
                }
            }
            _ => break,
        }
    }
    (p, col)
}

#[inline]
fn skip_blockquote_marker(src: &[u8], p: usize, end: usize, col: usize) -> (usize, usize) {
    let (mut q, mut c) = advance_indent_cols(src, p, end, col, 3);
    if q < end && src[q] == b'>' {
        q += 1;
        c += 1;
        if q < end && (src[q] == b' ' || (src[q] == b'\t' && (4 - (c & 3)) == 1)) {
            q += 1;
            c += 1;
        }
        return (q, c);
    }
    (p, col)
}

/// Skips one CommonMark list marker + post-marker whitespace up to `required_indent` virtual columns.
fn skip_list_item_marker(
    src: &[u8],
    start: usize,
    line_end: usize,
    start_col: usize,
    required_indent: usize,
) -> (usize, usize) {
    let (mut p, mut col) = advance_indent_cols(src, start, line_end, start_col, 3);
    if p < line_end && matches!(src[p], b'-' | b'*' | b'+') {
        p += 1;
        col += 1;
    } else {
        let d0 = p;
        while p < line_end && src[p].is_ascii_digit() {
            p += 1;
            col += 1;
        }
        if p > d0 && p < line_end && matches!(src[p], b'.' | b')') {
            p += 1;
            col += 1;
        }
    }
    let rem = start_col
        .saturating_add(required_indent)
        .saturating_sub(col);
    advance_indent_cols(src, p, line_end, col, rem)
}

/// Detects a GFM task checkbox (`[ ]`, `[x]`, `[X]`) starting at `content_start` on `line_end`.
#[inline]
fn detect_task_checkbox(
    src: &[u8],
    content_start: usize,
    line_end: usize,
) -> Option<(usize, usize)> {
    let p = content_start;
    if p + 3 <= line_end
        && src[p] == b'['
        && matches!(src[p + 1], b' ' | b'x' | b'X')
        && src[p + 2] == b']'
        && (p + 3 == line_end || matches!(src[p + 3], b' ' | b'\t'))
    {
        let check_byte = p + 1;
        let mut text_start = p + 3;
        if text_start < line_end && matches!(src[text_start], b' ' | b'\t') {
            text_start += 1;
        }
        return Some((check_byte, text_start));
    }
    None
}

/// Locates the primary language token byte span on a fenced code opening line.
fn locate_fence_lang_span(
    src: &[u8],
    line_start: usize,
    line_end: usize,
    fence_char: u8,
) -> (usize, usize) {
    let mut p = line_start;
    while p < line_end && src[p] != fence_char {
        p += 1;
    }
    while p < line_end && src[p] == fence_char {
        p += 1;
    }
    while p < line_end && matches!(src[p], b' ' | b'\t') {
        p += 1;
    }
    let ls = p;
    while p < line_end && !matches!(src[p], b' ' | b'\t' | b',') {
        p += 1;
    }
    (ls, p)
}

impl BlockSink for CstSpanSink<'_> {
    #[inline]
    fn wants_ref_defs(&self) -> bool {
        true
    }

    fn on_container_open(
        &mut self,
        kind: ContainerKind,
        _label: &str,
        meta: LineMeta,
    ) -> Result<u32, MarkdownError> {
        let line_end = self.abs(meta.byte_end);
        let end = self.abs(meta.next_byte);
        let (block_start, marker_byte, marker_col) = self.opening_cursor(meta);
        let parent_block = self.active_parent_block();
        let (rec_idx, track_kind, next_byte, next_col) = match kind {
            ContainerKind::List { ordered, .. } => {
                let idx = self.blocks.len();
                self.blocks.push(BlockRec {
                    start: block_start,
                    end,
                    parent_block,
                    data: BlockData::List { ordered },
                });
                (Some(idx), TrackKind::List, marker_byte, marker_col)
            }
            ContainerKind::ListItem {
                required_indent, ..
            } => {
                let req = usize::from(required_indent);
                let (content_byte, content_col) =
                    skip_list_item_marker(self.src, marker_byte, line_end, marker_col, req);
                let idx = self.blocks.len();
                self.blocks.push(BlockRec {
                    start: block_start,
                    end,
                    parent_block,
                    data: BlockData::ListItem {
                        check_byte: None,
                        checked: false,
                        text_start: content_byte,
                    },
                });
                (
                    Some(idx),
                    TrackKind::ListItem {
                        required_indent: req,
                    },
                    content_byte,
                    content_col,
                )
            }
            ContainerKind::BlockQuote => {
                let (nb, nc) = skip_blockquote_marker(self.src, marker_byte, line_end, marker_col);
                (None, TrackKind::BlockQuote, nb, nc)
            }
            ContainerKind::FootnoteDef => {
                let mut p = marker_byte;
                while p < line_end && self.src[p] != b':' {
                    p += 1;
                }
                if p < line_end {
                    p += 1;
                }
                while p < line_end && matches!(self.src[p], b' ' | b'\t') {
                    p += 1;
                }
                (
                    None,
                    TrackKind::FootnoteDef,
                    p,
                    marker_col + (p - marker_byte),
                )
            }
        };
        self.container_stack.push(ContainerTrack {
            block_idx: rec_idx,
            kind: track_kind,
            open_line: meta.line_num,
            open_next_byte: next_byte,
            open_next_col: next_col,
        });
        Ok(rec_idx.map_or(u32::MAX, |i| i as u32))
    }

    fn on_container_close(
        &mut self,
        id: u32,
        _kind: ContainerKind,
        end_byte: u64,
    ) -> Result<(), MarkdownError> {
        let _ = self.container_stack.pop();
        let abs_end = self.abs(end_byte);
        if id != u32::MAX
            && let Some(rec) = self.blocks.get_mut(id as usize)
        {
            rec.end = abs_end.max(rec.start);
        }
        Ok(())
    }

    fn on_task_item(&mut self, item_id: u32, checked: bool, meta: LineMeta) {
        if item_id == u32::MAX {
            return;
        }
        let line_end = self.abs(meta.byte_end);
        if let Some(rec) = self.blocks.get_mut(item_id as usize)
            && let BlockData::ListItem {
                check_byte: ref mut cb,
                checked: ref mut ck,
                text_start: ref mut ts,
            } = rec.data
            && let Some((check_pos, new_ts)) = detect_task_checkbox(self.src, *ts, line_end)
        {
            *cb = Some(check_pos);
            *ck = checked;
            *ts = new_ts;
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
        if depth == 0 {
            let bs = self.abs(meta.byte_start);
            let be = self.abs(meta.next_byte);
            let line_end = self.abs(meta.byte_end);
            let ts = (bs + title_off).min(line_end);
            let te = (ts + content.len()).min(line_end);
            self.push_heading(level, HeadingStyle::Atx, bs, be, ts, te);
        }
        Ok(())
    }

    fn on_paragraph_line(
        &mut self,
        _depth: usize,
        _text: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.para_lines.push((
            self.abs(meta.byte_start),
            self.abs(meta.byte_end),
            self.abs(meta.next_byte),
        ));
        Ok(())
    }

    fn on_paragraph_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        if let (Some(&(s, _, _)), Some(&(_, e, _))) =
            (self.para_lines.first(), self.para_lines.last())
        {
            let parent_block = self.active_parent_block();
            let skip_for_li = parent_block.is_some_and(|pb| {
                matches!(self.blocks[pb].data, BlockData::ListItem { .. })
                    && s <= self.blocks[pb].start
            });
            if !skip_for_li && s < e {
                self.blocks.push(BlockRec {
                    start: s,
                    end: e,
                    parent_block,
                    data: BlockData::Paragraph,
                });
            }
        }
        self.para_lines.clear();
        Ok(())
    }

    fn on_setext_heading(
        &mut self,
        depth: usize,
        level: u8,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        if depth == 0
            && let (Some(&(first_s, _, _)), Some(&(_, last_e, _))) =
                (self.para_lines.first(), self.para_lines.last())
        {
            let be = self.abs(meta.next_byte);
            self.push_heading(level, HeadingStyle::Setext, first_s, be, first_s, last_e);
        }
        self.para_lines.clear();
        Ok(())
    }

    fn on_table_open(
        &mut self,
        _depth: usize,
        delim_line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        if self.para_lines.len() > 1 {
            let s = self.para_lines[0].0;
            let e = self.para_lines[self.para_lines.len() - 2].1;
            let parent_block = self.active_parent_block();
            let skip_for_li = parent_block.is_some_and(|pb| {
                matches!(self.blocks[pb].data, BlockData::ListItem { .. })
                    && s <= self.blocks[pb].start
            });
            if !skip_for_li && s < e {
                self.blocks.push(BlockRec {
                    start: s,
                    end: e,
                    parent_block,
                    data: BlockData::Paragraph,
                });
            }
        }
        self.para_lines.clear();
        if parse_table_delim(delim_line).is_none() {
            self.open_table = None;
            return Ok(());
        }
        let (bs, _, _) = self.opening_cursor(meta);
        let delim_end = self.abs(meta.byte_end);
        self.open_table = Some(OpenTableRec {
            byte_start: bs,
            delim_end,
            header: None,
            body_rows: Vec::new(),
            byte_end: delim_end,
        });
        Ok(())
    }

    fn on_table_row(&mut self, _text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        let (rs, _, _) = self.opening_cursor(meta);
        let re = self.abs(meta.byte_end);
        let Some(ref mut ot) = self.open_table else {
            return Ok(());
        };
        if ot.header.is_none() {
            ot.header = Some(TableRowRec {
                byte_start: rs,
                byte_end: re,
            });
            ot.byte_start = ot.byte_start.min(rs);
        } else {
            ot.body_rows.push(TableRowRec {
                byte_start: rs,
                byte_end: re,
            });
            ot.byte_end = ot.byte_end.max(re);
        }
        Ok(())
    }

    fn on_table_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        if let Some(ot) = self.open_table.take()
            && let Some(header) = ot.header
        {
            let parent_block = self.active_parent_block();
            let end = ot.byte_end.max(self.abs(end_byte)).min(self.src.len());
            let final_end = ot.byte_end.max(ot.delim_end).min(end);
            self.blocks.push(BlockRec {
                start: ot.byte_start,
                end: final_end,
                parent_block,
                data: BlockData::Table {
                    header,
                    delim_end: ot.delim_end,
                    body_rows: ot.body_rows,
                },
            });
        }
        Ok(())
    }

    fn on_fence_open(
        &mut self,
        _depth: usize,
        _containers: &[ContainerFrame],
        _findent: usize,
        fence_char: u8,
        _fence_len: usize,
        info: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        let (bs, marker_byte, _) = self.opening_cursor(meta);
        let line_end = self.abs(meta.byte_end);
        let next_b = self.abs(meta.next_byte);
        let (lang_s, lang_e) = if split_fence_info(info).0.is_empty() {
            let (ls, _) = locate_fence_lang_span(self.src, marker_byte, line_end, fence_char);
            (ls, ls)
        } else {
            locate_fence_lang_span(self.src, marker_byte, line_end, fence_char)
        };
        self.open_code = Some(OpenCodeRec {
            fence_char,
            byte_start: bs,
            byte_end: next_b,
            lang_start: lang_s,
            lang_end: lang_e,
            body_start: next_b,
            body_end: next_b,
            saw_body: false,
            last_nonblank_end: next_b,
        });
        Ok(())
    }

    fn on_fence_line(&mut self, _text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        let nb = self.abs(meta.next_byte);
        if let Some(ref mut oc) = self.open_code {
            oc.saw_body = true;
            oc.body_end = nb;
            oc.byte_end = nb;
        }
        Ok(())
    }

    fn on_fence_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        if let Some(mut oc) = self.open_code.take() {
            if !oc.saw_body {
                oc.body_end = oc.body_start;
            }
            oc.byte_end = oc.byte_end.max(self.abs(end_byte));
            let parent_block = self.active_parent_block();
            self.blocks.push(BlockRec {
                start: oc.byte_start,
                end: oc.byte_end,
                parent_block,
                data: BlockData::CodeBlock {
                    fence_char: oc.fence_char,
                    lang_start: oc.lang_start,
                    lang_end: oc.lang_end,
                    body_start: oc.body_start,
                    body_end: oc.body_end,
                },
            });
        }
        Ok(())
    }

    fn on_indented_code_open(
        &mut self,
        _depth: usize,
        _containers: &[ContainerFrame],
        _first_line_body_off: usize,
        _first_line_lead_spaces: u8,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        let (bs, _, _) = self.opening_cursor(meta);
        let nb = self.abs(meta.next_byte);
        self.open_code = Some(OpenCodeRec {
            fence_char: b' ',
            byte_start: bs,
            byte_end: nb,
            lang_start: bs,
            lang_end: bs,
            body_start: bs,
            body_end: nb,
            saw_body: true,
            last_nonblank_end: nb,
        });
        Ok(())
    }

    fn on_indented_code_line(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        let nb = self.abs(meta.next_byte);
        if let Some(ref mut oc) = self.open_code
            && !super::super::block::is_blank(text)
        {
            oc.last_nonblank_end = nb;
        }
        Ok(())
    }

    fn on_indented_code_close(
        &mut self,
        _end_byte: u64,
        _end_line: u32,
    ) -> Result<(), MarkdownError> {
        if let Some(oc) = self.open_code.take() {
            let parent_block = self.active_parent_block();
            self.blocks.push(BlockRec {
                start: oc.byte_start,
                end: oc.last_nonblank_end,
                parent_block,
                data: BlockData::CodeBlock {
                    fence_char: b' ',
                    lang_start: oc.byte_start,
                    lang_end: oc.byte_start,
                    body_start: oc.byte_start,
                    body_end: oc.last_nonblank_end,
                },
            });
        }
        Ok(())
    }

    fn on_html_block_open(
        &mut self,
        _depth: usize,
        _kind: HtmlBlockType,
        _first_line: &str,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Strictly O(N) Inline Link & Table Cell Byte-Span Scanners
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
struct LinkSpan {
    outer_start: usize,
    outer_end: usize,
    /// `None` for autolinks `<https://...>`.
    text: Option<(usize, usize)>,
    href: (usize, usize),
    angle_bracketed: bool,
    title: Option<(usize, usize, u8)>,
}

/// Memoization state preventing $O(N^2)$ rescans on adversarial inputs (`"[[[[..."`, `"<<<<..."`,
/// unmatched backticks, unbalanced parens/quotes).
struct LinkScanMemo {
    no_rbracket_from: usize,
    no_gt_from: usize,
    no_rparen_from: usize,
    no_dquote_from: usize,
    no_squote_from: usize,
    unmatched_ticks_lo: u64,
    unmatched_ticks_hi: Vec<usize>,
    /// Lazy single-pass `(open_br, close_br)` table built once if bracket scans exceed budget.
    bracket_map: Option<Vec<(usize, usize)>>,
    bracket_work: usize,
    /// Lazy single-pass `last_pos` table per backtick run length built once if tick scans exceed budget.
    tick_last_pos: Option<Vec<(usize, usize)>>,
    tick_work: usize,
}

impl LinkScanMemo {
    fn new(len: usize) -> Self {
        Self {
            no_rbracket_from: len,
            no_gt_from: len,
            no_rparen_from: len,
            no_dquote_from: len,
            no_squote_from: len,
            unmatched_ticks_lo: 0,
            unmatched_ticks_hi: Vec::new(),
            bracket_map: None,
            bracket_work: 0,
            tick_last_pos: None,
            tick_work: 0,
        }
    }

    #[inline]
    fn is_tick_unmatched(&self, run: usize, pos: usize) -> bool {
        if run > 0 && run <= 64 && (self.unmatched_ticks_lo & (1u64 << (run - 1))) != 0 {
            return true;
        }
        if run > 64 && self.unmatched_ticks_hi.contains(&run) {
            return true;
        }
        if let Some(ref map) = self.tick_last_pos {
            return match map.binary_search_by_key(&run, |&(r, _)| r) {
                Ok(idx) => pos >= map[idx].1,
                Err(_) => true,
            };
        }
        false
    }

    #[inline]
    fn mark_tick_unmatched(&mut self, run: usize) {
        if run > 0 && run <= 64 {
            self.unmatched_ticks_lo |= 1u64 << (run - 1);
        } else if run > 64 && !self.unmatched_ticks_hi.contains(&run) {
            self.unmatched_ticks_hi.push(run);
        }
    }

    fn ensure_tick_last_pos(&mut self, bytes: &[u8]) {
        if self.tick_last_pos.is_some() {
            return;
        }
        let mut pairs: Vec<(usize, usize)> = Vec::new();
        let mut j = 0usize;
        while let Some(rel) = kern_md::memchr_byte(b'`', &bytes[j..]) {
            let p = j + rel;
            let run = kern_md::count_byte_run(&bytes[p..], b'`');
            match pairs.binary_search_by_key(&run, |&(r, _)| r) {
                Ok(idx) => pairs[idx].1 = p,
                Err(idx) => pairs.insert(idx, (run, p)),
            }
            j = p + run;
        }
        self.tick_last_pos = Some(pairs);
    }

    fn ensure_bracket_map(&mut self, bytes: &[u8]) {
        if self.bracket_map.is_some() {
            return;
        }
        let mut pairs: Vec<(usize, usize)> = Vec::new();
        let mut stack: Vec<usize> = Vec::new();
        let n = bytes.len();
        let mut i = 0usize;
        while i < n {
            match bytes[i] {
                b'\\' if i + 1 < n => i += 2,
                b'`' => i = skip_code_span(bytes, i, self),
                b'[' => {
                    let slot = pairs.len();
                    pairs.push((i, 0));
                    stack.push(slot);
                    i += 1;
                }
                b']' => {
                    if let Some(slot) = stack.pop() {
                        pairs[slot].1 = i;
                    }
                    i += 1;
                }
                b'\n' if bytes.get(i + 1) == Some(&b'\n') => {
                    stack.clear();
                    i += 2;
                }
                _ => i += 1,
            }
        }
        pairs.retain(|&(_, c)| c != 0);
        self.bracket_map = Some(pairs);
    }
}

/// Deduplicated CommonMark backtick code-span skipper with O(N) memoization.
fn skip_code_span(bytes: &[u8], start: usize, memo: &mut LinkScanMemo) -> usize {
    let run = kern_md::count_byte_run(&bytes[start..], b'`');
    if memo.is_tick_unmatched(run, start) {
        return start + run;
    }
    let mut j = start + run;
    while let Some(rel) = kern_md::memchr_byte(b'`', &bytes[j..]) {
        let p = j + rel;
        let k = p + kern_md::count_byte_run(&bytes[p..], b'`');
        if k - p == run {
            return k;
        }
        j = k;
    }
    memo.tick_work = memo.tick_work.saturating_add(bytes.len() - start);
    memo.mark_tick_unmatched(run);
    if memo.tick_work > bytes.len().max(256) {
        memo.ensure_tick_last_pos(bytes);
    }
    start + run
}

/// Scans `src[lo..hi]` for CommonMark inline links `[text](dest "title")` and autolinks `<url>`,
/// skipping backslash escapes, backtick code spans, and image links `![alt](src)` in strictly $O(N)$ time.
fn scan_inline_links(src: &[u8], lo: usize, hi: usize) -> Vec<LinkSpan> {
    let mut out = Vec::new();
    let bytes = &src[lo..hi];
    if kern_md::memchr2_byte(b'[', b'<', bytes).is_none() {
        return out;
    }
    let n = bytes.len();
    let mut memo = LinkScanMemo::new(n);
    let mut i = 0usize;
    while i < n {
        match bytes[i] {
            b'\\' if i + 1 < n => i += 2,
            b'`' => i = skip_code_span(bytes, i, &mut memo),
            b'!' if bytes.get(i + 1) == Some(&b'[') => {
                if let Some((close_br, close_p)) = try_skip_image(bytes, i + 1, &mut memo) {
                    i = close_p.unwrap_or(close_br + 1);
                } else {
                    i += 2;
                }
            }
            b'[' => {
                if let Some((span, next_i)) = try_parse_inline_link(bytes, lo, i, &mut memo) {
                    out.push(span);
                    i = next_i;
                } else {
                    i += 1;
                }
            }
            b'<' => {
                if i < memo.no_gt_from {
                    if let Some((end, _)) = try_angle_autolink(bytes, i) {
                        out.push(LinkSpan {
                            outer_start: lo + i,
                            outer_end: lo + end,
                            text: None,
                            href: (lo + i + 1, lo + end - 1),
                            angle_bracketed: true,
                            title: None,
                        });
                        i = end;
                        continue;
                    }
                    let rem = &bytes[i + 1..];
                    if rem.len() <= 2050 && kern_md::memchr2_byte(b'>', b'<', rem).is_none() {
                        memo.no_gt_from = memo.no_gt_from.min(i);
                    }
                }
                i += 1;
            }
            _ => i += 1,
        }
    }
    out
}

fn find_matching_rbracket(bytes: &[u8], open_br: usize, memo: &mut LinkScanMemo) -> Option<usize> {
    if open_br >= memo.no_rbracket_from {
        return None;
    }
    if let Some(ref map) = memo.bracket_map {
        return map
            .binary_search_by_key(&open_br, |&(o, _)| o)
            .ok()
            .map(|idx| map[idx].1);
    }
    let mut i = open_br + 1;
    let mut depth = 0usize;
    let mut saw_rbracket = false;
    let n = bytes.len();
    while i < n {
        match bytes[i] {
            b'\\' if i + 1 < n => i += 2,
            b'`' => i = skip_code_span(bytes, i, memo),
            b'[' => {
                depth += 1;
                i += 1;
            }
            b']' => {
                saw_rbracket = true;
                if depth == 0 {
                    memo.bracket_work = memo.bracket_work.saturating_add(i - open_br);
                    if memo.bracket_work > bytes.len().max(256) && bytes.get(i + 1) != Some(&b'(') {
                        memo.ensure_bracket_map(bytes);
                    }
                    return Some(i);
                }
                depth -= 1;
                i += 1;
            }
            b'\n' if bytes.get(i + 1) == Some(&b'\n') => {
                memo.bracket_work = memo.bracket_work.saturating_add(i - open_br);
                if memo.bracket_work > bytes.len().max(256) {
                    memo.ensure_bracket_map(bytes);
                }
                return None;
            }
            _ => i += 1,
        }
    }
    if !saw_rbracket {
        memo.no_rbracket_from = memo.no_rbracket_from.min(open_br);
    } else {
        memo.bracket_work = memo.bracket_work.saturating_add(n - open_br);
        if memo.bracket_work > bytes.len().max(256) {
            memo.ensure_bracket_map(bytes);
        }
    }
    None
}

fn try_skip_image(
    bytes: &[u8],
    open_br: usize,
    memo: &mut LinkScanMemo,
) -> Option<(usize, Option<usize>)> {
    let close_br = find_matching_rbracket(bytes, open_br, memo)?;
    if bytes.get(close_br + 1) == Some(&b'(')
        && let Some((_, next_i)) = try_parse_inline_link(bytes, 0, open_br, memo)
    {
        return Some((close_br, Some(next_i)));
    }
    Some((close_br, None))
}

fn try_parse_inline_link(
    bytes: &[u8],
    base: usize,
    open_br: usize,
    memo: &mut LinkScanMemo,
) -> Option<(LinkSpan, usize)> {
    let close_br = find_matching_rbracket(bytes, open_br, memo)?;
    if bytes.get(close_br + 1) != Some(&b'(') {
        return None;
    }
    let n = bytes.len();
    let mut p = close_br + 2;
    if p >= memo.no_rparen_from {
        return None;
    }
    while p < n && matches!(bytes[p], b' ' | b'\t' | b'\r' | b'\n') {
        p += 1;
    }
    if p >= n {
        memo.no_rparen_from = memo.no_rparen_from.min(close_br + 2);
        return None;
    }
    // Parse destination.
    let (href_s, href_e, angle_bracketed) = if bytes[p] == b'<' {
        if p >= memo.no_gt_from {
            return None;
        }
        let hs = p + 1;
        p += 1;
        while p < n {
            match bytes[p] {
                b'\\' if p + 1 < n => p += 2,
                b'>' => break,
                b'\n' | b'\r' | b'<' => return None,
                _ => p += 1,
            }
        }
        if p >= n || bytes[p] != b'>' {
            memo.no_gt_from = memo.no_gt_from.min(hs - 1);
            return None;
        }
        let he = p;
        p += 1;
        (hs, he, true)
    } else if bytes[p] == b')' {
        (p, p, false)
    } else {
        let hs = p;
        let mut parens = 0usize;
        let mut saw_rparen = false;
        while p < n {
            match bytes[p] {
                b'\\' if p + 1 < n => p += 2,
                b'(' => {
                    parens += 1;
                    p += 1;
                }
                b')' => {
                    saw_rparen = true;
                    if parens == 0 {
                        break;
                    }
                    parens -= 1;
                    p += 1;
                }
                b if b <= 0x20 || b == 0x7F => break,
                _ => p += 1,
            }
        }
        if p >= n && !saw_rparen {
            memo.no_rparen_from = memo.no_rparen_from.min(hs);
        }
        if parens != 0 {
            return None;
        }
        (hs, p, false)
    };
    let ws_start = p;
    while p < n && matches!(bytes[p], b' ' | b'\t' | b'\r' | b'\n') {
        p += 1;
    }
    // Optional title.
    let title = if p < n && p > ws_start && matches!(bytes[p], b'"' | b'\'' | b'(') {
        let open_q = bytes[p];
        let close_q = if open_q == b'(' { b')' } else { open_q };
        let no_close = match close_q {
            b'"' => memo.no_dquote_from,
            b'\'' => memo.no_squote_from,
            _ => memo.no_rparen_from,
        };
        if p + 1 >= no_close {
            return None;
        }
        let ts = p + 1;
        p += 1;
        while p < n {
            match bytes[p] {
                b'\\' if p + 1 < n => p += 2,
                b if b == close_q => break,
                b'(' if open_q == b'(' => return None,
                _ => p += 1,
            }
        }
        if p >= n || bytes[p] != close_q {
            match close_q {
                b'"' => memo.no_dquote_from = memo.no_dquote_from.min(ts),
                b'\'' => memo.no_squote_from = memo.no_squote_from.min(ts),
                _ => memo.no_rparen_from = memo.no_rparen_from.min(ts),
            }
            return None;
        }
        let te = p;
        p += 1;
        while p < n && matches!(bytes[p], b' ' | b'\t' | b'\r' | b'\n') {
            p += 1;
        }
        Some((base + ts, base + te, open_q))
    } else {
        None
    };
    if p >= n || bytes[p] != b')' {
        if p >= n {
            memo.no_rparen_from = memo.no_rparen_from.min(close_br + 2);
        }
        return None;
    }
    let outer_end = base + p + 1;
    Some((
        LinkSpan {
            outer_start: base + open_br,
            outer_end,
            text: Some((base + open_br + 1, base + close_br)),
            href: (base + href_s, base + href_e),
            angle_bracketed,
            title,
        },
        p + 1,
    ))
}

/// Splits a GFM table row `src[row_start..row_end]` into `(raw_start, trim_start, trim_end, raw_end)`
/// byte spans per cell, skipping any enclosing blockquote prefixes and matching `block::split_table_row`.
fn split_table_row_spans(
    src: &[u8],
    row_start: usize,
    row_end: usize,
) -> Vec<(usize, usize, usize, usize)> {
    let mut lo = row_start;
    let mut hi = row_end;
    // Skip any enclosing blockquote `>` prefixes on the row line.
    loop {
        let (next_lo, _) = skip_blockquote_marker(src, lo, hi, 0);
        if next_lo == lo {
            break;
        }
        lo = next_lo;
    }
    while lo < hi && matches!(src[lo], b' ' | b'\t') {
        lo += 1;
    }
    while hi > lo && matches!(src[hi - 1], b' ' | b'\t') {
        hi -= 1;
    }
    if lo < hi && src[lo] == b'|' {
        lo += 1;
    }
    if hi > lo && src[hi - 1] == b'|' && !(hi >= lo + 2 && src[hi - 2] == b'\\') {
        hi -= 1;
    }
    let mut cells = Vec::new();
    let mut cell_s = lo;
    let mut i = lo;
    while i < hi {
        if src[i] == b'\\' && i + 1 < hi && src[i + 1] == b'|' {
            i += 2;
        } else if src[i] == b'|' {
            cells.push(trim_cell_span(src, cell_s, i));
            i += 1;
            cell_s = i;
        } else {
            i += 1;
        }
    }
    cells.push(trim_cell_span(src, cell_s, hi));
    cells
}

#[inline]
fn trim_cell_span(src: &[u8], raw_s: usize, raw_e: usize) -> (usize, usize, usize, usize) {
    let mut ts = raw_s;
    let mut te = raw_e;
    while ts < te && matches!(src[ts], b' ' | b'\t') {
        ts += 1;
    }
    while te > ts && matches!(src[te - 1], b' ' | b'\t') {
        te -= 1;
    }
    (raw_s, ts, te, raw_e)
}

// ---------------------------------------------------------------------------
// Lossless CST Construction (`parse_markdown_cst`)
// ---------------------------------------------------------------------------

struct CstEmitter {
    b: CstBuilder,
    cur: usize,
    headings: Vec<HeadingRec>,
    blocks: Vec<BlockRec>,
    child_sections: Vec<Vec<usize>>,
    root_sections: Vec<usize>,
    child_blocks: Vec<Vec<usize>>,
    root_blocks: Vec<usize>,
}

impl CstEmitter {
    #[inline]
    fn src_len(&self) -> usize {
        self.b.source_bytes().len()
    }

    fn advance_raw(&mut self, to: usize, kind: TK) -> Result<(), EditError> {
        let to = to.min(self.src_len());
        if to > self.cur {
            push_src_tok(&mut self.b, kind, 0, self.cur, to)?;
            self.cur = to;
        }
        Ok(())
    }

    fn emit_inline_region(&mut self, end: usize) -> Result<(), EditError> {
        let end = end.min(self.src_len());
        if end <= self.cur {
            return Ok(());
        }
        let links = scan_inline_links(self.b.source_bytes(), self.cur, end);
        for lk in links {
            if lk.outer_start < self.cur || lk.outer_end > end {
                continue;
            }
            self.advance_raw(lk.outer_start, TK::TEXT)?;
            let is_auto = u32::from(lk.text.is_none());
            let _ = self.b.start_node(SK_LINK, 0, is_auto)?;
            if let Some((ts, te)) = lk.text {
                self.advance_raw(ts, TK::PUNCT)?;
                let _ = self.b.start_node(SK_LINK_TEXT, 0, 0)?;
                push_src_tok(&mut self.b, TK::TEXT, 0, ts, te)?;
                self.cur = te;
                self.b.finish_node()?;
            }
            self.advance_raw(lk.href.0, TK::PUNCT)?;
            let _ = self
                .b
                .start_node(SK_LINK_HREF, 0, u32::from(lk.angle_bracketed))?;
            push_src_tok(&mut self.b, TK::TEXT, 0, lk.href.0, lk.href.1)?;
            self.cur = lk.href.1;
            self.b.finish_node()?;
            if let Some((tis, tie, qch)) = lk.title {
                self.advance_raw(tis, TK::PUNCT)?;
                let _ = self.b.start_node(SK_LINK_TITLE, 0, u32::from(qch))?;
                push_src_tok(&mut self.b, TK::TEXT, 0, tis, tie)?;
                self.cur = tie;
                self.b.finish_node()?;
            }
            self.advance_raw(lk.outer_end, TK::PUNCT)?;
            self.b.finish_node()?;
        }
        self.advance_raw(end, TK::TEXT)
    }

    fn emit_table_row(&mut self, row: &TableRowRec, is_header: bool) -> Result<(), EditError> {
        let rs = row.byte_start;
        let re = row.byte_end;
        if rs < self.cur || re > self.src_len() || rs > re {
            return Ok(());
        }
        self.advance_raw(rs, TK::SCALAR)?;
        let _ = self.b.start_node(SK_TABLE_ROW, 0, u32::from(is_header))?;
        let spans = split_table_row_spans(self.b.source_bytes(), rs, re);
        for (_, ts, te, _) in spans {
            if ts < self.cur || te > re {
                continue;
            }
            self.advance_raw(ts, TK::PUNCT)?;
            let _ = self.b.start_node(SK_TABLE_CELL, 0, u32::from(is_header))?;
            if ts == te {
                push_src_tok(&mut self.b, TK::TEXT, 0, ts, te)?;
            } else {
                self.emit_inline_region(te)?;
            }
            self.b.finish_node()?;
        }
        self.advance_raw(re, TK::PUNCT)?;
        self.b.finish_node()?;
        Ok(())
    }

    fn emit_block(&mut self, blk_idx: usize, limit_end: usize) -> Result<(), EditError> {
        let blk = self.blocks[blk_idx].clone();
        let end = blk.end.min(limit_end).min(self.src_len());
        if blk.start < self.cur || blk.start > end {
            return Ok(());
        }
        self.advance_raw(blk.start, TK::SCALAR)?;
        match blk.data {
            BlockData::Table {
                header,
                delim_end,
                body_rows,
            } => {
                let _ = self.b.start_node(SK_TABLE, 0, 0)?;
                let _ = self.b.start_node(SK_TABLE_HEAD, 0, 0)?;
                self.emit_table_row(&header, true)?;
                self.advance_raw(delim_end.min(end), TK::PUNCT)?;
                self.b.finish_node()?;
                if !body_rows.is_empty() {
                    let _ = self.b.start_node(SK_TABLE_BODY, 0, 0)?;
                    for row in &body_rows {
                        if row.byte_end <= end {
                            self.emit_table_row(row, false)?;
                        }
                    }
                    self.advance_raw(end, TK::SCALAR)?;
                    self.b.finish_node()?;
                } else {
                    self.advance_raw(end, TK::SCALAR)?;
                }
                self.b.finish_node()?;
            }
            BlockData::List { ordered } => {
                let _ = self
                    .b
                    .start_node(SK_LIST, 0, if ordered { LIST_OL } else { LIST_UL })?;
                let kids = self.child_blocks[blk_idx].clone();
                for c in kids {
                    if self.blocks[c].start < end {
                        self.emit_block(c, end)?;
                    }
                }
                self.advance_raw(end, TK::SCALAR)?;
                self.b.finish_node()?;
            }
            BlockData::ListItem {
                check_byte,
                checked,
                text_start,
            } => {
                let meta = match check_byte {
                    None => ITEM_PLAIN,
                    Some(_) if checked => ITEM_TASK_CHECKED,
                    Some(_) => ITEM_TASK_UNCHECKED,
                };
                let _ = self.b.start_node(SK_LIST_ITEM, 0, meta)?;
                if let Some(cb) = check_byte
                    && cb >= self.cur
                    && cb < end
                {
                    self.advance_raw(cb, TK::PUNCT)?;
                    let _ = self.b.start_node(SK_TASK_CHECK, 0, u32::from(checked))?;
                    push_src_tok(&mut self.b, TK::SCALAR, 0, cb, cb + 1)?;
                    self.cur = cb + 1;
                    self.b.finish_node()?;
                }
                let ts = text_start.max(self.cur).min(end);
                self.advance_raw(ts, TK::PUNCT)?;
                let kids = self.child_blocks[blk_idx].clone();
                for c in kids {
                    let cs = self.blocks[c].start;
                    if cs >= self.cur && cs < end {
                        self.emit_inline_region(cs)?;
                        self.emit_block(c, end)?;
                    }
                }
                self.emit_inline_region(end)?;
                self.b.finish_node()?;
            }
            BlockData::Paragraph => {
                let _ = self.b.start_node(SK_PARAGRAPH, 0, 0)?;
                self.emit_inline_region(end)?;
                self.b.finish_node()?;
            }
            BlockData::CodeBlock {
                fence_char,
                lang_start,
                lang_end,
                body_start,
                body_end,
            } => {
                let _ = self.b.start_node(SK_CODE_BLOCK, 0, u32::from(fence_char))?;
                if fence_char != b' ' && lang_start >= self.cur && lang_end <= end {
                    self.advance_raw(lang_start, TK::PUNCT)?;
                    let _ = self.b.start_node(SK_CODE_LANG, 0, 0)?;
                    push_src_tok(&mut self.b, TK::IDENT, 0, lang_start, lang_end)?;
                    self.cur = lang_end;
                    self.b.finish_node()?;
                    let bs = body_start.max(self.cur).min(end);
                    self.advance_raw(bs, TK::PUNCT)?;
                    let be = body_end.max(self.cur).min(end);
                    let _ = self.b.start_node(SK_CODE_BODY, 0, 0)?;
                    push_src_tok(&mut self.b, TK::TEXT, 0, self.cur, be)?;
                    self.cur = be;
                    self.b.finish_node()?;
                    self.advance_raw(end, TK::PUNCT)?;
                } else {
                    let _ = self.b.start_node(SK_CODE_BODY, 0, 0)?;
                    push_src_tok(&mut self.b, TK::TEXT, 0, self.cur, end)?;
                    self.cur = end;
                    self.b.finish_node()?;
                }
                self.b.finish_node()?;
            }
        }
        Ok(())
    }

    fn emit_blocks_in_range(
        &mut self,
        root_block_cursor: &mut usize,
        range_end: usize,
    ) -> Result<(), EditError> {
        while *root_block_cursor < self.root_blocks.len() {
            let bidx = self.root_blocks[*root_block_cursor];
            let bs = self.blocks[bidx].start;
            if bs >= range_end {
                break;
            }
            *root_block_cursor += 1;
            if bs >= self.cur {
                self.emit_block(bidx, range_end)?;
            }
        }
        self.advance_raw(range_end, TK::SCALAR)
    }

    fn emit_section(
        &mut self,
        sec_idx: usize,
        root_block_cursor: &mut usize,
    ) -> Result<(), EditError> {
        let h = self.headings[sec_idx].clone();
        if h.byte_start < self.cur || h.section_end > self.src_len() {
            return Ok(());
        }
        self.advance_raw(h.byte_start, TK::SCALAR)?;
        let _ = self.b.start_node(SK_SECTION, 0, u32::from(h.level))?;

        let h_meta = u32::from(h.level)
            | if h.style == HeadingStyle::Setext {
                1 << 8
            } else {
                0
            };
        let _ = self.b.start_node(SK_HEADING, 0, h_meta)?;
        let ts = h.title_start.max(self.cur).min(h.byte_end);
        let te = h.title_end.max(ts).min(h.byte_end);
        self.advance_raw(ts, TK::PUNCT)?;
        let _ = self.b.start_node(SK_HEADING_TEXT, 0, 0)?;
        if ts == te {
            push_src_tok(&mut self.b, TK::TEXT, 0, ts, te)?;
        } else {
            self.emit_inline_region(te)?;
        }
        self.b.finish_node()?;
        self.advance_raw(h.byte_end, TK::PUNCT)?;
        self.b.finish_node()?;

        let _ = self.b.start_node(SK_SECTION_BODY, 0, 0)?;
        if h.byte_end == h.section_end {
            push_src_tok(&mut self.b, TK::TEXT, 0, self.cur, self.cur)?;
        } else {
            let subs = self.child_sections[sec_idx].clone();
            for sub_idx in subs {
                let sub_start = self.headings[sub_idx].byte_start;
                if sub_start >= self.cur && sub_start <= h.section_end {
                    self.emit_blocks_in_range(root_block_cursor, sub_start)?;
                    self.emit_section(sub_idx, root_block_cursor)?;
                }
            }
            self.emit_blocks_in_range(root_block_cursor, h.section_end)?;
        }
        self.b.finish_node()?;

        self.b.finish_node()?;
        Ok(())
    }
}

fn locate_fm_close_line_start(src: &[u8], fm: &FrontmatterSpan) -> usize {
    let body_s = fm.body_start as usize;
    let body_e = fm.body_end as usize;
    let fm_end = fm.byte_end as usize;
    if body_e >= fm_end {
        return fm_end;
    }
    if src.get(body_e) == Some(&b'\r') && src.get(body_e + 1) == Some(&b'\n') {
        (body_e + 2).min(fm_end)
    } else if matches!(src.get(body_e), Some(&b'\n' | &b'\r')) {
        (body_e + 1).min(fm_end)
    } else if body_s == body_e {
        body_s
    } else {
        body_e
    }
}

/// Parses `src` into a lossless, span-indexed Markdown [`CstTree`] without copying `src`.
pub(crate) fn parse_markdown_cst(src: SourceBuf) -> Result<CstTree, EditError> {
    let total_len = src.len();
    let opts = MarkdownOptions::default();

    let (fm_opt, headings, blocks, child_sections, root_sections, child_blocks, root_blocks) = {
        let bytes = src.as_bytes();
        let ra = SliceReadAt::new(bytes);

        let (fm_opt, body_off) =
            match probe_frontmatter_read_at(&ra, &opts, total_len as u64).map_err(map_md_err)? {
                Some((fm, bo, _)) => (Some(fm), bo as usize),
                None => (None, 0usize),
            };

        let sink = CstSpanSink::new(bytes, body_off);
        let machine = BlockMachine::new(sink, opts.max_depth);
        let sub_ra = SliceReadAt::new(&bytes[body_off..]);
        let mut finished =
            run_block_machine_read_at(&sub_ra, &opts, &NeverCancel, machine, body_off == 0)
                .map_err(map_md_err)?;
        finished.finalize(total_len);

        let mut child_sections = vec![Vec::new(); finished.headings.len()];
        let mut root_sections = Vec::new();
        for (i, h) in finished.headings.iter().enumerate() {
            match h.parent_idx {
                Some(p) => child_sections[p].push(i),
                None => root_sections.push(i),
            }
        }
        let mut child_blocks = vec![Vec::new(); finished.blocks.len()];
        let mut root_blocks = Vec::new();
        for (i, blk) in finished.blocks.iter().enumerate() {
            match blk.parent_block {
                Some(p) => child_blocks[p].push(i),
                None => root_blocks.push(i),
            }
        }
        root_blocks.sort_by_key(|&i| finished.blocks[i].start);
        for kids in &mut child_blocks {
            if kids.len() > 1 {
                kids.sort_by_key(|&i| finished.blocks[i].start);
            }
        }
        (
            fm_opt,
            finished.headings,
            finished.blocks,
            child_sections,
            root_sections,
            child_blocks,
            root_blocks,
        )
    };

    let mut b = CstBuilder::new(FormatId::Markdown, src);
    let _ = b.start_node(SK::ROOT, 0, 0)?;
    let _ = b.start_node(SK_MD_DOC, 0, 0)?;

    let mut em = CstEmitter {
        b,
        cur: 0,
        headings,
        blocks,
        child_sections,
        root_sections,
        child_blocks,
        root_blocks,
    };

    if let Some(ref fm) = fm_opt {
        let fm_start = fm.byte_start as usize;
        let fm_end = fm.byte_end as usize;
        let body_start = fm.body_start as usize;
        let close_start = locate_fm_close_line_start(em.b.source_bytes(), fm);
        em.advance_raw(fm_start, TK::SCALAR)?;
        let _ =
            em.b.start_node(SK_FRONTMATTER, 0, fm_lang_to_meta(fm.lang))?;
        em.advance_raw(body_start, TK::PUNCT)?;
        let _ = em.b.start_node(SK_FM_BODY, 0, 0)?;
        push_src_tok(&mut em.b, TK::TEXT, 0, body_start, close_start)?;
        em.cur = close_start;
        em.b.finish_node()?;
        em.advance_raw(fm_end, TK::PUNCT)?;
        em.b.finish_node()?;
    }

    let mut root_blk_cursor = 0usize;
    let roots = em.root_sections.clone();
    for sec_idx in roots {
        let sec_start = em.headings[sec_idx].byte_start;
        if sec_start >= em.cur {
            em.emit_blocks_in_range(&mut root_blk_cursor, sec_start)?;
            em.emit_section(sec_idx, &mut root_blk_cursor)?;
        }
    }
    em.emit_blocks_in_range(&mut root_blk_cursor, total_len)?;

    em.b.finish_node()?; // SK_MD_DOC
    push_src_tok(&mut em.b, TK::EOF, 0, total_len, total_len)?;
    em.b.finish_node()?; // SK::ROOT
    em.b.finish().map_err(EditError::from)
}

// ---------------------------------------------------------------------------
// Owned-Arena TreeTape Projection & TapeProvenance Alignment
// ---------------------------------------------------------------------------

struct ArenaTapeSink<'a> {
    src: &'a [u8],
    inner: TapeSink<'static>,
}

impl<'a> ArenaTapeSink<'a> {
    fn new(src: &'a [u8]) -> Self {
        let est = (src.len() / 24).clamp(16, 1 << 20);
        Self {
            src,
            inner: TapeSink::with_capacity(&[], est),
        }
    }

    fn finish(self, close_off: u64) -> Result<TreeTape<'static>, EditError> {
        self.inner
            .finish(close_off)
            .map_err(|_| EditError::Limit(CstLimitError::NodeLimitExceeded))
    }
}

impl DemandSink for ArenaTapeSink<'_> {
    const IS_NOOP: bool = false;
    const CAN_SKIP: bool = false;
    type Regs = <TapeSink<'static> as DemandSink>::Regs;

    #[inline(always)]
    fn init_regs(&mut self) -> Self::Regs {
        self.inner.init_regs()
    }
    #[inline(always)]
    fn finish_regs(&mut self, regs: Self::Regs) {
        self.inner.finish_regs(regs);
    }
    #[inline(always)]
    fn on_scalar(
        &mut self,
        regs: Self::Regs,
        lo: u64,
        len: u32,
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        if len == 0 {
            return self.inner.on_scalar(regs, 0, 0, kind, role, flags);
        }
        let s = lo as usize;
        let e = s.saturating_add(len as usize).min(self.src.len());
        self.inner
            .on_scalar_bytes(regs, &self.src[s..e], kind, role, flags)
    }
    #[inline(always)]
    fn on_scalar_bytes(
        &mut self,
        regs: Self::Regs,
        bytes: &[u8],
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        self.inner.on_scalar_bytes(regs, bytes, kind, role, flags)
    }
    #[inline(always)]
    fn on_typed_scalar(
        &mut self,
        regs: Self::Regs,
        payload: u64,
        meta: u32,
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        self.inner
            .on_typed_scalar(regs, payload, meta, kind, role, flags)
    }
    #[inline(always)]
    fn on_open(
        &mut self,
        regs: Self::Regs,
        lo: u64,
        kind: NK,
        role: NodeRole,
    ) -> (Self::Regs, SinkAction) {
        self.inner.on_open(regs, lo, kind, role)
    }
    #[inline(always)]
    fn on_close(
        &mut self,
        regs: Self::Regs,
        close_offset: u64,
        kind: NK,
    ) -> (Self::Regs, SinkAction) {
        self.inner.on_close(regs, close_offset, kind)
    }
}

fn cst_node_tag_matches(tree: &CstTree, nid: NodeId, tag: &[u8]) -> bool {
    let Some(n) = tree.node(nid) else {
        return false;
    };
    match n.syntax_kind() {
        SK_FRONTMATTER => tag == b"frontmatter",
        SK_SECTION => tag == b"section",
        SK_HEADING => {
            let lvl = (n.meta & 0xFF) as u8;
            matches!(
                (lvl, tag),
                (1, b"h1") | (2, b"h2") | (3, b"h3") | (4, b"h4") | (5, b"h5") | (6, b"h6")
            )
        }
        SK_PARAGRAPH => tag == b"p",
        SK_TABLE => tag == b"table",
        SK_TABLE_HEAD => tag == b"thead",
        SK_TABLE_BODY => tag == b"tbody",
        SK_TABLE_ROW => tag == b"tr",
        SK_TABLE_CELL => (n.meta == 1 && tag == b"th") || (n.meta == 0 && tag == b"td"),
        SK_LIST => (n.meta == LIST_UL && tag == b"ul") || (n.meta == LIST_OL && tag == b"ol"),
        SK_LIST_ITEM => tag == b"li",
        SK_TASK_CHECK => tag == b"input",
        SK_LINK => tag == b"a",
        SK_CODE_BLOCK => tag == b"pre",
        _ => false,
    }
}

fn is_provenance_elem(kind: SK) -> bool {
    matches!(
        kind,
        SK_FRONTMATTER
            | SK_SECTION
            | SK_HEADING
            | SK_PARAGRAPH
            | SK_TABLE
            | SK_TABLE_HEAD
            | SK_TABLE_BODY
            | SK_TABLE_ROW
            | SK_TABLE_CELL
            | SK_LIST
            | SK_LIST_ITEM
            | SK_TASK_CHECK
            | SK_LINK
            | SK_CODE_BLOCK
    )
}

fn collect_direct_prov_children(
    tree: &CstTree,
    parent: NodeId,
    include_sections: bool,
) -> Vec<NodeId> {
    let mut out = Vec::new();
    let mut stack: Vec<NodeId> = Vec::new();
    for c in tree.children_of(parent).iter().rev() {
        if let Some(cn) = c.as_node() {
            stack.push(cn);
        }
    }
    while let Some(nid) = stack.pop() {
        if let Some(k) = tree.kind_of(nid) {
            if is_provenance_elem(k) && (include_sections || k != SK_SECTION) {
                out.push(nid);
                continue;
            }
            // Step through transparent structural wrappers (`SK_SECTION_BODY`, `SK_HEADING_TEXT`,
            // and `SK_SECTION` when the tape is flat without `<section>` wrappers).
            if matches!(k, SK_SECTION_BODY | SK_HEADING_TEXT)
                || (!include_sections && k == SK_SECTION)
            {
                for c in tree.children_of(nid).iter().rev() {
                    if let Some(cn) = c.as_node() {
                        stack.push(cn);
                    }
                }
            }
        }
    }
    out
}

fn cst_node_src_span(tree: &CstTree, nid: NodeId) -> Option<(usize, usize)> {
    let ft = tree.first_token(nid).and_then(|t| tree.token(t))?;
    let lt = tree.last_token(nid).and_then(|t| tree.token(t))?;
    if ft.span.is_synth() || lt.span.is_synth() {
        return None;
    }
    Some((ft.span.offset() as usize, lt.span.end()))
}

fn tape_elem_src_span(
    tape: &TreeTape<'_>,
    elem_idx: usize,
    elem_end: usize,
) -> Option<(usize, usize)> {
    use crate::model::{SPAN_OFFSET_MASK, node_flags};
    let nodes = tape.nodes();
    let mut lo = usize::MAX;
    let mut hi = 0usize;
    let end = elem_end.min(nodes.len());
    for &n in &nodes[elem_idx + 1..end] {
        if matches!(n.kind(), Some(NK::Text | NK::Attr))
            && n.n() > 0
            && (n.flags() & node_flags::IN_ARENA) == 0
        {
            let s = (n.lo() & SPAN_OFFSET_MASK) as usize;
            let e = s.saturating_add(n.n() as usize);
            lo = lo.min(s);
            hi = hi.max(e);
        }
    }
    (lo < hi).then_some((lo, hi))
}

fn tape_elem_attr<'a>(
    tape: &'a TreeTape<'a>,
    elem_idx: usize,
    attr_name: &[u8],
) -> Option<&'a [u8]> {
    let nodes = tape.nodes();
    let elem = *nodes.get(elem_idx)?;
    let attr_count = (elem.lo() & 0xFFFF) as usize;
    let mut cur = elem_idx + 2;
    for _ in 0..attr_count {
        let kn = *nodes.get(cur)?;
        let vn = *nodes.get(cur + 1)?;
        if tape.raw_bytes(kn) == Some(attr_name) {
            return tape.raw_bytes(vn);
        }
        cur += 2;
    }
    None
}

fn cst_link_href_bytes(tree: &CstTree, link_nid: NodeId) -> Option<&[u8]> {
    for &c in tree.children_of(link_nid) {
        if let Some(cn) = c.as_node()
            && tree.kind_of(cn) == Some(SK_LINK_HREF)
            && let Some(tid) = tree.first_token(cn)
        {
            return Some(tree.token_bytes(tid));
        }
    }
    None
}

fn list_item_has_leading_inline_text(tree: &CstTree, li_nid: NodeId) -> bool {
    for &c in tree.children_of(li_nid) {
        if let Some(cn) = c.as_node() {
            if tree.kind_of(cn) == Some(SK_PARAGRAPH) {
                return false;
            }
            if tree.kind_of(cn) == Some(SK_LINK) {
                return true;
            }
        } else if let Some(tid) = c.as_token()
            && tree.is_tok_kind(tid, TK::TEXT)
            && tree
                .token_bytes(tid)
                .iter()
                .any(|b| !b.is_ascii_whitespace())
        {
            return true;
        }
    }
    false
}

pub(crate) fn build_markdown_tape_provenance(
    tape: &TreeTape<'_>,
    tree: &CstTree,
) -> Vec<TapeProvenance> {
    struct ProvFrame {
        end: usize,
        cst_nid: NodeId,
        /// `true` for non-CST opaque block containers (`blockquote`, `pre > code`, etc.)
        /// whose descendants must never steal CST nodes from enclosing containers.
        opaque: bool,
        /// `true` when this frame owns its own `children` cursor (matched a real CST node);
        /// `false` for inline/loose-`<p>` pass-through wrappers that share the enclosing CST
        /// container's `children` cursor.
        owns_cursor: bool,
        children: Vec<NodeId>,
        cursor: usize,
        /// For `SK_LIST_ITEM`, whether we have already seen the unwrapped first `<p>`.
        seen_li_unwrapped_p: bool,
    }

    let nodes = tape.nodes();
    let doc_id = doc_node(tree).unwrap_or_else(|| tree.root());
    let root_cid = ChildId::node(tree.root()).unwrap_or_else(|_| unreachable!());
    let is_clean = tree.is_clean();
    let tape_has_sections = nodes.iter().enumerate().any(|(i, n)| {
        n.kind() == Some(NK::Element)
            && nodes.get(i + 1).and_then(|&tn| tape.raw_bytes(tn)) == Some(b"section")
    });

    let mut prov = Vec::with_capacity(nodes.len());
    let mut open_stack: Vec<ProvFrame> = vec![ProvFrame {
        end: nodes.len(),
        cst_nid: doc_id,
        opaque: false,
        owns_cursor: true,
        children: collect_direct_prov_children(tree, doc_id, tape_has_sections),
        cursor: 0,
        seen_li_unwrapped_p: false,
    }];

    for (i, &node) in nodes.iter().enumerate() {
        while open_stack.len() > 1 && open_stack.last().is_some_and(|f| i >= f.end) {
            open_stack.pop();
        }
        let parent_nid = open_stack.last().map_or(doc_id, |f| f.cst_nid);
        let mapped = match node.kind() {
            Some(NK::Document) => {
                let end = i.saturating_add(node.n().max(1) as usize);
                open_stack.clear();
                open_stack.push(ProvFrame {
                    end,
                    cst_nid: doc_id,
                    opaque: false,
                    owns_cursor: true,
                    children: collect_direct_prov_children(tree, doc_id, tape_has_sections),
                    cursor: 0,
                    seen_li_unwrapped_p: false,
                });
                doc_id
            }
            Some(NK::Element) => {
                let elem_end = i.saturating_add(node.n().max(1) as usize);
                let tag = nodes
                    .get(i + 1)
                    .and_then(|&tn| tape.raw_bytes(tn))
                    .unwrap_or(b"");
                let parent_opaque = open_stack.last().is_some_and(|f| f.opaque);

                // Find the nearest enclosing CST container frame that owns a child cursor.
                let owner_idx = open_stack.iter().rposition(|f| f.owns_cursor);
                let mut matched_nid = None;

                if !parent_opaque && let Some(oidx) = owner_idx {
                    let owner_nid = open_stack[oidx].cst_nid;
                    let is_unwrapped_li_p = tag == b"p"
                        && tree.kind_of(owner_nid) == Some(SK_LIST_ITEM)
                        && !open_stack[oidx].seen_li_unwrapped_p
                        && list_item_has_leading_inline_text(tree, owner_nid);
                    if is_unwrapped_li_p {
                        open_stack[oidx].seen_li_unwrapped_p = true;
                    } else {
                        let tape_span = is_clean
                            .then(|| tape_elem_src_span(tape, i, elem_end))
                            .flatten();
                        let tape_href = (tag == b"a")
                            .then(|| tape_elem_attr(tape, i, b"href"))
                            .flatten();

                        let owner = &mut open_stack[oidx];
                        let mut scan = owner.cursor;
                        while scan < owner.children.len() {
                            let cand = owner.children[scan];
                            let cand_span =
                                is_clean.then(|| cst_node_src_span(tree, cand)).flatten();

                            // Clean-tree byte-span containment: never match a CST node that starts
                            // strictly after this tape element, and skip CST nodes that ended
                            // strictly before this tape element (e.g. link-reference definitions).
                            if let (Some((tlo, thi)), Some((clo, chi))) = (tape_span, cand_span) {
                                if chi <= tlo {
                                    scan += 1;
                                    continue;
                                }
                                if clo >= thi {
                                    break;
                                }
                                if tlo < clo || thi > chi {
                                    break;
                                }
                            }

                            if cst_node_tag_matches(tree, cand, tag) {
                                if tag == b"a"
                                    && let (Some(th), Some(ch)) =
                                        (tape_href, cst_link_href_bytes(tree, cand))
                                {
                                    let href_ok =
                                        th == ch || th.strip_prefix(b"mailto:") == Some(ch);
                                    if !href_ok {
                                        // Unmatched ref-link / GFM bare autolink must not steal
                                        // a later inline `SK_LINK`.
                                        break;
                                    }
                                }
                                matched_nid = Some(cand);
                                owner.cursor = scan + 1;
                                break;
                            }

                            // Without a span showing `cand` lies strictly before `tape_span`, do
                            // not leap over unrelated CST siblings (except skipping an earlier
                            // link-ref-def paragraph only if we know `cand` is a paragraph and we
                            // are looking for a non-paragraph block after it).
                            if tape_span.is_none()
                                && tree.kind_of(cand) == Some(SK_PARAGRAPH)
                                && tag != b"p"
                                && !matches!(
                                    tag,
                                    b"a" | b"em" | b"strong" | b"del" | b"code" | b"img" | b"br"
                                )
                            {
                                scan += 1;
                                continue;
                            }
                            break;
                        }
                    }
                }

                if let Some(nid) = matched_nid {
                    let children = collect_direct_prov_children(tree, nid, tape_has_sections);
                    open_stack.push(ProvFrame {
                        end: elem_end,
                        cst_nid: nid,
                        opaque: false,
                        owns_cursor: true,
                        children,
                        cursor: 0,
                        seen_li_unwrapped_p: false,
                    });
                    nid
                } else {
                    // Block-level non-CST containers (like `blockquote`) are opaque so their
                    // inner headings/paragraphs/links never steal CST nodes from outer containers.
                    let becomes_opaque = parent_opaque
                        || matches!(tag, b"blockquote" | b"hr" | b"html-block")
                        || (tag == b"code" && tree.kind_of(parent_nid) == Some(SK_CODE_BLOCK));
                    open_stack.push(ProvFrame {
                        end: elem_end,
                        cst_nid: parent_nid,
                        opaque: becomes_opaque,
                        owns_cursor: false,
                        children: Vec::new(),
                        cursor: 0,
                        seen_li_unwrapped_p: false,
                    });
                    parent_nid
                }
            }
            _ => parent_nid,
        };
        prov.push(TapeProvenance::Direct(
            ChildId::node(mapped).unwrap_or(root_cid),
        ));
    }
    prov
}

/// Projects a Markdown [`CstTree`] into an owned (`'static`) [`TreeTape`] by rendering first.
pub(crate) fn project_markdown_tape_owned(
    tree: &CstTree,
) -> Result<(TreeTape<'static>, Option<TreeFacts>), EditError> {
    let rendered = tree.render();
    let mut sink = ArenaTapeSink::new(&rendered);
    let close = parse_markdown_with_sink(
        &rendered,
        &MarkdownOptions::default(),
        &NeverCancel,
        &mut sink,
    )
    .map_err(map_md_err)?;
    let tape = sink.finish(close as u64)?;
    Ok((tape, None))
}

pub(crate) fn project_markdown_tape<'t>(
    tree: &'t CstTree,
) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
    if tree.is_clean() {
        let (tape, facts) = parse_markdown(tree.source().as_bytes()).map_err(map_md_err)?;
        let prov = build_markdown_tape_provenance(&tape, tree);
        return Ok((tape, facts, prov));
    }
    let (tape, facts) = project_markdown_tape_owned(tree)?;
    let prov = build_markdown_tape_provenance(&tape, tree);
    Ok((tape, facts, prov))
}
