//! Lossless Textproto CST parser, `TreeTape` + `TreeFacts` projector, and byte-preserving
//! `CstEditDriver` (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::vec;
use alloc::vec::Vec;

use super::textproto::{
    TpNum, decode_textproto_str_into_bounded, fmt_tp_f64, is_valid_tp_field_name,
    parse_tp_number_str, scan_quoted_textproto_str, scan_tp_field_key, scan_tp_number,
};
use super::{DEFAULT_MAX_DEPTH, ProtobufOptions};
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, Position,
    ValueSpec, define_kv_format_adapter, impl_kv_cst_adapter,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    apply_hoisted_comment, capture_file_prefix, compute_hoisted_comment,
    detect_newline_with_ancestors, has_nl, mutate_kv_comment, push_src_tok,
    record_trivia_comments_to_facts, reorder_slot_nodes, resolve_child_slot, resolve_entry_by_kind,
    slot_idx_where, splice_reordered_slots, synth_tok, transfer_file_prefix,
    unwrap_kv_comment_entry,
};
use crate::model::cst::layout::{EditError, EditError as EE};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{
    ChildId, CstBuilder, CstTree, NodeId, TokenId, TriviaKind, node_flags as NF, token_flags as TF,
};
use crate::model::cst::trivia::{CommentPolicy, CommentStyle, leading_indent_bytes};
use crate::model::cst::{FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::diag::CstLimitError;
use crate::model::facts::TreeFacts;
use crate::model::typed_model::TapeBuilder;
use crate::model::write::write_quoted_escaped_str;
use crate::model::{MAX_SCALAR_LEN, TreeTape};

const DEFAULT_TP_OPTS: ProtobufOptions = ProtobufOptions {
    max_depth: DEFAULT_MAX_DEPTH,
    max_nodes: 0,
    max_bytes: super::DEFAULT_MAX_BYTES,
    preserve_unknown_fields: true,
    emit_defaults: false,
};

define_kv_format_adapter!(
    TextprotoCstAdapter,
    ProtobufOptions,
    TEXTPROTO_DRIVER,
    textproto_driver,
    DEFAULT_TP_OPTS,
    parse_textproto_cst_with_options,
    project_textproto_tape_with_options,
    root_value_node
);

/// Parses a `.textproto` source buffer into a lossless [`CstTree`] with default options.
pub fn parse_textproto_cst(src: SourceBuf) -> Result<CstTree, EE> {
    parse_textproto_cst_with_options(src, ProtobufOptions::default())
}

/// Parses a `.textproto` source buffer into a lossless [`CstTree`] under `opts`.
pub fn parse_textproto_cst_with_options(
    src: SourceBuf,
    opts: ProtobufOptions,
) -> Result<CstTree, EE> {
    parse_textproto_cst_with_options_offset(src, opts).map_err(|(e, _)| e)
}

/// Parses a `.textproto` source buffer into a lossless [`CstTree`] under `opts`, returning the
/// failing byte offset on error.
pub fn parse_textproto_cst_with_options_offset(
    src: SourceBuf,
    opts: ProtobufOptions,
) -> Result<CstTree, (EE, usize)> {
    let max_depth = if opts.max_depth == 0 {
        DEFAULT_MAX_DEPTH
    } else {
        opts.max_depth
    };
    let mut b = CstBuilder::new(FormatId::Textproto, src);
    b.start_node(SK::ROOT, 0, 0).map_err(|e| (EE::from(e), 0))?;
    b.start_node(SK::OBJECT, 0, 0)
        .map_err(|e| (EE::from(e), 0))?;
    {
        let mut p = CstParser {
            pos: 0,
            max_depth,
            max_nodes: opts.max_nodes,
            nodes: 0,
            b: &mut b,
        };
        if let Err(e) = p.parse_members(None, 0) {
            return Err((e, p.pos));
        }
    }
    let end = b.source_bytes().len();
    b.finish_node().map_err(|e| (EE::from(e), end))?;
    b.finish_node().map_err(|e| (EE::from(e), end))?;
    b.finish().map_err(|e| (EE::from(e), end))
}

/// Projects a [`CstTree`] into a [`TreeTape`], optional [`TreeFacts`], and 1:1 [`TapeProvenance`].
pub fn project_textproto_tape(
    tree: &CstTree,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_textproto_tape_with_options(tree, ProtobufOptions::default())
}

/// Projects a [`CstTree`] into a [`TreeTape`], optional [`TreeFacts`], and 1:1 [`TapeProvenance`].
pub fn project_textproto_tape_with_options(
    tree: &CstTree,
    opts: ProtobufOptions,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    let root = root_value_node(tree).ok_or(EE::SyntaxError)?;
    let mut proj = TpProjector {
        tree,
        opts,
        tb: TapeBuilder::new(),
        facts: TreeFacts::default(),
        prov: Vec::new(),
        emitted: 0,
    };
    proj.project_object(root, 0)?;
    let tape = proj.tb.finish().map_err(|_| EE::SyntaxError)?;
    let has_facts = !proj.facts.is_empty();
    if has_facts {
        proj.facts.finalize();
    }
    Ok((tape, has_facts.then_some(proj.facts), proj.prov))
}

struct CstParser<'b> {
    pos: usize,
    max_depth: usize,
    max_nodes: usize,
    nodes: usize,
    b: &'b mut CstBuilder,
}

