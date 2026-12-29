//! Lossless HTML5 [`CstEditDriver`] adapter providing read-only span-indexed CST projection,
//! byte-span queries, and `TapeProvenance` alignment over [`crate::formats::html::edit::HtmlEditor`].
//!
//! Mutating edits for [`FormatId::Html`] are executed directly through `ops::edit::EditSession`,
//! which preserves 100% of untouched bytes verbatim (including implicit/unclosed tags and foreign
//! namespaces) via `HtmlEditor`.

#![forbid(unsafe_code)]

use alloc::vec;
use alloc::vec::Vec;

use super::edit::{HtmlEditError, HtmlEditor, HtmlNodeId};
use super::{HtmlError, parse_html};
use crate::model::NodeKind as NK;
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, Position,
    ValueSpec, patch_caps,
};
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::helpers::push_src_tok;
use crate::model::cst::layout::EditError;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstBuilder, CstTree, NodeId};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::cst::{CstLimitError, FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

/// HTML5 CST adapter exposed through `formats::dispatch::cst_driver`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct HtmlCstAdapter;

const HTML_DRIVER: HtmlCstAdapter = HtmlCstAdapter;

#[inline]
pub(crate) fn html_driver() -> &'static dyn CstEditDriver {
    &HTML_DRIVER
}

fn map_html_err(err: HtmlError) -> EditError {
    match err {
        HtmlError::DepthExceeded => EditError::Limit(CstLimitError::DepthExceeded),
        HtmlError::NodeLimitExceeded | HtmlError::OutOfMemory => {
            EditError::Limit(CstLimitError::NodeLimitExceeded)
        }
        HtmlError::InvalidOption(_) => EditError::InvalidTarget,
        HtmlError::Write(_) => EditError::UnspellableValue,
    }
}

/// Shared mapping from [`HtmlEditError`] to format-neutral [`EditError`].
pub(crate) fn map_html_edit_err(err: HtmlEditError) -> EditError {
    match err {
        HtmlEditError::InvalidUtf8 => EditError::Limit(CstLimitError::InvalidUtf8),
        HtmlEditError::NodeNotFound | HtmlEditError::AttributeNotFound => EditError::NotFound,
        HtmlEditError::InvalidTagName | HtmlEditError::InvalidAttributeName => EditError::BadName,
        HtmlEditError::VoidElement | HtmlEditError::InvalidTarget => EditError::InvalidTarget,
        HtmlEditError::UnsafeRawText => EditError::UnspellableValue,
        HtmlEditError::DepthExceeded => EditError::Limit(CstLimitError::DepthExceeded),
        HtmlEditError::NodeLimitExceeded | HtmlEditError::OutOfMemory => {
            EditError::Limit(CstLimitError::NodeLimitExceeded)
        }
        HtmlEditError::VerificationFailed => EditError::InvalidResult,
    }
}

/// Builds a span-preserving [`CstTree`] mirroring [`HtmlEditor`]'s element spans.
pub(crate) fn build_html_cst(src: SourceBuf) -> Result<CstTree, EditError> {
    let editor = HtmlEditor::from_utf8_vec(src.as_bytes().to_vec()).map_err(map_html_edit_err)?;
    build_html_cst_from_editor(&editor, src)
}

