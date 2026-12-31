//! Lossless HCL2 Concrete Syntax Tree (CST) parser and zero-CST validator (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`), unified behind a single `HclParser<S: HclParseSink>` engine with
//! an explicit heap container stack.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::cst::helpers::AdaptiveNameIndex;
use crate::model::cst::layout::EditError;
use crate::model::cst::source::{SourceBuf, SpanRef};
use crate::model::cst::tree::{
    CstBuilder, CstSnapshot, CstTree, TriviaKind as TrK, node_flags as NF, token_flags as TF,
};
use crate::model::cst::{CstLimitError, FormatId, SyntaxKind as SK, TokenKind as TK};

use super::scalar::{
    HclNumber, decode_hcl_heredoc_preserving_tpl, decode_hcl_string,
    decode_hcl_string_preserving_tpl, is_ident_start_ascii, parse_hcl_number,
    scan_hcl_heredoc_budgeted, scan_hcl_quoted_budgeted, scan_ident_end, step_eol_at,
};
use super::{
    HclLimits, SK_ATTR, SK_BLOCK, SK_BLOCK_SEG, SK_EXPR, SK_HEREDOC, TF_HEREDOC_INDENTED,
    TF_TEMPLATE,
};
use crate::model::{
    DEFAULT_MAX_DEPTH, DemandSink, MAX_SCALAR_LEN, NodeKind as NK, NodeRole as NR, SinkAction,
    TapeSink, TreeTape, node_flags,
};

const ATTR_TAG: u32 = u32::MAX;

macro_rules! fwd { ($($i:item)*) => { $($i)* }; }
fwd! {
    /// Parses an HCL2 document into a lossless [`CstTree`] with default [`HclLimits`].
    pub fn parse_hcl_cst(src: SourceBuf) -> Result<CstTree, EditError> { parse_hcl_cst_with_limits(src, HclLimits::default()) }
    /// Validates raw UTF-8 bytes as HCL2 without allocating a CST.
    pub fn validate(src: &[u8]) -> Result<(), EditError> {
        validate_with_limits_offset(src, HclLimits::default()).map_err(|(e, _)| e)
    }
    pub(crate) fn validate_with_limits_offset(src: &[u8], limits: HclLimits) -> Result<(), (EditError, usize)> {
        if src.len() > SpanRef::MAX_LEN {
            return parse_hcl_cst_with_limits_offset(
                SourceBuf::from_utf8(src.to_vec()).map_err(|e| (EditError::from(e), 0))?,
                limits,
            )
            .map(|_| ());
        }
        if let Err(e) = core::str::from_utf8(src) {
            return Err((EditError::Limit(CstLimitError::InvalidUtf8), e.valid_up_to()));
        }
        let mut p = HclParser::new(ValidateSink(src), limits);
        p.parse_root().map_err(|e| (e, p.st.pos))
    }
    #[derive(Clone, Copy)] struct KeyEntry(u32, u32, u32, bool);
    impl KeyEntry {
        #[inline(always)] fn bytes<'a>(self, src: &'a [u8], arena: &'a [u8]) -> &'a [u8] { let base = if self.3 { arena } else { src }; &base[self.0 as usize..self.0 as usize + self.1 as usize] }
    }
    #[derive(Clone, Copy)] struct ExprSnap<Snap: Copy>(usize, usize, u32, u32, Snap);
}

struct NameTable {
    entries: Vec<KeyEntry>,
    arena: Vec<u8>,
}

impl NameTable {
    fn new() -> Self {
        Self {
            entries: Vec::with_capacity(32),
            arena: Vec::new(),
        }
    }
    #[inline]
    fn find(&self, src: &[u8], start: usize, idx: &AdaptiveNameIndex, key: &[u8]) -> Option<u32> {
        idx.find_from(start, self.entries.len(), key, |i| {
            self.entries[i].bytes(src, &self.arena)
        })
        .map(|i| self.entries[i].2)
    }
    #[inline]
    fn push(&mut self, src: &[u8], start: usize, idx: &mut AdaptiveNameIndex, e: KeyEntry) {
        self.entries.push(e);
        idx.record_from(start, self.entries.len(), |k| {
            self.entries[k].bytes(src, &self.arena)
        });
    }
    #[inline]
    fn push_src(
        &mut self,
        src: &[u8],
        start: usize,
        idx: &mut AdaptiveNameIndex,
        s: usize,
        e: usize,
        tag: u32,
    ) {
        self.push(
            src,
            start,
            idx,
            KeyEntry(s as u32, (e - s) as u32, tag, false),
        );
    }
    fn intern_obj_key(
        &mut self,
        src: &[u8],
        ktk: TK,
        ks: usize,
        ke: usize,
    ) -> Result<KeyEntry, EditError> {
        if ktk != TK::STRING {
            return Ok(KeyEntry(ks as u32, (ke - ks) as u32, ATTR_TAG, false));
        }
        Ok(match decode_hcl_string(&src[ks..ke])? {
            Cow::Borrowed(_) => KeyEntry((ks + 1) as u32, (ke - ks - 2) as u32, ATTR_TAG, false),
            Cow::Owned(s) => {
                let off = u32::try_from(self.arena.len())
                    .map_err(|_| EditError::Limit(CstLimitError::SourceTooLarge))?;
                let len = u32::try_from(s.len())
                    .map_err(|_| EditError::Limit(CstLimitError::SourceTooLarge))?;
                self.arena.extend_from_slice(s.as_bytes());
                KeyEntry(off, len, ATTR_TAG, true)
            }
        })
    }
}

type Span = (usize, usize);
type Tr = (u32, u32, u32);
type LabelSpan = (TK, u8, usize, usize, u32, u32);

trait HclParseSink {
    const COLLECT_TRIVIA: bool;
    type Snap: Copy;