impl CstParser<'_> {
    #[inline]
    fn byte_at(&self, i: usize) -> Option<u8> {
        self.b.source_bytes().get(i).copied()
    }

    #[inline]
    fn len(&self) -> usize {
        self.b.source_bytes().len()
    }

    fn bump(&mut self) -> Result<(), EE> {
        self.nodes += 1;
        if self.max_nodes != 0 && self.nodes > self.max_nodes {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        Ok(())
    }

    fn push_ws_and_comments(&mut self) -> Result<(), EE> {
        while let Some(c) = self.byte_at(self.pos) {
            match c {
                b' ' | b'\t' => {
                    let s = self.pos;
                    while self.byte_at(self.pos) == Some(c) {
                        self.pos += 1;
                    }
                    let k = if c == b'\t' {
                        TriviaKind::Tab
                    } else {
                        TriviaKind::Space
                    };
                    self.b.push_src_trivia(k, s, self.pos - s)?;
                }
                b'\r' | b'\n' => {
                    let s = self.pos;
                    if c == b'\r' && self.byte_at(self.pos + 1) == Some(b'\n') {
                        self.pos += 2;
                    } else {
                        self.pos += 1;
                    }
                    self.b
                        .push_src_trivia(TriviaKind::Newline, s, self.pos - s)?;
                }
                b'#' => {
                    let s = self.pos;
                    while let Some(x) = self.byte_at(self.pos)
                        && !matches!(x, b'\n' | b'\r')
                    {
                        self.pos += 1;
                    }
                    self.b
                        .push_src_trivia(TriviaKind::LineComment, s, self.pos - s)?;
                }
                _ => break,
            }
        }
        Ok(())
    }

    fn push_inline_trivia(&mut self) -> Result<(), EE> {
        while let Some(c) = self.byte_at(self.pos) {
            match c {
                b' ' | b'\t' => {
                    let s = self.pos;
                    while self.byte_at(self.pos) == Some(c) {
                        self.pos += 1;
                    }
                    let k = if c == b'\t' {
                        TriviaKind::Tab
                    } else {
                        TriviaKind::Space
                    };
                    self.b.push_src_trivia(k, s, self.pos - s)?;
                }
                b'#' => {
                    let s = self.pos;
                    while let Some(x) = self.byte_at(self.pos)
                        && !matches!(x, b'\n' | b'\r')
                    {
                        self.pos += 1;
                    }
                    self.b
                        .push_src_trivia(TriviaKind::LineComment, s, self.pos - s)?;
                    break;
                }
                _ => break,
            }
        }
        if self.byte_at(self.pos) == Some(b'\r') && self.byte_at(self.pos + 1) == Some(b'\n') {
            self.b.push_src_trivia(TriviaKind::Newline, self.pos, 2)?;
            self.pos += 2;
        } else if matches!(self.byte_at(self.pos), Some(b'\n' | b'\r')) {
            self.b.push_src_trivia(TriviaKind::Newline, self.pos, 1)?;
            self.pos += 1;
        }
        Ok(())
    }

    fn push_inline_trivia_if_eol_or_comment(&mut self) -> Result<(), EE> {
        let mut p = self.pos;
        while matches!(self.byte_at(p), Some(b' ' | b'\t')) {
            p += 1;
        }
        if matches!(self.byte_at(p), Some(b'#' | b'\n' | b'\r') | None) {
            self.push_inline_trivia()?;
        }
        Ok(())
    }

    fn peek_past_ws_and_comments(&self) -> Option<u8> {
        let mut p = self.pos;
        while let Some(c) = self.byte_at(p) {
            match c {
                b' ' | b'\t' | b'\r' | b'\n' => p += 1,
                b'#' => {
                    while let Some(x) = self.byte_at(p)
                        && x != b'\n'
                    {
                        p += 1;
                    }
                }
                other => return Some(other),
            }
        }
        None
    }

    fn parse_members(&mut self, close: Option<u8>, depth: usize) -> Result<(), EE> {
        if depth > self.max_depth {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        loop {
            let l0 = self.b.mark_trivia();
            self.push_ws_and_comments()?;
            let l1 = self.b.mark_trivia();
            let Some(c) = self.byte_at(self.pos) else {
                if close.is_some() {
                    return Err(EE::SyntaxError);
                }
                let eof = self.len();
                push_src_tok(self.b, TK::EOF, 0, eof, eof, (l0, l1, l1))?;
                break;
            };
            if close == Some(c) {
                let s = self.pos;
                self.pos += 1;
                self.push_inline_trivia_if_eol_or_comment()?;
                let t1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::PUNCT, 0, s, s + 1, (l0, l1, t1))?;
                break;
            }
            if matches!(c, b'}' | b'>') {
                return Err(EE::SyntaxError);
            }
            self.bump()?;
            self.b.start_node(SK::MEMBER, 0, 0)?;

            let (ks, ke) =
                scan_tp_field_key(self.b.source_bytes(), self.pos).map_err(|_| EE::SyntaxError)?;
            self.pos = ke;
            let k_t1 = self.b.mark_trivia();
            push_src_tok(self.b, TK::IDENT, 0, ks, ke, (l0, l1, k_t1))?;

            let s0 = self.b.mark_trivia();
            self.push_ws_and_comments()?;
            let s1 = self.b.mark_trivia();

            if self.byte_at(self.pos) == Some(b':') {
                let cs = self.pos;
                self.pos += 1;
                self.push_ws_and_comments()?;
                let st1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::PUNCT, 0, cs, cs + 1, (s0, s1, st1))?;
                self.parse_value(depth, (st1, st1), false)?;
            } else if matches!(self.byte_at(self.pos), Some(b'{' | b'<')) {
                self.parse_value(depth, (s0, s1), false)?;
            } else {
                return Err(EE::SyntaxError);
            }

            // Support optional ',' or ';' even after a newline/comment (`a: 1 # c\n , b: 2`).
            if matches!(self.peek_past_ws_and_comments(), Some(b',' | b';')) {
                let c0 = self.b.mark_trivia();
                self.push_ws_and_comments()?;
                let c1 = self.b.mark_trivia();
                let ss = self.pos;
                self.pos += 1;
                self.push_inline_trivia_if_eol_or_comment()?;
                let ct1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::PUNCT, 0, ss, ss + 1, (c0, c1, ct1))?;
            }
            self.b.finish_node()?;
        }
        Ok(())
    }

    fn parse_value(&mut self, depth: usize, lead: (u32, u32), in_list: bool) -> Result<(), EE> {
        let Some(c) = self.byte_at(self.pos) else {
            return Err(EE::SyntaxError);
        };
        match c {
            b'{' | b'<' => {
                let close = if c == b'{' { b'}' } else { b'>' };
                let s = self.pos;
                self.pos += 1;
                self.b.start_node(SK::OBJECT, NF::FLOW, 0)?;
                self.push_inline_trivia()?;
                let t1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::PUNCT, 0, s, s + 1, (lead.0, lead.1, t1))?;
                self.parse_members(Some(close), depth + 1)?;
                self.b.finish_node()?;
                Ok(())
            }
            b'[' => {
                if in_list {
                    return Err(EE::SyntaxError);
                }
                if depth + 1 > self.max_depth {
                    return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                }
                let s = self.pos;
                self.pos += 1;
                self.b.start_node(SK::ARRAY, NF::FLOW, 0)?;
                self.push_ws_and_comments()?;
                let ot1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::PUNCT, 0, s, s + 1, (lead.0, lead.1, ot1))?;
                loop {
                    let il0 = self.b.mark_trivia();
                    self.push_ws_and_comments()?;
                    let il1 = self.b.mark_trivia();
                    if self.byte_at(self.pos) == Some(b']') {
                        let cs = self.pos;
                        self.pos += 1;
                        self.push_inline_trivia_if_eol_or_comment()?;
                        let t1 = self.b.mark_trivia();
                        push_src_tok(self.b, TK::PUNCT, 0, cs, cs + 1, (il0, il1, t1))?;
                        break;
                    }
                    self.bump()?;
                    self.b.start_node(SK::ITEM, 0, 0)?;
                    self.parse_value(depth + 1, (il0, il1), true)?;
                    let cl0 = self.b.mark_trivia();
                    self.push_ws_and_comments()?;
                    let cl1 = self.b.mark_trivia();
                    if self.byte_at(self.pos) == Some(b',') {
                        let cms = self.pos;
                        self.pos += 1;
                        let ct1 = self.b.mark_trivia();
                        push_src_tok(self.b, TK::PUNCT, 0, cms, cms + 1, (cl0, cl1, ct1))?;
                        self.b.finish_node()?;
                    } else if self.byte_at(self.pos) == Some(b']') {
                        self.b.finish_node()?;
                        let cs = self.pos;
                        self.pos += 1;
                        self.push_inline_trivia_if_eol_or_comment()?;
                        let ct1 = self.b.mark_trivia();
                        push_src_tok(self.b, TK::PUNCT, 0, cs, cs + 1, (cl0, cl1, ct1))?;
                        break;
                    } else {
                        return Err(EE::SyntaxError);
                    }
                }
                self.b.finish_node()?;
                Ok(())
            }
            b'"' | b'\'' => {
                self.b.start_node(SK::SCALAR, 0, 0)?;
                let mut cur_lead = lead;
                loop {
                    let q = self.byte_at(self.pos).ok_or(EE::SyntaxError)?;
                    let s = self.pos;
                    let end = scan_quoted_textproto_str(self.b.source_bytes(), s, q)
                        .map_err(|_| EE::SyntaxError)?;
                    let fl = if q == b'\'' {
                        TF::SINGLE_QUOTED
                    } else {
                        TF::DOUBLE_QUOTED
                    };
                    self.pos = end;
                    let save_pos = self.pos;
                    let next_nonws = self.peek_past_ws_and_comments();
                    if matches!(next_nonws, Some(b'"' | b'\'')) {
                        self.push_ws_and_comments()?;
                        let t1 = self.b.mark_trivia();
                        push_src_tok(self.b, TK::STRING, fl, s, end, (cur_lead.0, cur_lead.1, t1))?;
                        cur_lead = (t1, t1);
                    } else {
                        self.pos = save_pos;
                        self.push_inline_trivia_if_eol_or_comment()?;
                        let t1 = self.b.mark_trivia();
                        push_src_tok(self.b, TK::STRING, fl, s, end, (cur_lead.0, cur_lead.1, t1))?;
                        break;
                    }
                }
                self.b.finish_node()?;
                Ok(())
            }
            b'-' | b'+' | b'0'..=b'9' | b'.' => {
                let s = self.pos;
                let (end, neg, body_start) =
                    scan_tp_number(self.b.source_bytes(), s).map_err(|_| EE::SyntaxError)?;
                self.pos = end;
                let raw = core::str::from_utf8(&self.b.source_bytes()[body_start..end])
                    .map_err(|_| EE::SyntaxError)?;
                parse_tp_number_str(raw, neg).map_err(|_| EE::SyntaxError)?;
                self.b.start_node(SK::SCALAR, 0, 0)?;
                self.push_inline_trivia_if_eol_or_comment()?;
                let t1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::NUMBER, 0, s, end, (lead.0, lead.1, t1))?;
                self.b.finish_node()?;
                Ok(())
            }
            b'A'..=b'Z' | b'a'..=b'z' | b'_' => {
                let s = self.pos;
                while self
                    .byte_at(self.pos)
                    .is_some_and(|ch| ch.is_ascii_alphanumeric() || ch == b'_')
                {
                    self.pos += 1;
                }
                let end = self.pos;
                self.b.start_node(SK::SCALAR, 0, 0)?;
                self.push_inline_trivia_if_eol_or_comment()?;
                let t1 = self.b.mark_trivia();
                push_src_tok(self.b, TK::SCALAR, 0, s, end, (lead.0, lead.1, t1))?;
                self.b.finish_node()?;
                Ok(())
            }
            _ => Err(EE::SyntaxError),
        }
    }
}