/// Builds a span-preserving [`CstTree`] directly from an already-parsed [`HtmlEditor`]
/// (zero double-parse).
pub(crate) fn build_html_cst_from_editor(
    editor: &HtmlEditor,
    src: SourceBuf,
) -> Result<CstTree, EditError> {
    let n = src.len();
    let mut b = CstBuilder::new(FormatId::Html, src);
    let _ = b.start_node(SK::ROOT, 0, 0)?;
    let _ = b.start_node(SK::XML_DOCUMENT, 0, HtmlNodeId::DOCUMENT.0)?;

    enum Frame {
        Enter(HtmlNodeId),
        Exit(usize),
    }

    let mut cur = 0usize;
    let mut stack: Vec<Frame> = editor
        .children(HtmlNodeId::DOCUMENT)
        .into_iter()
        .rev()
        .map(Frame::Enter)
        .collect();

    while let Some(frame) = stack.pop() {
        match frame {
            Frame::Exit(end) => {
                if end > cur && end <= n {
                    push_src_tok(&mut b, TK::SCALAR, 0, cur, end, (0, 0, 0))?;
                    cur = end;
                }
                b.finish_node()?;
            }
            Frame::Enter(id) => {
                let Some(sp) = editor.element_span(id) else {
                    continue;
                };
                if sp.outer.start < cur || sp.outer.end > n {
                    continue;
                }
                if sp.outer.start > cur {
                    push_src_tok(&mut b, TK::SCALAR, 0, cur, sp.outer.start, (0, 0, 0))?;
                    cur = sp.outer.start;
                }
                let _ = b.start_node(SK::XML_ELEMENT, 0, id.0)?;
                if sp.tag_name.start > cur && sp.tag_name.start <= n {
                    push_src_tok(&mut b, TK::PUNCT, 0, cur, sp.tag_name.start, (0, 0, 0))?;
                    cur = sp.tag_name.start;
                }
                if sp.tag_name.end > cur && sp.tag_name.end <= n {
                    push_src_tok(&mut b, TK::IDENT, 0, cur, sp.tag_name.end, (0, 0, 0))?;
                    cur = sp.tag_name.end;
                }
                if sp.start_tag.end > cur && sp.start_tag.end <= n {
                    push_src_tok(&mut b, TK::PUNCT, 0, cur, sp.start_tag.end, (0, 0, 0))?;
                    cur = sp.start_tag.end;
                }
                stack.push(Frame::Exit(sp.outer.end));
                for cid in editor.children(id).into_iter().rev() {
                    stack.push(Frame::Enter(cid));
                }
            }
        }
    }
    if cur < n {
        push_src_tok(&mut b, TK::SCALAR, 0, cur, n, (0, 0, 0))?;
    }
    b.finish_node()?;
    push_src_tok(&mut b, TK::EOF, 0, n, n, (0, 0, 0))?;
    b.finish_node()?;
    b.finish().map_err(EditError::from)
}

#[inline]
fn is_implicit_html_wrapper(tag: &[u8]) -> bool {
    tag.eq_ignore_ascii_case(b"html")
        || tag.eq_ignore_ascii_case(b"head")
        || tag.eq_ignore_ascii_case(b"body")
        || tag.eq_ignore_ascii_case(b"tbody")
}

/// Builds a preorder [`TapeProvenance`] vector aligning `tape` nodes with `tree` element nodes
/// by tag name, skipping implicit HTML5 wrapper elements synthesized by `parse_html` (`html`,
/// `head`, `body`, `tbody`) that are absent from the raw source CST.
pub(crate) fn build_html_tape_provenance(
    tape: &TreeTape<'_>,
    tree: &CstTree,
) -> Vec<TapeProvenance> {
    let nodes = tape.nodes();
    let doc_id = tree
        .children_of(tree.root())
        .iter()
        .find_map(|c| {
            c.as_node()
                .filter(|&n| tree.kind_of(n) == Some(SK::XML_DOCUMENT))
        })
        .unwrap_or_else(|| tree.root());
    let root_cid = ChildId::node(tree.root()).unwrap_or_else(|_| unreachable!());

    // Preorder list of (NodeId, tag_bytes) skipping only synthetic Document wrappers.
    let mut cst_elems: Vec<(NodeId, &[u8])> = Vec::new();
    let mut stack = vec![doc_id];
    while let Some(nid) = stack.pop() {
        if tree.kind_of(nid) == Some(SK::XML_ELEMENT) {
            cst_elems.push((nid, elem_tag_bytes(tree, nid).unwrap_or(b"")));
        }
        for c in tree.children_of(nid).iter().rev() {
            if let Some(cn) = c.as_node() {
                stack.push(cn);
            }
        }
    }

    let mut elem_cursor = 0usize;
    let mut prov = Vec::with_capacity(nodes.len());
    let mut open_stack: Vec<(usize, NodeId)> = vec![(nodes.len(), doc_id)];
    let mut i = 0usize;
    while i < nodes.len() {
        while open_stack.len() > 1 && open_stack.last().is_some_and(|&(end, _)| i >= end) {
            open_stack.pop();
        }
        let parent_elem = open_stack.last().map_or(doc_id, |&(_, nid)| nid);
        let node = nodes[i];
        let mapped = match node.kind() {
            Some(NK::Document) => {
                open_stack.clear();
                open_stack.push((i.saturating_add(node.n().max(1) as usize), doc_id));
                doc_id
            }
            Some(NK::Element) => {
                let tag = nodes
                    .get(i + 1)
                    .and_then(|&tn| tape.raw_bytes(tn))
                    .unwrap_or(b"");
                let mut found = None;
                if let Some(&(nid, ctag)) = cst_elems.get(elem_cursor)
                    && ctag.eq_ignore_ascii_case(tag)
                {
                    found = Some(nid);
                    elem_cursor += 1;
                } else if !is_implicit_html_wrapper(tag) {
                    // Only look ahead among direct siblings inside the same parent (stopping if we
                    // cross outside `parent_elem` so foster-parented nodes never skip an ancestor).
                    let limit = cst_elems.len().min(elem_cursor + 8);
                    for (pos, &(nid, ctag)) in cst_elems[elem_cursor..limit].iter().enumerate() {
                        if tree.parent_of(nid) == parent_elem && ctag.eq_ignore_ascii_case(tag) {
                            found = Some(nid);
                            elem_cursor += pos + 1;
                            break;
                        }
                    }
                }
                let target = found.unwrap_or(parent_elem);
                open_stack.push((i.saturating_add(node.n().max(1) as usize), target));
                target
            }
            _ => parent_elem,
        };
        let entry = TapeProvenance::Direct(ChildId::node(mapped).unwrap_or(root_cid));
        prov.push(entry);
        i += 1;
    }
    prov
}