    fn src(&self) -> &[u8];
    fn mark(&self) -> u32 {
        0
    }
    fn trivia_builder(&mut self) -> Option<&mut CstBuilder> {
        None
    }
    fn start_root(&mut self) -> Result<(), EditError> {
        Ok(())
    }
    fn finish_eof(&mut self, _p: usize, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn finish_node(&mut self) -> Result<(), EditError> {
        Ok(())
    }
    fn close_block(&mut self, _cp: usize, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn attr_open(&mut self, _id: Span, _eq: usize, _it: Tr, _et: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn block_open(
        &mut self,
        _id: Span,
        _ls: &[LabelSpan],
        _op: usize,
        _it: Tr,
        _ot: Tr,
    ) -> Result<(), EditError> {
        Ok(())
    }
    fn tuple_item(&mut self) -> Result<(), EditError> {
        Ok(())
    }
    fn obj_member(
        &mut self,
        _kt: (TK, u8, Span),
        _sp: usize,
        _kt_tr: Tr,
        _st: Tr,
    ) -> Result<(), EditError> {
        Ok(())
    }
    fn comma_close(&mut self, _cp: usize, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn delim_open(&mut self, _is_obj: bool) -> Result<Self::Snap, EditError>;
    fn delim_punct(&mut self, _s: usize, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn leaf_val(&mut self, _sk: SK, _tk: TK, _fl: u8, _sp: Span, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn delim_close(&mut self, _cp: usize, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
    fn delim_rollback(&mut self, _snap: Self::Snap) {}
    fn delim_expr(&mut self, _sp: Span, _tr: Tr) -> Result<(), EditError> {
        Ok(())
    }
}

struct CstSink {
    builder: CstBuilder,
}

impl CstSink {
    #[inline]
    fn tok(&mut self, tk: TK, tf: u8, (s, n): Span, (a, b, c): Tr) -> Result<(), EditError> {
        self.builder
            .push_token_marked(tk, tf, SpanRef::source(s, n)?, a, b, c)?;
        Ok(())
    }
    #[inline]
    fn punct(&mut self, s: usize, tr: Tr) -> Result<(), EditError> {
        self.tok(TK::PUNCT, 0, (s, 1), tr)
    }
    #[inline]
    fn leaf(
        &mut self,
        nk: SK,
        meta: u32,
        tk: TK,
        tf: u8,
        (s, n): Span,
        tr: Tr,
    ) -> Result<(), EditError> {
        self.builder
            .push_leaf_node_marked(nk, meta, tk, tf, SpanRef::source(s, n)?, tr)?;
        Ok(())
    }
}

impl HclParseSink for CstSink {
    const COLLECT_TRIVIA: bool = true;
    type Snap = CstSnapshot;

    #[inline(always)]
    fn src(&self) -> &[u8] {
        self.builder.source_bytes()
    }
    #[inline(always)]
    fn mark(&self) -> u32 {
        self.builder.mark_trivia()
    }
    #[inline(always)]
    fn trivia_builder(&mut self) -> Option<&mut CstBuilder> {
        Some(&mut self.builder)
    }
    fn start_root(&mut self) -> Result<(), EditError> {
        self.builder.start_node(SK::ROOT, 0, 0)?;
        Ok(())
    }
    fn finish_eof(&mut self, p: usize, tr: Tr) -> Result<(), EditError> {
        self.tok(TK::EOF, 0, (p, 0), tr)?;
        self.builder.finish_node()?;
        Ok(())
    }
    fn finish_node(&mut self) -> Result<(), EditError> {
        self.builder.finish_node()?;
        Ok(())
    }
    fn close_block(&mut self, cp: usize, tr: Tr) -> Result<(), EditError> {
        self.punct(cp, tr)?;
        self.finish_node()
    }
    fn attr_open(&mut self, (s, e): Span, eq: usize, it: Tr, et: Tr) -> Result<(), EditError> {
        self.builder.start_node(SK_ATTR, 0, 0)?;
        self.tok(TK::IDENT, 0, (s, e - s), it)?;
        self.punct(eq, et)
    }
    fn block_open(
        &mut self,
        (s, e): Span,
        ls: &[LabelSpan],
        op: usize,
        it: Tr,
        ot: Tr,
    ) -> Result<(), EditError> {
        self.builder.start_node(SK_BLOCK, 0, 0)?;
        if ls.is_empty() {
            self.tok(TK::IDENT, 0, (s, e - s), it)?;
        } else {
            self.leaf(SK_BLOCK_SEG, 0, TK::IDENT, 0, (s, e - s), it)?;
            for (li, &(tk, tf, ls_, ll, a, b)) in ls.iter().enumerate() {
                self.leaf(SK_BLOCK_SEG, (li + 1) as u32, tk, tf, (ls_, ll), (a, a, b))?;
            }
        }
        self.punct(op, ot)
    }
    fn tuple_item(&mut self) -> Result<(), EditError> {
        self.builder.start_node(SK::ITEM, NF::FLOW, 0)?;
        Ok(())
    }
    fn obj_member(
        &mut self,
        (ktk, ktf, (ks, ke)): (TK, u8, Span),
        sp: usize,
        kt: Tr,
        st: Tr,
    ) -> Result<(), EditError> {
        self.builder.start_node(SK::MEMBER, NF::FLOW, 0)?;
        self.tok(ktk, ktf, (ks, ke - ks), kt)?;
        self.punct(sp, st)
    }
    fn comma_close(&mut self, cp: usize, tr: Tr) -> Result<(), EditError> {
        self.punct(cp, tr)?;
        self.finish_node()
    }
    fn delim_open(&mut self, is_obj: bool) -> Result<CstSnapshot, EditError> {
        let snap = self.builder.snapshot();
        self.builder
            .start_node(if is_obj { SK::OBJECT } else { SK::ARRAY }, NF::FLOW, 0)?;
        Ok(snap)
    }
    fn delim_punct(&mut self, s: usize, tr: Tr) -> Result<(), EditError> {
        self.punct(s, tr)
    }
    fn leaf_val(&mut self, sk: SK, tk: TK, fl: u8, (s, e): Span, tr: Tr) -> Result<(), EditError> {
        self.leaf(sk, 0, tk, fl, (s, e - s), tr)
    }
    fn delim_close(&mut self, cp: usize, tr: Tr) -> Result<(), EditError> {
        self.punct(cp, tr)?;
        self.finish_node()
    }
    fn delim_rollback(&mut self, snap: CstSnapshot) {
        self.builder.rollback(snap);
    }
    fn delim_expr(&mut self, (s, e): Span, tr: Tr) -> Result<(), EditError> {
        self.leaf(SK_EXPR, 0, TK::SCALAR, 0, (s, e - s), tr)
    }
}

struct ValidateSink<'a>(&'a [u8]);

impl HclParseSink for ValidateSink<'_> {
    const COLLECT_TRIVIA: bool = false;
    type Snap = ();
    #[inline(always)]
    fn src(&self) -> &[u8] {
        self.0
    }
    fn delim_open(&mut self, _: bool) -> Result<(), EditError> {
        Ok(())
    }
}

const HNONE: u32 = u32::MAX;
enum HKind {
    Body {
        has_blocks: bool,
    },
    Attr(Span),
    Block {
        bt: Span,
        lbl_lo: u32,
        lbl_len: u16,
        has_blocks: bool,
    },
    Obj,
    Member {
        ktk: TK,
        k: Span,
    },
    Arr,
    TupleItem,
    Leaf {
        sk: SK,
        tk: TK,
        fl: u8,
        sp: Span,
    },
}
struct HNode {
    kind: HKind,
    first: u32,
    last: u32,
    next: u32,
}
#[derive(Clone, Copy)]
struct DirectSnap(usize, usize, usize, u32, u32, u32);

struct DirectHclSink<'a> {
    src: &'a [u8],
    nodes: Vec<HNode>,
    labels: Vec<(TK, Span)>,
    stack: Vec<u32>,
}

impl<'a> DirectHclSink<'a> {
    fn new(src: &'a [u8]) -> Self {
        Self {
            src,
            nodes: Vec::with_capacity((src.len() / 24).clamp(16, 1 << 18)),
            labels: Vec::new(),
            stack: Vec::with_capacity(16),
        }
    }
    #[inline]
    fn push_child(&mut self, kind: HKind, push_stack: bool) -> Result<u32, EditError> {
        let idx = u32::try_from(self.nodes.len())
            .map_err(|_| EditError::Limit(CstLimitError::NodeLimitExceeded))?;
        self.nodes.push(HNode {
            kind,
            first: HNONE,
            last: HNONE,
            next: HNONE,
        });
        if let Some(&p) = self.stack.last() {
            let prev = self.nodes[p as usize].last;
            self.nodes[p as usize].last = idx;
            if prev == HNONE {
                self.nodes[p as usize].first = idx;
            } else {
                self.nodes[prev as usize].next = idx;
            }
        }
        if push_stack {
            self.stack.push(idx);
        }
        Ok(idx)
    }
}

impl HclParseSink for DirectHclSink<'_> {
    const COLLECT_TRIVIA: bool = false;
    type Snap = DirectSnap;
    #[inline(always)]
    fn src(&self) -> &[u8] {
        self.src
    }
    fn start_root(&mut self) -> Result<(), EditError> {
        self.push_child(HKind::Body { has_blocks: false }, true)
            .map(|_| ())
    }
    fn finish_eof(&mut self, _: usize, _: Tr) -> Result<(), EditError> {
        self.stack.pop();
        Ok(())
    }
    fn finish_node(&mut self) -> Result<(), EditError> {
        self.stack.pop();
        Ok(())
    }
    fn close_block(&mut self, _: usize, _: Tr) -> Result<(), EditError> {
        self.stack.pop();
        Ok(())
    }
    fn comma_close(&mut self, _: usize, _: Tr) -> Result<(), EditError> {
        self.stack.pop();
        Ok(())
    }
    fn delim_close(&mut self, _: usize, _: Tr) -> Result<(), EditError> {
        self.stack.pop();
        Ok(())
    }
    fn attr_open(&mut self, id: Span, _: usize, _: Tr, _: Tr) -> Result<(), EditError> {
        self.push_child(HKind::Attr(id), true).map(|_| ())
    }
    fn tuple_item(&mut self) -> Result<(), EditError> {
        self.push_child(HKind::TupleItem, true).map(|_| ())
    }
    fn obj_member(
        &mut self,
        (ktk, _, k): (TK, u8, Span),
        _: usize,
        _: Tr,
        _: Tr,
    ) -> Result<(), EditError> {
        self.push_child(HKind::Member { ktk, k }, true).map(|_| ())
    }
    fn leaf_val(&mut self, sk: SK, tk: TK, fl: u8, sp: Span, _: Tr) -> Result<(), EditError> {
        self.push_child(HKind::Leaf { sk, tk, fl, sp }, false)
            .map(|_| ())
    }
    fn delim_expr(&mut self, sp: Span, _: Tr) -> Result<(), EditError> {
        self.push_child(
            HKind::Leaf {
                sk: SK_EXPR,
                tk: TK::SCALAR,
                fl: 0,
                sp,
            },
            false,
        )
        .map(|_| ())
    }
    fn block_open(
        &mut self,
        bt: Span,
        ls: &[LabelSpan],
        _: usize,
        _: Tr,
        _: Tr,
    ) -> Result<(), EditError> {
        if let Some(&p) = self.stack.last()
            && let HKind::Body { has_blocks } | HKind::Block { has_blocks, .. } =
                &mut self.nodes[p as usize].kind
        {
            *has_blocks = true;
        }
        let lbl_lo = self.labels.len() as u32;
        for &(tk, _, s, l, _, _) in ls {
            self.labels.push((tk, (s, s + l)));
        }
        let lbl_len = u16::try_from(ls.len())
            .map_err(|_| EditError::Limit(CstLimitError::NodeLimitExceeded))?;
        self.push_child(
            HKind::Block {
                bt,
                lbl_lo,
                lbl_len,
                has_blocks: false,
            },
            true,
        )
        .map(|_| ())
    }
    fn delim_open(&mut self, is_obj: bool) -> Result<DirectSnap, EditError> {
        let p = self.stack.last().copied().unwrap_or(0);
        let snap = DirectSnap(
            self.nodes.len(),
            self.labels.len(),
            self.stack.len(),
            p,
            self.nodes[p as usize].first,
            self.nodes[p as usize].last,
        );
        self.push_child(if is_obj { HKind::Obj } else { HKind::Arr }, true)?;
        Ok(snap)
    }
    fn delim_rollback(&mut self, DirectSnap(nl, ll, sl, p, pf, pl): DirectSnap) {
        self.nodes.truncate(nl);
        self.labels.truncate(ll);
        self.stack.truncate(sl);
        (self.nodes[p as usize].first, self.nodes[p as usize].last) = (pf, pl);
        if pl != HNONE {
            self.nodes[pl as usize].next = HNONE;
        }
    }
}

enum DirectSlot {
    Attr(u32),
    Block(u32),
    BlockArr(usize),
    LabelMap(usize, usize),
}
#[derive(Default)]
struct DirectSlotMap<'a> {
    entries: Vec<(Cow<'a, str>, DirectSlot)>,
    index: AdaptiveNameIndex,
}
impl<'a> DirectSlotMap<'a> {
    fn find(&self, key: &str) -> Option<usize> {
        self.index.find(self.entries.len(), key.as_bytes(), |i| {
            self.entries[i].0.as_bytes()
        })
    }
    fn push(&mut self, key: Cow<'a, str>, slot: DirectSlot) {
        self.entries.push((key, slot));
        self.index
            .record(self.entries.len(), |i| self.entries[i].0.as_bytes());
    }
}

fn collect_direct_body<'a>(
    src: &'a [u8],
    nodes: &[HNode],
    labels: &[(TK, Span)],
    body_idx: u32,
    depth: usize,
    maps: &mut Vec<DirectSlotMap<'a>>,
    arrays: &mut Vec<Vec<u32>>,
) -> Result<usize, EditError> {
    let mi = maps.len();
    maps.push(DirectSlotMap::default());
    let (mut cur, mut lbl_buf) = (nodes[body_idx as usize].first, Vec::<Cow<'a, str>>::new());
    while cur != HNONE {
        let n = &nodes[cur as usize];
        match n.kind {
            HKind::Attr((s, e)) => {
                let name = core::str::from_utf8(&src[s..e]).map_err(|_| EditError::SyntaxError)?;
                if maps[mi].find(name).is_some() {
                    return Err(EditError::SyntaxError);
                }
                maps[mi].push(Cow::Borrowed(name), DirectSlot::Attr(cur));
            }
            HKind::Block {
                bt: (bs, be),
                lbl_lo,
                lbl_len,
                ..
            } => {
                if depth.saturating_add(1).saturating_add(lbl_len as usize) > DEFAULT_MAX_DEPTH {
                    return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
                }
                let btype =
                    core::str::from_utf8(&src[bs..be]).map_err(|_| EditError::SyntaxError)?;
                lbl_buf.clear();
                for &(tk, (s, e)) in &labels[lbl_lo as usize..lbl_lo as usize + lbl_len as usize] {
                    lbl_buf.push(if tk == TK::STRING {
                        decode_hcl_string(&src[s..e])?
                    } else {
                        Cow::Borrowed(
                            core::str::from_utf8(&src[s..e]).map_err(|_| EditError::SyntaxError)?,
                        )
                    });
                }
                let (mut cm, mut key, mut li) = (mi, Cow::Borrowed(btype), 0usize);
                loop {
                    let rem = lbl_buf.len() - li;
                    if let Some(ei) = maps[cm].find(&key) {
                        if rem == 0 {
                            match maps[cm].entries[ei].1 {
                                DirectSlot::Block(f) => {
                                    let ai = arrays.len();
                                    arrays.push(vec![f, cur]);
                                    maps[cm].entries[ei].1 = DirectSlot::BlockArr(ai);
                                    break;
                                }
                                DirectSlot::BlockArr(ai) => {
                                    arrays[ai].push(cur);
                                    break;
                                }
                                _ => return Err(EditError::SyntaxError),
                            }
                        } else if let DirectSlot::LabelMap(arity, smi) = maps[cm].entries[ei].1
                            && arity == rem
                        {
                            cm = smi;
                            key = core::mem::replace(&mut lbl_buf[li], Cow::Borrowed(""));
                            li += 1;
                        } else {
                            return Err(EditError::SyntaxError);
                        }
                    } else if rem == 0 {
                        maps[cm].push(key, DirectSlot::Block(cur));
                        break;
                    } else {
                        let sub = maps.len();
                        maps.push(DirectSlotMap::default());
                        maps[cm].push(key, DirectSlot::LabelMap(rem, sub));
                        cm = sub;
                        key = core::mem::replace(&mut lbl_buf[li], Cow::Borrowed(""));
                        li += 1;
                    }
                }
            }
            _ => {}
        }
        cur = n.next;
    }
    Ok(mi)
}

/// Parses UTF-8 HCL2 directly into a zero-copy [`TreeTape`] without constructing a CST.
pub(crate) fn parse_hcl_tape_with_limits_offset<'a>(
    src: &'a [u8],
    limits: HclLimits,
) -> Result<TreeTape<'a>, (EditError, usize)> {
    if src.len() > SpanRef::MAX_LEN {
        return Err((EditError::Limit(CstLimitError::SourceTooLarge), 0));
    }
    if let Err(e) = core::str::from_utf8(src) {
        return Err((
            EditError::Limit(CstLimitError::InvalidUtf8),
            e.valid_up_to(),
        ));
    }
    let mut p = HclParser::new(DirectHclSink::new(src), limits);
    p.parse_root().map_err(|e| (e, p.st.pos))?;
    let DirectHclSink { nodes, labels, .. } = p.sink;
    let mut sink = TapeSink::with_capacity(src, nodes.len().saturating_mul(2).max(16));
    let mut regs = sink.init_regs();
    let res = emit_hcl_direct(src, &nodes, &labels, &mut sink, &mut regs);
    sink.finish_regs(regs);
    res.map_err(|e| (e, src.len()))?;
    sink.finish(src.len() as u64).map_err(|_| {
        (
            EditError::Limit(CstLimitError::NodeLimitExceeded),
            src.len(),
        )
    })
}

fn emit_hcl_direct<'a>(
    src: &'a [u8],
    nodes: &[HNode],
    labels: &[(TK, Span)],
    sink: &mut TapeSink<'a>,
    regs: &mut <TapeSink<'a> as DemandSink>::Regs,
) -> Result<(), EditError> {
    enum Frame {
        FastBody(u32),
        Map(usize, usize, usize),
        BlkArr(usize, usize, usize),
        Arr(u32),
        Obj(u32),
    }
    macro_rules! emit {
        ($c:expr) => {{
            let (nr, a) = $c;
            *regs = nr;
            if a == SinkAction::Abort {
                return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
            }
        }};
    }
    macro_rules! str_sl {
        ($s:expr, $e:expr, $r:expr) => {{
            let (s, e) = ($s, $e);
            if e - s > MAX_SCALAR_LEN {
                return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
            }
            emit!(sink.on_scalar(
                *regs,
                s as u64,
                (e - s) as u32,
                NK::String,
                $r,
                if src[s..e].is_ascii() {
                    node_flags::PURE_ASCII
                } else {
                    0
                }
            ));
        }};
    }
    macro_rules! str_bs {
        ($b:expr, $r:expr) => {{
            let b: &[u8] = $b;
            emit!(sink.on_scalar_bytes(
                *regs,
                b,
                NK::String,
                $r,
                if b.is_ascii() {
                    node_flags::PURE_ASCII
                } else {
                    0
                }
            ));
        }};
    }
    let (mut maps, mut arrays, mut st) = (Vec::new(), Vec::new(), Vec::<Frame>::with_capacity(16));
    macro_rules! open_body {
        ($bi:expr, $d:expr) => {{
            let (bi, d) = ($bi, $d);
            emit!(sink.on_open(*regs, 0, NK::Object, NR::Value));
            if matches!(
                nodes[bi as usize].kind,
                HKind::Body { has_blocks: true }
                    | HKind::Block {
                        has_blocks: true,
                        ..
                    }
            ) {
                let mi = collect_direct_body(src, nodes, labels, bi, d, &mut maps, &mut arrays)?;
                st.push(Frame::Map(mi, 0, d));
            } else {
                st.push(Frame::FastBody(nodes[bi as usize].first));
            }
        }};
    }
    macro_rules! emit_val { ($vn:expr) => {{
        let vn = $vn;
        if vn == HNONE { return Err(EditError::SyntaxError); }
        match nodes[vn as usize].kind {
            HKind::Arr => { emit!(sink.on_open(*regs, 0, NK::Array, NR::Value)); st.push(Frame::Arr(nodes[vn as usize].first)); }
            HKind::Obj => { emit!(sink.on_open(*regs, 0, NK::Object, NR::Value)); st.push(Frame::Obj(nodes[vn as usize].first)); }
            HKind::Leaf { sk, tk, fl, sp: (s, e) } => {
                let raw = &src[s..e];
                match sk {
                    SK::SCALAR => match tk {
                        TK::NULL => emit!(sink.on_scalar(*regs, s as u64, 0, NK::Null, NR::Value, 0)),
                        TK::BOOL => emit!(sink.on_scalar(*regs, s as u64, 0, if raw == b"true" { NK::True } else { NK::False }, NR::Value, 0)),
                        TK::NUMBER => match parse_hcl_number(raw)? {
                            HclNumber::Int(v) => emit!(sink.on_typed_scalar(*regs, v as u64, 0, NK::Int, NR::Value, 0)),
                            HclNumber::Float(f) => emit!(sink.on_typed_scalar(*regs, f.to_bits(), 0, NK::Float, NR::Value, 0)),
                        },
                        TK::STRING => {
                            let is_tpl = (fl & TF_TEMPLATE) != 0;
                            if !is_tpl && raw.len() >= 2 && memchr::memchr3(b'\\', b'$', b'%', &raw[1..raw.len() - 1]).is_none() { str_sl!(s + 1, e - 1, NR::Value); }
                            else { let dec = decode_hcl_string_preserving_tpl(raw, is_tpl)?; str_bs!(dec.as_bytes(), NR::Value); }
                        }
                        _ => str_sl!(s, e, NR::Value),
                    },
                    x if x == SK_HEREDOC => { let dec = decode_hcl_heredoc_preserving_tpl(raw, (fl & TF_TEMPLATE) != 0)?; str_bs!(dec.as_bytes(), NR::Value); }
                    _ => str_sl!(s, e, NR::Value),
                }
            }
            _ => return Err(EditError::SyntaxError),
        }
    }}; }
    open_body!(0, 0);
    while let Some(top) = st.last_mut() {
        match top {
            Frame::FastBody(cur) => {
                let idx = *cur;
                if idx == HNONE {
                    st.pop();
                    emit!(sink.on_close(*regs, 0, NK::Object));
                } else {
                    *cur = nodes[idx as usize].next;
                    let HKind::Attr((s, e)) = nodes[idx as usize].kind else {
                        return Err(EditError::SyntaxError);
                    };
                    str_sl!(s, e, NR::Key);
                    emit_val!(nodes[idx as usize].first);
                }
            }
            Frame::Map(mi, next, depth) => {
                let (m, ei, d) = (*mi, *next, *depth);
                if ei >= maps[m].entries.len() {
                    st.pop();
                    emit!(sink.on_close(*regs, 0, NK::Object));
                } else {
                    *next += 1;
                    str_bs!(maps[m].entries[ei].0.as_bytes(), NR::Key);
                    match maps[m].entries[ei].1 {
                        DirectSlot::Attr(an) => emit_val!(nodes[an as usize].first),
                        DirectSlot::Block(bn) => open_body!(bn, d + 1),
                        DirectSlot::BlockArr(ai) => {
                            emit!(sink.on_open(*regs, 0, NK::Array, NR::Value));
                            st.push(Frame::BlkArr(ai, 0, d + 1));
                        }
                        DirectSlot::LabelMap(_, smi) => {
                            emit!(sink.on_open(*regs, 0, NK::Object, NR::Value));
                            st.push(Frame::Map(smi, 0, d + 1));
                        }
                    }
                }
            }
            Frame::BlkArr(ai, next, depth) => {
                let (a, bi, d) = (*ai, *next, *depth);
                if bi >= arrays[a].len() {
                    st.pop();
                    emit!(sink.on_close(*regs, 0, NK::Array));
                } else {
                    *next += 1;
                    open_body!(arrays[a][bi], d + 1);
                }
            }
            Frame::Arr(cur) => {
                let idx = *cur;
                if idx == HNONE {
                    st.pop();
                    emit!(sink.on_close(*regs, 0, NK::Array));
                } else {
                    *cur = nodes[idx as usize].next;
                    let vn = if matches!(nodes[idx as usize].kind, HKind::TupleItem) {
                        nodes[idx as usize].first
                    } else {
                        idx
                    };
                    emit_val!(vn);
                }
            }
            Frame::Obj(cur) => {
                let idx = *cur;
                if idx == HNONE {
                    st.pop();
                    emit!(sink.on_close(*regs, 0, NK::Object));
                } else {
                    *cur = nodes[idx as usize].next;
                    let HKind::Member { ktk, k: (ks, ke) } = nodes[idx as usize].kind else {
                        return Err(EditError::SyntaxError);
                    };
                    if ktk != TK::STRING {
                        str_sl!(ks, ke, NR::Key);
                    } else if ke - ks >= 2
                        && memchr::memchr3(b'\\', b'$', b'%', &src[ks + 1..ke - 1]).is_none()
                    {
                        str_sl!(ks + 1, ke - 1, NR::Key);
                    } else {
                        let dec = decode_hcl_string(&src[ks..ke])?;
                        str_bs!(dec.as_bytes(), NR::Key);
                    }
                    emit_val!(nodes[idx as usize].first);
                }
            }
        }
    }
    Ok(())
}

