//! Unified two-pass CommonMark 0.31.2 + GFM parser:
//! - Pass 1: allocation-bounded [`BlockMachine`] builds a compact 16-byte [`BlockEntry`] spine
//!   plus link-reference and footnote maps (using NEON/AVX2/SWAR `scan_line_end` and
//!   `find_closing_fence` leaps for top-level fences/frontmatter).
//! - Pass 2: reusable L1-resident [`InlineScratch`] (`Vec<Mark>`) emits directly into either a
//!   full `MARKUP_TREE` [`TreeTape`] + [`TreeFacts`] or any streaming [`DemandSink`] with O(1)
//!   `SkipSubtree` jumping (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::CancelToken;
use crate::kern::markdown as kern_md;
use crate::model::facts::{FactKind, FactStyle, TreeFacts};
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, ParseErrorKind, SinkAction, TapeSink, TreeTape,
    hash_name16, node_flags, node_ns, pack_element_lo,
};

use super::block::{
    BLK_ALT_STYLE, BLK_CONTAINER, BLK_CONTIGUOUS, BLK_HAS_NUL, BLK_IS_TIGHT, BLK_ORDERED,
    BLK_TASK_CHECK, BLK_TASK_ITEM, BlockEntry, BlockKind, BlockMachine, BlockSink, CalloutKind,
    ContainerFrame, ContainerKind, FrontmatterKind, HtmlBlockType, LineMeta, LineSpan,
    MAX_FRONTMATTER_BYTES, SlugDedupTable, TableAlign, derive_hash_seed, is_frontmatter_body_valid,
    parse_table_delim, slug_base, split_fence_info, split_fence_info_fast, split_table_row,
};
use super::inline::{FootnoteDefSet, RefLinkMap, normalize_ref_label};
use super::inline_fast::{InlineEmitSink, InlineScratch, extract_plain_text};
use super::{MarkdownError, MarkdownOptions};

// ---------------------------------------------------------------------------
// Internal MarkdownSink adapter + static tag/attr arena interning
// ---------------------------------------------------------------------------

trait MarkdownSink: DemandSink {
    #[inline(always)]
    fn set_elem_meta(&mut self, _regs: Self::Regs, _idx: u32, _h16: u16) {}
    #[inline(always)]
    fn try_arena_span(
        &mut self,
        _regs: Self::Regs,
        _off: u32,
        _len: u32,
        _k: NodeKind,
        _r: NodeRole,
        _fl: u16,
    ) -> Option<(Self::Regs, SinkAction)> {
        None
    }
    #[inline(always)]
    fn intern_arena_bytes(&mut self, _bytes: &[u8]) -> Option<u32> {
        None
    }
    #[inline(always)]
    fn failure_kind(&self) -> Option<ParseErrorKind> {
        None
    }
}

impl MarkdownSink for TapeSink<'_> {
    #[inline(always)]
    fn set_elem_meta(&mut self, regs: Self::Regs, idx: u32, h16: u16) {
        self.set_node_meta(regs, idx, node_ns::NONE, h16);
    }
    #[inline(always)]
    fn try_arena_span(
        &mut self,
        regs: Self::Regs,
        off: u32,
        len: u32,
        k: NodeKind,
        r: NodeRole,
        fl: u16,
    ) -> Option<(Self::Regs, SinkAction)> {
        Some(self.on_arena_span(regs, off, len, k, r, fl))
    }
    #[inline(always)]
    fn intern_arena_bytes(&mut self, bytes: &[u8]) -> Option<u32> {
        TapeSink::intern_arena_bytes(self, bytes)
    }
    #[inline(always)]
    fn failure_kind(&self) -> Option<ParseErrorKind> {
        TapeSink::failure_kind(self)
    }
}

struct GenericSinkAdapter<'a, S: DemandSink>(&'a mut S);

impl<S: DemandSink> DemandSink for GenericSinkAdapter<'_, S> {
    const IS_NOOP: bool = S::IS_NOOP;
    const CAN_SKIP: bool = S::CAN_SKIP;
    type Regs = S::Regs;

    #[inline(always)]
    fn init_regs(&mut self) -> Self::Regs {
        self.0.init_regs()
    }
    #[inline(always)]
    fn finish_regs(&mut self, regs: Self::Regs) {
        self.0.finish_regs(regs);
    }
    #[inline(always)]
    fn on_scalar(
        &mut self,
        regs: Self::Regs,
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        self.0.on_scalar(regs, lo, len, kind, role, flags)
    }
    #[inline(always)]
    fn on_scalar_bytes(
        &mut self,
        regs: Self::Regs,
        bytes: &[u8],
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        self.0.on_scalar_bytes(regs, bytes, kind, role, flags)
    }
    #[inline(always)]
    fn on_typed_scalar(
        &mut self,
        regs: Self::Regs,
        payload: u64,
        meta: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        self.0
            .on_typed_scalar(regs, payload, meta, kind, role, flags)
    }
    #[inline(always)]
    fn on_open(
        &mut self,
        regs: Self::Regs,
        lo: u64,
        kind: NodeKind,
        role: NodeRole,
    ) -> (Self::Regs, SinkAction) {
        self.0.on_open(regs, lo, kind, role)
    }
    #[inline(always)]
    fn on_close(
        &mut self,
        regs: Self::Regs,
        close_offset: u64,
        kind: NodeKind,
    ) -> (Self::Regs, SinkAction) {
        self.0.on_close(regs, close_offset, kind)
    }
}

impl<S: DemandSink> MarkdownSink for GenericSinkAdapter<'_, S> {}

const STATIC_INTERN_SLOTS: usize = 51;

#[inline]
const fn static_intern_slot(b: &[u8]) -> Option<usize> {
    match b {
        b"p" => Some(0),
        b"li" => Some(1),
        b"ul" => Some(2),
        b"ol" => Some(3),
        b"h1" => Some(4),
        b"h2" => Some(5),
        b"h3" => Some(6),
        b"h4" => Some(7),
        b"h5" => Some(8),
        b"h6" => Some(9),
        b"section" => Some(10),
        b"pre" => Some(11),
        b"code" => Some(12),
        b"a" => Some(13),
        b"img" => Some(14),
        b"em" => Some(15),
        b"strong" => Some(16),
        b"del" => Some(17),
        b"br" => Some(18),
        b"hr" => Some(19),
        b"blockquote" => Some(20),
        b"table" => Some(21),
        b"thead" => Some(22),
        b"tbody" => Some(23),
        b"tr" => Some(24),
        b"th" => Some(25),
        b"td" => Some(26),
        b"input" => Some(27),
        b"frontmatter" => Some(28),
        b"div" => Some(29),
        b"sup" => Some(30),
        b"href" => Some(31),
        b"src" => Some(32),
        b"alt" => Some(33),
        b"title" => Some(34),
        b"class" => Some(35),
        b"id" => Some(36),
        b"data-level" => Some(37),
        b"data-title" => Some(38),
        b"start" => Some(39),
        b"align" => Some(40),
        b"type" => Some(41),
        b"disabled" => Some(42),
        b"checked" => Some(43),
        b"lang" => Some(44),
        b"data-lang" => Some(45),
        b"data-info" => Some(46),
        b"data-callout" => Some(47),
        b"data-task" => Some(48),
        b"data-footnote-ref" => Some(49),
        b"data-footnote-def" => Some(50),
        _ => None,
    }
}

enum EmitErr {
    Stop,
    Err(MarkdownError),
}

impl From<MarkdownError> for EmitErr {
    #[inline]
    fn from(e: MarkdownError) -> Self {
        Self::Err(e)
    }
}

struct TapeOut<'src, S: MarkdownSink> {
    src: &'src [u8],
    sink: S,
    regs: S::Regs,
    count: u32,
    max_nodes: usize,
    max_depth: usize,
    semantic_depth: usize,
    preserve_styles: bool,
    facts: TreeFacts,
    finished: bool,
    last_src_end: u64,
    intern: [u32; STATIC_INTERN_SLOTS],
    open_depth: usize,
    skip_depth: usize,
    skip_suppress_close: bool,
    stop_offset: usize,
}

impl<S: MarkdownSink> Drop for TapeOut<'_, S> {
    fn drop(&mut self) {
        if !self.finished {
            self.sink.finish_regs(self.regs);
        }
    }
}

impl<'src, S: MarkdownSink> TapeOut<'src, S> {
    fn new(
        src: &'src [u8],
        mut sink: S,
        max_nodes: usize,
        max_depth: usize,
        preserve_styles: bool,
    ) -> Self {
        let regs = sink.init_regs();
        Self {
            src,
            sink,
            regs,
            count: 0,
            max_nodes: max_nodes.min(u32::MAX as usize),
            max_depth,
            semantic_depth: 0,
            preserve_styles,
            facts: TreeFacts::new(),
            finished: false,
            last_src_end: 0,
            intern: [u32::MAX; STATIC_INTERN_SLOTS],
            open_depth: 0,
            skip_depth: 0,
            skip_suppress_close: false,
            stop_offset: src.len(),
        }
    }

    #[inline(always)]
    fn push_depth(&mut self) -> Result<(), EmitErr> {
        if self.semantic_depth >= self.max_depth {
            return Err(EmitErr::Err(MarkdownError::DepthLimitExceeded));
        }
        self.semantic_depth += 1;
        Ok(())
    }

    #[inline(always)]
    fn pop_depth(&mut self) {
        self.semantic_depth = self.semantic_depth.saturating_sub(1);
    }

    #[inline(always)]
    fn src_offset(&self, bytes: &[u8]) -> Option<usize> {
        if bytes.is_empty() {
            return None;
        }
        let base = self.src.as_ptr().addr();
        let ptr = bytes.as_ptr().addr();
        let end = ptr.checked_add(bytes.len())?;
        if ptr >= base && end <= base + self.src.len() {
            Some(ptr - base)
        } else {
            None
        }
    }

    #[inline(always)]
    fn abort_err(&self) -> MarkdownError {
        match self.sink.failure_kind() {
            Some(ParseErrorKind::OutOfMemory) => MarkdownError::OutOfMemory,
            Some(ParseErrorKind::NodeLimitExceeded) => MarkdownError::NodeLimitExceeded,
            _ => MarkdownError::SinkAborted,
        }
    }

    #[inline]
    fn handle_open_action(&mut self, act: SinkAction, off: u64) -> Result<bool, EmitErr> {
        match act {
            SinkAction::Continue => {
                self.open_depth += 1;
                Ok(true)
            }
            SinkAction::SkipSubtree | SinkAction::SkipRestOfContainer if S::CAN_SKIP => {
                self.skip_depth = 1;
                self.skip_suppress_close = true;
                Ok(false)
            }
            SinkAction::Stop => {
                self.stop_offset = off as usize;
                Err(EmitErr::Stop)
            }
            SinkAction::Abort => Err(EmitErr::Err(self.abort_err())),
            _ => {
                self.open_depth += 1;
                Ok(true)
            }
        }
    }