fn member_key_tok(tree: &CstTree, m: NodeId) -> Option<TokenId> {
    tree.children_of(m).first()?.as_token()
}

fn member_val_node(tree: &CstTree, m: NodeId) -> Option<NodeId> {
    tree.children_of(m).iter().find_map(|c| c.as_node())
}

struct TpProjector<'t> {
    tree: &'t CstTree,
    opts: ProtobufOptions,
    tb: TapeBuilder,
    facts: TreeFacts,
    prov: Vec<TapeProvenance>,
    emitted: usize,
}

impl<'t> TpProjector<'t> {
    #[inline]
    fn record_node(&mut self, cid: ChildId) -> Result<u32, EE> {
        let idx = self.emitted;
        self.emitted += 1;
        if self.opts.max_nodes != 0 && self.emitted > self.opts.max_nodes {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        self.prov.push(TapeProvenance::Direct(cid));
        u32::try_from(idx).map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))
    }

    fn record_node_comments(&mut self, nid: NodeId, tape_idx: u32) {
        if let Some(ft) = self.tree.first_token(nid)
            && self.tree.token(ft).is_some_and(|t| t.has_comment())
        {
            record_trivia_comments_to_facts(
                self.tree,
                &mut self.facts,
                self.tree.leading_trivia(ft),
                tape_idx,
            );
        }
        if let Some(lt) = self.tree.last_token(nid)
            && self.tree.token(lt).is_some_and(|t| t.has_comment())
        {
            record_trivia_comments_to_facts(
                self.tree,
                &mut self.facts,
                self.tree.trailing_trivia(lt),
                tape_idx,
            );
        }
    }

    fn project_object(&mut self, obj: NodeId, depth: usize) -> Result<(), EE> {
        use alloc::collections::btree_map::Entry;
        if depth > self.opts.max_depth && self.opts.max_depth != 0 {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        let mut order: Vec<&'t str> = Vec::new();
        let mut grouped: BTreeMap<&'t str, Vec<(NodeId, TokenId, NodeId)>> = BTreeMap::new();
        for ch in self.tree.children_of(obj) {
            if let Some(m) = ch.as_node()
                && self.tree.kind_of(m) == Some(SK::MEMBER)
            {
                let kt = member_key_tok(self.tree, m).ok_or(EE::SyntaxError)?;
                let vn = member_val_node(self.tree, m).ok_or(EE::SyntaxError)?;
                let k =
                    core::str::from_utf8(self.tree.token_bytes(kt)).map_err(|_| EE::SyntaxError)?;
                match grouped.entry(k) {
                    Entry::Vacant(e) => {
                        order.push(k);
                        e.insert(alloc::vec![(vn, kt, m)]);
                    }
                    Entry::Occupied(mut e) => e.get_mut().push((vn, kt, m)),
                }
            }
        }
        let obj_cid = ChildId::node(obj)?;
        let obj_ti = self.record_node(obj_cid)?;
        // Record opening-brace leading/trailing comments (`sub # pre-brace\n{ # inline-open`)
        // strictly on non-root `TK::PUNCT` (`{`/`<`) tokens so root and first-member comments
        // are never duplicated.
        if let Some(open_tok) = self
            .tree
            .children_of(obj)
            .first()
            .and_then(|c| c.as_token())
            && self.tree.is_tok_kind(open_tok, TK::PUNCT)
            && self.tree.token(open_tok).is_some_and(|t| t.has_comment())
        {
            record_trivia_comments_to_facts(
                self.tree,
                &mut self.facts,
                self.tree.leading_trivia(open_tok),
                obj_ti,
            );
            record_trivia_comments_to_facts(
                self.tree,
                &mut self.facts,
                self.tree.trailing_trivia(open_tok),
                obj_ti,
            );
        }
        self.tb.begin_object();
        for k in order {
            let vals = &grouped[k];
            let first_kt = vals[0].1;
            let k_ti = self.record_node(ChildId::token(first_kt)?)?;
            // Record leading comments for both the first and any repeated occurrences of `k`
            // plus any comments attached to `:`, `,`, or `;` punctuation tokens on each member.
            for &(_, kt, member) in vals {
                if self.tree.token(kt).is_some_and(|t| t.has_comment()) {
                    record_trivia_comments_to_facts(
                        self.tree,
                        &mut self.facts,
                        self.tree.leading_trivia(kt),
                        k_ti,
                    );
                }
                for mch in self.tree.children_of(member) {
                    if let Some(pt) = mch.as_token()
                        && self.tree.is_tok_kind(pt, TK::PUNCT)
                        && self.tree.token(pt).is_some_and(|t| t.has_comment())
                    {
                        record_trivia_comments_to_facts(
                            self.tree,
                            &mut self.facts,
                            self.tree.leading_trivia(pt),
                            k_ti,
                        );
                        record_trivia_comments_to_facts(
                            self.tree,
                            &mut self.facts,
                            self.tree.trailing_trivia(pt),
                            k_ti,
                        );
                    }
                }
            }
            self.tb.key(k);
            if vals.len() == 1 {
                self.project_val(vals[0].0, depth + 1)?;
            } else {
                let first_vn = vals[0].0;
                self.record_node(ChildId::node(first_vn)?)?;
                self.tb.begin_array();
                for &(vn, _, _) in vals {
                    self.project_val(vn, depth + 1)?;
                }
                self.tb.end_array();
            }
        }
        // Record footer comments before closing `}`/`>` (or EOF for root) and inline comments
        // trailing `}`/`>`.
        if let Some(last_tok) = self.tree.last_child_token(obj)
            && self.tree.token(last_tok).is_some_and(|t| t.has_comment())
        {
            if self.tree.is_tok_kind(last_tok, TK::EOF) {
                record_trivia_comments_to_facts(
                    self.tree,
                    &mut self.facts,
                    self.tree.leading_trivia(last_tok),
                    obj_ti,
                );
            } else if self.tree.is_tok_kind(last_tok, TK::PUNCT) {
                record_trivia_comments_to_facts(
                    self.tree,
                    &mut self.facts,
                    self.tree.leading_trivia(last_tok),
                    obj_ti,
                );
                record_trivia_comments_to_facts(
                    self.tree,
                    &mut self.facts,
                    self.tree.trailing_trivia(last_tok),
                    obj_ti,
                );
            }
        }
        self.tb.end_object();
        Ok(())
    }

    fn project_val(&mut self, vn: NodeId, depth: usize) -> Result<(), EE> {
        match self.tree.kind_of(vn) {
            Some(SK::OBJECT) => self.project_object(vn, depth),
            Some(SK::ARRAY) => {
                if depth > self.opts.max_depth && self.opts.max_depth != 0 {
                    return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                }
                let arr_ti = self.record_node(ChildId::node(vn)?)?;
                self.record_node_comments(vn, arr_ti);
                self.tb.begin_array();
                for ch in self.tree.children_of(vn) {
                    if let Some(it) = ch.as_node()
                        && self.tree.kind_of(it) == Some(SK::ITEM)
                        && let Some(iv) = it.first_child_node(self.tree)
                    {
                        self.project_val(iv, depth + 1)?;
                    }
                }
                self.tb.end_array();
                Ok(())
            }
            Some(SK::SCALAR) => {
                let ti = self.record_node(ChildId::node(vn)?)?;
                self.record_node_comments(vn, ti);
                let children = self.tree.children_of(vn);
                let first_tok = children
                    .iter()
                    .find_map(|c| c.as_token())
                    .ok_or(EE::SyntaxError)?;
                let tk_raw = self.tree.token(first_tok).ok_or(EE::SyntaxError)?.kind;
                if tk_raw == TK::STRING.0 {
                    let cap = MAX_SCALAR_LEN.min(self.opts.max_bytes);
                    let mut buf = Vec::new();
                    for ch in children {
                        if let Some(tid) = ch.as_token() {
                            let raw = self.tree.token_bytes(tid);
                            let q = *raw.first().ok_or(EE::SyntaxError)?;
                            decode_textproto_str_into_bounded(raw, q, cap, &mut buf)
                                .map_err(|_| EE::SyntaxError)?;
                        }
                    }
                    match core::str::from_utf8(&buf) {
                        Ok(s) => self.tb.str(s),
                        Err(_) => self.tb.bytes(&buf),
                    }
                } else {
                    let raw = core::str::from_utf8(self.tree.token_bytes(first_tok))
                        .map_err(|_| EE::SyntaxError)?;
                    if tk_raw == TK::NUMBER.0 {
                        let (neg, body) = if let Some(r) = raw.strip_prefix('-') {
                            (true, r.trim_start())
                        } else if let Some(r) = raw.strip_prefix('+') {
                            (false, r.trim_start())
                        } else {
                            (false, raw)
                        };
                        match parse_tp_number_str(body, neg).map_err(|_| EE::SyntaxError)? {
                            TpNum::Int(i) => self.tb.i64(i),
                            TpNum::Uint(u) => self.tb.u64(u),
                            TpNum::Float(f) => self.tb.f64(f),
                        }
                    } else {
                        match raw {
                            "true" | "True" | "t" => self.tb.bool(true),
                            "false" | "False" | "f" => self.tb.bool(false),
                            s if s.eq_ignore_ascii_case("inf")
                                || s.eq_ignore_ascii_case("infinity") =>
                            {
                                self.tb.f64(f64::INFINITY)
                            }
                            s if s.eq_ignore_ascii_case("nan") => self.tb.f64(f64::NAN),
                            _ => self.tb.str(raw),
                        }
                    }
                }
                Ok(())
            }
            _ => Err(EE::SyntaxError),
        }
    }
}

