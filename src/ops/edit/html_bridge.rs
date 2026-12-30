//! Lossless HTML5 editing bridge between [`super::EditSession`] and
//! [`crate::formats::html::edit::HtmlEditor`].

use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::html::DEFAULT_HTML_MAX_DEPTH;
pub(super) use crate::formats::html::cst::map_html_edit_err;
use crate::formats::html::edit::{HtmlChildSpec, HtmlEditor, HtmlInsertPos, HtmlNodeId};
use crate::model::cst::CstLimitError;
use crate::model::cst::FormatId;
use crate::model::cst::SyntaxKind as SK;
use crate::model::cst::driver::{
    EditStep, FactEdit, FactSelector, InsertSpec, Position, ValueSpec,
};
use crate::model::cst::editor::TextEdit;
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
use crate::model::facts::FactMask;

use super::{CommitResult, EditOptions, EditTarget, HtmlSessionState};

fn is_html_doc_section(tag: &str) -> bool {
    tag.eq_ignore_ascii_case("body")
        || tag.eq_ignore_ascii_case("head")
        || tag.eq_ignore_ascii_case("frameset")
}

fn is_html_table_section(tag: &str) -> bool {
    tag.eq_ignore_ascii_case("tbody")
        || tag.eq_ignore_ascii_case("thead")
        || tag.eq_ignore_ascii_case("tfoot")
}

fn is_html_table_cell(tag: &str) -> bool {
    tag.eq_ignore_ascii_case("td") || tag.eq_ignore_ascii_case("th")
}

fn implicit_table_wrappers(parent_tag: &str, child_tag: &str) -> usize {
    if parent_tag.eq_ignore_ascii_case("table") {
        if is_html_table_cell(child_tag) {
            2
        } else if child_tag.eq_ignore_ascii_case("tr") {
            1
        } else {
            0
        }
    } else if is_html_table_section(parent_tag) && is_html_table_cell(child_tag) {
        1
    } else {
        0
    }
}

fn html_node_depth(editor: &HtmlEditor, mut id: HtmlNodeId, next_child_tag: &str) -> usize {
    let mut depth = 0usize;
    let mut table_implicit = 0usize;
    let mut prev_tag = next_child_tag;
    let mut top = None;
    let mut second = None;
    while !id.is_document() {
        depth += 1;
        if let Some(cur_tag) = editor.tag_name(id) {
            table_implicit += implicit_table_wrappers(cur_tag, prev_tag);
            prev_tag = cur_tag;
        } else {
            prev_tag = "";
        }
        second = top;
        top = Some(id);
        let Some(p) = editor.parent(id) else {
            break;
        };
        id = p;
    }
    let doc_implicit = match top {
        None => {
            if next_child_tag.eq_ignore_ascii_case("html") {
                0
            } else if is_html_doc_section(next_child_tag) {
                1
            } else {
                2
            }
        }
        Some(root_elem)
            if editor
                .tag_name(root_elem)
                .is_some_and(|t| t.eq_ignore_ascii_case("html")) =>
        {
            match second {
                Some(child) if editor.tag_name(child).is_some_and(is_html_doc_section) => 0,
                Some(_) => 1,
                None => usize::from(!is_html_doc_section(next_child_tag)),
            }
        }
        Some(root_elem) if editor.tag_name(root_elem).is_some_and(is_html_doc_section) => 1,
        Some(_) => 2,
    };
    depth + table_implicit + doc_implicit
}

fn with_html_rollback<R>(
    editor: &mut HtmlEditor,
    f: impl FnOnce(&mut HtmlEditor) -> Result<R, EditError>,
) -> Result<R, EditError> {
    let saved = editor.clone();
    let res = f(editor);
    if res.is_err() {
        *editor = saved;
    }
    res
}

#[derive(Debug, Clone)]
pub(super) enum HtmlTarget {
    Element(HtmlNodeId),
    Attr { elem: HtmlNodeId, name: String },
    Text(HtmlNodeId),
}