/// Parses an HCL2 document into a lossless [`CstTree`] enforcing `limits`.
pub fn parse_hcl_cst_with_limits(src: SourceBuf, limits: HclLimits) -> Result<CstTree, EditError> {
    parse_hcl_cst_with_limits_offset(src, limits).map_err(|(e, _)| e)
}

pub(crate) fn parse_hcl_cst_with_limits_offset(
    src: SourceBuf,
    limits: HclLimits,
) -> Result<CstTree, (EditError, usize)> {
    let mut p = HclParser::new(
        CstSink {
            builder: CstBuilder::new(FormatId::Hcl, src),
        },
        limits,
    );
    p.parse_root().map_err(|e| (e, p.st.pos))?;
    p.sink
        .builder
        .finish()
        .map_err(|e| (EditError::from(e), p.st.pos))
}

enum ParseFrame<S: HclParseSink> {
    Body(bool, usize, AdaptiveNameIndex, bool, usize),
    Tuple(bool, bool, bool, usize, ExprSnap<S::Snap>),
    Object(
        bool,
        bool,
        usize,
        usize,
        AdaptiveNameIndex,
        Option<usize>,
        usize,
        ExprSnap<S::Snap>,
    ),
}

struct HclState {
    pos: usize,
    limits: HclLimits,
    node_count: usize,
    rescan_budget: usize,
    labels: Vec<LabelSpan>,
    names: NameTable,
}