trait NodeValExt {
    fn first_child_node(self, tree: &CstTree) -> Option<NodeId>;
}
impl NodeValExt for NodeId {
    fn first_child_node(self, tree: &CstTree) -> Option<NodeId> {
        tree.children_of(self).iter().find_map(|c| c.as_node())
    }
}

fn item_slots(tree: &CstTree, c: NodeId) -> Vec<usize> {
    slot_idx_where(tree, c, |k| matches!(k, SK::MEMBER | SK::ITEM))
}

fn resolve_entry(tree: &CstTree, target: ChildId) -> Result<(NodeId, usize, NodeId), EE> {
    resolve_entry_by_kind(
        tree,
        target,
        |k| matches!(k, SK::MEMBER | SK::ITEM),
        |k| matches!(k, SK::SCALAR | SK::OBJECT | SK::ARRAY),
    )
}

fn resolve_slot(tree: &CstTree, c: NodeId, pos: Position) -> Result<usize, EE> {
    let slots = item_slots(tree, c);
    let end = if tree.last_child_token(c).is_some() {
        tree.children_of(c).len().saturating_sub(1)
    } else {
        tree.children_of(c).len()
    };
    resolve_child_slot(
        tree,
        c,
        &slots,
        slots.first().copied().unwrap_or(end),
        end,
        pos,
    )
}