fn value_spec_to_string(value: &ValueSpec, allow_null: bool) -> Option<String> {
    match value {
        ValueSpec::Null if allow_null => Some(String::new()),
        ValueSpec::String(s) => Some(s.clone()),
        ValueSpec::Int(n) => Some(format!("{n}")),
        ValueSpec::Bool(b) => Some(String::from(if *b { "true" } else { "false" })),
        ValueSpec::Float(f) if f.is_finite() => Some(format!("{f}")),
        ValueSpec::Raw(raw) if crate::model::diag::canonical_decimal(raw.as_bytes()).is_some() => {
            Some(raw.clone())
        }
        _ => None,
    }
}

pub(super) const SYNTH_HTML_TAG: u32 = 1 << 30;

pub(super) fn decode_html_id(tree: &CstTree, nid: NodeId) -> Result<HtmlNodeId, EditError> {
    if (nid.0 & SYNTH_HTML_TAG) != 0 {
        return Ok(HtmlNodeId(nid.0 & !SYNTH_HTML_TAG));
    }
    let meta = tree.node(nid).ok_or(EditError::NotFound)?.meta;
    Ok(HtmlNodeId(meta))
}

pub(super) fn encode_html_id(
    tree: &CstTree,
    cst_index: &[(u32, NodeId)],
    id: HtmlNodeId,
) -> Result<NodeId, EditError> {
    if id.is_document() {
        return Ok(tree
            .children_of(tree.root())
            .iter()
            .find_map(|c| {
                c.as_node()
                    .filter(|&n| tree.kind_of(n) == Some(SK::XML_DOCUMENT))
            })
            .unwrap_or_else(|| tree.root()));
    }
    if let Ok(pos) = cst_index.binary_search_by_key(&id.0, |&(meta, _)| meta) {
        return Ok(cst_index[pos].1);
    }
    if id.0 >= SYNTH_HTML_TAG {
        return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
    }
    Ok(NodeId(id.0 | SYNTH_HTML_TAG))
}

fn resolve_target(
    editor: &HtmlEditor,
    tree: &CstTree,
    target: EditTarget<'_>,
) -> Result<HtmlTarget, EditError> {
    match target {
        EditTarget::Node(cid) => {
            let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
            let id = decode_html_id(tree, nid)?;
            if id.is_document() || editor.tag_name(id).is_some() {
                Ok(HtmlTarget::Element(id))
            } else {
                Err(EditError::NotFound)
            }
        }
        EditTarget::Path(steps) => {
            let mut cur = HtmlNodeId::DOCUMENT;
            for (idx, &step) in steps.iter().enumerate() {
                let is_last = idx + 1 == steps.len();
                match step {
                    EditStep::Attr(name) => {
                        if !is_last || cur.is_document() {
                            return Err(EditError::InvalidTarget);
                        }
                        return Ok(HtmlTarget::Attr {
                            elem: cur,
                            name: String::from(name),
                        });
                    }
                    EditStep::Key(k) if k.starts_with('@') => {
                        if !is_last || cur.is_document() {
                            return Err(EditError::InvalidTarget);
                        }
                        return Ok(HtmlTarget::Attr {
                            elem: cur,
                            name: String::from(&k[1..]),
                        });
                    }
                    EditStep::Key("#text") => {
                        if !is_last || cur.is_document() {
                            return Err(EditError::InvalidTarget);
                        }
                        return Ok(HtmlTarget::Text(cur));
                    }
                    EditStep::Key(tag) | EditStep::ExpandedName { local: tag, .. } => {
                        cur = editor
                            .find_child_by_tag(cur, tag)
                            .ok_or(EditError::NotFound)?;
                    }
                    EditStep::Index(i) => {
                        if cur.is_document() {
                            cur = editor
                                .children(cur)
                                .get(i)
                                .copied()
                                .ok_or(EditError::NotFound)?;
                        } else {
                            let sibs = editor.same_name_siblings(cur);
                            if sibs.len() >= 2 && sibs[0] == cur {
                                cur = sibs.get(i).copied().ok_or(EditError::NotFound)?;
                            } else {
                                cur = editor
                                    .children(cur)
                                    .get(i)
                                    .copied()
                                    .ok_or(EditError::NotFound)?;
                            }
                        }
                    }
                }
            }
            Ok(HtmlTarget::Element(cur))
        }
    }
}