    #[inline]
    fn handle_scalar_action(
        &mut self,
        act: SinkAction,
        role: NodeRole,
        off: u64,
    ) -> Result<bool, EmitErr> {
        match act {
            SinkAction::Continue => Ok(true),
            SinkAction::SkipSubtree if S::CAN_SKIP && role == NodeRole::Key => Ok(false),
            SinkAction::SkipRestOfContainer if S::CAN_SKIP && self.open_depth >= 1 => {
                self.skip_depth = 1;
                self.skip_suppress_close = false;
                Ok(false)
            }
            SinkAction::Stop => {
                self.stop_offset = off as usize;
                Err(EmitErr::Stop)
            }
            SinkAction::Abort => Err(EmitErr::Err(self.abort_err())),
            _ => {
                debug_assert!(
                    !(role == NodeRole::Value && act == SinkAction::SkipSubtree),
                    "SkipSubtree is invalid from on_scalar(NodeRole::Value)"
                );
                Ok(true)
            }
        }
    }

    #[inline]
    fn handle_close_action(&mut self, act: SinkAction, off: u64) -> Result<(), EmitErr> {
        self.open_depth = self.open_depth.saturating_sub(1);
        match act {
            SinkAction::Continue => Ok(()),
            SinkAction::SkipRestOfContainer if S::CAN_SKIP && self.open_depth >= 1 => {
                self.skip_depth = 1;
                self.skip_suppress_close = false;
                Ok(())
            }
            SinkAction::Stop => {
                self.stop_offset = off as usize;
                Err(EmitErr::Stop)
            }
            SinkAction::Abort => Err(EmitErr::Err(self.abort_err())),
            _ => Ok(()),
        }
    }

    #[inline]
    fn open_doc(&mut self) -> Result<u32, EmitErr> {
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(EmitErr::Err(MarkdownError::NodeLimitExceeded));
        }
        let (r, act) = self
            .sink
            .on_open(self.regs, 0, NodeKind::Document, NodeRole::Value);
        self.regs = r;
        let _ = self.handle_open_action(act, 0)?;
        self.count = idx + 1;
        Ok(idx)
    }

    #[inline]
    fn close_doc(&mut self, off: u64) -> Result<(), EmitErr> {
        if S::CAN_SKIP && self.skip_depth > 0 {
            self.skip_depth = 0;
            if self.skip_suppress_close || self.open_depth == 0 {
                return Ok(());
            }
        }
        if self.open_depth == 0 {
            return Ok(());
        }
        let (r, act) = self.sink.on_close(self.regs, off, NodeKind::Document);
        self.regs = r;
        self.handle_close_action(act, off)
    }

    #[inline]
    fn open_elem(&mut self, tag: &[u8], attrs: &[(&[u8], &[u8])]) -> Result<u32, EmitErr> {
        if S::CAN_SKIP && self.skip_depth > 0 {
            self.skip_depth += 1;
            return Ok(0);
        }
        let attr_count = attrs.len().min(u16::MAX as usize) as u16;
        let h16 = hash_name16(tag);
        let lo = pack_element_lo(attr_count, 0, node_ns::NONE, h16);
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(EmitErr::Err(MarkdownError::NodeLimitExceeded));
        }
        let cur_off = self.last_src_end;
        let (r, act) = self
            .sink
            .on_open(self.regs, lo, NodeKind::Element, NodeRole::Value);
        self.regs = r;
        if !self.handle_open_action(act, cur_off)? {
            return Ok(idx);
        }
        self.count = idx + 1;

        if !self.emit_scalar_inner(tag, NodeKind::String, NodeRole::Key, 0, h16)? {
            if S::CAN_SKIP && self.skip_depth == 0 {
                self.skip_depth = 1;
                self.skip_suppress_close = false;
            }
            return Ok(idx);
        }
        for &(k, v) in &attrs[..attr_count as usize] {
            if S::CAN_SKIP && self.skip_depth > 0 {
                break;
            }
            let ah = hash_name16(k);
            let keep_val = self.emit_scalar_inner(k, NodeKind::String, NodeRole::Key, 0, ah)?;
            if !keep_val {
                continue;
            }
            if S::CAN_SKIP && self.skip_depth > 0 {
                break;
            }
            if kern_md::memchr_byte(0, v).is_none() {
                let _ = self.emit_scalar_inner(v, NodeKind::Attr, NodeRole::Value, 0, ah)?;
            } else {
                let clean = replace_nul_bytes(v);
                let _ = self.emit_scalar_inner(&clean, NodeKind::Attr, NodeRole::Value, 0, ah)?;
            }
        }
        Ok(idx)
    }

    #[inline]
    fn close_elem(&mut self, off: u64) -> Result<(), EmitErr> {
        if S::CAN_SKIP && self.skip_depth > 0 {
            self.skip_depth -= 1;
            if self.skip_depth == 0 && !self.skip_suppress_close {
                let (r, act) = self.sink.on_close(self.regs, off, NodeKind::Element);
                self.regs = r;
                return self.handle_close_action(act, off);
            }
            return Ok(());
        }
        let (r, act) = self.sink.on_close(self.regs, off, NodeKind::Element);
        self.regs = r;
        self.handle_close_action(act, off)
    }

    #[inline(always)]
    fn set_style(&mut self, elem_idx: u32, style: FactStyle) {
        if self.preserve_styles && (!S::CAN_SKIP || self.skip_depth == 0) {
            self.facts.push(elem_idx, FactKind::Style(style));
        }
    }

    #[inline]
    fn emit_scalar_inner(
        &mut self,
        bytes: &[u8],
        kind: NodeKind,
        role: NodeRole,
        extra_flags: u16,
        h16: u16,
    ) -> Result<bool, EmitErr> {
        if S::CAN_SKIP && self.skip_depth > 0 {
            return Ok(true);
        }
        if bytes.len() > MAX_SCALAR_LEN {
            return Err(EmitErr::Err(MarkdownError::ScalarTooLong));
        }
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(EmitErr::Err(MarkdownError::NodeLimitExceeded));
        }
        let fl = extra_flags
            | if crate::kern::utf8::is_all_ascii(bytes) {
                node_flags::PURE_ASCII
            } else {
                0
            };
        let (r, act, end_off) = if bytes.is_empty() {
            let (r, act) = self.sink.on_scalar(self.regs, 0, 0, kind, role, fl);
            (r, act, self.last_src_end)
        } else if let Some(off) = self.src_offset(bytes) {
            let (r, act) =
                self.sink
                    .on_scalar(self.regs, off as u64, bytes.len() as u32, kind, role, fl);
            (r, act, (off + bytes.len()) as u64)
        } else if let Some(slot) = static_intern_slot(bytes) {
            let cached = self.intern[slot];
            let arena_off = if cached != u32::MAX {
                Some(cached)
            } else if let Some(off) = self.sink.intern_arena_bytes(bytes) {
                self.intern[slot] = off;
                Some(off)
            } else {
                None
            };
            if let Some(aoff) = arena_off
                && let Some((r, act)) =
                    self.sink
                        .try_arena_span(self.regs, aoff, bytes.len() as u32, kind, role, fl)
            {
                (r, act, self.last_src_end)
            } else {
                let (r, act) = self.sink.on_scalar_bytes(self.regs, bytes, kind, role, fl);
                (r, act, self.last_src_end)
            }
        } else {
            let (r, act) = self.sink.on_scalar_bytes(self.regs, bytes, kind, role, fl);
            (r, act, self.last_src_end)
        };
        self.regs = r;
        let cont = self.handle_scalar_action(act, role, end_off)?;
        if h16 != 0 {
            self.sink.set_elem_meta(self.regs, idx, h16);
        }
        self.count = idx + 1;
        Ok(cont)
    }

    #[inline(always)]
    fn emit_text_no_nul(&mut self, bytes: &[u8]) -> Result<(), EmitErr> {
        let ws = if bytes
            .iter()
            .all(|&b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        {
            node_flags::IS_WS_ONLY
        } else {
            0
        };
        let _ = self.emit_scalar_inner(bytes, NodeKind::Text, NodeRole::Value, ws, 0)?;
        Ok(())
    }

    #[inline]
    fn emit_text(&mut self, bytes: &[u8]) -> Result<(), EmitErr> {
        if kern_md::memchr_byte(0, bytes).is_some() {
            let clean_owned = replace_nul_bytes(bytes);
            return self.emit_text_no_nul(&clean_owned);
        }
        self.emit_text_no_nul(bytes)
    }

    #[inline]
    fn emit_raw_html(&mut self, bytes: &[u8]) -> Result<(), EmitErr> {
        let clean_owned;
        let slice = if kern_md::memchr_byte(0, bytes).is_some() {
            clean_owned = replace_nul_bytes(bytes);
            clean_owned.as_slice()
        } else {
            bytes
        };
        let _ = self.emit_scalar_inner(
            slice,
            NodeKind::Text,
            NodeRole::Value,
            node_flags::IS_RAW_HTML,
            0,
        )?;
        Ok(())
    }

    #[inline]
    fn emit_comment(&mut self, bytes: &[u8]) -> Result<(), EmitErr> {
        let clean_owned;
        let slice = if kern_md::memchr_byte(0, bytes).is_some() {
            clean_owned = replace_nul_bytes(bytes);
            clean_owned.as_slice()
        } else {
            bytes
        };
        let _ = self.emit_scalar_inner(slice, NodeKind::Comment, NodeRole::Value, 0, 0)?;
        Ok(())
    }
}

impl<'src> TapeOut<'src, TapeSink<'src>> {
    fn finish_tape(
        mut self,
        close_off: u64,
    ) -> Result<(TreeTape<'src>, Option<TreeFacts>), MarkdownError> {
        self.finished = true;
        self.sink.finish_regs(self.regs);
        let mut dummy = TapeSink::new(&[]);
        core::mem::swap(&mut self.sink, &mut dummy);
        let tape = dummy.finish(close_off).map_err(|e| match e.kind {
            ParseErrorKind::OutOfMemory => MarkdownError::OutOfMemory,
            _ => MarkdownError::NodeLimitExceeded,
        })?;
        self.facts.finalize();
        let facts = core::mem::take(&mut self.facts);
        Ok((tape, (!facts.is_empty()).then_some(facts)))
    }
}

fn replace_nul_bytes(src: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(src.len() + 2);
    let mut start = 0usize;
    while let Some(rel) = kern_md::memchr_byte(0, &src[start..]) {
        out.extend_from_slice(&src[start..start + rel]);
        out.extend_from_slice("\u{FFFD}".as_bytes());
        start += rel + 1;
    }
    out.extend_from_slice(&src[start..]);
    out
}

// ---------------------------------------------------------------------------
// Pass-1 SpineBlockSink (builds compact 16 B BlockEntry spine + Ref/Footnote maps)
// ---------------------------------------------------------------------------

struct SpineData {
    blocks: Vec<BlockEntry>,
    line_spans: Vec<LineSpan>,
    /// Start/end byte spans for container/block timestamps (parallel to `blocks`).
    block_bounds: Vec<(u32, u32)>,
    /// Byte slices stored out-of-line in `arena` (info strings, footnote labels, stripped lines).
    arena: Vec<u8>,
    refs: RefLinkMap,
    footnotes: FootnoteDefSet,
    /// Index of the currently open leaf block (if any).
    cur_leaf: Option<u32>,
    /// True if current open leaf's lines are contiguous in `src` separated solely by `\n`.
    cur_leaf_contiguous: bool,
    cur_leaf_src_start: u32,
    cur_leaf_src_end: u32,
    cur_leaf_first_ls: u32,
    cur_leaf_ls_count: u32,
    /// Code block info string range `(off, len, in_arena)`.
    code_infos: Vec<(u32, u32, bool)>,
    /// Table delimiter lines stored in `arena` `(off, len)` indexed by `extra`.
    table_delims: Vec<(u32, u32)>,
    /// Footnote labels stored in `arena` `(off, len)` indexed by `extra`.
    fn_labels: Vec<(u32, u32)>,
    /// True while a top-level `FencedCode` is open so Pass-1 driver can NEON-leap!
    top_fence_open: Option<(u8, usize, u16)>,
    src_base: usize,
    src_len: usize,
    /// Top-level `<section>` grouping stack `(block_idx, level)`.
    section_stack: Vec<(u32, u8)>,
    group_sections: bool,
    /// Optional frontmatter span `(kind, body_start, body_end, close_end)`.
    frontmatter: Option<(FrontmatterKind, u32, u32, u32)>,
}