fn is_comma_tok(tree: &CstTree, cid: ChildId) -> bool {
    cid.as_token()
        .is_some_and(|t| tree.is_tok_kind(t, TK::PUNCT) && tree.token_bytes(t) == b",")
}

fn has_item_comma(tree: &CstTree, item: NodeId) -> bool {
    tree.children_of(item)
        .last()
        .is_some_and(|&c| is_comma_tok(tree, c))
}

fn strip_item_comma(ed: &mut BatchEditor<'_>, item: NodeId) {
    if has_item_comma(ed.tree(), item) {
        let idx = ed.tree().children_of(item).len() - 1;
        ed.remove_child(item, idx);
    }
}

fn ensure_item_comma(ed: &mut BatchEditor<'_>, item: NodeId) -> Result<(), EE> {
    if has_item_comma(ed.tree(), item) {
        return Ok(());
    }
    let idx = ed.tree().children_of(item).len();
    let sp = vec![ed.sp()?];
    let comma = synth_tok(ed, TK::PUNCT, 0, b",", &[], &sp)?;
    ed.splice_children(item, idx..idx, vec![comma]);
    Ok(())
}

fn normalize_array_commas(ed: &mut BatchEditor<'_>, items: &[NodeId]) -> Result<(), EE> {
    for (i, &it) in items.iter().enumerate() {
        if i == 0
            && let Some((fo, ft)) = ed.tree().first_token_with_owner(it)
        {
            let lead = ed.tree().leading_trivia(ft);
            if lead.iter().all(|p| p.kind().is_horizontal_ws()) && !lead.is_empty() {
                ed.set_lead(fo, ft, Vec::new());
            }
        }
        if i + 1 < items.len() {
            ensure_item_comma(ed, it)?;
        } else {
            strip_item_comma(ed, it);
        }
    }
    Ok(())
}

fn format_tp_scalar(val: &ValueSpec, old_flags: u8) -> Result<(TK, u8, Vec<u8>), EE> {
    let mut b = Vec::new();
    match val {
        ValueSpec::Bool(v) => Ok((
            TK::SCALAR,
            0,
            if *v {
                b"true".to_vec()
            } else {
                b"false".to_vec()
            },
        )),
        ValueSpec::Int(v) => {
            crate::model::write::write_i64_bytes(*v, &mut b);
            Ok((TK::NUMBER, 0, b))
        }
        ValueSpec::Float(f) => {
            fmt_tp_f64(*f, &mut b);
            Ok((TK::NUMBER, 0, b))
        }
        ValueSpec::String(s) => {
            let q = if (old_flags & TF::SINGLE_QUOTED) != 0 {
                b'\''
            } else {
                b'"'
            };
            let fl = if q == b'\'' {
                TF::SINGLE_QUOTED
            } else {
                TF::DOUBLE_QUOTED
            };
            write_quoted_escaped_str(s.as_bytes(), q, false, &mut b);
            Ok((TK::STRING, fl, b))
        }
        ValueSpec::Raw(raw) => {
            if raw.contains(['\n', '\r']) {
                return Err(EE::SyntaxError);
            }
            let probe = alloc::format!("k: {raw}\n");
            let t = parse_textproto_cst(SourceBuf::from_utf8(probe.into_bytes())?)?;
            let root = root_value_node(&t).ok_or(EE::SyntaxError)?;
            // Must contain exactly 1 member + EOF (rejects injected members/fields).
            let members: Vec<NodeId> = t
                .children_of(root)
                .iter()
                .filter_map(|c| c.as_node().filter(|&n| t.kind_of(n) == Some(SK::MEMBER)))
                .collect();
            if members.len() != 1 {
                return Err(EE::SyntaxError);
            }
            let m = members[0];
            let vn = member_val_node(&t, m).ok_or(EE::SyntaxError)?;
            // Must be a single scalar value node with exactly one token and no comments.
            if t.kind_of(vn) != Some(SK::SCALAR) || t.children_of(vn).len() != 1 {
                return Err(EE::SyntaxError);
            }
            let tok = t.children_of(vn)[0].as_token().ok_or(EE::SyntaxError)?;
            let ti = t.token(tok).ok_or(EE::SyntaxError)?;
            if ti.has_comment() {
                return Err(EE::SyntaxError);
            }
            // Reject trailing comments on key/colon/EOF as well.
            if let Some(kt) = member_key_tok(&t, m)
                && t.token(kt).is_some_and(|x| x.has_comment())
            {
                return Err(EE::SyntaxError);
            }
            if let Some(eof) = t.last_child_token(root)
                && t.token(eof).is_some_and(|x| x.has_comment())
            {
                return Err(EE::SyntaxError);
            }
            if t.token_bytes(tok) != raw.trim().as_bytes() {
                return Err(EE::SyntaxError);
            }
            Ok((TK(ti.kind), ti.flags, t.token_bytes(tok).to_vec()))
        }
        _ => Err(EE::UnspellableValue),
    }
}