pub(super) fn html_resolve_child_id(
    editor: &HtmlEditor,
    tree: &CstTree,
    cst_index: &[(u32, NodeId)],
    target: EditTarget<'_>,
) -> Result<ChildId, EditError> {
    match resolve_target(editor, tree, target)? {
        HtmlTarget::Element(id) | HtmlTarget::Text(id) => {
            Ok(ChildId::node(encode_html_id(tree, cst_index, id)?)?)
        }
        HtmlTarget::Attr { elem, name } => {
            if editor.has_attribute(elem, &name) {
                Ok(ChildId::node(encode_html_id(tree, cst_index, elem)?)?)
            } else {
                Err(EditError::NotFound)
            }
        }
    }
}

fn apply_object_members(
    editor: &mut HtmlEditor,
    tree: &CstTree,
    cst_index: &[(u32, NodeId)],
    elem: HtmlNodeId,
    members: &[(String, ValueSpec)],
) -> Result<(), EditError> {
    with_html_rollback(editor, |ed| {
        let mut attrs = Vec::new();
        let mut child_members = Vec::new();
        for (k, v) in members {
            if let Some(attr) = k.strip_prefix('@') {
                attrs.push((
                    attr,
                    value_spec_to_string(v, false).ok_or(EditError::UnspellableValue)?,
                ));
            } else {
                child_members.push((k.as_str(), v));
            }
        }
        for (k, v) in attrs {
            ed.set_attribute(elem, k, &v).map_err(map_html_edit_err)?;
        }
        if !child_members.is_empty() || members.is_empty() {
            ed.set_text(elem, "").map_err(map_html_edit_err)?;
            for (k, v) in child_members {
                insert_member_into(ed, tree, cst_index, elem, HtmlInsertPos::Last, k, v.clone())?;
            }
        }
        Ok(())
    })
}