impl SpineData {
    fn new(src: &[u8], group_sections: bool) -> Self {
        let est_blocks = (src.len() / 48).max(16);
        Self {
            blocks: Vec::with_capacity(est_blocks),
            line_spans: Vec::with_capacity(est_blocks / 4),
            block_bounds: Vec::with_capacity(est_blocks),
            arena: Vec::new(),
            refs: RefLinkMap::new(),
            footnotes: FootnoteDefSet::new(),
            cur_leaf: None,
            cur_leaf_contiguous: false,
            cur_leaf_src_start: 0,
            cur_leaf_src_end: 0,
            cur_leaf_first_ls: 0,
            cur_leaf_ls_count: 0,
            code_infos: Vec::new(),
            table_delims: Vec::new(),
            fn_labels: Vec::new(),
            top_fence_open: None,
            src_base: src.as_ptr().addr(),
            src_len: src.len(),
            section_stack: if group_sections {
                Vec::with_capacity(6)
            } else {
                Vec::new()
            },
            group_sections,
            frontmatter: None,
        }
    }

    #[inline(always)]
    fn push_arena(&mut self, bytes: &[u8]) -> Result<(u32, u32), MarkdownError> {
        let total = self
            .arena
            .len()
            .checked_add(bytes.len())
            .ok_or(MarkdownError::ScalarTooLong)?;
        if total > MAX_SCALAR_LEN {
            return Err(MarkdownError::ScalarTooLong);
        }
        let off = self.arena.len() as u32;
        self.arena.extend_from_slice(bytes);
        Ok((off, bytes.len() as u32))
    }

    #[inline(always)]
    fn try_src_span(&self, s: &str) -> Option<(u32, u32)> {
        if s.is_empty() {
            return Some((0, 0));
        }
        let ptr = s.as_ptr().addr();
        let end = ptr.checked_add(s.len())?;
        if ptr >= self.src_base && end <= self.src_base + self.src_len {
            let off = (ptr - self.src_base) as u32;
            Some((off, off + s.len() as u32))
        } else {
            None
        }
    }

    #[inline]
    fn push_line_span(
        &mut self,
        s: &str,
        src: &[u8],
        is_first: bool,
        has_nul: bool,
    ) -> Result<(), MarkdownError> {
        if let Some(leaf_idx) = self.cur_leaf
            && has_nul
        {
            self.blocks[leaf_idx as usize].flags |= BLK_HAS_NUL;
        }
        if let Some((ls_s, ls_e)) = self.try_src_span(s) {
            if is_first {
                self.cur_leaf_contiguous = true;
                self.cur_leaf_src_start = ls_s;
                self.cur_leaf_src_end = ls_e;
                self.cur_leaf_first_ls = self.line_spans.len() as u32;
                self.cur_leaf_ls_count = 0;
            } else if self.cur_leaf_contiguous
                && ls_s == self.cur_leaf_src_end + 1
                && src.get(self.cur_leaf_src_end as usize) == Some(&b'\n')
            {
                self.cur_leaf_src_end = ls_e;
            } else {
                if self.cur_leaf_contiguous {
                    // Spill prior contiguous span as the first LineSpan entry.
                    self.cur_leaf_first_ls = self.line_spans.len() as u32;
                    let mut p = self.cur_leaf_src_start as usize;
                    let e = self.cur_leaf_src_end as usize;
                    let mut cnt = 0u32;
                    while p <= e {
                        let nl = kern_md::memchr_byte(b'\n', &src[p..e]).map_or(e, |r| p + r);
                        self.line_spans
                            .push(LineSpan::from_src(p as u32, nl as u32));
                        cnt += 1;
                        if nl == e {
                            break;
                        }
                        p = nl + 1;
                    }
                    self.cur_leaf_ls_count = cnt;
                    self.cur_leaf_contiguous = false;
                }
                self.line_spans.push(LineSpan::from_src(ls_s, ls_e));
                self.cur_leaf_ls_count += 1;
            }
        } else {
            if is_first {
                self.cur_leaf_contiguous = false;
                self.cur_leaf_first_ls = self.line_spans.len() as u32;
                self.cur_leaf_ls_count = 0;
            } else if self.cur_leaf_contiguous {
                self.cur_leaf_first_ls = self.line_spans.len() as u32;
                let mut p = self.cur_leaf_src_start as usize;
                let e = self.cur_leaf_src_end as usize;
                let mut cnt = 0u32;
                while p <= e {
                    let nl = kern_md::memchr_byte(b'\n', &src[p..e]).map_or(e, |r| p + r);
                    self.line_spans
                        .push(LineSpan::from_src(p as u32, nl as u32));
                    cnt += 1;
                    if nl == e {
                        break;
                    }
                    p = nl + 1;
                }
                self.cur_leaf_ls_count = cnt;
                self.cur_leaf_contiguous = false;
            }
            let (off, len) = self.push_arena(s.as_bytes())?;
            self.line_spans.push(LineSpan::from_arena(off, off + len));
            self.cur_leaf_ls_count += 1;
        }
        Ok(())
    }

    #[inline]
    fn push_table_row_span(&mut self, s: &str, has_nul: bool) -> Result<(), MarkdownError> {
        if let Some(leaf_idx) = self.cur_leaf
            && has_nul
        {
            self.blocks[leaf_idx as usize].flags |= BLK_HAS_NUL;
        }
        self.cur_leaf_contiguous = false;
        let ls = if let Some((ls_s, ls_e)) = self.try_src_span(s) {
            LineSpan::from_src(ls_s, ls_e)
        } else {
            let (off, len) = self.push_arena(s.as_bytes())?;
            LineSpan::from_arena(off, off + len)
        };
        self.line_spans.push(ls);
        self.cur_leaf_ls_count += 1;
        Ok(())
    }

    #[inline]
    fn finalize_leaf(&mut self, end_byte: u32) {
        let Some(idx) = self.cur_leaf.take() else {
            return;
        };
        let b = &mut self.blocks[idx as usize];
        if self.cur_leaf_ls_count == 0 && b.kind != BlockKind::Table {
            b.flags |= BLK_CONTIGUOUS;
            b.start_or_aux = self.cur_leaf_src_start;
            b.end_or_count = self.cur_leaf_src_end;
        } else {
            b.flags &= !BLK_CONTIGUOUS;
            b.start_or_aux = self.cur_leaf_first_ls;
            b.end_or_count = self.cur_leaf_ls_count;
        }
        self.block_bounds[idx as usize].1 = end_byte;
        self.cur_leaf_contiguous = false;
        self.cur_leaf_ls_count = 0;
    }

    #[inline]
    fn push_block(&mut self, entry: BlockEntry, start: u32, end: u32) -> u32 {
        let idx = self.blocks.len() as u32;
        self.blocks.push(entry);
        self.block_bounds.push((start, end));
        idx
    }

    #[inline]
    fn close_sections_for_level_at(&mut self, level: u8, end_idx: u32, end_byte: u32) {
        while let Some(&(sec_idx, open_lvl)) = self.section_stack.last() {
            if open_lvl < level {
                break;
            }
            self.section_stack.pop();
            self.blocks[sec_idx as usize].end_or_count = end_idx;
            self.block_bounds[sec_idx as usize].1 = end_byte;
        }
    }

    #[inline]
    fn close_sections_for_level(&mut self, level: u8, end_byte: u32) {
        let cur_idx = self.blocks.len() as u32;
        self.close_sections_for_level_at(level, cur_idx, end_byte);
    }

    #[inline]
    fn open_section_if_top(&mut self, depth: usize, level: u8, start_byte: u32) {
        if depth == 0 && self.group_sections {
            self.close_sections_for_level(level, start_byte);
            let idx = self.push_block(
                BlockEntry {
                    kind: BlockKind::Section,
                    flags: BLK_CONTAINER,
                    aux_u8: level,
                    start_or_aux: 0,
                    end_or_count: 0,
                    extra: 0,
                },
                start_byte,
                start_byte,
            );
            self.section_stack.push((idx, level));
        }
    }

    fn close_all_sections(&mut self, eof: u32) {
        let end_idx = self.blocks.len() as u32;
        while let Some((sec_idx, _)) = self.section_stack.pop() {
            self.blocks[sec_idx as usize].end_or_count = end_idx;
            self.block_bounds[sec_idx as usize].1 = eof;
        }
    }

    #[inline]
    fn materialize_leaf_str<'a>(
        &'a self,
        entry: BlockEntry,
        src: &'a [u8],
        trim_lines: bool,
    ) -> Cow<'a, str> {
        if (entry.flags & BLK_CONTIGUOUS) != 0 {
            let s = entry.start_or_aux as usize;
            let e = entry.end_or_count as usize;
            let slice = src.get(s..e).unwrap_or(&[]);
            let txt = core::str::from_utf8(slice).unwrap_or("");
            if !trim_lines {
                return Cow::Borrowed(txt);
            }
            if !txt.contains('\n') {
                return Cow::Borrowed(txt.trim_matches([' ', '\t']));
            }
            let mut out = String::with_capacity(txt.len());
            let mut lines = txt.split('\n').peekable();
            let mut first = true;
            while let Some(line) = lines.next() {
                if !first {
                    out.push('\n');
                }
                first = false;
                let t = line.trim_start_matches([' ', '\t']);
                if lines.peek().is_none() {
                    out.push_str(t.trim_end_matches([' ', '\t']));
                } else {
                    out.push_str(t);
                }
            }
            return Cow::Owned(out);
        }
        let first = entry.start_or_aux as usize;
        let cnt = entry.end_or_count as usize;
        if cnt == 0 {
            return Cow::Borrowed("");
        }
        if cnt == 1 {
            let ls = self.line_spans[first];
            let raw = if ls.in_arena() {
                &self.arena[ls.start as usize..ls.end() as usize]
            } else {
                src.get(ls.start as usize..ls.end() as usize).unwrap_or(&[])
            };
            let txt = core::str::from_utf8(raw).unwrap_or("");
            return Cow::Borrowed(if trim_lines {
                txt.trim_matches([' ', '\t'])
            } else {
                txt
            });
        }
        let mut out = String::new();
        for k in 0..cnt {
            if k > 0 {
                out.push('\n');
            }
            let ls = self.line_spans[first + k];
            let raw = if ls.in_arena() {
                &self.arena[ls.start as usize..ls.end() as usize]
            } else {
                src.get(ls.start as usize..ls.end() as usize).unwrap_or(&[])
            };
            let txt = core::str::from_utf8(raw).unwrap_or("");
            if trim_lines {
                let t = txt.trim_start_matches([' ', '\t']);
                if k + 1 == cnt {
                    out.push_str(t.trim_end_matches([' ', '\t']));
                } else {
                    out.push_str(t);
                }
            } else {
                out.push_str(txt);
            }
        }
        Cow::Owned(out)
    }
}