impl HclState {
    fn new(src_len: usize, limits: HclLimits) -> Self {
        Self {
            pos: 0,
            limits,
            node_count: 0,
            rescan_budget: src_len.saturating_mul(4).max(64 * 1024),
            labels: Vec::new(),
            names: NameTable::new(),
        }
    }
    fwd! {
        #[inline] fn bump(&mut self) -> Result<(), EditError> { self.node_count += 1; if self.limits.max_nodes > 0 && self.node_count > self.limits.max_nodes { return Err(EditError::Limit(CstLimitError::NodeLimitExceeded)); } Ok(()) }
        #[inline] fn check_depth(&self, d: usize) -> Result<(), EditError> { if d > self.limits.max_depth { return Err(EditError::Limit(CstLimitError::DepthExceeded)); } Ok(()) }
        #[inline] fn charge_rescan(&mut self, bytes: usize) -> Result<(), EditError> { if bytes > self.rescan_budget { return Err(EditError::Limit(CstLimitError::NodeLimitExceeded)); } self.rescan_budget -= bytes; Ok(()) }
        #[inline] fn scan_quoted_at(&mut self, src: &[u8], s: usize, d: usize) -> Result<(usize, bool), EditError> { let max_d = self.limits.max_depth.saturating_sub(d).saturating_add(1); scan_hcl_quoted_budgeted(src, s, max_d, &mut self.rescan_budget) }
    }
    fn check_and_push_attr(
        &mut self,
        src: &[u8],
        es: usize,
        idx: &mut AdaptiveNameIndex,
        s: usize,
        e: usize,
    ) -> Result<(), EditError> {
        if self.names.find(src, es, idx, &src[s..e]).is_some() {
            return Err(EditError::SyntaxError);
        }
        self.names.push_src(src, es, idx, s, e, ATTR_TAG);
        self.bump()
    }
    #[allow(clippy::too_many_arguments)]
    fn check_and_push_block(
        &mut self,
        src: &[u8],
        es: usize,
        idx: &mut AdaptiveNameIndex,
        s: usize,
        e: usize,
        arity: usize,
        depth: usize,
    ) -> Result<usize, EditError> {
        let next_depth = depth.saturating_add(1).saturating_add(arity);
        match self.names.find(src, es, idx, &src[s..e]) {
            Some(ATTR_TAG) => return Err(EditError::SyntaxError),
            Some(p) if p as usize != arity => return Err(EditError::SyntaxError),
            None => self.names.push_src(src, es, idx, s, e, arity as u32),
            _ => {}
        }
        self.check_depth(next_depth)?;
        self.bump()?;
        Ok(next_depth)
    }
    fn scan_and_check_obj_key(
        &mut self,
        src: &[u8],
        es: usize,
        idx: &mut AdaptiveNameIndex,
        c: u8,
        depth: usize,
    ) -> Result<(TK, u8, usize, usize), EditError> {
        self.bump()?;
        let ks = self.pos;
        let (ktk, ktf, ke) = scan_obj_key_raw(
            src,
            &mut self.pos,
            ks,
            c,
            depth,
            self.limits.max_depth,
            &mut self.rescan_budget,
        )?;
        let ke_entry = self.names.intern_obj_key(src, ktk, ks, ke)?;
        if self
            .names
            .find(src, es, idx, ke_entry.bytes(src, &self.names.arena))
            .is_some()
        {
            return Err(EditError::SyntaxError);
        }
        self.names.push(src, es, idx, ke_entry);
        Ok((ktk, ktf, ks, ke))
    }
}

struct HclParser<S: HclParseSink> {
    sink: S,
    st: HclState,
}

impl<S: HclParseSink> HclParser<S> {
    fn new(sink: S, limits: HclLimits) -> Self {
        let st = HclState::new(sink.src().len(), limits);
        Self { sink, st }
    }