fn elem_tag_bytes(tree: &CstTree, nid: NodeId) -> Option<&[u8]> {
    for &c in tree.children_of(nid) {
        if let Some(tid) = c.as_token()
            && tree.is_tok_kind(tid, TK::IDENT)
        {
            return Some(tree.token_bytes(tid));
        }
    }
    None
}

fn child_elems(tree: &CstTree, nid: NodeId) -> Vec<NodeId> {
    tree.children_of(nid)
        .iter()
        .filter_map(|c| {
            c.as_node()
                .filter(|&n| tree.kind_of(n) == Some(SK::XML_ELEMENT))
        })
        .collect()
}

impl CstEditDriver for HtmlCstAdapter {
    fn parse(&self, src: SourceBuf) -> Result<CstTree, EditError> {
        build_html_cst(src)
    }

    fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EditError> {
        parse_html(bytes).map(|_| ()).map_err(map_html_err)
    }

    fn project_tape<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        let (tape, facts) = parse_html(tree.source().as_bytes()).map_err(map_html_err)?;
        let prov = build_html_tape_provenance(&tape, tree);
        Ok((tape, facts, prov))
    }

    fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> {
        tree.children_of(tree.root())
            .iter()
            .find_map(|c| {
                c.as_node()
                    .filter(|&n| tree.kind_of(n) == Some(SK::XML_DOCUMENT))
            })
            .or_else(|| Some(tree.root()))
    }

    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EditError> {
        match step {
            EditStep::Key(tag) | EditStep::ExpandedName { local: tag, .. } => {
                if tag.starts_with('@') || tag == "#text" {
                    return Ok(cur);
                }
                for nid in child_elems(tree, cur) {
                    if let Some(raw) = elem_tag_bytes(tree, nid)
                        && raw.eq_ignore_ascii_case(tag.as_bytes())
                    {
                        return Ok(nid);
                    }
                }
                Err(EditError::NotFound)
            }
            EditStep::Attr(_) => Ok(cur),
            EditStep::Index(i) => child_elems(tree, cur)
                .get(i)
                .copied()
                .ok_or(EditError::NotFound),
        }
    }

    fn set(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _value: ValueSpec,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    fn insert(
        &self,
        _tree: &mut CstTree,
        _container: ChildId,
        _pos: Position,
        _spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        Err(EditError::InvalidTarget)
    }

    fn delete(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EditError> {
        Err(EditError::InvalidTarget)
    }

    fn rename(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _new_key: &str,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    fn reorder(
        &self,
        _tree: &mut CstTree,
        _container: ChildId,
        _new_order: &[usize],
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    fn set_fact(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _fact: FactEdit,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    fn delete_fact(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _selector: FactSelector,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    fn flow_to_block(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _indent: usize,
        _tab: bool,
    ) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }

    fn block_to_flow(&self, _tree: &mut CstTree, _target: ChildId) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }

    fn patch_caps(&self) -> u8 {
        patch_caps::SPECIAL_SEG | patch_caps::MULTI_STEP
    }

    fn is_virtual_leaf_seg(&self, seg: &str) -> bool {
        seg.starts_with('@') || seg == "#text"
    }

    fn is_mutable_map_container(&self, tree: &CstTree, nid: NodeId) -> bool {
        matches!(
            tree.kind_of(nid),
            Some(SK::ROOT | SK::XML_DOCUMENT | SK::XML_ELEMENT)
        )
    }

    fn is_array_container(
        &self,
        _tree: &CstTree,
        _nid: NodeId,
        _last: Option<EditStep<'_>>,
        _add_key: Option<&str>,
    ) -> bool {
        false
    }
}