fn insert_member_into(
    editor: &mut HtmlEditor,
    tree: &CstTree,
    cst_index: &[(u32, NodeId)],
    parent: HtmlNodeId,
    pos: HtmlInsertPos,
    key: &str,
    value: ValueSpec,
) -> Result<NodeId, EditError> {
    struct InsertTask {
        parent: HtmlNodeId,
        pos: HtmlInsertPos,
        key: String,
        value: ValueSpec,
        elem_depth: usize,
        array_depth: usize,
        record_result: bool,
    }

    let base_depth = if key.starts_with('@') || key == "#text" {
        0
    } else {
        html_node_depth(editor, parent, key)
    };
    let mut stack = vec![InsertTask {
        parent,
        pos,
        key: String::from(key),
        value,
        elem_depth: base_depth,
        array_depth: 0,
        record_result: true,
    }];
    let mut result_id = NodeId::NONE;

    while let Some(task) = stack.pop() {
        if let Some(attr) = task.key.strip_prefix('@') {
            let val =
                value_spec_to_string(&task.value, false).ok_or(EditError::UnspellableValue)?;
            editor
                .set_attribute(task.parent, attr, &val)
                .map_err(map_html_edit_err)?;
            if task.record_result {
                result_id = encode_html_id(tree, cst_index, task.parent)?;
            }
            continue;
        }
        if task.key == "#text" {
            let txt = value_spec_to_string(&task.value, true).ok_or(EditError::UnspellableValue)?;
            let id = editor
                .insert_child(task.parent, task.pos, HtmlChildSpec::Text(txt))
                .map_err(map_html_edit_err)?;
            if task.record_result {
                result_id = encode_html_id(tree, cst_index, id)?;
            }
            continue;
        }
        if let ValueSpec::Array(items) = task.value {
            if items.is_empty() {
                return Err(EditError::EmptyMarkupArray);
            }
            if task.elem_depth >= DEFAULT_HTML_MAX_DEPTH
                || task.array_depth >= DEFAULT_HTML_MAX_DEPTH
            {
                return Err(EditError::Limit(CstLimitError::DepthExceeded));
            }
            let next_arr = task.array_depth + 1;
            let len = items.len();
            let push_task = |stack: &mut Vec<InsertTask>, item, rec| {
                stack.push(InsertTask {
                    parent: task.parent,
                    pos: task.pos,
                    key: task.key.clone(),
                    value: item,
                    elem_depth: task.elem_depth,
                    array_depth: next_arr,
                    record_result: task.record_result && rec,
                });
            };
            match task.pos {
                HtmlInsertPos::First | HtmlInsertPos::After(_) | HtmlInsertPos::At(_) => {
                    for (idx, item) in items.into_iter().enumerate() {
                        push_task(&mut stack, item, idx + 1 == len);
                    }
                }
                HtmlInsertPos::Last | HtmlInsertPos::Before(_) => {
                    for (rev_idx, item) in items.into_iter().rev().enumerate() {
                        push_task(&mut stack, item, rev_idx == 0);
                    }
                }
            }
            continue;
        }
        if task.elem_depth >= DEFAULT_HTML_MAX_DEPTH {
            return Err(EditError::Limit(CstLimitError::DepthExceeded));
        }
        if let Some(txt) = value_spec_to_string(&task.value, true) {
            let id = editor
                .insert_child(
                    task.parent,
                    task.pos,
                    HtmlChildSpec::Element {
                        tag: task.key,
                        attrs: Vec::new(),
                        text: (!txt.is_empty()).then_some(txt),
                    },
                )
                .map_err(map_html_edit_err)?;
            if task.record_result {
                result_id = encode_html_id(tree, cst_index, id)?;
            }
            continue;
        }
        match task.value {
            ValueSpec::Object(members) => {
                let inserted_is_root_html =
                    task.parent.is_document() && task.key.eq_ignore_ascii_case("html");
                let parent_table_tag = if task.key.eq_ignore_ascii_case("table") {
                    Some("table")
                } else if is_html_table_section(&task.key) {
                    Some("tbody")
                } else {
                    None
                };
                let id = editor
                    .insert_child(
                        task.parent,
                        task.pos,
                        HtmlChildSpec::Element {
                            tag: task.key,
                            attrs: Vec::new(),
                            text: None,
                        },
                    )
                    .map_err(map_html_edit_err)?;
                if task.record_result {
                    result_id = encode_html_id(tree, cst_index, id)?;
                }
                let child_depth = task.elem_depth + 1;
                for (mk, mv) in members.into_iter().rev() {
                    let extra = if mk.starts_with('@') || mk == "#text" {
                        0
                    } else if inserted_is_root_html && !is_html_doc_section(&mk) {
                        1
                    } else if let Some(ptag) = parent_table_tag {
                        implicit_table_wrappers(ptag, &mk)
                    } else {
                        0
                    };
                    stack.push(InsertTask {
                        parent: id,
                        pos: HtmlInsertPos::Last,
                        key: mk,
                        value: mv,
                        elem_depth: child_depth + extra,
                        array_depth: 0,
                        record_result: false,
                    });
                }
            }
            ValueSpec::Raw(raw) => {
                let id = editor
                    .insert_child(
                        task.parent,
                        task.pos,
                        HtmlChildSpec::Element {
                            tag: task.key,
                            attrs: Vec::new(),
                            text: None,
                        },
                    )
                    .map_err(map_html_edit_err)?;
                editor.set_inner_html(id, &raw).map_err(map_html_edit_err)?;
                if task.record_result {
                    result_id = encode_html_id(tree, cst_index, id)?;
                }
            }
            _ => return Err(EditError::UnspellableValue),
        }
    }
    Ok(result_id)
}