fn build_val_node(
    ed: &mut BatchEditor<'_>,
    val: &ValueSpec,
    indent: &[u8],
    nl: &[u8],
) -> Result<ChildId, EE> {
    match val {
        ValueSpec::Object(entries) => {
            let mut ch = Vec::new();
            let mut open_tr = Vec::new();
            if !entries.is_empty() {
                open_tr.push(ed.nl(nl)?);
            }
            ch.push(synth_tok(ed, TK::PUNCT, 0, b"{", &[], &open_tr)?);
            let mut inner_ind = indent.to_vec();
            inner_ind.extend_from_slice(b"  ");
            for (k, v) in entries {
                ch.push(build_member(ed, k, v, &inner_ind, nl)?);
            }
            let close_lead = if entries.is_empty() || indent.is_empty() {
                Vec::new()
            } else {
                vec![ed.make_synth_trivia(TriviaKind::Space, indent)?]
            };
            ch.push(synth_tok(ed, TK::PUNCT, 0, b"}", &close_lead, &[])?);
            Ok(ChildId::node(ed.alloc_synth_node(
                SK::OBJECT,
                NF::FLOW,
                0,
                &ch,
            )?)?)
        }
        ValueSpec::Array(items) => {
            let mut ch = Vec::new();
            ch.push(synth_tok(ed, TK::PUNCT, 0, b"[", &[], &[])?);
            for (i, it) in items.iter().enumerate() {
                let vn = build_val_node(ed, it, indent, nl)?;
                let mut ich = vec![vn];
                if i + 1 < items.len() {
                    let sp = vec![ed.sp()?];
                    ich.push(synth_tok(ed, TK::PUNCT, 0, b",", &[], &sp)?);
                }
                ch.push(ChildId::node(ed.alloc_synth_node(SK::ITEM, 0, 0, &ich)?)?);
            }
            ch.push(synth_tok(ed, TK::PUNCT, 0, b"]", &[], &[])?);
            Ok(ChildId::node(ed.alloc_synth_node(
                SK::ARRAY,
                NF::FLOW,
                0,
                &ch,
            )?)?)
        }
        _ => {
            let (tk, fl, bytes) = format_tp_scalar(val, 0)?;
            let tok = synth_tok(ed, tk, fl, &bytes, &[], &[])?;
            Ok(ChildId::node(ed.alloc_synth_node(
                SK::SCALAR,
                0,
                0,
                &[tok],
            )?)?)
        }
    }
}

fn build_member(
    ed: &mut BatchEditor<'_>,
    key: &str,
    val: &ValueSpec,
    indent: &[u8],
    nl: &[u8],
) -> Result<ChildId, EE> {
    if !is_valid_tp_field_name(key) {
        return Err(EE::BadName);
    }
    let lead = if indent.is_empty() {
        Vec::new()
    } else {
        vec![ed.make_synth_trivia(TriviaKind::Space, indent)?]
    };
    let kt = synth_tok(ed, TK::IDENT, 0, key.as_bytes(), &lead, &[])?;
    let sep_tr = vec![ed.sp()?];
    let col = synth_tok(ed, TK::PUNCT, 0, b":", &[], &sep_tr)?;
    let vc = build_val_node(ed, val, indent, nl)?;
    if let Some(vn) = vc.as_node()
        && let Some((owner, lt)) = ed.tree().last_token_with_owner(vn)
    {
        let mut tr = ed.tree().trailing_trivia(lt).to_vec();
        if !has_nl(&tr) {
            tr.push(ed.nl(nl)?);
            ed.set_trail(owner, lt, tr);
        }
    }
    Ok(ChildId::node(ed.alloc_synth_node(
        SK::MEMBER,
        0,
        0,
        &[kt, col, vc],
    )?)?)
}

fn ensure_tok_nl(
    ed: &mut BatchEditor<'_>,
    owner: NodeId,
    lt: TokenId,
    nl: &[u8],
) -> Result<(), EE> {
    let mut tr = ed.tree().trailing_trivia(lt).to_vec();
    if !has_nl(&tr) {
        tr.push(ed.nl(nl)?);
        ed.set_trail(owner, lt, tr);
    }
    Ok(())
}

impl_kv_cst_adapter!(TextprotoCstAdapter, move_node);

impl CstEditDriver for TextprotoCstAdapter {
    fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> {
        parse_textproto_cst_with_options(src, self.options)
    }

    fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> {
        validate_with_options(bytes, self.options)
    }