struct SpineBlockSink<'src> {
    src: &'src [u8],
    data: SpineData,
    saw_first_line_in_leaf: bool,
}

impl<'src> BlockSink for SpineBlockSink<'src> {
    #[inline]
    fn wants_ref_defs(&self) -> bool {
        true
    }

    #[inline]
    fn on_ref_def(&mut self, key: String, dest: String, title: Option<String>) {
        self.data.refs.entry(key).or_insert((dest, title));
    }

    fn on_container_open(
        &mut self,
        kind: ContainerKind,
        label: &str,
        meta: LineMeta,
    ) -> Result<u32, MarkdownError> {
        let idx = match kind {
            ContainerKind::BlockQuote => self.data.push_block(
                BlockEntry {
                    kind: BlockKind::BlockQuote,
                    flags: BLK_CONTAINER,
                    aux_u8: 0,
                    start_or_aux: 0,
                    end_or_count: 0,
                    extra: 0,
                },
                meta.byte_start as u32,
                meta.byte_end as u32,
            ),
            ContainerKind::List { ordered, start, .. } => {
                let fl = BLK_CONTAINER | BLK_IS_TIGHT | if ordered { BLK_ORDERED } else { 0 };
                self.data.push_block(
                    BlockEntry {
                        kind: BlockKind::List,
                        flags: fl,
                        aux_u8: 0,
                        start_or_aux: 0,
                        end_or_count: 0,
                        extra: start,
                    },
                    meta.byte_start as u32,
                    meta.byte_end as u32,
                )
            }
            ContainerKind::ListItem { .. } => self.data.push_block(
                BlockEntry {
                    kind: BlockKind::ListItem,
                    flags: BLK_CONTAINER,
                    aux_u8: 0,
                    start_or_aux: 0,
                    end_or_count: 0,
                    extra: 0,
                },
                meta.byte_start as u32,
                meta.byte_end as u32,
            ),
            ContainerKind::FootnoteDef => {
                let norm = normalize_ref_label(label);
                if !norm.is_empty() {
                    self.data.footnotes.insert(norm);
                }
                let (off, len) = self.data.push_arena(label.as_bytes())?;
                let fi = self.data.fn_labels.len() as u32;
                self.data.fn_labels.push((off, len));
                self.data.push_block(
                    BlockEntry {
                        kind: BlockKind::FootnoteDef,
                        flags: BLK_CONTAINER,
                        aux_u8: 0,
                        start_or_aux: 0,
                        end_or_count: 0,
                        extra: fi,
                    },
                    meta.byte_start as u32,
                    meta.byte_end as u32,
                )
            }
        };
        Ok(idx)
    }

    fn on_container_close(
        &mut self,
        id: u32,
        _kind: ContainerKind,
        end_byte: u64,
    ) -> Result<(), MarkdownError> {
        let end_idx = self.data.blocks.len() as u32;
        self.data.blocks[id as usize].end_or_count = end_idx;
        self.data.block_bounds[id as usize].1 = end_byte as u32;
        Ok(())
    }

    #[inline]
    fn on_list_loose(&mut self, list_id: u32) {
        self.data.blocks[list_id as usize].flags &= !BLK_IS_TIGHT;
    }

    #[inline]
    fn on_callout(&mut self, bq_id: u32, kind: CalloutKind) {
        self.data.blocks[bq_id as usize].kind = BlockKind::Callout;
        self.data.blocks[bq_id as usize].aux_u8 = kind as u8;
    }

    #[inline]
    fn on_task_item(&mut self, item_id: u32, checked: bool, _meta: LineMeta) {
        let fl = BLK_TASK_ITEM | if checked { BLK_TASK_CHECK } else { 0 };
        self.data.blocks[item_id as usize].flags |= fl;
    }