pub(super) fn html_set_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
    value: ValueSpec,
) -> Result<(), EditError> {
    match resolve_target(&hs.editor, tree, target)? {
        HtmlTarget::Attr { elem, name } => {
            if !hs.editor.has_attribute(elem, &name) {
                return Err(EditError::NotFound);
            }
            let val = value_spec_to_string(&value, false).ok_or(EditError::UnspellableValue)?;
            hs.editor
                .set_attribute(elem, &name, &val)
                .map_err(map_html_edit_err)
        }
        HtmlTarget::Text(elem) => {
            let txt = value_spec_to_string(&value, true).ok_or(EditError::UnspellableValue)?;
            hs.editor.set_text(elem, &txt).map_err(map_html_edit_err)
        }
        HtmlTarget::Element(elem) => {
            if let Some(txt) = value_spec_to_string(&value, true) {
                return hs.editor.set_text(elem, &txt).map_err(map_html_edit_err);
            }
            if let ValueSpec::Raw(raw) = value {
                return hs
                    .editor
                    .replace_element(elem, HtmlChildSpec::RawHtml(raw))
                    .map_err(map_html_edit_err);
            }
            if let ValueSpec::Object(members) = value {
                return apply_object_members(&mut hs.editor, tree, &hs.cst_index, elem, &members);
            }
            Err(EditError::UnspellableValue)
        }
    }
}

pub(super) fn html_insert_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    container: EditTarget<'_>,
    pos: Position,
    spec: InsertSpec,
) -> Result<NodeId, EditError> {
    let HtmlTarget::Element(parent) = resolve_target(&hs.editor, tree, container)? else {
        return Err(EditError::InvalidTarget);
    };
    let hpos = match pos {
        Position::First => HtmlInsertPos::First,
        Position::Last => HtmlInsertPos::Last,
        Position::At(i) => HtmlInsertPos::At(i),
        Position::Before(cid) => HtmlInsertPos::Before(decode_html_id(
            tree,
            cid.as_node().ok_or(EditError::InvalidTarget)?,
        )?),
        Position::After(cid) => HtmlInsertPos::After(decode_html_id(
            tree,
            cid.as_node().ok_or(EditError::InvalidTarget)?,
        )?),
    };
    match spec {
        InsertSpec::Member { key, value } => with_html_rollback(&mut hs.editor, |ed| {
            insert_member_into(ed, tree, &hs.cst_index, parent, hpos, &key, value)
        }),
        InsertSpec::Raw(raw) => {
            let id = hs
                .editor
                .insert_child(parent, hpos, HtmlChildSpec::RawHtml(raw))
                .map_err(map_html_edit_err)?;
            encode_html_id(tree, &hs.cst_index, id)
        }
        InsertSpec::Item(value) => {
            let child = if let Some(txt) = value_spec_to_string(&value, true) {
                HtmlChildSpec::Text(txt)
            } else if let ValueSpec::Raw(raw) = value {
                HtmlChildSpec::RawHtml(raw)
            } else {
                return Err(EditError::UnspellableValue);
            };
            let id = hs
                .editor
                .insert_child(parent, hpos, child)
                .map_err(map_html_edit_err)?;
            encode_html_id(tree, &hs.cst_index, id)
        }
    }
}

pub(super) fn html_delete_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
) -> Result<(), EditError> {
    match resolve_target(&hs.editor, tree, target)? {
        HtmlTarget::Attr { elem, name } => hs
            .editor
            .remove_attribute(elem, &name)
            .map_err(map_html_edit_err),
        HtmlTarget::Element(elem) => hs.editor.remove_element(elem).map_err(map_html_edit_err),
        HtmlTarget::Text(elem) => hs.editor.set_text(elem, "").map_err(map_html_edit_err),
    }
}