    fn project_tape<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
        project_textproto_tape_with_options(tree, self.options)
    }

    fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> {
        root_value_node(tree)
    }

    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EE> {
        match step {
            EditStep::Key(k) => {
                if tree.kind_of(cur) != Some(SK::OBJECT) {
                    return Err(EE::InvalidTarget);
                }
                let mut matches = Vec::new();
                for ch in tree.children_of(cur) {
                    if let Some(m) = ch.as_node()
                        && tree.kind_of(m) == Some(SK::MEMBER)
                        && let Some(kt) = member_key_tok(tree, m)
                        && tree.token_bytes(kt) == k.as_bytes()
                    {
                        matches.push(m);
                    }
                }
                match matches.as_slice() {
                    [] => Err(EE::NotFound),
                    [only] => member_val_node(tree, *only).ok_or(EE::InvalidTarget),
                    // Repeated field: return the first MEMBER node so a following `Index(i)`
                    // step selects the `i`-th occurrence cleanly.
                    [first, ..] => Ok(*first),
                }
            }
            EditStep::Index(i) => {
                if tree.kind_of(cur) == Some(SK::MEMBER) {
                    let obj = tree.parent_of(cur);
                    let kt = member_key_tok(tree, cur).ok_or(EE::InvalidTarget)?;
                    let key_bytes = tree.token_bytes(kt);
                    let mut seen = 0usize;
                    for ch in tree.children_of(obj) {
                        if let Some(m) = ch.as_node()
                            && tree.kind_of(m) == Some(SK::MEMBER)
                            && let Some(mkt) = member_key_tok(tree, m)
                            && tree.token_bytes(mkt) == key_bytes
                        {
                            if seen == i {
                                return member_val_node(tree, m).ok_or(EE::InvalidTarget);
                            }
                            seen += 1;
                        }
                    }
                    return Err(EE::NotFound);
                }
                if tree.kind_of(cur) != Some(SK::ARRAY) {
                    return Err(EE::InvalidTarget);
                }
                let mut seen = 0usize;
                for ch in tree.children_of(cur) {
                    if let Some(it) = ch.as_node()
                        && tree.kind_of(it) == Some(SK::ITEM)
                    {
                        if seen == i {
                            return it.first_child_node(tree).ok_or(EE::InvalidTarget);
                        }
                        seen += 1;
                    }
                }
                Err(EE::NotFound)
            }
            _ => Err(EE::InvalidTarget),
        }
    }

    fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EE> {
        let vn = match target.as_node() {
            Some(n) if tree.kind_of(n) == Some(SK::MEMBER) => {
                member_val_node(tree, n).ok_or(EE::InvalidTarget)?
            }
            Some(n) if matches!(tree.kind_of(n), Some(SK::SCALAR | SK::OBJECT | SK::ARRAY)) => n,
            _ => return Err(EE::InvalidTarget),
        };
        let parent = tree.parent_of(vn);
        if parent.is_none() {
            return Err(EE::InvalidTarget);
        }
        let slot = tree
            .children_of(parent)
            .iter()
            .position(|&c| c.as_node() == Some(vn))
            .ok_or(EE::InvalidTarget)?;
        // Check if parent is a colon-less `sub { ... }` member being replaced by a non-object value.
        let needs_colon = tree.kind_of(parent) == Some(SK::MEMBER)
            && !matches!(value, ValueSpec::Object(_))
            && !tree.children_of(parent)[..slot].iter().any(|c| {
                c.as_token()
                    .is_some_and(|t| tree.is_tok_kind(t, TK::PUNCT) && tree.token_bytes(t) == b":")
            });
        let old_flags = tree
            .first_token(vn)
            .and_then(|t| tree.token(t))
            .map_or(0, |t| t.flags);
        let old_lead = tree
            .first_token(vn)
            .map(|t| tree.leading_trivia(t).to_vec())
            .unwrap_or_default();
        let old_trail = tree
            .last_token(vn)
            .map(|t| tree.trailing_trivia(t).to_vec())
            .unwrap_or_default();
        let indent = leading_indent_bytes(tree, parent);
        let nl = detect_newline_with_ancestors(tree, parent);
        BatchEditor::run(tree, |ed| {
            let new_val = if value.is_scalar() && !matches!(value, ValueSpec::Null) {
                let (tk, fl, bytes) = format_tp_scalar(&value, old_flags)?;
                let nt = synth_tok(ed, tk, fl, &bytes, &[], &old_trail)?;
                ChildId::node(ed.alloc_synth_node(SK::SCALAR, 0, 0, &[nt])?)?
            } else {
                let nn_cid = build_val_node(ed, &value, &indent, nl)?;
                if let Some(nn) = nn_cid.as_node()
                    && !old_trail.is_empty()
                    && let Some((lo, lt)) = ed.tree().last_token_with_owner(nn)
                {
                    let mut tr = ed.tree().trailing_trivia(lt).to_vec();
                    tr.extend_from_slice(&old_trail);
                    ed.set_trail(lo, lt, tr);
                }
                nn_cid
            };
            if needs_colon {
                // Insert `:` before the new scalar/array value, preserving comments in `old_lead`
                // while normalizing plain horizontal spacing between key and `{` to `: `.
                let colon_lead = if old_lead
                    .iter()
                    .any(|t| matches!(t.kind(), TriviaKind::LineComment | TriviaKind::BlockComment))
                {
                    old_lead.as_slice()
                } else {
                    &[]
                };
                let sp = vec![ed.sp()?];
                let colon = synth_tok(ed, TK::PUNCT, 0, b":", colon_lead, &sp)?;
                ed.splice_children(parent, slot..slot + 1, vec![colon, new_val]);
            } else {
                if !old_lead.is_empty()
                    && let Some(nn) = new_val.as_node()
                    && let Some((fo, ft)) = ed.tree().first_token_with_owner(nn)
                {
                    let mut l = old_lead.clone();
                    l.extend_from_slice(ed.tree().leading_trivia(ft));
                    ed.set_lead(fo, ft, l);
                }
                ed.replace_subtree(parent, slot, new_val);
            }
            Ok(())
        })
    }

    fn insert(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EE> {
        let c = container.as_node().ok_or(EE::InvalidTarget)?;
        let kind = tree.kind_of(c).ok_or(EE::InvalidTarget)?;
        let nl = detect_newline_with_ancestors(tree, c);
        let is_root = tree.parent_of(c) == tree.root();
        let indent = if is_root {
            Vec::new()
        } else {
            let mut ind = leading_indent_bytes(tree, c);
            ind.extend_from_slice(b"  ");
            ind
        };
        let slot = resolve_slot(tree, c, pos)?;
        let mut created = NodeId::NONE;
        BatchEditor::run(tree, |ed| {
            let new_child = match (kind, spec) {
                (SK::OBJECT, InsertSpec::Member { key, value }) => {
                    build_member(ed, &key, &value, &indent, nl)?
                }
                (SK::ARRAY, InsertSpec::Item(value)) => {
                    let vn = build_val_node(ed, &value, &indent, nl)?;
                    ChildId::node(ed.alloc_synth_node(SK::ITEM, 0, 0, &[vn])?)?
                }
                _ => return Err(EE::InvalidTarget),
            };
            if kind == SK::OBJECT && slot > 0 {
                let prev = ed.tree().children_of(c).get(slot - 1).copied();
                if let Some(p) = prev {
                    let last = p
                        .as_token()
                        .map(|t| (c, t))
                        .or_else(|| p.as_node().and_then(|n| ed.tree().last_token_with_owner(n)));
                    if let Some((o, lt)) = last {
                        ensure_tok_nl(ed, o, lt, nl)?;
                    }
                }
            }
            created = new_child.as_node().ok_or(EE::InvalidTarget)?;
            if kind == SK::ARRAY {
                let mut items: Vec<NodeId> = item_slots(ed.tree(), c)
                    .into_iter()
                    .filter_map(|si| ed.tree().child_node(c, si))
                    .collect();
                let ins_idx = item_slots(ed.tree(), c)
                    .iter()
                    .position(|&si| si >= slot)
                    .unwrap_or(items.len());
                items.insert(ins_idx, created);
                ed.splice_children(c, slot..slot, vec![new_child]);
                normalize_array_commas(ed, &items)?;
            } else {
                ed.splice_children(c, slot..slot, vec![new_child]);
            }
            Ok(())
        })?;
        Ok(created)
    }

    fn delete(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EE> {
        let (c, slot, entry) = resolve_entry(tree, target)?;
        let deleted_first_token = tree.first_token(entry);
        let hoisted = compute_hoisted_comment(tree, c, slot, entry, policy);
        let pfx = capture_file_prefix(tree, false);
        let is_arr = tree.kind_of(c) == Some(SK::ARRAY);
        let remaining_items: Vec<NodeId> = if is_arr {
            item_slots(tree, c)
                .into_iter()
                .filter(|&si| si != slot)
                .filter_map(|si| tree.child_node(c, si))
                .collect()
        } else {
            Vec::new()
        };
        BatchEditor::run(tree, |ed| {
            apply_hoisted_comment(ed, hoisted.as_ref());
            ed.splice_children(c, slot..slot + 1, Vec::new());
            if is_arr {
                normalize_array_commas(ed, &remaining_items)?;
            }
            Ok(())
        })?;
        transfer_file_prefix(tree, pfx, false, b"\n")?;
        Ok(DeleteOutcome {
            deleted_first_token,
            hoisted,
        })
    }

    fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> {
        if !is_valid_tp_field_name(new_key) {
            return Err(EE::BadName);
        }
        let (_, _, entry) = resolve_entry(tree, target)?;
        if tree.kind_of(entry) != Some(SK::MEMBER) {
            return Err(EE::InvalidTarget);
        }
        let kt = member_key_tok(tree, entry).ok_or(EE::InvalidTarget)?;
        let lead = tree.leading_trivia(kt).to_vec();
        let trail = tree.trailing_trivia(kt).to_vec();
        BatchEditor::run(tree, |ed| {
            let nt = synth_tok(ed, TK::IDENT, 0, new_key.as_bytes(), &lead, &trail)?;
            ed.replace_subtree(entry, 0, nt);
            Ok(())
        })
    }

    fn reorder(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        new_order: &[usize],
    ) -> Result<(), EE> {
        let c = container.as_node().ok_or(EE::InvalidTarget)?;
        let slots = item_slots(tree, c);
        let ordered = reorder_slot_nodes(tree, c, &slots, new_order)?;
        let kind = tree.kind_of(c);
        let nl = detect_newline_with_ancestors(tree, c);
        BatchEditor::run(tree, |ed| {
            if kind == Some(SK::OBJECT) {
                for &n in &ordered[..ordered.len().saturating_sub(1)] {
                    if let Some((o, lt)) = ed.tree().last_token_with_owner(n) {
                        ensure_tok_nl(ed, o, lt, nl)?;
                    }
                }
            } else if kind == Some(SK::ARRAY) {
                normalize_array_commas(ed, &ordered)?;
            }
            splice_reordered_slots(ed, c, &slots, &ordered)
        })
    }

    fn move_node(
        &self,
        tree: &mut CstTree,
        src: ChildId,
        dst_container: ChildId,
        pos: Position,
        policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EE> {
        let (sc, ss, entry) = resolve_entry(tree, src)?;
        let dc = dst_container.as_node().ok_or(EE::InvalidTarget)?;
        // Reject cycles (moving into self or a descendant) and mismatched container/item kinds.
        if entry == dc || tree.is_ancestor_of(entry, dc) {
            return Err(EE::InvalidTarget);
        }
        let ek = tree.kind_of(entry);
        let dk = tree.kind_of(dc);
        let kind_ok = (ek == Some(SK::MEMBER) && dk == Some(SK::OBJECT))
            || (ek == Some(SK::ITEM) && dk == Some(SK::ARRAY));
        if !kind_ok {
            return Err(EE::InvalidTarget);
        }
        let deleted_first_token = tree.first_token(entry);
        let hoisted = compute_hoisted_comment(tree, sc, ss, entry, policy);
        let dst_slot = resolve_slot(tree, dc, pos)?;
        let nl = detect_newline_with_ancestors(tree, dc);
        let eff_slot = if sc == dc && ss < dst_slot {
            dst_slot - 1
        } else {
            dst_slot
        };
        // Compute exact post-splice children locally because `BatchEditor` defers mutations
        // until commit; reading `ed.tree()` after `splice_children` returns pre-splice state.
        let ec = ChildId::node(entry)?;
        let mut src_children_after: Vec<ChildId> = tree.children_of(sc).to_vec();
        src_children_after.remove(ss);
        let mut dst_children_after: Vec<ChildId> = if sc == dc {
            src_children_after.clone()
        } else {
            tree.children_of(dc).to_vec()
        };
        dst_children_after.insert(eff_slot, ec);
        let prev_obj_child = if dk == Some(SK::OBJECT) && eff_slot > 0 {
            dst_children_after.get(eff_slot - 1).copied()
        } else {
            None
        };
        let src_items_after: Vec<NodeId> = if tree.kind_of(sc) == Some(SK::ARRAY) && sc != dc {
            src_children_after
                .iter()
                .filter_map(|c| c.as_node())
                .filter(|&n| tree.kind_of(n) == Some(SK::ITEM))
                .collect()
        } else {
            Vec::new()
        };
        let dst_items_after: Vec<NodeId> = if dk == Some(SK::ARRAY) {
            dst_children_after
                .iter()
                .filter_map(|c| c.as_node())
                .filter(|&n| tree.kind_of(n) == Some(SK::ITEM))
                .collect()
        } else {
            Vec::new()
        };
        BatchEditor::run(tree, |ed| {
            apply_hoisted_comment(ed, hoisted.as_ref());
            ed.splice_children(sc, ss..ss + 1, Vec::new());
            if let Some(prev) = prev_obj_child {
                let last = prev.as_token().map(|t| (dc, t)).or_else(|| {
                    prev.as_node()
                        .and_then(|n| ed.tree().last_token_with_owner(n))
                });
                if let Some((o, lt)) = last {
                    ensure_tok_nl(ed, o, lt, nl)?;
                }
            }
            ed.splice_children(dc, eff_slot..eff_slot, vec![ec]);
            if dk == Some(SK::OBJECT)
                && let Some((o, lt)) = ed.tree().last_token_with_owner(entry)
            {
                ensure_tok_nl(ed, o, lt, nl)?;
            }
            if !src_items_after.is_empty() {
                normalize_array_commas(ed, &src_items_after)?;
            }
            if !dst_items_after.is_empty() {
                normalize_array_commas(ed, &dst_items_after)?;
            }
            Ok(())
        })?;
        Ok(DeleteOutcome {
            deleted_first_token,
            hoisted,
        })
    }

    fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FactEdit) -> Result<(), EE> {
        let (sel, body) = match fact {
            FactEdit::HeadComment(s) => (FactSelector::HeadComment, s),
            FactEdit::InlineComment(s) => (FactSelector::InlineComment, s),
            FactEdit::FooterComment(s) => (FactSelector::FooterComment, s),
            _ => return Err(EE::UnspellableValue),
        };
        mutate_tp_comment(tree, target, sel, Some(&body))
    }

    fn delete_fact(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        selector: FactSelector,
    ) -> Result<(), EE> {
        mutate_tp_comment(tree, target, selector, None)
    }
}

fn mutate_tp_comment(
    tree: &mut CstTree,
    target: ChildId,
    sel: FactSelector,
    body: Option<&str>,
) -> Result<(), EE> {
    let inline = if sel == FactSelector::InlineComment {
        let entry = unwrap_kv_comment_entry(tree, target)?;
        Some(tree.last_token_with_owner(entry).ok_or(EE::InvalidTarget)?)
    } else {
        None
    };
    mutate_kv_comment(
        tree,
        target,
        sel,
        body,
        CommentStyle::HASH_LINE,
        inline,
        |ed, nl, _| {
            let _ = (ed, nl);
            Ok(())
        },
    )
}