    fwd! {
        #[inline(always)] fn src(&self) -> &[u8] { self.sink.src() }
        #[cold] fn rollback_to_expr(&mut self, ExprSnap(sp, nc, l0, l1, bsnap): ExprSnap<S::Snap>, se: bool, ab: bool, depth: usize) -> Result<(), EditError> {
            self.sink.delim_rollback(bsnap);
            (self.st.pos, self.st.node_count) = (sp, nc);
            let end = scan_general_expr_raw(self.sink.src(), &mut self.st.pos, se, depth, self.st.limits.max_depth, &mut self.st.rescan_budget)?;
            self.st.charge_rescan(end.saturating_sub(sp))?;
            self.finish_val_trailing(se, ab)?;
            let t1 = self.sink.mark();
            self.sink.delim_expr((sp, end), (l0, l1, t1))
        }
        #[allow(clippy::too_many_arguments)]
        fn close_delim(&mut self, l0: u32, l1: u32, se: bool, ab: bool, depth: usize, snap: ExprSnap<S::Snap>) -> Result<(), EditError> {
            let cp = self.st.pos;
            if has_expr_cont(self.src(), cp + 1, se) { return self.rollback_to_expr(snap, se, ab, depth); }
            self.st.pos = cp + 1;
            self.finish_val_trailing(se, ab)?;
            let t1 = self.sink.mark();
            self.sink.delim_close(cp, (l0, l1, t1))
        }
        fn finish_comma_item(&mut self, p0: u32, p1: u32) -> Result<(), EditError> {
            let cp = self.st.pos;
            self.st.pos += 1;
            self.collect_inline_tail()?;
            let t1 = self.sink.mark();
            self.sink.comma_close(cp, (p0, p1, t1))
        }
    }

    fn parse_root(&mut self) -> Result<(), EditError> {
        self.sink.start_root()?;
        let mut has_bom = false;
        if self.src().starts_with(&[0xEF, 0xBB, 0xBF]) {
            if S::COLLECT_TRIVIA
                && let Some(b) = self.sink.trivia_builder()
            {
                b.push_src_trivia(TrK::Other, 0, 3)?;
            }
            self.st.pos = 3;
            has_bom = true;
        }
        let mut stack = vec![ParseFrame::Body(
            false,
            0,
            AdaptiveNameIndex::new(),
            false,
            0,
        )];
        while !stack.is_empty() {
            let (frame_idx, parent_in_blk) = (stack.len() - 1, stack.len() >= 3);
            match stack.last_mut().unwrap() {
                ParseFrame::Body(in_blk, estart, idx, after_attr, body_depth) => {
                    if *after_attr {
                        *after_attr = false;
                        self.sink.finish_node()?;
                    }
                    let (ib, es, depth) = (*in_blk, *estart, *body_depth);
                    let l0 = if has_bom {
                        has_bom = false;
                        0
                    } else {
                        self.sink.mark()
                    };
                    let _ = self.collect_ws_nl()?;
                    let l1 = self.sink.mark();
                    if self.st.pos >= self.src().len() {
                        if ib {
                            return Err(EditError::SyntaxError);
                        }
                        self.sink.finish_eof(self.st.pos, (l0, l1, l1))?;
                        self.st.names.entries.truncate(es);
                        stack.pop();
                        break;
                    }
                    if ib && self.src()[self.st.pos] == b'}' {
                        let cp = self.st.pos;
                        self.st.pos += 1;
                        if !self.collect_stmt_tail(parent_in_blk)? {
                            return Err(EditError::SyntaxError);
                        }
                        let t1 = self.sink.mark();
                        stack.pop();
                        self.sink.close_block(cp, (l0, l1, t1))?;
                        self.st.names.entries.truncate(es);
                        continue;
                    }
                    let start = self.st.pos;
                    let ie = scan_ident_end(self.src(), start)?.ok_or(EditError::SyntaxError)?;
                    self.st.pos = ie;
                    self.collect_hws_bc()?;
                    let aid1 = self.sink.mark();
                    if self.src().get(self.st.pos) == Some(&b'=')
                        && !matches!(self.src().get(self.st.pos + 1), Some(b'=' | b'>'))
                    {
                        self.st
                            .check_and_push_attr(self.sink.src(), es, idx, start, ie)?;
                        let eq = self.st.pos;
                        self.st.pos += 1;
                        let eq0 = self.sink.mark();
                        self.collect_hws_bc()?;
                        let eq1 = self.sink.mark();
                        self.sink
                            .attr_open((start, ie), eq, (l0, l1, aid1), (eq0, eq0, eq1))?;
                        let e0 = self.sink.mark();
                        if self.start_expr(e0, e0, true, ib, depth + 1, &mut stack)? {
                            if let ParseFrame::Body(_, _, _, aa, _) = &mut stack[frame_idx] {
                                *aa = true;
                            }
                        } else {
                            self.sink.finish_node()?;
                        }
                    } else {
                        self.st.labels.clear();
                        while self.st.pos < self.src().len() && self.src()[self.st.pos] != b'{' {
                            self.st.check_depth(
                                depth.saturating_add(2).saturating_add(self.st.labels.len()),
                            )?;
                            let ls = self.st.pos;
                            let (tk, tf, le) = if self.src()[ls] == b'"' {
                                let (e, tpl) =
                                    self.st.scan_quoted_at(self.sink.src(), ls, depth)?;
                                self.st.pos = e;
                                (
                                    TK::STRING,
                                    TF::DOUBLE_QUOTED | if tpl { TF_TEMPLATE } else { 0 },
                                    e,
                                )
                            } else if let Some(e) = scan_ident_end(self.src(), ls)? {
                                self.st.pos = e;
                                (TK::IDENT, 0, e)
                            } else {
                                return Err(EditError::SyntaxError);
                            };
                            let al0 = self.sink.mark();
                            self.collect_hws_bc()?;
                            let al1 = self.sink.mark();
                            self.st.labels.push((tk, tf, ls, le - ls, al0, al1));
                        }
                        if self.src().get(self.st.pos) != Some(&b'{') {
                            return Err(EditError::SyntaxError);
                        }
                        let arity = self.st.labels.len();
                        let next_depth = self.st.check_and_push_block(
                            self.sink.src(),
                            es,
                            idx,
                            start,
                            ie,
                            arity,
                            depth,
                        )?;
                        let op = self.st.pos;
                        self.st.pos += 1;
                        let o0 = self.sink.mark();
                        let _ = self.collect_stmt_tail(true)?;
                        let o1 = self.sink.mark();
                        self.sink.block_open(
                            (start, ie),
                            &self.st.labels,
                            op,
                            (l0, l1, aid1),
                            (o0, o0, o1),
                        )?;
                        stack.push(ParseFrame::Body(
                            true,
                            self.st.names.entries.len(),
                            AdaptiveNameIndex::new(),
                            false,
                            next_depth,
                        ));
                    }
                }
                ParseFrame::Tuple(se, ab, after_item, tup_depth, snap) => {
                    let (se, ab, depth, snap) = (*se, *ab, *tup_depth, *snap);
                    if *after_item {
                        *after_item = false;
                        let p0 = self.sink.mark();
                        let _ = self.collect_ws_nl()?;
                        let p1 = self.sink.mark();
                        match self.src().get(self.st.pos) {
                            Some(b',') => self.finish_comma_item(p0, p1)?,
                            Some(b']') => {
                                self.sink.finish_node()?;
                                stack.pop();
                                self.close_delim(p0, p1, se, ab, depth, snap)?;
                                continue;
                            }
                            _ => return Err(EditError::SyntaxError),
                        }
                    }
                    let i0 = self.sink.mark();
                    let _ = self.collect_ws_nl()?;
                    let i1 = self.sink.mark();
                    match *self.src().get(self.st.pos).ok_or(EditError::SyntaxError)? {
                        b']' => {
                            stack.pop();
                            self.close_delim(i0, i1, se, ab, depth, snap)?;
                        }
                        b',' => return Err(EditError::SyntaxError),
                        _ => {
                            self.st.bump()?;
                            *after_item = true;
                            self.sink.tuple_item()?;
                            let _ = self.start_expr(i0, i1, false, false, depth + 1, &mut stack)?;
                        }
                    }
                }
                ParseFrame::Object(se, ab, estart, astart, idx, val_start, obj_depth, snap) => {
                    let (se, ab, es, as_, depth, snap) =
                        (*se, *ab, *estart, *astart, *obj_depth, *snap);
                    let mut m0 = self.sink.mark();
                    if let Some(vs) = val_start.take() {
                        let av = self.st.pos;
                        let pnl = self.collect_ws_nl()?;
                        let p1 = self.sink.mark();
                        let vnl = self.src()[vs..av].ends_with(b"\n");
                        match self.src().get(self.st.pos) {
                            Some(b',') => {
                                self.finish_comma_item(m0, p1)?;
                                m0 = self.sink.mark();
                            }
                            Some(b'}') => {
                                self.sink.finish_node()?;
                                self.st.names.entries.truncate(es);
                                self.st.names.arena.truncate(as_);
                                stack.pop();
                                self.close_delim(m0, p1, se, ab, depth, snap)?;
                                continue;
                            }
                            _ if pnl || vnl => self.sink.finish_node()?,
                            _ => return Err(EditError::SyntaxError),
                        }
                    }
                    let _ = self.collect_ws_nl()?;
                    let m1 = self.sink.mark();
                    let c = *self.src().get(self.st.pos).ok_or(EditError::SyntaxError)?;
                    if c == b'}' {
                        self.st.names.entries.truncate(es);
                        self.st.names.arena.truncate(as_);
                        stack.pop();
                        self.close_delim(m0, m1, se, ab, depth, snap)?;
                        continue;
                    }
                    if c == b',' {
                        return Err(EditError::SyntaxError);
                    }
                    let (ktk, ktf, ks, ke) =
                        self.st
                            .scan_and_check_obj_key(self.sink.src(), es, idx, c, depth + 1)?;
                    let _ = self.collect_ws_nl()?;
                    let ak1 = self.sink.mark();
                    let sp = self.st.pos;
                    let sep = *self.src().get(sp).ok_or(EditError::SyntaxError)?;
                    if !matches!(sep, b'=' | b':')
                        || (sep == b'=' && matches!(self.src().get(sp + 1), Some(b'=' | b'>')))
                    {
                        return Err(EditError::SyntaxError);
                    }
                    self.st.pos += 1;
                    let s0 = self.sink.mark();
                    let _ = self.collect_ws_nl()?;
                    let s1 = self.sink.mark();
                    self.sink
                        .obj_member((ktk, ktf, (ks, ke)), sp, (m0, m1, ak1), (s0, s0, s1))?;
                    *val_start = Some(self.st.pos);
                    let e0 = self.sink.mark();
                    let _ = self.start_expr(e0, e0, false, true, depth + 1, &mut stack)?;
                }
            }
        }
        (self.st.pos >= self.src().len())
            .then_some(())
            .ok_or(EditError::SyntaxError)
    }

    #[allow(clippy::too_many_arguments)]
    fn start_expr(
        &mut self,
        l0: u32,
        l1: u32,
        se: bool,
        ab: bool,
        d: usize,
        stack: &mut Vec<ParseFrame<S>>,
    ) -> Result<bool, EditError> {
        self.st.check_depth(d)?;
        let s = self.st.pos;
        let b = *self.src().get(s).ok_or(EditError::SyntaxError)?;
        if matches!(b, b'[' | b'{') && !looks_like_for(self.src(), s + 1, b) {
            let is_obj = b == b'{';
            let saved_nc = self.st.node_count;
            let bsnap = self.sink.delim_open(is_obj)?;
            let snap = ExprSnap(s, saved_nc, l0, l1, bsnap);
            self.st.bump()?;
            self.st.pos += 1;
            self.collect_inline_tail()?;
            let t1 = self.sink.mark();
            self.sink.delim_punct(s, (l0, l1, t1))?;
            stack.push(if !is_obj {
                ParseFrame::Tuple(se, ab, false, d, snap)
            } else {
                ParseFrame::Object(
                    se,
                    ab,
                    self.st.names.entries.len(),
                    self.st.names.arena.len(),
                    AdaptiveNameIndex::new(),
                    None,
                    d,
                    snap,
                )
            });
            return Ok(true);
        }
        let (sk, tk, fl, end) = scan_leaf_or_expr_raw(
            self.sink.src(),
            &mut self.st.pos,
            s,
            b,
            se,
            d,
            self.st.limits.max_depth,
            &mut self.st.rescan_budget,
        )?;
        self.finish_val_trailing(se, ab)?;
        let t1 = self.sink.mark();
        self.sink.leaf_val(sk, tk, fl, (s, end), (l0, l1, t1))?;
        Ok(false)
    }

    #[inline(always)]
    fn push_trivia(&mut self, k: TrK, s: usize, n: usize) -> Result<(), EditError> {
        if S::COLLECT_TRIVIA
            && let Some(b) = self.sink.trivia_builder()
        {
            b.push_src_trivia(k, s, n)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn finish_val_trailing(&mut self, se: bool, ab: bool) -> Result<(), EditError> {
        if let Some(&b) = self.src().get(self.st.pos) {
            if b == b'\n' {
                self.push_trivia(TrK::Newline, self.st.pos, 1)?;
                self.st.pos += 1;
                return Ok(());
            }
            if !se && matches!(b, b',' | b']' | b'}') {
                return Ok(());
            }
        }
        if S::COLLECT_TRIVIA {
            finish_val_trailing_core::<true>(
                &[],
                &mut self.st.pos,
                self.sink.trivia_builder(),
                se,
                ab,
            )
        } else {
            finish_val_trailing_core::<false>(self.sink.src(), &mut self.st.pos, None, se, ab)
        }
    }
    #[inline(always)]
    fn collect_hws_bc(&mut self) -> Result<(), EditError> {
        let (src, p) = (self.sink.src(), self.st.pos);
        if src.get(p) == Some(&b' ') {
            let e = skip_run(src, p + 1, b' ');
            if !matches!(src.get(e), Some(b'\t' | b'/')) {
                self.push_trivia(TrK::Space, p, e - p)?;
                self.st.pos = e;
                return Ok(());
            }
        }
        if S::COLLECT_TRIVIA {
            collect_hws_bc_core::<true>(&[], &mut self.st.pos, self.sink.trivia_builder())
        } else {
            collect_hws_bc_core::<false>(src, &mut self.st.pos, None)
        }
    }
    #[inline(always)]
    fn collect_inline_tail(&mut self) -> Result<(), EditError> {
        let _ = self.collect_stmt_tail(false)?;
        Ok(())
    }
    #[inline(always)]
    fn collect_stmt_tail(&mut self, ab: bool) -> Result<bool, EditError> {
        if self.src().get(self.st.pos) == Some(&b'\n') {
            self.push_trivia(TrK::Newline, self.st.pos, 1)?;
            self.st.pos += 1;
            return Ok(true);
        }
        if S::COLLECT_TRIVIA {
            collect_stmt_tail_core::<true>(&[], &mut self.st.pos, self.sink.trivia_builder(), ab)
        } else {
            collect_stmt_tail_core::<false>(self.sink.src(), &mut self.st.pos, None, ab)
        }
    }
    #[inline(always)]
    fn collect_ws_nl(&mut self) -> Result<bool, EditError> {
        let (src, p) = (self.sink.src(), self.st.pos);
        if src.get(p) == Some(&b' ') {
            let e = skip_run(src, p + 1, b' ');
            if src
                .get(e)
                .is_none_or(|&nb| nb > b' ' && nb != b'#' && nb != b'/')
            {
                self.push_trivia(TrK::Space, p, e - p)?;
                self.st.pos = e;
                return Ok(false);
            }
        }
        if S::COLLECT_TRIVIA {
            collect_ws_nl_core::<true>(&[], &mut self.st.pos, self.sink.trivia_builder())
        } else {
            collect_ws_nl_core::<false>(src, &mut self.st.pos, None)
        }
    }
}

#[inline]
fn scan_lc_raw(src: &[u8], pos: usize) -> Option<(usize, usize)> {
    let lead = match (src.get(pos), src.get(pos + 1)) {
        (Some(b'#'), _) => 1,
        (Some(b'/'), Some(b'/')) => 2,
        _ => return None,
    };
    let end = match memchr::memchr(b'\n', &src[pos + lead..]) {
        Some(rel) => {
            let nl = pos + lead + rel;
            nl - usize::from(nl > pos + lead && src[nl - 1] == b'\r')
        }
        None => src.len(),
    };
    Some((pos, end))
}

#[inline(always)]
fn emit_tr<const TRIVIA: bool>(
    b: &mut Option<&mut CstBuilder>,
    k: TrK,
    s: usize,
    n: usize,
) -> Result<(), EditError> {
    if TRIVIA && let Some(builder) = b.as_deref_mut() {
        builder.push_src_trivia(k, s, n)?;
    }
    Ok(())
}

#[inline(always)]
fn tr_src<'a>(src: &'a [u8], b: &'a Option<&mut CstBuilder>) -> &'a [u8] {
    b.as_deref().map_or(src, CstBuilder::source_bytes)
}

#[inline(never)]
fn collect_hws_bc_core<const TRIVIA: bool>(
    src_in: &[u8],
    pos: &mut usize,
    mut builder: Option<&mut CstBuilder>,
) -> Result<(), EditError> {
    let mut p = *pos;
    loop {
        let src = tr_src(src_in, &builder);
        let Some(&b) = src.get(p) else {
            *pos = p;
            return Ok(());
        };
        if b == b' ' || b == b'\t' {
            let e = skip_run(src, p + 1, b);
            emit_tr::<TRIVIA>(
                &mut builder,
                if b == b' ' { TrK::Space } else { TrK::Tab },
                p,
                e - p,
            )?;
            p = e;
            if b == b' ' && !matches!(tr_src(src_in, &builder).get(p), Some(b'\t' | b'/')) {
                *pos = p;
                return Ok(());
            }
        } else if b == b'/' && src.get(p + 1) == Some(&b'*') {
            let e = skip_bc(src, p).ok_or(EditError::SyntaxError)?;
            emit_tr::<TRIVIA>(&mut builder, TrK::BlockComment, p, e - p)?;
            p = e;
        } else {
            *pos = p;
            return Ok(());
        }
    }
}

#[inline(never)]
fn collect_stmt_tail_core<const TRIVIA: bool>(
    src_in: &[u8],
    pos: &mut usize,
    mut builder: Option<&mut CstBuilder>,
    ab: bool,
) -> Result<bool, EditError> {
    collect_hws_bc_core::<TRIVIA>(src_in, pos, builder.as_deref_mut())?;
    let lc = if let Some((s, end)) = scan_lc_raw(tr_src(src_in, &builder), *pos) {
        *pos = end;
        emit_tr::<TRIVIA>(&mut builder, TrK::LineComment, s, end - s)?;
        true
    } else {
        false
    };
    let eol = if let Some(next) = step_eol_at(tr_src(src_in, &builder), *pos) {
        let s = *pos;
        *pos = next;
        emit_tr::<TRIVIA>(&mut builder, TrK::Newline, s, next - s)?;
        true
    } else {
        false
    };
    let src = tr_src(src_in, &builder);
    Ok((*pos >= src.len()) || lc || eol || (ab && src.get(*pos) == Some(&b'}')))
}

#[inline(never)]
fn finish_val_trailing_core<const TRIVIA: bool>(
    src_in: &[u8],
    pos: &mut usize,
    mut builder: Option<&mut CstBuilder>,
    se: bool,
    ab: bool,
) -> Result<(), EditError> {
    if se {
        if !collect_stmt_tail_core::<TRIVIA>(src_in, pos, builder.as_deref_mut(), ab)? {
            let src = tr_src(src_in, &builder);
            if *pos < src.len() && !(ab && src[*pos] == b'}') {
                return Err(EditError::SyntaxError);
            }
        }
    } else {
        collect_hws_bc_core::<TRIVIA>(src_in, pos, builder.as_deref_mut())?;
        if !matches!(tr_src(src_in, &builder).get(*pos), Some(b',' | b']' | b'}')) {
            let _ = collect_stmt_tail_core::<TRIVIA>(src_in, pos, builder, false)?;
        }
    }
    Ok(())
}

#[inline(never)]
fn collect_ws_nl_core<const TRIVIA: bool>(
    src_in: &[u8],
    pos: &mut usize,
    mut builder: Option<&mut CstBuilder>,
) -> Result<bool, EditError> {
    let (mut nl, mut p) = (false, *pos);
    loop {
        let src = tr_src(src_in, &builder);
        let Some(&b) = src.get(p) else {
            *pos = p;
            return Ok(nl);
        };
        match b {
            b' ' | b'\t' => {
                let e = skip_run(src, p + 1, b);
                emit_tr::<TRIVIA>(
                    &mut builder,
                    if b == b' ' { TrK::Space } else { TrK::Tab },
                    p,
                    e - p,
                )?;
                p = e;
                if b == b' '
                    && tr_src(src_in, &builder)
                        .get(p)
                        .is_none_or(|&nb| nb > b' ' && nb != b'#' && nb != b'/')
                {
                    *pos = p;
                    return Ok(nl);
                }
            }
            b'\n' => {
                emit_tr::<TRIVIA>(&mut builder, TrK::Newline, p, 1)?;
                p += 1;
                nl = true;
            }
            b'\r' if src.get(p + 1) == Some(&b'\n') => {
                emit_tr::<TRIVIA>(&mut builder, TrK::Newline, p, 2)?;
                p += 2;
                nl = true;
            }
            b'#' | b'/' if b == b'#' || src.get(p + 1) == Some(&b'/') => {
                if let Some((s, end)) = scan_lc_raw(src, p) {
                    emit_tr::<TRIVIA>(&mut builder, TrK::LineComment, s, end - s)?;
                    p = end;
                }
                nl = true;
            }
            b'/' if src.get(p + 1) == Some(&b'*') => {
                let e = skip_bc(src, p).ok_or(EditError::SyntaxError)?;
                nl |= memchr::memchr(b'\n', &src[p..e]).is_some();
                emit_tr::<TRIVIA>(&mut builder, TrK::BlockComment, p, e - p)?;
                p = e;
            }
            _ => {
                *pos = p;
                return Ok(nl);
            }
        }
    }
}

pub(super) fn try_scan_num(src: &[u8], start: usize) -> Result<Option<usize>, EditError> {
    let mut i = start + usize::from(src.get(start) == Some(&b'-'));
    if !src.get(i).is_some_and(u8::is_ascii_digit) {
        return Ok(None);
    }
    while i < src.len() && src[i].is_ascii_digit() {
        i += 1;
    }
    if src.get(i) == Some(&b'.') && src.get(i + 1).is_some_and(u8::is_ascii_digit) {
        i += 1;
        while i < src.len() && src[i].is_ascii_digit() {
            i += 1;
        }
    }
    if matches!(src.get(i), Some(b'e' | b'E')) {
        i += 1 + usize::from(matches!(src.get(i + 1), Some(b'+' | b'-')));
        if !src.get(i).is_some_and(u8::is_ascii_digit) {
            return Err(EditError::SyntaxError);
        }
        while i < src.len() && src[i].is_ascii_digit() {
            i += 1;
        }
    }
    if src
        .get(i)
        .is_some_and(|&ch| ch >= 0x80 || is_ident_start_ascii(ch))
    {
        return Err(EditError::SyntaxError);
    }
    Ok(Some(i))
}

#[allow(clippy::too_many_arguments)]
fn scan_obj_key_raw(
    src: &[u8],
    pos: &mut usize,
    ks: usize,
    c: u8,
    d: usize,
    max_depth: usize,
    budget: &mut usize,
) -> Result<(TK, u8, usize), EditError> {
    let mut is_id = false;
    let max_d = max_depth.saturating_sub(d).saturating_add(1);
    let (ktk, ktf, ke) = if c == b'"' {
        let (e, tpl) = scan_hcl_quoted_budgeted(src, ks, max_d, budget)?;
        *pos = e;
        (
            TK::STRING,
            TF::DOUBLE_QUOTED | if tpl { TF_TEMPLATE } else { 0 },
            e,
        )
    } else if c != b'('
        && let Some(e) = scan_ident_end(src, ks)?
    {
        (*pos, is_id) = (e, true);
        (TK::IDENT, 0, e)
    } else if c.is_ascii_digit() {
        let e = try_scan_num(src, ks)?.ok_or(EditError::SyntaxError)?;
        *pos = e;
        (TK::NUMBER, 0, e)
    } else {
        return Ok((
            TK::SCALAR,
            0,
            scan_general_expr_raw(src, pos, true, d, max_depth, budget)?,
        ));
    };
    if (is_id && src.get(*pos) == Some(&b'(')) || has_expr_cont(src, *pos, true) {
        *pos = ks;
        return Ok((
            TK::SCALAR,
            0,
            scan_general_expr_raw(src, pos, true, d, max_depth, budget)?,
        ));
    }
    Ok((ktk, ktf, ke))
}

#[allow(clippy::too_many_arguments)]
fn scan_leaf_or_expr_raw(
    src: &[u8],
    pos: &mut usize,
    s: usize,
    b: u8,
    se: bool,
    d: usize,
    max_depth: usize,
    budget: &mut usize,
) -> Result<(SK, TK, u8, usize), EditError> {
    let max_d = max_depth.saturating_sub(d).saturating_add(1);
    if b == b'"' {
        let (e, tpl) = scan_hcl_quoted_budgeted(src, s, max_d, budget)?;
        if !has_expr_cont(src, e, se) {
            *pos = e;
            return Ok((
                SK::SCALAR,
                TK::STRING,
                TF::DOUBLE_QUOTED | if tpl { TF_TEMPLATE } else { 0 },
                e,
            ));
        }
        let cost = e.saturating_sub(s);
        if cost > *budget {
            return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
        }
        *budget -= cost;
    } else if b == b'<' && src.get(s + 1) == Some(&b'<') {
        let (e, ind, tpl) = scan_hcl_heredoc_budgeted(src, s, max_d, budget)?;
        if !has_expr_cont(src, e, se) {
            *pos = e;
            return Ok((
                SK_HEREDOC,
                TK::SCALAR,
                (if ind { TF_HEREDOC_INDENTED } else { 0 }) | if tpl { TF_TEMPLATE } else { 0 },
                e,
            ));
        }
        let cost = e.saturating_sub(s);
        if cost > *budget {
            return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
        }
        *budget -= cost;
    } else if let Some(e) = scan_ident_end(src, s)? {
        let kw = match &src[s..e] {
            b"true" | b"false" => Some(TK::BOOL),
            b"null" => Some(TK::NULL),
            _ => None,
        };
        if let Some(tk) = kw
            && !has_expr_cont(src, e, se)
        {
            *pos = e;
            return Ok((SK::SCALAR, tk, 0, e));
        }
    } else if (b.is_ascii_digit() || (b == b'-' && src.get(s + 1).is_some_and(u8::is_ascii_digit)))
        && let Some(e) = try_scan_num(src, s)?
        && !has_expr_cont(src, e, se)
    {
        *pos = e;
        return Ok((SK::SCALAR, TK::NUMBER, 0, e));
    }
    Ok((
        SK_EXPR,
        TK::SCALAR,
        0,
        scan_general_expr_raw(src, pos, se, d, max_depth, budget)?,
    ))
}

fn scan_general_expr_raw(
    src: &[u8],
    pos: &mut usize,
    stop_nl: bool,
    depth: usize,
    max_depth: usize,
    budget: &mut usize,
) -> Result<usize, EditError> {
    if depth > max_depth {
        return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
    }
    let (start, len) = (*pos, src.len());
    let (
        mut delims,
        mut last_end,
        mut expect_op,
        mut prev_dot,
        mut prev_lbrack,
        mut dangling_op,
        mut tern_depth,
    ) = (Vec::<u8>::new(), start, true, false, false, false, 0usize);
    macro_rules! adv {
        ($p:expr, $eo:expr, $pd:expr, $pl:expr, $do_:expr) => {{
            let next = $p;
            (
                *pos,
                last_end,
                expect_op,
                prev_dot,
                prev_lbrack,
                dangling_op,
            ) = (next, next, $eo, $pd, $pl, $do_);
        }};
    }
    while *pos < len {
        let (nested, b) = (!delims.is_empty(), src[*pos]);
        if let Some(nnl) = step_eol_at(src, *pos) {
            if !nested {
                if expect_op {
                    return Err(EditError::SyntaxError);
                }
                let (next, _, ok) = skip_ign_raw(src, *pos);
                if stop_nl || !ok || !starts_bin_or_tern(src, next) {
                    break;
                }
            }
            *pos = nnl;
            continue;
        }
        if b == b'#' || src.get(*pos..*pos + 2) == Some(b"//") {
            if !nested {
                if expect_op {
                    return Err(EditError::SyntaxError);
                }
                break;
            }
            *pos = memchr::memchr(b'\n', &src[*pos..]).map_or(len, |r| *pos + r);
            continue;
        }
        match b {
            b' ' | b'\t' => *pos += 1,
            b'/' if src.get(*pos + 1) == Some(&b'*') => {
                *pos = skip_bc(src, *pos).ok_or(EditError::SyntaxError)?;
            }
            b',' | b']' | b'}' | b')' if !nested => break,
            b',' => adv!(*pos + 1, true, false, false, false),
            b'=' if !nested && !matches!(src.get(*pos + 1), Some(b'=' | b'>')) => {
                break;
            }
            b':' if !nested && !expect_op => {
                if tern_depth > 0 {
                    tern_depth -= 1;
                    adv!(*pos + 1, true, false, false, true);
                } else {
                    break;
                }
            }
            b'(' | b'[' | b'{' => {
                delims.push(match b {
                    b'(' => b')',
                    b'[' => b']',
                    _ => b'}',
                });
                if depth + delims.len() > max_depth {
                    return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
                }
                adv!(*pos + 1, true, false, b == b'[', false);
            }
            b')' | b']' | b'}' => {
                if dangling_op || delims.pop() != Some(b) {
                    return Err(EditError::SyntaxError);
                }
                adv!(*pos + 1, false, false, false, false);
            }
            b'"' => {
                let max_d = max_depth
                    .saturating_sub(depth + delims.len())
                    .saturating_add(1);
                adv!(
                    scan_hcl_quoted_budgeted(src, *pos, max_d, budget)?.0,
                    false,
                    false,
                    false,
                    false
                );
            }
            b'<' if src.get(*pos + 1) == Some(&b'<') => {
                let max_d = max_depth
                    .saturating_sub(depth + delims.len())
                    .saturating_add(1);
                adv!(
                    scan_hcl_heredoc_budgeted(src, *pos, max_d, budget)?.0,
                    false,
                    false,
                    false,
                    false
                );
            }
            b'*' if prev_dot || prev_lbrack => adv!(*pos + 1, false, false, false, false),
            b'+' | b'-' | b'*' | b'/' | b'%' | b'!' | b'?' | b'&' | b'|' | b'<' | b'>' | b'='
            | b':' => {
                if b == b'?' && !nested {
                    tern_depth += 1;
                }
                let step = match (b, src.get(*pos + 1)) {
                    (b'=', Some(b'=' | b'>'))
                    | (b'!' | b'<' | b'>', Some(b'='))
                    | (b'&', Some(b'&'))
                    | (b'|', Some(b'|')) => 2,
                    _ => 1,
                };
                adv!(*pos + step, true, false, false, true);
            }
            b'.' => {
                let ell = src.get(*pos..*pos + 3) == Some(b"...");
                adv!(*pos + if ell { 3 } else { 1 }, !ell, !ell, false, !ell);
            }
            _ => {
                let end = if let Some(e) = scan_ident_end(src, *pos)? {
                    e
                } else if b.is_ascii_digit() {
                    try_scan_num(src, *pos)?.ok_or(EditError::SyntaxError)?
                } else {
                    return Err(EditError::SyntaxError);
                };
                adv!(end, false, false, false, false);
            }
        }
    }
    if !delims.is_empty() || tern_depth != 0 || last_end == start || expect_op {
        return Err(EditError::SyntaxError);
    }
    *pos = last_end;
    Ok(last_end)
}

fwd! {
    #[inline(always)]
    fn skip_run(src: &[u8], mut p: usize, b: u8) -> usize {
        for &c in &src[p..] { if c != b { break; } p += 1; }
        p
    }
    fn skip_bc(src: &[u8], start: usize) -> Option<usize> {
        let mut i = start + 2;
        while i + 1 < src.len() {
            let rel = memchr::memchr(b'*', &src[i..src.len() - 1])?;
            let p = i + rel;
            if src[p + 1] == b'/' { return Some(p + 2); }
            i = p + 1;
        }
        None
    }
    pub(super) fn skip_ign_raw(src: &[u8], mut p: usize) -> (usize, bool, bool) {
        let mut nl = false;
        while p < src.len() {
            match src[p] {
                b' ' | b'\t' => p += 1,
                b'\n' => { nl = true; p += 1; }
                b'\r' if src.get(p + 1) == Some(&b'\n') => { nl = true; p += 2; }
                b'#' | b'/' if src[p] == b'#' || src.get(p + 1) == Some(&b'/') => {
                    p = memchr::memchr(b'\n', &src[p..]).map_or(src.len(), |r| p + r);
                }
                b'/' if src.get(p + 1) == Some(&b'*') => { let Some(e) = skip_bc(src, p) else { return (src.len(), nl, false); }; nl |= memchr::memchr(b'\n', &src[p..e]).is_some(); p = e; }
                _ => break,
            }
        }
        (p, nl, true)
    }
    fn starts_bin_or_tern(src: &[u8], pos: usize) -> bool {
        match src.get(pos) {
            Some(b'?' | b'+' | b'-' | b'*' | b'/' | b'%' | b'<' | b'>') => true,
            Some(b'=' | b'!') => src.get(pos + 1) == Some(&b'='),
            Some(b'&') => src.get(pos + 1) == Some(&b'&'),
            Some(b'|') => src.get(pos + 1) == Some(&b'|'),
            _ => false,
        }
    }
    #[inline(always)]
    fn has_expr_cont(src: &[u8], pos: usize, stop_nl: bool) -> bool {
        let Some(&b) = src.get(pos) else { return false; };
        if matches!(b, b',' | b']' | b'}') || (stop_nl && matches!(b, b'\n' | b'\r' | b'#')) {
            return false;
        }
        has_expr_cont_slow(src, pos, stop_nl)
    }
    #[inline(never)]
    fn has_expr_cont_slow(src: &[u8], pos: usize, stop_nl: bool) -> bool {
        let b = src[pos];
        if !stop_nl && b == b'\n' {
            let p = skip_run(src, pos + 1, b' ');
            if src.get(p).is_some_and(|&nb| nb.is_ascii_alphabetic() || matches!(nb, b'_' | b'}' | b']' | b'"')) {
                return false;
            }
        }
        let cur = if stop_nl {
            let mut p = pos;
            while p < src.len() {
                match src[p] {
                    b' ' | b'\t' => p += 1,
                    b'\n' | b'\r' | b'#' => return false,
                    b'/' if src.get(p + 1) == Some(&b'/') => return false,
                    b'/' if src.get(p + 1) == Some(&b'*') => {
                        let Some(e) = skip_bc(src, p) else { return false; };
                        if src[p..e].contains(&b'\n') { return false; }
                        p = e;
                    }
                    _ => break,
                }
            }
            p
        } else {
            let (cur, _, ok) = skip_ign_raw(src, pos);
            if !ok { return false; }
            cur
        };
        cur < src.len() && (starts_bin_or_tern(src, cur) || src[cur] == b'[' || (src[cur] == b'.' && src.get(cur..cur + 3) != Some(b"...")))
    }
    #[inline]
    fn looks_like_for(src: &[u8], after_open: usize, open_ch: u8) -> bool {
        if !matches!(src.get(after_open), Some(b'f' | b' ' | b'\t' | b'\n' | b'\r' | b'#' | b'/')) {
            return false;
        }
        let (p, _, ok) = skip_ign_raw(src, after_open);
        if !ok || src.get(p..p + 3) != Some(b"for") { return false; }
        let Ok(Some(end)) = scan_ident_end(src, p) else { return false; };
        if end != p + 3 { return false; }
        if open_ch == b'[' { return true; }
        let Ok(Some(k1)) = scan_ident_end(src, skip_ign_raw(src, end).0) else { return false; };
        let mut p = skip_ign_raw(src, k1).0;
        if src.get(p) == Some(&b',') {
            let Ok(Some(k2)) = scan_ident_end(src, skip_ign_raw(src, p + 1).0) else { return false; };
            p = skip_ign_raw(src, k2).0;
        }
        matches!(scan_ident_end(src, p), Ok(Some(e)) if &src[p..e] == b"in")
    }
}