pub(super) fn html_rename_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
    new_key: &str,
) -> Result<(), EditError> {
    match resolve_target(&hs.editor, tree, target)? {
        HtmlTarget::Attr { elem, name } => hs
            .editor
            .rename_attribute(elem, &name, new_key)
            .map_err(map_html_edit_err),
        HtmlTarget::Element(elem) => hs
            .editor
            .rename_element(elem, new_key)
            .map_err(map_html_edit_err),
        HtmlTarget::Text(_) => Err(EditError::InvalidTarget),
    }
}

pub(super) fn html_reorder_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    container: EditTarget<'_>,
    new_order: &[usize],
) -> Result<(), EditError> {
    let HtmlTarget::Element(elem) = resolve_target(&hs.editor, tree, container)? else {
        return Err(EditError::InvalidTarget);
    };
    hs.editor
        .reorder_children(elem, new_order)
        .map_err(map_html_edit_err)
}

pub(super) fn html_replace_raw_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
    raw: &str,
) -> Result<(), EditError> {
    match resolve_target(&hs.editor, tree, target)? {
        HtmlTarget::Element(elem) => hs
            .editor
            .replace_element(elem, HtmlChildSpec::RawHtml(String::from(raw)))
            .map_err(map_html_edit_err),
        HtmlTarget::Text(elem) => hs
            .editor
            .set_inner_html(elem, raw)
            .map_err(map_html_edit_err),
        HtmlTarget::Attr { .. } => Err(EditError::InvalidTarget),
    }
}

pub(super) fn html_set_fact_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
    fact: FactEdit,
) -> Result<(), EditError> {
    let HtmlTarget::Element(elem) = resolve_target(&hs.editor, tree, target)? else {
        return Err(EditError::InvalidTarget);
    };
    match fact {
        FactEdit::XmlAttr { name, value } => hs
            .editor
            .set_attribute(elem, &name, &value)
            .map_err(map_html_edit_err),
        _ => Err(EditError::InvalidTarget),
    }
}

pub(super) fn html_delete_fact_target(
    hs: &mut HtmlSessionState,
    tree: &CstTree,
    target: EditTarget<'_>,
    selector: FactSelector,
) -> Result<(), EditError> {
    let HtmlTarget::Element(elem) = resolve_target(&hs.editor, tree, target)? else {
        return Err(EditError::InvalidTarget);
    };
    match selector {
        FactSelector::XmlAttr(name) => hs
            .editor
            .remove_attribute(elem, &name)
            .map_err(map_html_edit_err),
        _ => Err(EditError::InvalidTarget),
    }
}

pub(super) fn html_commit_session(
    hs: &HtmlSessionState,
    opts: EditOptions,
) -> Result<CommitResult, EditError> {
    let committed = if opts.verify {
        hs.editor.commit_verified()
    } else {
        hs.editor.commit()
    }
    .map_err(map_html_edit_err)?;

    let target_fmt = opts.target_format.unwrap_or(FormatId::Html);
    if target_fmt != FormatId::Html {
        let (tape, facts) = crate::formats::html::parse_html(&committed.bytes)
            .map_err(|_| EditError::InvalidResult)?;
        let (out, dropped) = super::write_tape_to_format(&tape, facts.as_ref(), target_fmt)?;
        let edits = if out == hs.editor.source() {
            Vec::new()
        } else {
            alloc::vec![TextEdit {
                start: 0,
                end: hs.editor.source().len(),
                replacement: out.clone(),
            }]
        };
        return Ok(CommitResult {
            bytes: out,
            edits,
            dropped,
            unshared: Vec::new(),
            encoding: hs.encoding,
        });
    }

    let edits = committed
        .splices
        .into_iter()
        .map(|sp| TextEdit {
            start: sp.start,
            end: sp.end,
            replacement: sp.replacement,
        })
        .collect();
    Ok(CommitResult {
        bytes: committed.bytes,
        edits,
        dropped: FactMask::NONE,
        unshared: Vec::new(),
        encoding: hs.encoding,
    })
}