    fn on_atx_heading(
        &mut self,
        depth: usize,
        level: u8,
        content: &str,
        _title_off: usize,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        self.data
            .open_section_if_top(depth, level, meta.byte_start as u32);
        let (s, e, fl) = match self.data.try_src_span(content) {
            Some((a, b)) => (a, b, BLK_CONTIGUOUS),
            None => {
                let (off, len) = self.data.push_arena(content.as_bytes())?;
                let ls_idx = self.data.line_spans.len() as u32;
                self.data
                    .line_spans
                    .push(LineSpan::from_arena(off, off + len));
                (ls_idx, 1, 0)
            }
        };
        let extra_nul = if meta.has_nul { BLK_HAS_NUL } else { 0 };
        self.data.push_block(
            BlockEntry {
                kind: BlockKind::Heading,
                flags: fl | extra_nul,
                aux_u8: level,
                start_or_aux: s,
                end_or_count: e,
                extra: 0,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        Ok(())
    }

    fn on_thematic_break(&mut self, _depth: usize, meta: LineMeta) -> Result<(), MarkdownError> {
        self.data.push_block(
            BlockEntry {
                kind: BlockKind::ThematicBreak,
                flags: 0,
                aux_u8: 0,
                start_or_aux: 0,
                end_or_count: 0,
                extra: 0,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        Ok(())
    }

    fn on_fence_open(
        &mut self,
        depth: usize,
        _containers: &[ContainerFrame],
        findent: usize,
        fence_char: u8,
        fence_len: usize,
        info: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        let info_idx = if info.is_empty() {
            u32::MAX
        } else {
            let (off, len, in_arena) = match self.data.try_src_span(info) {
                Some((s, e)) => (s, e - s, false),
                None => {
                    let (off, len) = self.data.push_arena(info.as_bytes())?;
                    (off, len, true)
                }
            };
            let ci = self.data.code_infos.len() as u32;
            self.data.code_infos.push((off, len, in_arena));
            ci
        };
        let fl = BLK_ORDERED | if fence_char != b'`' { BLK_ALT_STYLE } else { 0 };
        let idx = self.data.push_block(
            BlockEntry {
                kind: BlockKind::CodeBlock,
                flags: fl,
                aux_u8: 0,
                start_or_aux: 0,
                end_or_count: 0,
                extra: info_idx,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        self.data.cur_leaf = Some(idx);
        self.data.cur_leaf_contiguous = true;
        self.data.cur_leaf_src_start = meta.next_byte as u32;
        self.data.cur_leaf_src_end = meta.next_byte as u32;
        self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
        self.data.cur_leaf_ls_count = 0;
        self.saw_first_line_in_leaf = false;
        if depth == 0 {
            self.data.top_fence_open = Some((fence_char, fence_len, findent as u16));
        }
        Ok(())
    }

    fn on_fence_line(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        let first = !self.saw_first_line_in_leaf;
        self.saw_first_line_in_leaf = true;
        self.data
            .push_line_span(text, self.src, first, meta.has_nul)?;
        Ok(())
    }

    fn on_fence_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        self.data.top_fence_open = None;
        if !self.saw_first_line_in_leaf {
            self.data.cur_leaf_src_end = self.data.cur_leaf_src_start;
        } else if self.data.cur_leaf_ls_count == 0
            && self.data.cur_leaf_src_start == self.data.cur_leaf_src_end
        {
            // Single empty body line: record a 1-entry LineSpan so Pass 2 emits `\n`.
            self.data.cur_leaf_contiguous = false;
            self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
            self.data.line_spans.push(LineSpan::from_src(0, 0));
            self.data.cur_leaf_ls_count = 1;
        }
        self.data.finalize_leaf(end_byte as u32);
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
        let idx = self.data.push_block(
            BlockEntry {
                kind: BlockKind::CodeBlock,
                flags: 0, // Indented code (BLK_ORDERED == 0)
                aux_u8: 0,
                start_or_aux: 0,
                end_or_count: 0,
                extra: u32::MAX,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        self.data.cur_leaf = Some(idx);
        self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
        self.data.cur_leaf_ls_count = 0;
        self.saw_first_line_in_leaf = false;
        Ok(())
    }

    fn on_indented_code_line(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        let first = !self.saw_first_line_in_leaf;
        self.saw_first_line_in_leaf = true;
        self.data
            .push_line_span(text, self.src, first, meta.has_nul)?;
        Ok(())
    }

    fn on_indented_code_close(
        &mut self,
        end_byte: u64,
        _end_line: u32,
    ) -> Result<(), MarkdownError> {
        // A contiguous indented code block is always a single non-blank line (any subsequent
        // line strips >= 1 indent byte, breaking contiguity into `line_spans`).
        if self.data.cur_leaf_contiguous {
            debug_assert!(
                !self.src
                    [self.data.cur_leaf_src_start as usize..self.data.cur_leaf_src_end as usize]
                    .iter()
                    .all(|&b| matches!(b, b' ' | b'\t' | b'\r'))
            );
        } else if self.data.cur_leaf_ls_count > 0 {
            // Trim trailing blank lines from multi-line indented code blocks.
            let first = self.data.cur_leaf_first_ls as usize;
            while self.data.cur_leaf_ls_count > 0 {
                let last_ls =
                    self.data.line_spans[first + self.data.cur_leaf_ls_count as usize - 1];
                let bytes = if last_ls.in_arena() {
                    &self.data.arena[last_ls.start as usize..last_ls.end() as usize]
                } else {
                    self.src
                        .get(last_ls.start as usize..last_ls.end() as usize)
                        .unwrap_or(&[])
                };
                if bytes.iter().all(|&b| matches!(b, b' ' | b'\t')) {
                    self.data.line_spans.pop();
                    self.data.cur_leaf_ls_count -= 1;
                } else {
                    break;
                }
            }
        }
        self.data.finalize_leaf(end_byte as u32);
        Ok(())
    }

    fn on_html_block_open(
        &mut self,
        _depth: usize,
        kind: HtmlBlockType,
        first_line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        // CommonMark 0.31.2 #713 short comments (`<!-->`, `<!--->`) stay `HtmlBlock` (`IS_RAW_HTML`)
        // so HTML and Markdown writers preserve them verbatim, while standard `<!--...-->` becomes
        // `BlockKind::HtmlComment` (`NodeKind::Comment`).
        let is_short_comment = kind == HtmlBlockType::Type2
            && first_line
                .trim_start_matches([' ', '\t'])
                .strip_prefix("<!--")
                .is_some_and(|after| after.starts_with('>') || after.starts_with("->"));
        let is_comment = kind == HtmlBlockType::Type2 && !is_short_comment;
        let idx = self.data.push_block(
            BlockEntry {
                kind: if is_comment {
                    BlockKind::HtmlComment
                } else {
                    BlockKind::HtmlBlock
                },
                flags: 0,
                aux_u8: kind as u8,
                start_or_aux: 0,
                end_or_count: 0,
                extra: 0,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        self.data.cur_leaf = Some(idx);
        self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
        self.data.cur_leaf_ls_count = 0;
        self.saw_first_line_in_leaf = true;
        self.data
            .push_line_span(first_line, self.src, true, meta.has_nul)?;
        Ok(())
    }

    fn on_html_block_line(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.data
            .push_line_span(text, self.src, false, meta.has_nul)?;
        Ok(())
    }

    fn on_html_block_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        self.data.finalize_leaf(end_byte as u32);
        Ok(())
    }

    fn on_paragraph_line(
        &mut self,
        _depth: usize,
        text: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        if self.data.cur_leaf.is_none() {
            let idx = self.data.push_block(
                BlockEntry {
                    kind: BlockKind::Paragraph,
                    flags: 0,
                    aux_u8: 0,
                    start_or_aux: 0,
                    end_or_count: 0,
                    extra: 0,
                },
                meta.byte_start as u32,
                meta.byte_end as u32,
            );
            self.data.cur_leaf = Some(idx);
            self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
            self.data.cur_leaf_ls_count = 0;
            self.saw_first_line_in_leaf = true;
            self.data
                .push_line_span(text, self.src, true, meta.has_nul)?;
        } else {
            self.data
                .push_line_span(text, self.src, false, meta.has_nul)?;
        }
        Ok(())
    }

    fn on_paragraph_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        self.data.finalize_leaf(end_byte as u32);
        Ok(())
    }

    fn on_setext_heading(
        &mut self,
        depth: usize,
        level: u8,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        // Promote the active Paragraph into a Setext Heading (and wrap in <section> if top-level!).
        let Some(p_idx) = self.data.cur_leaf.take() else {
            return Ok(());
        };
        let p_start = self.data.block_bounds[p_idx as usize].0;
        self.data.cur_leaf = Some(p_idx);
        self.data.finalize_leaf(meta.byte_end as u32);
        let h_entry = BlockEntry {
            kind: BlockKind::Heading,
            flags: self.data.blocks[p_idx as usize].flags | BLK_ALT_STYLE,
            aux_u8: level,
            start_or_aux: self.data.blocks[p_idx as usize].start_or_aux,
            end_or_count: self.data.blocks[p_idx as usize].end_or_count,
            extra: 0,
        };
        if depth == 0 && self.data.group_sections {
            // Insert Section container right before this heading by shifting one slot (rare Setext!).
            self.data.close_sections_for_level_at(level, p_idx, p_start);
            self.data.blocks[p_idx as usize] = BlockEntry {
                kind: BlockKind::Section,
                flags: BLK_CONTAINER,
                aux_u8: level,
                start_or_aux: 0,
                end_or_count: 0,
                extra: 0,
            };
            self.data.block_bounds[p_idx as usize] = (p_start, meta.byte_end as u32);
            self.data.push_block(h_entry, p_start, meta.byte_end as u32);
            self.data.section_stack.push((p_idx, level));
        } else {
            self.data.blocks[p_idx as usize] = h_entry;
            self.data.block_bounds[p_idx as usize].1 = meta.byte_end as u32;
        }
        Ok(())
    }

    fn on_table_open(
        &mut self,
        _depth: usize,
        delim_line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        // Pop the preceding header line out of the open Paragraph, preserving earlier non-blank lines!
        let mut earlier_lines_left = false;
        if self.data.cur_leaf.is_some() {
            if self.data.cur_leaf_ls_count > 1 {
                self.data.line_spans.pop();
                self.data.cur_leaf_ls_count -= 1;
                let first = self.data.cur_leaf_first_ls as usize;
                let cnt = self.data.cur_leaf_ls_count as usize;
                let all_blank = (0..cnt).all(|k| {
                    let ls = self.data.line_spans[first + k];
                    let bytes = if ls.in_arena() {
                        &self.data.arena[ls.start as usize..ls.end() as usize]
                    } else {
                        self.src
                            .get(ls.start as usize..ls.end() as usize)
                            .unwrap_or(&[])
                    };
                    bytes.iter().all(|&b| matches!(b, b' ' | b'\t'))
                });
                if all_blank {
                    self.data.line_spans.truncate(first);
                    self.data.cur_leaf_ls_count = 0;
                    self.data.blocks.pop();
                    self.data.block_bounds.pop();
                    self.data.cur_leaf = None;
                } else {
                    earlier_lines_left = true;
                }
            } else if !self.data.cur_leaf_contiguous && self.data.cur_leaf_ls_count == 1 {
                self.data.line_spans.pop();
                self.data.cur_leaf_ls_count = 0;
                self.data.blocks.pop();
                self.data.block_bounds.pop();
                self.data.cur_leaf = None;
            } else if self.data.cur_leaf_contiguous
                && self.data.cur_leaf_src_end > self.data.cur_leaf_src_start
                && let Some(rel) = memchr::memrchr(
                    b'\n',
                    &self.src[self.data.cur_leaf_src_start as usize
                        ..self.data.cur_leaf_src_end as usize],
                )
            {
                // Split contiguous multi-line paragraph before its last `\n` so intro lines stay.
                let new_end = self.data.cur_leaf_src_start + rel as u32;
                let rem = &self.src[self.data.cur_leaf_src_start as usize..new_end as usize];
                if rem
                    .iter()
                    .all(|&b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                {
                    self.data.blocks.pop();
                    self.data.block_bounds.pop();
                    self.data.cur_leaf = None;
                } else {
                    self.data.cur_leaf_src_end = new_end;
                    earlier_lines_left = true;
                }
            } else {
                // Single contiguous header line: drop the paragraph block.
                self.data.blocks.pop();
                self.data.block_bounds.pop();
                self.data.cur_leaf = None;
            }
            if earlier_lines_left {
                self.data.finalize_leaf(meta.byte_start as u32);
            }
        }
        let (off, len) = self.data.push_arena(delim_line.as_bytes())?;
        let ti = self.data.table_delims.len() as u32;
        self.data.table_delims.push((off, len));
        let idx = self.data.push_block(
            BlockEntry {
                kind: BlockKind::Table,
                flags: 0,
                aux_u8: 0,
                start_or_aux: 0,
                end_or_count: 0,
                extra: ti,
            },
            meta.byte_start as u32,
            meta.byte_end as u32,
        );
        self.data.cur_leaf = Some(idx);
        self.data.cur_leaf_contiguous = false;
        self.data.cur_leaf_first_ls = self.data.line_spans.len() as u32;
        self.data.cur_leaf_ls_count = 0;
        self.saw_first_line_in_leaf = false;
        Ok(())
    }

    fn on_table_row(&mut self, text: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.saw_first_line_in_leaf = true;
        self.data.push_table_row_span(text, meta.has_nul)?;
        Ok(())
    }

    fn on_table_close(&mut self, end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        self.data.finalize_leaf(end_byte as u32);
        Ok(())
    }
}

/// Runs Pass 1 over `src`, leaping across top-level fenced code blocks with NEON/AVX2
/// `kern::markdown::find_closing_fence`.
fn run_spine_pass1(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<SpineData, MarkdownError> {
    if src.len() > MAX_SCALAR_LEN {
        return Err(MarkdownError::ScalarTooLong);
    }
    let src_str = core::str::from_utf8(src).map_err(|_| MarkdownError::InvalidUtf8)?;
    let bom_off = if src.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let mut pos = bom_off;
    let mut line_num = 1u32;

    let mut sink = SpineBlockSink {
        src,
        data: SpineData::new(src, opts.group_sections),
        saw_first_line_in_leaf: false,
    };

    // Frontmatter check at offset 0 (after BOM), bounded to 64 KiB.
    if opts.frontmatter && pos < src.len() {
        let init_end = src.len().min(MAX_FRONTMATTER_BYTES);
        if pos < init_end {
            let first_scan = kern_md::scan_line_end(&src[pos..init_end]);
            let first_truncated = first_scan.end == kern_md::LineEnd::Eof
                || (first_scan.end == kern_md::LineEnd::Cr
                    && pos + first_scan.total_len == init_end
                    && init_end < src.len());
            if !first_truncated {
                let first_line = &src_str[pos..pos + first_scan.content_len];
                if let Some(fk) = FrontmatterKind::open_match(first_line) {
                    let body_start = pos + first_scan.total_len;
                    let search_end = body_start
                        .saturating_add(MAX_FRONTMATTER_BYTES)
                        .min(src.len());
                    let (close_a, close_b) = fk.close_delims();
                    let mut scan = body_start;
                    let mut body_lines: Vec<&str> = Vec::new();
                    while scan < search_end {
                        let ls = kern_md::scan_line_end(&src[scan..search_end]);
                        if search_end < src.len() && ls.end == kern_md::LineEnd::Eof {
                            break;
                        }
                        let s = &src_str[scan..scan + ls.content_len];
                        let trimmed = s.trim_end_matches([' ', '\t']);
                        let truncated_at_limit = search_end < src.len()
                            && ls.end == kern_md::LineEnd::Cr
                            && scan + ls.total_len == search_end;
                        if !truncated_at_limit && (trimmed == close_a || trimmed == close_b) {
                            if is_frontmatter_body_valid(fk.lang(), &body_lines) {
                                let body_end = scan;
                                let close_end = scan + ls.total_len;
                                sink.data.frontmatter = Some((
                                    fk,
                                    body_start as u32,
                                    body_end as u32,
                                    close_end as u32,
                                ));
                                pos = close_end;
                                line_num = (body_lines.len() as u32) + 3;
                            }
                            break;
                        }
                        body_lines.push(s);
                        scan += ls.total_len;
                        if ls.end == kern_md::LineEnd::Eof {
                            break;
                        }
                    }
                }
            }
        }
    }

    let mut machine = BlockMachine::new(sink, opts.max_depth);

    while pos < src.len() {
        if (line_num & 0x3FF) == 0 && cancel.is_cancelled() {
            return Err(MarkdownError::Cancelled);
        }
        let ls = kern_md::scan_line_end(&src[pos..]);
        let line = &src_str[pos..pos + ls.content_len];
        let meta = LineMeta {
            byte_start: pos as u64,
            byte_end: (pos + ls.content_len) as u64,
            next_byte: (pos + ls.total_len) as u64,
            line_num,
            has_nul: ls.has_nul,
        };
        machine.feed_line(line, meta)?;
        pos += ls.total_len;
        line_num = line_num.saturating_add(1);

        // Vectorized NEON/AVX2 closing-fence leap for top-level unindented fenced code blocks!
        if let Some((fc, flen, strip_cols)) = machine.sink.data.top_fence_open.take()
            && strip_cols == 0
        {
            if let Some((body_end_rel, after_close_rel)) =
                kern_md::find_closing_fence(&src[pos..], fc, flen)
            {
                let body_end = pos + body_end_rel;
                let after_close = pos + after_close_rel;
                let has_nul = kern_md::memchr_byte(0, &src[pos..body_end]).is_some();
                if let Some(leaf_idx) = machine.sink.data.cur_leaf {
                    if has_nul {
                        machine.sink.data.blocks[leaf_idx as usize].flags |= BLK_HAS_NUL;
                    }
                    machine.sink.data.cur_leaf_contiguous = true;
                    machine.sink.data.cur_leaf_src_start = pos as u32;
                    machine.sink.data.cur_leaf_src_end = body_end as u32;
                    machine.sink.data.cur_leaf_ls_count = 0;
                    machine.sink.saw_first_line_in_leaf = body_end > pos;
                }
                machine.sink.data.finalize_leaf(after_close as u32);
                machine.close_top_fence_direct(after_close as u64, line_num)?;
                pos = after_close;
                line_num = line_num.saturating_add(1);
            } else {
                // Unclosed fence runs to EOF: record contiguous span directly!
                let body_end = src.len();
                let has_nul = kern_md::memchr_byte(0, &src[pos..body_end]).is_some();
                if let Some(leaf_idx) = machine.sink.data.cur_leaf {
                    if has_nul {
                        machine.sink.data.blocks[leaf_idx as usize].flags |= BLK_HAS_NUL;
                    }
                    machine.sink.data.cur_leaf_contiguous = true;
                    machine.sink.data.cur_leaf_src_start = pos as u32;
                    machine.sink.data.cur_leaf_src_end = body_end as u32;
                    machine.sink.data.cur_leaf_ls_count = 0;
                    machine.sink.saw_first_line_in_leaf = body_end > pos;
                }
                pos = body_end;
            }
        }
    }

    let mut sink = machine.finish(src.len() as u64)?;
    sink.data.close_all_sections(src.len() as u32);
    Ok(sink.data)
}

// ---------------------------------------------------------------------------
// Pass-2 Direct Emission (`InlineEmitSink` -> `TapeOut`)
// ---------------------------------------------------------------------------

struct TapeInlineSink<'a, 'src, S: MarkdownSink> {
    out: &'a mut TapeOut<'src, S>,
    end_off: u64,
    has_nul: bool,
    err: Option<EmitErr>,
    tmp: &'a mut Vec<u8>,
    tmp_str: &'a mut String,
    capped_stack: Vec<&'static [u8]>,
}

impl<'a, 'src, S: MarkdownSink> TapeInlineSink<'a, 'src, S> {
    #[inline(always)]
    fn capture(&mut self, r: Result<(), EmitErr>) {
        if self.err.is_none()
            && let Err(e) = r
        {
            self.err = Some(e);
        }
    }
}

impl<'b, 'src, S: MarkdownSink> InlineEmitSink<'b> for TapeInlineSink<'_, 'src, S> {
    #[inline(always)]
    fn on_text(&mut self, s: &'b str) {
        if s.is_empty() || self.err.is_some() {
            return;
        }
        let r = if self.has_nul {
            self.out.emit_text(s.as_bytes())
        } else {
            self.out.emit_text_no_nul(s.as_bytes())
        };
        self.capture(r);
    }

    #[inline(always)]
    fn on_text_bytes(&mut self, b: &[u8]) {
        if b.is_empty() || self.err.is_some() {
            return;
        }
        let r = if self.has_nul {
            self.out.emit_text(b)
        } else {
            self.out.emit_text_no_nul(b)
        };
        self.capture(r);
    }

    #[inline]
    fn on_raw_html(&mut self, s: &'b str) {
        if s.is_empty() || self.err.is_some() {
            return;
        }
        let r = self.out.emit_raw_html(s.as_bytes());
        self.capture(r);
    }

    #[inline]
    fn on_comment(&mut self, body: &'b str) {
        if self.err.is_some() {
            return;
        }
        let r = self.out.emit_comment(body.as_bytes());
        self.capture(r);
    }

    #[inline]
    fn on_hard_break(&mut self) {
        if self.err.is_some() {
            return;
        }
        let end = self.end_off;
        let r = self
            .out
            .open_elem(b"br", &[])
            .and_then(|_| self.out.close_elem(end));
        self.capture(r);
    }

    #[inline]
    fn on_code_span(&mut self, raw: &'b str, space_trimmed: bool) {
        if self.err.is_some() {
            return;
        }
        let inner = if space_trimmed && raw.len() >= 2 {
            &raw[1..raw.len() - 1]
        } else {
            raw
        };
        let end = self.end_off;
        let has_nl = kern_md::memchr_byte(b'\n', inner.as_bytes()).is_some();
        if !has_nl {
            let r = self
                .out
                .open_elem(b"code", &[])
                .and_then(|_| {
                    if !inner.is_empty() {
                        if self.has_nul {
                            self.out.emit_text(inner.as_bytes())
                        } else {
                            self.out.emit_text_no_nul(inner.as_bytes())
                        }
                    } else {
                        Ok(())
                    }
                })
                .and_then(|_| self.out.close_elem(end));
            self.capture(r);
            return;
        }
        self.tmp.clear();
        let bytes = inner.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            if bytes[i] == b'\n' {
                self.tmp.push(b' ');
            } else {
                self.tmp.push(bytes[i]);
            }
            i += 1;
        }
        let r = self
            .out
            .open_elem(b"code", &[])
            .and_then(|_| self.out.emit_text(self.tmp))
            .and_then(|_| self.out.close_elem(end));
        self.capture(r);
    }

    #[inline]
    fn on_open_em(&mut self, underscore: bool) {
        if self.err.is_some() {
            return;
        }
        if self.out.semantic_depth >= self.out.max_depth {
            let lit: &'static [u8] = if underscore { b"_" } else { b"*" };
            self.capped_stack.push(lit);
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.semantic_depth += 1;
        let r = self.out.open_elem(b"em", &[]).map(|idx| {
            if underscore {
                self.out.set_style(idx, FactStyle::Underscore);
            }
        });
        self.capture(r);
    }

    #[inline]
    fn on_close_em(&mut self) {
        if self.err.is_some() {
            return;
        }
        if let Some(lit) = self.capped_stack.pop() {
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.pop_depth();
        let r = self.out.close_elem(self.end_off);
        self.capture(r);
    }

    #[inline]
    fn on_open_strong(&mut self, underscore: bool) {
        if self.err.is_some() {
            return;
        }
        if self.out.semantic_depth >= self.out.max_depth {
            let lit: &'static [u8] = if underscore { b"__" } else { b"**" };
            self.capped_stack.push(lit);
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.semantic_depth += 1;
        let r = self.out.open_elem(b"strong", &[]).map(|idx| {
            if underscore {
                self.out.set_style(idx, FactStyle::Underscore);
            }
        });
        self.capture(r);
    }

    #[inline]
    fn on_close_strong(&mut self) {
        if self.err.is_some() {
            return;
        }
        if let Some(lit) = self.capped_stack.pop() {
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.pop_depth();
        let r = self.out.close_elem(self.end_off);
        self.capture(r);
    }

    #[inline]
    fn on_open_del(&mut self, double: bool) {
        if self.err.is_some() {
            return;
        }
        if self.out.semantic_depth >= self.out.max_depth {
            let lit: &'static [u8] = if double { b"~~" } else { b"~" };
            self.capped_stack.push(lit);
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.semantic_depth += 1;
        let r = self.out.open_elem(b"del", &[]).map(|_| ());
        self.capture(r);
    }

    #[inline]
    fn on_close_del(&mut self) {
        if self.err.is_some() {
            return;
        }
        if let Some(lit) = self.capped_stack.pop() {
            let r = self.out.emit_text_no_nul(lit);
            self.capture(r);
            return;
        }
        self.out.pop_depth();
        let r = self.out.close_elem(self.end_off);
        self.capture(r);
    }

    #[inline]
    fn on_open_link(&mut self, href: &str, title: Option<&str>, _is_autolink: bool) {
        if self.err.is_some() {
            return;
        }
        if self.out.semantic_depth >= self.out.max_depth {
            self.capped_stack.push(b"");
            return;
        }
        self.out.semantic_depth += 1;
        let r = if let Some(t) = title {
            self.out.open_elem(
                b"a",
                &[(b"href", href.as_bytes()), (b"title", t.as_bytes())],
            )
        } else {
            self.out.open_elem(b"a", &[(b"href", href.as_bytes())])
        };
        self.capture(r.map(|_| ()));
    }

    #[inline]
    fn on_close_link(&mut self) {
        if self.err.is_some() {
            return;
        }
        if self.capped_stack.pop().is_some() {
            return;
        }
        self.out.pop_depth();
        let r = self.out.close_elem(self.end_off);
        self.capture(r);
    }

    #[inline]
    fn on_image(&mut self, src: &str, alt: &str, title: Option<&str>) {
        if self.err.is_some() {
            return;
        }
        let end = self.end_off;
        let r = if let Some(t) = title {
            self.out.open_elem(
                b"img",
                &[
                    (b"src", src.as_bytes()),
                    (b"alt", alt.as_bytes()),
                    (b"title", t.as_bytes()),
                ],
            )
        } else {
            self.out.open_elem(
                b"img",
                &[(b"src", src.as_bytes()), (b"alt", alt.as_bytes())],
            )
        }
        .and_then(|_| self.out.close_elem(end));
        self.capture(r);
    }

    #[inline]
    fn on_footnote_ref(&mut self, label: &'b str, slug: &str) {
        if self.err.is_some() {
            return;
        }
        let end = self.end_off;
        self.tmp_str.clear();
        self.tmp_str.push_str("#fn-");
        self.tmp_str.push_str(slug);
        let href_len = self.tmp_str.len();
        self.tmp_str.push_str("fnref-");
        self.tmp_str.push_str(slug);
        let href = &self.tmp_str.as_bytes()[..href_len];
        let id = &self.tmp_str.as_bytes()[href_len..];
        let r = self
            .out
            .open_elem(b"sup", &[])
            .and_then(|_| {
                self.out.open_elem(
                    b"a",
                    &[
                        (b"href", href),
                        (b"id", id),
                        (b"data-footnote-ref", label.as_bytes()),
                    ],
                )
            })
            .and_then(|_| self.out.emit_text(label.as_bytes()))
            .and_then(|_| self.out.close_elem(end))
            .and_then(|_| self.out.close_elem(end));
        self.capture(r);
    }
}

#[inline]
fn level_bytes(level: u8) -> &'static [u8] {
    match level {
        1 => b"1",
        2 => b"2",
        3 => b"3",
        4 => b"4",
        5 => b"5",
        _ => b"6",
    }
}

#[inline]
fn heading_tag(level: u8) -> &'static [u8] {
    match level {
        1 => b"h1",
        2 => b"h2",
        3 => b"h3",
        4 => b"h4",
        5 => b"h5",
        _ => b"h6",
    }
}

fn emit_spine<'src, S: MarkdownSink>(
    src: &'src [u8],
    spine: &SpineData,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    out: &mut TapeOut<'src, S>,
) -> Result<(), EmitErr> {
    out.open_doc()?;

    if let Some((fk, body_s, body_e, close_e)) = spine.frontmatter {
        out.last_src_end = 0;
        out.open_elem(b"frontmatter", &[(b"lang", fk.lang().as_bytes())])?;
        let mut body = &src[body_s as usize..body_e as usize];
        // Normalize trailing single newline so frontmatter payload matches existing contract.
        if let Some(b) = body.strip_suffix(b"\n") {
            body = b.strip_suffix(b"\r").unwrap_or(b);
        } else if let Some(b) = body.strip_suffix(b"\r") {
            body = b;
        }
        if !body.is_empty() {
            if kern_md::memchr_byte(b'\r', body).is_none() {
                out.emit_text(body)?;
            } else {
                let norm = core::str::from_utf8(body)
                    .unwrap_or("")
                    .replace("\r\n", "\n")
                    .replace('\r', "\n");
                out.emit_text(norm.as_bytes())?;
            }
        }
        out.close_elem(close_e as u64)?;
    }

    let ref_opt = (!spine.refs.is_empty()).then_some(&spine.refs);
    let fn_opt = (!spine.footnotes.is_empty()).then_some(&spine.footnotes);
    let mut inline_scratch = InlineScratch::new();
    let ref_budget = src
        .len()
        .saturating_mul(10)
        .max(64 * 1024)
        .min(opts.max_bytes);
    inline_scratch.set_ref_expand_budget(ref_budget);
    let mut slugs = SlugDedupTable::new(
        (spine.blocks.len() / 3).max(16),
        derive_hash_seed(opts.hash_seed, src.len(), src),
    );
    let mut open_stack: Vec<(u32, BlockKind, u32)> = Vec::with_capacity(16);
    let mut cls_buf = String::with_capacity(32);
    let mut id_buf = String::with_capacity(32);
    let mut num_buf = [0u8; 10];
    let mut plain_buf = String::new();
    let mut tmp_buf: Vec<u8> = Vec::new();
    let mut tmp_str: String = String::new();
    let mut tight_item_stack: Vec<bool> = Vec::with_capacity(16);

    let nblocks = spine.blocks.len();
    let mut bi = 0usize;
    while bi < nblocks {
        if (bi & 0xFF) == 0 && cancel.is_cancelled() {
            return Err(EmitErr::Err(MarkdownError::Cancelled));
        }
        // Close any containers whose `end_block_idx <= bi`.
        while let Some(&(_, kind, end_idx)) = open_stack.last() {
            if (bi as u32) < end_idx {
                break;
            }
            open_stack.pop();
            let close_off = spine
                .block_bounds
                .get(end_idx.saturating_sub(1) as usize)
                .map_or(src.len() as u64, |b| b.1 as u64);
            match kind {
                BlockKind::List => {
                    tight_item_stack.pop();
                    out.pop_depth();
                    out.close_elem(close_off)?;
                }
                BlockKind::BlockQuote | BlockKind::Callout | BlockKind::FootnoteDef => {
                    out.pop_depth();
                    out.close_elem(close_off)?;
                }
                BlockKind::Section | BlockKind::ListItem => {
                    out.close_elem(close_off)?;
                }
                _ => {}
            }
        }

        let entry = spine.blocks[bi];
        let (bstart, bend) = spine.block_bounds[bi];
        let bstart_u64 = bstart as u64;
        let bend_u64 = bend as u64;

        // O(1) skip for DemandSink when inside a skipped subtree!
        if S::CAN_SKIP && out.skip_depth > 0 {
            if (entry.flags & BLK_CONTAINER) != 0 {
                let jump = entry.end_or_count as usize;
                if jump > bi {
                    bi = jump;
                    continue;
                }
            }
            bi += 1;
            continue;
        }

        match entry.kind {
            BlockKind::Section => {
                // Peek immediately following Heading to compute `id` & `data-title` in ONE pass.
                let next_entry = spine.blocks.get(bi + 1).copied();
                let next_raw = next_entry
                    .filter(|he| he.kind == BlockKind::Heading)
                    .map(|he| spine.materialize_leaf_str(he, src, true));
                let (slug_off, slug_len, title_cow) = if let Some(ref raw) = next_raw {
                    if !raw.is_empty()
                        && raw.len() <= 64
                        && kern_md::scan_ascii_class_64(raw.as_bytes(), &kern_md::LUT_INLINE_GFM)
                            == 0
                    {
                        let (o, l) = slugs.intern_title(raw);
                        (o, l, Cow::Borrowed(raw.as_ref()))
                    } else {
                        plain_buf.clear();
                        extract_plain_text(
                            &mut inline_scratch,
                            raw,
                            ref_opt,
                            fn_opt,
                            &mut plain_buf,
                        );
                        if inline_scratch.ref_expand_exceeded() {
                            return Err(EmitErr::Err(MarkdownError::ByteLimitExceeded));
                        }
                        let (o, l) = slugs.intern_title(&plain_buf);
                        (o, l, Cow::Borrowed(plain_buf.as_str()))
                    }
                } else {
                    let (o, l) = slugs.intern_title("section");
                    (o, l, Cow::Borrowed(""))
                };
                let slug_s = slugs.get_str(slug_off, slug_len);
                out.last_src_end = bstart_u64;
                let prev_skip = out.skip_depth;
                out.open_elem(
                    b"section",
                    &[
                        (b"id", slug_s.as_bytes()),
                        (b"data-level", level_bytes(entry.aux_u8)),
                        (b"data-title", title_cow.as_bytes()),
                    ],
                )?;
                if S::CAN_SKIP && out.skip_depth > prev_skip {
                    // O(1) subtree skip straight past entire `<section>`!
                    out.skip_depth = 0;
                    if !out.skip_suppress_close {
                        out.close_elem(bend_u64)?;
                    }
                    bi = (entry.end_or_count as usize).max(bi + 1);
                    continue;
                }
                open_stack.push((bi as u32, BlockKind::Section, entry.end_or_count));
                // Emit immediately following heading reusing the exact computed slug & raw slice!
                if let Some(he) = next_entry
                    && he.kind == BlockKind::Heading
                    && let Some(raw) = next_raw
                {
                    let (_, h_end) = spine.block_bounds[bi + 1];
                    let h_idx = if opts.heading_ids {
                        out.open_elem(heading_tag(he.aux_u8), &[(b"id", slug_s.as_bytes())])?
                    } else {
                        out.open_elem(heading_tag(he.aux_u8), &[])?
                    };
                    if (he.flags & BLK_ALT_STYLE) != 0 {
                        out.set_style(h_idx, FactStyle::Setext);
                    }
                    emit_inline_direct(
                        &mut inline_scratch,
                        &raw,
                        (he.flags & BLK_HAS_NUL) != 0,
                        ref_opt,
                        fn_opt,
                        h_end as u64,
                        &mut tmp_buf,
                        &mut tmp_str,
                        out,
                    )?;
                    out.close_elem(h_end as u64)?;
                    bi += 2;
                    continue;
                }
                bi += 1;
            }
            BlockKind::Heading => {
                let raw = spine.materialize_leaf_str(entry, src, true);
                let h_idx = if opts.heading_ids {
                    plain_buf.clear();
                    extract_plain_text(&mut inline_scratch, &raw, ref_opt, fn_opt, &mut plain_buf);
                    if inline_scratch.ref_expand_exceeded() {
                        return Err(EmitErr::Err(MarkdownError::ByteLimitExceeded));
                    }
                    let (so, sl) = slugs.intern_title(&plain_buf);
                    let slug_s = slugs.get_str(so, sl);
                    out.open_elem(heading_tag(entry.aux_u8), &[(b"id", slug_s.as_bytes())])?
                } else {
                    out.open_elem(heading_tag(entry.aux_u8), &[])?
                };
                if (entry.flags & BLK_ALT_STYLE) != 0 {
                    out.set_style(h_idx, FactStyle::Setext);
                }
                out.last_src_end = bend_u64;
                emit_inline_direct(
                    &mut inline_scratch,
                    &raw,
                    (entry.flags & BLK_HAS_NUL) != 0,
                    ref_opt,
                    fn_opt,
                    bend_u64,
                    &mut tmp_buf,
                    &mut tmp_str,
                    out,
                )?;
                out.close_elem(bend_u64)?;
                bi += 1;
            }
            BlockKind::Paragraph => {
                let in_tight = tight_item_stack.last().copied().unwrap_or(false)
                    && open_stack
                        .last()
                        .is_some_and(|(_, k, _)| *k == BlockKind::ListItem);
                let raw = spine.materialize_leaf_str(entry, src, true);
                let has_nul = (entry.flags & BLK_HAS_NUL) != 0;
                if in_tight {
                    out.last_src_end = bend_u64;
                    emit_inline_direct(
                        &mut inline_scratch,
                        &raw,
                        has_nul,
                        ref_opt,
                        fn_opt,
                        bend_u64,
                        &mut tmp_buf,
                        &mut tmp_str,
                        out,
                    )?;
                } else {
                    out.last_src_end = bstart_u64;
                    out.open_elem(b"p", &[])?;
                    out.last_src_end = bend_u64;
                    emit_inline_direct(
                        &mut inline_scratch,
                        &raw,
                        has_nul,
                        ref_opt,
                        fn_opt,
                        bend_u64,
                        &mut tmp_buf,
                        &mut tmp_str,
                        out,
                    )?;
                    out.close_elem(bend_u64)?;
                }
                bi += 1;
            }
            BlockKind::CodeBlock => {
                let is_fenced = (entry.flags & BLK_ORDERED) != 0;
                out.last_src_end = bstart_u64;
                let prev_skip = out.skip_depth;
                let pre_idx = out.open_elem(b"pre", &[])?;
                if S::CAN_SKIP && out.skip_depth > prev_skip {
                    out.skip_depth = 0;
                    if !out.skip_suppress_close {
                        out.close_elem(bend_u64)?;
                    }
                    bi += 1;
                    continue;
                }
                if !is_fenced {
                    out.set_style(pre_idx, FactStyle::IndentedCode);
                } else if (entry.flags & BLK_ALT_STYLE) != 0 {
                    out.set_style(pre_idx, FactStyle::TildeFence);
                }
                let owned_lang: String;
                let owned_extra: String;
                let (lang_s, extra_s): (&str, &str) = if is_fenced && entry.extra != u32::MAX {
                    let (off, len, in_arena) = spine.code_infos[entry.extra as usize];
                    let bytes = if in_arena {
                        &spine.arena[off as usize..off as usize + len as usize]
                    } else {
                        &src[off as usize..off as usize + len as usize]
                    };
                    let info_s = core::str::from_utf8(bytes).unwrap_or("");
                    if let Some(pair) = split_fence_info_fast(info_s) {
                        pair
                    } else {
                        let (l, e) = split_fence_info(info_s);
                        owned_lang = l;
                        owned_extra = e;
                        (&owned_lang, &owned_extra)
                    }
                } else {
                    ("", "")
                };
                let mut code_attrs: [(&[u8], &[u8]); 3] = [(b"", b""), (b"", b""), (b"", b"")];
                let mut na = 0usize;
                cls_buf.clear();
                if !lang_s.is_empty() {
                    cls_buf.push_str("language-");
                    cls_buf.push_str(lang_s);
                    code_attrs[na] = (b"class", cls_buf.as_bytes());
                    na += 1;
                    code_attrs[na] = (b"data-lang", lang_s.as_bytes());
                    na += 1;
                }
                if !extra_s.is_empty() {
                    code_attrs[na] = (b"data-info", extra_s.as_bytes());
                    na += 1;
                }
                out.open_elem(b"code", &code_attrs[..na])?;
                out.last_src_end = bend_u64;
                if (entry.flags & BLK_CONTIGUOUS) != 0 {
                    let s = entry.start_or_aux as usize;
                    let e = entry.end_or_count as usize;
                    if e > s {
                        let body = &src[s..e];
                        let needs_nl = !matches!(body[body.len() - 1], b'\n' | b'\r');
                        if !needs_nl
                            && (entry.flags & BLK_HAS_NUL) == 0
                            && kern_md::memchr_byte(b'\r', body).is_none()
                        {
                            out.emit_text_no_nul(body)?;
                        } else if !needs_nl && kern_md::memchr_byte(b'\r', body).is_none() {
                            out.emit_text(body)?;
                        } else if kern_md::memchr_byte(b'\r', body).is_none() {
                            tmp_buf.clear();
                            tmp_buf.extend_from_slice(body);
                            tmp_buf.push(b'\n');
                            out.emit_text(&tmp_buf)?;
                        } else {
                            let mut norm = core::str::from_utf8(body)
                                .unwrap_or("")
                                .replace("\r\n", "\n")
                                .replace('\r', "\n");
                            if needs_nl {
                                norm.push('\n');
                            }
                            out.emit_text(norm.as_bytes())?;
                        }
                    }
                } else if entry.end_or_count > 0 {
                    let mut body = spine.materialize_leaf_str(entry, src, false).into_owned();
                    body.push('\n');
                    out.emit_text(body.as_bytes())?;
                }
                out.close_elem(bend_u64)?;
                out.close_elem(bend_u64)?;
                bi += 1;
            }
            BlockKind::HtmlBlock => {
                let raw = spine.materialize_leaf_str(entry, src, false);
                out.last_src_end = bend_u64;
                out.emit_raw_html(raw.as_bytes())?;
                bi += 1;
            }
            BlockKind::HtmlComment => {
                // Intentional markup-tree DOM choice: emit a first-class `NodeKind::Comment` and
                // parse any trailing content on the closing line (e.g. `<!-- comment --> *em*`)
                // as a trailing `<p>`, rather than emitting CommonMark §4.6 literal Type 2 raw HTML.
                let raw = spine.materialize_leaf_str(entry, src, false);
                let body = raw
                    .trim_start()
                    .strip_prefix("<!--")
                    .unwrap_or(raw.as_ref());
                let (clean, trailing) = if let Some(pos) = body.find("-->") {
                    (&body[..pos], body[pos + 3..].trim())
                } else {
                    (body, "")
                };
                out.last_src_end = bend_u64;
                out.emit_comment(clean.as_bytes())?;
                if !trailing.is_empty() {
                    out.open_elem(b"p", &[])?;
                    emit_inline_direct(
                        &mut inline_scratch,
                        trailing,
                        (entry.flags & BLK_HAS_NUL) != 0,
                        ref_opt,
                        fn_opt,
                        bend_u64,
                        &mut tmp_buf,
                        &mut tmp_str,
                        out,
                    )?;
                    out.close_elem(bend_u64)?;
                }
                bi += 1;
            }
            BlockKind::ThematicBreak => {
                out.last_src_end = bstart_u64;
                out.open_elem(b"hr", &[])?;
                out.close_elem(bend_u64)?;
                bi += 1;
            }
            BlockKind::BlockQuote => {
                out.push_depth()?;
                out.last_src_end = bstart_u64;
                out.open_elem(b"blockquote", &[])?;
                open_stack.push((bi as u32, BlockKind::BlockQuote, entry.end_or_count));
                bi += 1;
            }
            BlockKind::Callout => {
                out.push_depth()?;
                let ck = CalloutKind::from_u8(entry.aux_u8).unwrap_or(CalloutKind::Note);
                out.last_src_end = bstart_u64;
                out.open_elem(b"blockquote", &[(b"data-callout", ck.as_bytes())])?;
                open_stack.push((bi as u32, BlockKind::Callout, entry.end_or_count));
                bi += 1;
            }
            BlockKind::List => {
                out.push_depth()?;
                let is_ordered = (entry.flags & BLK_ORDERED) != 0;
                let is_tight = (entry.flags & BLK_IS_TIGHT) != 0;
                out.last_src_end = bstart_u64;
                let list_idx = if is_ordered {
                    if entry.extra != 1 {
                        let start_s = super::block::fmt_u32_stack(entry.extra, &mut num_buf);
                        out.open_elem(b"ol", &[(b"start", start_s)])?
                    } else {
                        out.open_elem(b"ol", &[])?
                    }
                } else {
                    out.open_elem(b"ul", &[])?
                };
                if !is_tight {
                    out.set_style(list_idx, FactStyle::LooseList);
                }
                tight_item_stack.push(is_tight);
                open_stack.push((bi as u32, BlockKind::List, entry.end_or_count));
                bi += 1;
            }
            BlockKind::ListItem => {
                let is_task = (entry.flags & BLK_TASK_ITEM) != 0;
                let is_checked = (entry.flags & BLK_TASK_CHECK) != 0;
                out.last_src_end = bstart_u64;
                if is_task {
                    let val = if is_checked {
                        b"checked".as_slice()
                    } else {
                        b"unchecked".as_slice()
                    };
                    out.open_elem(b"li", &[(b"data-task", val)])?;
                    let task_end = bstart_u64.saturating_add(3).min(bend_u64);
                    out.last_src_end = task_end;
                    if is_checked {
                        out.open_elem(
                            b"input",
                            &[
                                (b"type", b"checkbox"),
                                (b"disabled", b""),
                                (b"checked", b""),
                            ],
                        )?;
                    } else {
                        out.open_elem(b"input", &[(b"type", b"checkbox"), (b"disabled", b"")])?;
                    }
                    out.close_elem(task_end)?;
                } else {
                    out.open_elem(b"li", &[])?;
                }
                open_stack.push((bi as u32, BlockKind::ListItem, entry.end_or_count));
                bi += 1;
            }
            BlockKind::FootnoteDef => {
                out.push_depth()?;
                let (off, len) = spine.fn_labels[entry.extra as usize];
                let lbl =
                    core::str::from_utf8(&spine.arena[off as usize..off as usize + len as usize])
                        .unwrap_or("");
                let slug = slug_base(lbl);
                id_buf.clear();
                id_buf.push_str("fn-");
                id_buf.push_str(&slug);
                out.last_src_end = bstart_u64;
                out.open_elem(
                    b"div",
                    &[
                        (b"id", id_buf.as_bytes()),
                        (b"data-footnote-def", lbl.as_bytes()),
                    ],
                )?;
                open_stack.push((bi as u32, BlockKind::FootnoteDef, entry.end_or_count));
                bi += 1;
            }
            BlockKind::Table => {
                debug_assert_eq!(entry.flags & BLK_CONTIGUOUS, 0);
                let (doff, dlen) = spine.table_delims[entry.extra as usize];
                let delim_s = core::str::from_utf8(
                    &spine.arena[doff as usize..doff as usize + dlen as usize],
                )
                .unwrap_or("");
                let aligns: Vec<TableAlign> = parse_table_delim(delim_s).unwrap_or_default();
                let col_count = aligns.len();
                let first = entry.start_or_aux as usize;
                let cnt = entry.end_or_count as usize;

                out.last_src_end = bstart_u64;
                out.open_elem(b"table", &[])?;
                if cnt > 0 {
                    // Header row (index 0).
                    let hls = spine.line_spans[first];
                    let hbytes = if hls.in_arena() {
                        &spine.arena[hls.start as usize..hls.end() as usize]
                    } else {
                        src.get(hls.start as usize..hls.end() as usize)
                            .unwrap_or(&[])
                    };
                    let hline = core::str::from_utf8(hbytes).unwrap_or("");
                    let headers = split_table_row(hline);
                    out.open_elem(b"thead", &[])?;
                    out.open_elem(b"tr", &[])?;
                    for (ci, hcell) in headers.iter().enumerate().take(col_count) {
                        let attr_arr;
                        let attrs: &[(&[u8], &[u8])] = match aligns[ci].as_attr() {
                            Some(a) => {
                                attr_arr = [(b"align".as_slice(), a)];
                                &attr_arr
                            }
                            None => &[],
                        };
                        out.open_elem(b"th", attrs)?;
                        emit_inline_direct(
                            &mut inline_scratch,
                            hcell,
                            (entry.flags & BLK_HAS_NUL) != 0,
                            ref_opt,
                            fn_opt,
                            bend_u64,
                            &mut tmp_buf,
                            &mut tmp_str,
                            out,
                        )?;
                        out.close_elem(bend_u64)?;
                    }
                    out.close_elem(bend_u64)?;
                    out.close_elem(bend_u64)?;
                }
                if cnt > 1 {
                    out.open_elem(b"tbody", &[])?;
                    for r in 1..cnt {
                        let rls = spine.line_spans[first + r];
                        let rbytes = if rls.in_arena() {
                            &spine.arena[rls.start as usize..rls.end() as usize]
                        } else {
                            src.get(rls.start as usize..rls.end() as usize)
                                .unwrap_or(&[])
                        };
                        let rline = core::str::from_utf8(rbytes).unwrap_or("");
                        let row = split_table_row(rline);
                        out.open_elem(b"tr", &[])?;
                        for (ci, align) in aligns.iter().enumerate().take(col_count) {
                            let attr_arr;
                            let attrs: &[(&[u8], &[u8])] = match align.as_attr() {
                                Some(a) => {
                                    attr_arr = [(b"align".as_slice(), a)];
                                    &attr_arr
                                }
                                None => &[],
                            };
                            out.open_elem(b"td", attrs)?;
                            if let Some(cell) = row.get(ci) {
                                emit_inline_direct(
                                    &mut inline_scratch,
                                    cell,
                                    (entry.flags & BLK_HAS_NUL) != 0,
                                    ref_opt,
                                    fn_opt,
                                    bend_u64,
                                    &mut tmp_buf,
                                    &mut tmp_str,
                                    out,
                                )?;
                            }
                            out.close_elem(bend_u64)?;
                        }
                        out.close_elem(bend_u64)?;
                    }
                    out.close_elem(bend_u64)?;
                }
                out.close_elem(bend_u64)?;
                bi += 1;
            }
        }
    }

    let eof_off = src.len() as u64;
    while let Some((_, kind, _)) = open_stack.pop() {
        if kind == BlockKind::List {
            tight_item_stack.pop();
        }
        out.close_elem(eof_off)?;
    }
    out.close_doc(eof_off)
}

#[inline]
#[allow(clippy::too_many_arguments)]
fn emit_inline_direct<'src, S: MarkdownSink>(
    scratch: &mut InlineScratch,
    input: &str,
    has_nul: bool,
    refs: Option<&RefLinkMap>,
    footnotes: Option<&FootnoteDefSet>,
    end_off: u64,
    tmp: &mut Vec<u8>,
    tmp_str: &mut String,
    out: &mut TapeOut<'src, S>,
) -> Result<(), EmitErr> {
    if (S::CAN_SKIP && out.skip_depth > 0) || input.is_empty() {
        return Ok(());
    }
    let mut isink = TapeInlineSink {
        out,
        end_off,
        has_nul,
        err: None,
        tmp,
        tmp_str,
        capped_stack: Vec::new(),
    };
    scratch.parse_and_emit(input, refs, footnotes, &mut isink);
    if let Some(e) = isink.err {
        return Err(e);
    }
    if scratch.ref_expand_exceeded() {
        return Err(EmitErr::Err(MarkdownError::ByteLimitExceeded));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Public module entry points
// ---------------------------------------------------------------------------

pub(super) fn parse_markdown_tape<'src>(
    src: &'src [u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(TreeTape<'src>, Option<TreeFacts>), MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    if src.len() > opts.max_bytes {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    let spine = run_spine_pass1(src, opts, cancel)?;
    let est_nodes = spine.blocks.len().saturating_mul(5).min(opts.max_nodes);
    let mut out = TapeOut::new(
        src,
        TapeSink::with_capacity(src, est_nodes),
        opts.max_nodes,
        opts.max_depth,
        opts.preserve_styles,
    );
    match emit_spine(src, &spine, opts, cancel, &mut out) {
        Ok(()) | Err(EmitErr::Stop) => out.finish_tape(src.len() as u64),
        Err(EmitErr::Err(e)) => Err(e),
    }
}

pub(super) fn parse_markdown_into_sink<S: DemandSink>(
    src: &[u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    sink: &mut S,
) -> Result<usize, MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    if src.len() > opts.max_bytes {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    let spine = run_spine_pass1(src, opts, cancel)?;
    let mut out = TapeOut::new(
        src,
        GenericSinkAdapter(sink),
        opts.max_nodes,
        opts.max_depth,
        opts.preserve_styles,
    );
    let res = emit_spine(src, &spine, opts, cancel, &mut out);
    out.finished = true;
    out.sink.finish_regs(out.regs);
    match res {
        Ok(()) => Ok(src.len()),
        Err(EmitErr::Stop) => Ok(out.stop_offset),
        Err(EmitErr::Err(e)) => Err(e),
    }
}
