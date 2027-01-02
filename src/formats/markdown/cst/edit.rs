//! Surgical Markdown CST value formatting and mutation helpers
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::cst::driver::{
    EditStep, FactEdit, FactSelector, InsertSpec, Position, ValueSpec,
};
use crate::model::cst::editor::BatchEditor;
use crate::model::cst::helpers::{canonical_decimal, node_parent_and_slot};
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};

use super::super::write::{
    max_run_len, push_angle_url_inner, push_escaped_cell_inner, push_escaped_title_quoted,
    push_md_url,
};
use super::path::{
    direct_children_of_kind, find_link_child, find_task_check, first_descendant_of_kind,
    resolve_single_node_step, same_kind_siblings, section_body_node, section_heading_text_node,
};
use super::{
    ITEM_TASK_CHECKED, ITEM_TASK_UNCHECKED, MdTarget, SK_CODE_BLOCK, SK_CODE_BODY, SK_CODE_LANG,
    SK_FM_BODY, SK_FRONTMATTER, SK_HEADING, SK_HEADING_TEXT, SK_LINK, SK_LINK_HREF, SK_LINK_TEXT,
    SK_LINK_TITLE, SK_LIST, SK_LIST_ITEM, SK_MD_DOC, SK_PARAGRAPH, SK_SECTION, SK_SECTION_BODY,
    SK_TABLE, SK_TABLE_BODY, SK_TABLE_CELL, SK_TABLE_HEAD, SK_TABLE_ROW, SK_TASK_CHECK, detect_eol,
    first_direct_child_of_kind, fm_delims, fm_lang_to_meta, fm_meta_to_lang,
    frontmatter_body_bytes, frontmatter_info, insert_new_frontmatter, is_kind, md_target_node,
    node_text_string, set_frontmatter_body, validate_frontmatter_body,
};

// ---------------------------------------------------------------------------
// Value Formatting & Escaping
// ---------------------------------------------------------------------------

pub(super) fn value_spec_to_string(value: &ValueSpec) -> Result<String, EditError> {
    match value {
        ValueSpec::Null => Ok(String::new()),
        ValueSpec::Bool(b) => Ok(String::from(if *b { "true" } else { "false" })),
        ValueSpec::Int(i) => Ok(format!("{i}")),
        ValueSpec::Float(f) if f.is_finite() => Ok(format!("{f}")),
        ValueSpec::String(s) => Ok(s.clone()),
        ValueSpec::Raw(raw) if canonical_decimal(raw.as_bytes()).is_some() => Ok(raw.clone()),
        _ => Err(EditError::UnspellableValue),
    }
}

fn parse_task_bool_str(s: &str, allow_empty_and_digits: bool) -> Option<bool> {
    if !allow_empty_and_digits && s == " " {
        return Some(false);
    }
    match s.trim().to_ascii_lowercase().as_str() {
        "true" | "x" | "checked" => Some(true),
        "false" | "unchecked" => Some(false),
        "1" | "" if allow_empty_and_digits => Some(true),
        "0" if allow_empty_and_digits => Some(false),
        _ => None,
    }
}

fn parse_task_bool(value: &ValueSpec) -> Result<bool, EditError> {
    match value {
        ValueSpec::Bool(b) => Ok(*b),
        ValueSpec::String(s) => parse_task_bool_str(s, true).ok_or(EditError::UnspellableValue),
        ValueSpec::Null => Ok(false),
        _ => Err(EditError::UnspellableValue),
    }
}

fn node_ends_with_nl(tree: &CstTree, nid: NodeId) -> bool {
    let mut stack: Vec<ChildId> = tree.children_of(nid).to_vec();
    while let Some(c) = stack.pop() {
        if let Some(tid) = c.as_token() {
            let bytes = tree.token_bytes(tid);
            if !bytes.is_empty() {
                return bytes.ends_with(b"\n");
            }
        } else if let Some(cn) = c.as_node() {
            stack.extend_from_slice(tree.children_of(cn));
        }
    }
    false
}

fn resolve_insert_slot(
    kids: &[ChildId],
    slots: &[usize],
    pos: Position,
    strict_anchors: bool,
) -> Result<usize, EditError> {
    let end_slot = if strict_anchors {
        kids.len()
    } else {
        slots.last().map_or(kids.len(), |&s| s + 1)
    };
    match pos {
        Position::First => Ok(slots.first().copied().unwrap_or(0)),
        Position::Last => Ok(end_slot),
        Position::At(i) => {
            if let Some(&s) = slots.get(i) {
                Ok(s)
            } else if !strict_anchors || i == slots.len() {
                Ok(end_slot)
            } else {
                Err(EditError::NotFound)
            }
        }
        Position::Before(anchor) => {
            if strict_anchors {
                let nid = anchor.as_node().ok_or(EditError::InvalidTarget)?;
                slots
                    .iter()
                    .copied()
                    .find(|&s| kids[s].as_node() == Some(nid))
                    .ok_or(EditError::NotFound)
            } else {
                kids.iter()
                    .position(|&c| c == anchor)
                    .ok_or(EditError::NotFound)
            }
        }
        Position::After(anchor) => {
            if strict_anchors {
                let nid = anchor.as_node().ok_or(EditError::InvalidTarget)?;
                slots
                    .iter()
                    .copied()
                    .find(|&s| kids[s].as_node() == Some(nid))
                    .map(|s| s + 1)
                    .ok_or(EditError::NotFound)
            } else {
                kids.iter()
                    .position(|&c| c == anchor)
                    .map(|s| s + 1)
                    .ok_or(EditError::NotFound)
            }
        }
    }
}

fn escape_table_cell(text: &str) -> Vec<u8> {
    let mut out = String::with_capacity(text.len());
    push_escaped_cell_inner(&mut out, text, false);
    out.into_bytes()
}

fn has_blank_line(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\n' || bytes[i] == b'\r' {
            if bytes[i] == b'\r' && bytes.get(i + 1) == Some(&b'\n') {
                i += 2;
            } else {
                i += 1;
            }
            while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
                i += 1;
            }
            if i < bytes.len() && matches!(bytes[i], b'\n' | b'\r') {
                return true;
            }
        } else {
            i += 1;
        }
    }
    false
}

fn escape_link_text(text: &str) -> Result<Vec<u8>, EditError> {
    if has_blank_line(text) {
        return Err(EditError::UnspellableValue);
    }
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    for &b in bytes {
        if matches!(b, b'\\' | b'[' | b']') {
            out.push(b'\\');
        }
        out.push(b);
    }
    Ok(out)
}

fn replace_fence_run(bytes: &[u8], fence_char: u8, new_len: usize) -> Option<(usize, Vec<u8>)> {
    let start = bytes.iter().position(|&b| b == fence_char)?;
    let mut end = start;
    while end < bytes.len() && bytes[end] == fence_char {
        end += 1;
    }
    let old_len = end - start;
    if old_len < 3 {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() - old_len + new_len);
    out.extend_from_slice(&bytes[..start]);
    for _ in 0..new_len {
        out.push(fence_char);
    }
    out.extend_from_slice(&bytes[end..]);
    Some((old_len, out))
}

fn indent_code_body(raw: &str, eol: &[u8]) -> Vec<u8> {
    if raw.is_empty() {
        return Vec::new();
    }
    let trimmed = raw
        .strip_suffix("\r\n")
        .or_else(|| raw.strip_suffix('\n'))
        .unwrap_or(raw);
    let mut out = Vec::with_capacity(raw.len() + 16);
    for line in trimmed.split('\n') {
        let line = line.strip_suffix('\r').unwrap_or(line);
        out.extend_from_slice(b"    ");
        out.extend_from_slice(line.as_bytes());
        out.extend_from_slice(eol);
    }
    out
}

fn format_link_href(
    url: &str,
    was_angle_bracketed: bool,
    is_autolink: bool,
) -> Result<Vec<u8>, EditError> {
    if url.bytes().any(|b| matches!(b, b'\r' | b'\n')) {
        return Err(EditError::UnspellableValue);
    }
    if is_autolink {
        if url.is_empty()
            || url
                .bytes()
                .any(|b| b <= 0x20 || b == 0x7F || matches!(b, b'<' | b'>'))
        {
            return Err(EditError::UnspellableValue);
        }
        return Ok(url.as_bytes().to_vec());
    }
    let mut out = String::with_capacity(url.len() + 2);
    if was_angle_bracketed {
        push_angle_url_inner(&mut out, url);
    } else {
        push_md_url(&mut out, url, url.is_empty());
    }
    Ok(out.into_bytes())
}

fn escape_link_title(title: &str, open_quote: u8) -> Vec<u8> {
    let close_q = if open_quote == b'(' {
        ')'
    } else {
        open_quote as char
    };
    let mut out = String::with_capacity(title.len());
    push_escaped_title_quoted(&mut out, title, close_q);
    out.into_bytes()
}

// ---------------------------------------------------------------------------
// Focused Structural Mutations
// ---------------------------------------------------------------------------

/// Updates a frontmatter block's `@lang` attribute and rewrites its opening/closing delimiters.
pub(crate) fn set_frontmatter_lang(
    tree: &mut CstTree,
    fm_nid: NodeId,
    raw_lang: &str,
) -> Result<(), EditError> {
    let lang = raw_lang.trim();
    if !matches!(lang, "yaml" | "toml" | "json") {
        return Err(EditError::UnspellableValue);
    }
    let cur_meta = tree.node(fm_nid).ok_or(EditError::InvalidTarget)?.meta;
    if fm_meta_to_lang(cur_meta) == lang {
        return Ok(());
    }
    let info = frontmatter_info(tree).ok_or(EditError::NotFound)?;
    if info.fm_node != fm_nid {
        return Err(EditError::InvalidTarget);
    }
    let body = frontmatter_body_bytes(tree, info);
    validate_frontmatter_body(lang, &body)?;

    let kids = tree.children_of(fm_nid);
    let open_tok = kids
        .first()
        .and_then(|c| c.as_token())
        .ok_or(EditError::InvalidTarget)?;
    let close_tok = kids
        .last()
        .and_then(|c| c.as_token())
        .ok_or(EditError::InvalidTarget)?;
    let (new_open_delim, new_close_delim) = fm_delims(lang);

    let open_orig = tree.token_bytes(open_tok);
    let open_eol = open_orig
        .iter()
        .position(|&b| matches!(b, b'\r' | b'\n'))
        .map_or(info.eol, |i| &open_orig[i..]);
    let mut open_bytes = Vec::with_capacity(new_open_delim.len() + open_eol.len());
    open_bytes.extend_from_slice(new_open_delim);
    open_bytes.extend_from_slice(open_eol);

    let close_orig = tree.token_bytes(close_tok);
    let close_tail = close_orig
        .iter()
        .position(|&b| matches!(b, b'\r' | b'\n'))
        .map_or(b"".as_slice(), |i| &close_orig[i..]);
    let mut close_bytes = Vec::with_capacity(new_close_delim.len() + close_tail.len());
    close_bytes.extend_from_slice(new_close_delim);
    close_bytes.extend_from_slice(close_tail);

    let new_meta = fm_lang_to_meta(lang);
    BatchEditor::run(tree, |ed| {
        ed.replace_token_bytes_in(fm_nid, open_tok, open_bytes);
        ed.replace_token_bytes_in(fm_nid, close_tok, close_bytes);
        ed.set_node_meta(fm_nid, new_meta);
        Ok(())
    })
}

fn set_task_check_value(
    tree: &mut CstTree,
    check_nid: NodeId,
    checked: bool,
) -> Result<(), EditError> {
    let tok = tree
        .first_token(check_nid)
        .ok_or(EditError::InvalidTarget)?;
    let parent_li = tree.parent_of(check_nid);
    let rep: &[u8] = if checked { b"x" } else { b" " };
    BatchEditor::run(tree, |ed| {
        if ed.tree().token_bytes(tok) != rep {
            ed.replace_token_bytes_in(check_nid, tok, rep.to_vec());
        }
        ed.set_node_meta(check_nid, u32::from(checked));
        if !parent_li.is_none() && is_kind(ed.tree(), parent_li, SK_LIST_ITEM) {
            ed.set_node_meta(
                parent_li,
                if checked {
                    ITEM_TASK_CHECKED
                } else {
                    ITEM_TASK_UNCHECKED
                },
            );
        }
        Ok(())
    })
}

fn replace_node_with_text(tree: &mut CstTree, nid: NodeId, bytes: &[u8]) -> Result<(), EditError> {
    let len = tree.children_of(nid).len();
    BatchEditor::run(tree, |ed| {
        let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, bytes, &[], &[])?)?;
        ed.splice_children(nid, 0..len, vec![tok]);
        Ok(())
    })
}

fn replace_first_token(tree: &mut CstTree, nid: NodeId, bytes: Vec<u8>) -> Result<(), EditError> {
    let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
    if tree.token_bytes(tok) == bytes.as_slice() {
        return Ok(());
    }
    BatchEditor::run(tree, |ed| {
        ed.replace_token_bytes_in(nid, tok, bytes);
        Ok(())
    })
}

fn apply_object_step_members(
    tree: &mut CstTree,
    nid: NodeId,
    members: Vec<(String, ValueSpec)>,
) -> Result<(), EditError> {
    for (k, v) in members {
        if let Ok(MdTarget::Node(cn)) = resolve_single_node_step(tree, nid, EditStep::Key(&k)) {
            set_node_value(tree, cn, v)?;
        }
    }
    Ok(())
}

fn set_existing_link_title(
    tree: &mut CstTree,
    title_nid: NodeId,
    title: &str,
) -> Result<(), EditError> {
    let qch = tree.node(title_nid).map_or(b'"', |n| (n.meta & 0xFF) as u8);
    let q = if matches!(qch, b'"' | b'\'' | b'(') {
        qch
    } else {
        b'"'
    };
    replace_first_token(tree, title_nid, escape_link_title(title, q))
}

fn set_inline_container_object(
    tree: &mut CstTree,
    nid: NodeId,
    members: Vec<(String, ValueSpec)>,
) -> Result<(), EditError> {
    let first_link = first_direct_child_of_kind(tree, nid, SK_LINK);
    for (k, v) in members {
        if k == "a"
            && let Some(ln) = first_link
        {
            set_node_value(tree, ln, v)?;
        } else if k == "#text" && first_link.is_none() {
            set_node_value(tree, nid, v)?;
        }
    }
    Ok(())
}

fn set_link_title(tree: &mut CstTree, link_nid: NodeId, title: &str) -> Result<(), EditError> {
    if let Some(tn) = find_link_child(tree, link_nid, SK_LINK_TITLE) {
        return set_existing_link_title(tree, tn, title);
    }
    if tree.node(link_nid).is_some_and(|n| n.meta == 1) {
        return Err(EditError::InvalidTarget);
    }
    let kids = tree.children_of(link_nid);
    let last_slot = kids.len().checked_sub(1).ok_or(EditError::InvalidTarget)?;
    let last_tok = kids[last_slot].as_token().ok_or(EditError::InvalidTarget)?;
    let tail_bytes = tree.token_bytes(last_tok).to_vec();
    let close_pos = tail_bytes
        .iter()
        .rposition(|&b| b == b')')
        .ok_or(EditError::InvalidTarget)?;
    let mut before_title = tail_bytes[..close_pos].to_vec();
    before_title.extend_from_slice(b" \"");
    let escaped = escape_link_title(title, b'"');
    let mut after_title = vec![b'"'];
    after_title.extend_from_slice(&tail_bytes[close_pos..]);
    BatchEditor::run(tree, |ed| {
        let t_open =
            ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &before_title, &[], &[])?)?;
        let t_val = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &escaped, &[], &[])?)?;
        let title_nid = ed.alloc_synth_node(SK_LINK_TITLE, 0, u32::from(b'"'), &[t_val])?;
        let t_close =
            ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &after_title, &[], &[])?)?;
        ed.splice_children(
            link_nid,
            last_slot..last_slot + 1,
            vec![t_open, ChildId::node(title_nid)?, t_close],
        );
        Ok(())
    })
}

fn delete_link_title(tree: &mut CstTree, link_nid: NodeId) -> Result<(), EditError> {
    let tn = find_link_child(tree, link_nid, SK_LINK_TITLE).ok_or(EditError::NotFound)?;
    let (_, slot) = node_parent_and_slot(tree, tn).map_err(|_| EditError::InvalidTarget)?;
    let kids = tree.children_of(link_nid);
    let prev_tok = slot
        .checked_sub(1)
        .and_then(|s| kids[s].as_token())
        .ok_or(EditError::InvalidTarget)?;
    let next_tok = kids
        .get(slot + 1)
        .and_then(|c| c.as_token())
        .ok_or(EditError::InvalidTarget)?;
    let prev_b = tree.token_bytes(prev_tok);
    let next_b = tree.token_bytes(next_tok);
    let mut merged = Vec::new();
    if prev_b.starts_with(b">") {
        merged.push(b'>');
    }
    if let Some(rp) = next_b.iter().rposition(|&b| b == b')') {
        merged.extend_from_slice(&next_b[rp..]);
    } else {
        merged.push(b')');
    }
    BatchEditor::run(tree, |ed| {
        let rep = ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &merged, &[], &[])?)?;
        ed.splice_children(link_nid, slot - 1..slot + 2, vec![rep]);
        Ok(())
    })
}

/// Frames a section body with surrounding blank lines according to document EOL and following content.
fn frame_section_body(body: &str, eol: &[u8], has_following: bool) -> Vec<u8> {
    let trimmed = body.trim_end_matches(['\r', '\n']);
    let mut bytes = Vec::with_capacity(trimmed.len() + eol.len() * 3);
    if !trimmed.is_empty() {
        bytes.extend_from_slice(eol);
        bytes.extend_from_slice(trimmed.as_bytes());
        bytes.extend_from_slice(eol);
        if has_following {
            bytes.extend_from_slice(eol);
        }
    } else if has_following {
        bytes.extend_from_slice(eol);
    }
    bytes
}

fn set_section_body(tree: &mut CstTree, body_nid: NodeId, new_body: &str) -> Result<(), EditError> {
    let sec_nid = tree.parent_of(body_nid);
    let eol = detect_eol(tree.source().as_bytes());
    let has_following = if let Ok((parent, slot)) = node_parent_and_slot(tree, sec_nid) {
        tree.children_of(parent)[slot + 1..].iter().any(|c| {
            c.as_node().is_some_and(|n| is_kind(tree, n, SK_SECTION))
                || c.as_token()
                    .is_some_and(|t| !tree.token_bytes(t).iter().all(|b| b.is_ascii_whitespace()))
        })
    } else {
        false
    };
    let bytes = frame_section_body(new_body, eol, has_following);
    replace_node_with_text(tree, body_nid, &bytes)
}

/// Replaces a list item's text while preserving its marker, optional task checkbox, and any child
/// block containers (such as nested `SK_LIST`, `SK_CODE_BLOCK`, or `SK_TABLE`).
fn set_list_item_text(tree: &mut CstTree, li_nid: NodeId, text: &str) -> Result<(), EditError> {
    let kids = tree.children_of(li_nid);
    let mut keep_prefix = 0usize;
    if let Some(ck_pos) = kids
        .iter()
        .position(|c| c.as_node().is_some_and(|n| is_kind(tree, n, SK_TASK_CHECK)))
    {
        keep_prefix = ck_pos + 1;
        if kids
            .get(keep_prefix)
            .and_then(|c| c.as_token())
            .is_some_and(|t| tree.is_tok_kind(t, TK::PUNCT))
        {
            keep_prefix += 1;
        }
    } else if kids
        .first()
        .and_then(|c| c.as_token())
        .is_some_and(|t| tree.is_tok_kind(t, TK::PUNCT))
    {
        keep_prefix = 1;
    }

    // Stop replacing before the first child block node (preserving nested `SK_LIST` etc.).
    let replace_end = kids[keep_prefix..]
        .iter()
        .position(|c| {
            c.as_node().is_some_and(|n| {
                matches!(tree.kind_of(n), Some(SK_LIST | SK_CODE_BLOCK | SK_TABLE))
            })
        })
        .map_or(kids.len(), |off| keep_prefix + off);

    let last_in_span_bytes: &[u8] = kids[keep_prefix..replace_end]
        .iter()
        .rev()
        .find_map(|c| {
            c.as_token()
                .or_else(|| c.as_node().and_then(|n| tree.last_token(n)))
        })
        .map_or(b"", |t| tree.token_bytes(t));
    let trailing_eol: &[u8] = if last_in_span_bytes.ends_with(b"\r\n\r\n") {
        b"\r\n\r\n"
    } else if last_in_span_bytes.ends_with(b"\n\n") {
        b"\n\n"
    } else if last_in_span_bytes.ends_with(b"\r\n") {
        b"\r\n"
    } else if last_in_span_bytes.ends_with(b"\n") {
        b"\n"
    } else if replace_end < kids.len() {
        detect_eol(tree.source().as_bytes())
    } else {
        b""
    };

    let mut bytes = Vec::with_capacity(text.len() + trailing_eol.len());
    bytes.extend_from_slice(text.trim_end_matches(['\r', '\n']).as_bytes());
    bytes.extend_from_slice(trailing_eol);
    BatchEditor::run(tree, |ed| {
        let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &bytes, &[], &[])?)?;
        ed.splice_children(li_nid, keep_prefix..replace_end, vec![tok]);
        Ok(())
    })
}

fn extract_section_object(
    members: Vec<(String, ValueSpec)>,
    default_level: u8,
    default_title: String,
) -> Result<(u8, String, String), EditError> {
    let mut lvl = default_level;
    let mut title = default_title;
    let mut body_s = String::new();
    for (mk, mv) in members {
        match mk.as_str() {
            "level" => {
                if let ValueSpec::Int(n) = mv
                    && (1..=6).contains(&n)
                {
                    lvl = n as u8;
                }
            }
            "heading" | "title" => title = value_spec_to_string(&mv)?,
            "body" | "content" | "text" => body_s = value_spec_to_string(&mv)?,
            _ => {}
        }
    }
    Ok((lvl, title, body_s))
}

/// Formats and inserts a new Markdown section into `scope` (`SK_MD_DOC` or `SK_SECTION`).
fn insert_section(
    tree: &mut CstTree,
    scope: NodeId,
    pos: Position,
    spec: InsertSpec,
) -> Result<NodeId, EditError> {
    let eol = detect_eol(tree.source().as_bytes());
    let default_level: u8 = if is_kind(tree, scope, SK_SECTION) {
        ((tree.node(scope).map_or(1, |n| n.meta) & 0xFF) as u8)
            .saturating_add(1)
            .min(6)
    } else {
        1
    };

    let (level, heading, body, raw_override): (u8, String, String, Option<String>) = match spec {
        InsertSpec::Member { key, value } => match value {
            ValueSpec::Object(members) => {
                let (lvl, title, body_s) = extract_section_object(members, default_level, key)?;
                (lvl, title, body_s, None)
            }
            other => (default_level, key, value_spec_to_string(&other)?, None),
        },
        InsertSpec::Item(value) => match value {
            ValueSpec::Object(members) => {
                let (lvl, title, body_s) =
                    extract_section_object(members, default_level, String::new())?;
                if title.is_empty() {
                    return Err(EditError::BadName);
                }
                (lvl, title, body_s, None)
            }
            ValueSpec::String(s) | ValueSpec::Raw(s) => {
                (default_level, String::new(), String::new(), Some(s))
            }
            _ => return Err(EditError::UnspellableValue),
        },
        InsertSpec::Raw(raw) => (default_level, String::new(), String::new(), Some(raw)),
    };

    let container = if is_kind(tree, scope, SK_SECTION) {
        section_body_node(tree, scope).ok_or(EditError::InvalidTarget)?
    } else {
        scope
    };

    let kids = tree.children_of(container);
    let existing_sec_slots: Vec<usize> = kids
        .iter()
        .enumerate()
        .filter_map(|(slot, c)| {
            c.as_node()
                .filter(|&n| is_kind(tree, n, SK_SECTION))
                .map(|_| slot)
        })
        .collect();
    let total_children = kids.len();
    let insert_slot = resolve_insert_slot(kids, &existing_sec_slots, pos, true)?;

    let mut lead_sep = Vec::new();
    if insert_slot > 0 {
        let prev_child = tree.children_of(container)[insert_slot - 1];
        let tail = prev_child
            .as_token()
            .or_else(|| prev_child.as_node().and_then(|pn| tree.last_token(pn)))
            .map_or(b"".as_slice(), |t| tree.token_bytes(t));
        if !tail.is_empty() && !tail.ends_with(b"\n\n") && !tail.ends_with(b"\r\n\r\n") {
            lead_sep.extend_from_slice(eol);
            if !tail.ends_with(b"\n") {
                lead_sep.extend_from_slice(eol);
            }
        }
    }
    let has_following = insert_slot < total_children;

    if let Some(raw) = raw_override {
        let mut full = lead_sep;
        full.extend_from_slice(raw.as_bytes());
        if !full.ends_with(b"\n") {
            full.extend_from_slice(eol);
        }
        if has_following && !full.ends_with(b"\n\n") && !full.ends_with(b"\r\n\r\n") {
            full.extend_from_slice(eol);
        }
        return BatchEditor::run(tree, |ed| {
            let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &full, &[], &[])?)?;
            let sec_nid = ed.alloc_synth_node(SK_SECTION, 0, u32::from(level), &[tok])?;
            ed.insert_child(container, insert_slot, ChildId::node(sec_nid)?);
            Ok(sec_nid)
        });
    }

    let mut pfx = lead_sep;
    pfx.extend(core::iter::repeat_n(b'#', usize::from(level)));
    pfx.push(b' ');
    let title_b = heading.trim().as_bytes().to_vec();
    let sfx = eol.to_vec();
    let body_b = frame_section_body(&body, eol, has_following);

    BatchEditor::run(tree, |ed| {
        let t_pfx = ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &pfx, &[], &[])?)?;
        let t_title = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &title_b, &[], &[])?)?;
        let ht_nid = ed.alloc_synth_node(SK_HEADING_TEXT, 0, 0, &[t_title])?;
        let t_sfx = ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &sfx, &[], &[])?)?;
        let hd_nid = ed.alloc_synth_node(
            SK_HEADING,
            0,
            u32::from(level),
            &[t_pfx, ChildId::node(ht_nid)?, t_sfx],
        )?;
        let t_body = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &body_b, &[], &[])?)?;
        let body_nid = ed.alloc_synth_node(SK_SECTION_BODY, 0, 0, &[t_body])?;
        let sec_nid = ed.alloc_synth_node(
            SK_SECTION,
            0,
            u32::from(level),
            &[ChildId::node(hd_nid)?, ChildId::node(body_nid)?],
        )?;
        ed.insert_child(container, insert_slot, ChildId::node(sec_nid)?);
        Ok(sec_nid)
    })
}

// ---------------------------------------------------------------------------
// Deduplicated Attribute & Sibling Array Dispatch
// ---------------------------------------------------------------------------

fn set_siblings_array(
    tree: &mut CstTree,
    nid: NodeId,
    items: Vec<ValueSpec>,
) -> Result<(), EditError> {
    let sibs = same_kind_siblings(tree, nid);
    if sibs.first() == Some(&nid) && sibs.len() == items.len() {
        for (sn, item) in sibs.into_iter().zip(items) {
            set_node_value(tree, sn, item)?;
        }
        return Ok(());
    }
    Err(EditError::LayoutConflict)
}

fn set_direct_children_array(
    tree: &mut CstTree,
    nid: NodeId,
    child_kind: SK,
    items: Vec<ValueSpec>,
) -> Result<(), EditError> {
    let children = direct_children_of_kind(tree, nid, child_kind);
    if children.len() != items.len() {
        return Err(EditError::LayoutConflict);
    }
    for (cn, item) in children.into_iter().zip(items) {
        set_node_value(tree, cn, item)?;
    }
    Ok(())
}

/// Unified attribute mutation dispatcher for `set`, `delete`, `insert`, `set_fact`, and `delete_fact`.
fn mutate_md_attr(
    tree: &mut CstTree,
    nid: NodeId,
    attr: &str,
    value: Option<ValueSpec>,
    allow_data_task_delete: bool,
) -> Result<NodeId, EditError> {
    let kind = tree.kind_of(nid).ok_or(EditError::InvalidTarget)?;
    match (kind, attr, value) {
        (SK_LINK, "href" | "url", Some(v)) => {
            let hn = find_link_child(tree, nid, SK_LINK_HREF).ok_or(EditError::NotFound)?;
            set_node_value(tree, hn, v)?;
            Ok(hn)
        }
        (SK_LINK, "title", Some(v)) => {
            set_link_title(tree, nid, &value_spec_to_string(&v)?)?;
            Ok(nid)
        }
        (SK_LINK, "title", None) => {
            delete_link_title(tree, nid)?;
            Ok(nid)
        }
        (SK_LIST_ITEM | SK_TASK_CHECK, "checked" | "data-task", val)
            if val.is_some() || attr == "checked" || allow_data_task_delete =>
        {
            let ck = if kind == SK_TASK_CHECK {
                nid
            } else {
                find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?
            };
            let b = match val {
                Some(ValueSpec::String(s)) if attr == "checked" && s.is_empty() => true,
                Some(v) => parse_task_bool(&v)?,
                None => false,
            };
            set_task_check_value(tree, ck, b)?;
            Ok(ck)
        }
        (SK_CODE_BLOCK, "lang" | "data-lang", val) => {
            let ln =
                first_direct_child_of_kind(tree, nid, SK_CODE_LANG).ok_or(EditError::NotFound)?;
            set_node_value(
                tree,
                ln,
                val.unwrap_or_else(|| ValueSpec::String(String::new())),
            )?;
            Ok(ln)
        }
        (SK_SECTION, "data-title", Some(v)) => {
            let ht = section_heading_text_node(tree, nid).ok_or(EditError::NotFound)?;
            set_node_value(tree, ht, v)?;
            Ok(ht)
        }
        (SK_FRONTMATTER, "lang", Some(v)) => {
            set_frontmatter_lang(tree, nid, &value_spec_to_string(&v)?)?;
            Ok(nid)
        }
        _ => Err(EditError::InvalidTarget),
    }
}

// ---------------------------------------------------------------------------
// Core Mutation Entry Points Shared by Driver & Ops/Edit Bridge
// ---------------------------------------------------------------------------

pub(crate) fn apply_md_set(
    tree: &mut CstTree,
    target: MdTarget,
    value: ValueSpec,
) -> Result<(), EditError> {
    match target {
        MdTarget::TaskAttr { check, attr } => {
            mutate_md_attr(tree, check, attr, Some(value), false)?;
            Ok(())
        }
        MdTarget::LinkAttr { link, attr } => {
            mutate_md_attr(tree, link, attr, Some(value), false)?;
            Ok(())
        }
        MdTarget::FmLang(fm_nid) => {
            mutate_md_attr(tree, fm_nid, "lang", Some(value), false)?;
            Ok(())
        }
        MdTarget::Sections(_) | MdTarget::Tables(_) | MdTarget::Tasks(_) | MdTarget::Links(_) => {
            Err(EditError::InvalidTarget)
        }
        MdTarget::ListItemText(li_nid) => {
            set_list_item_text(tree, li_nid, &value_spec_to_string(&value)?)
        }
        MdTarget::Node(nid) => set_node_value(tree, nid, value),
    }
}

pub(super) fn set_node_value(
    tree: &mut CstTree,
    nid: NodeId,
    value: ValueSpec,
) -> Result<(), EditError> {
    let kind = tree.kind_of(nid).ok_or(EditError::InvalidTarget)?;
    if let ValueSpec::Raw(raw) = &value
        && canonical_decimal(raw.as_bytes()).is_none()
        && !matches!(kind, SK_FM_BODY | SK_CODE_BODY)
    {
        return replace_node_raw(tree, nid, raw);
    }
    match kind {
        SK_FRONTMATTER => {
            let info = frontmatter_info(tree).ok_or(EditError::NotFound)?;
            match value {
                ValueSpec::String(s) | ValueSpec::Raw(s) => {
                    set_frontmatter_body(tree, info, s.into_bytes())
                }
                _ => Err(EditError::UnspellableValue),
            }
        }
        SK_FM_BODY => {
            let info = frontmatter_info(tree).ok_or(EditError::NotFound)?;
            let s = value_spec_to_string(&value)?;
            set_frontmatter_body(tree, info, s.into_bytes())
        }
        SK_HEADING => {
            let ht = first_direct_child_of_kind(tree, nid, SK_HEADING_TEXT)
                .ok_or(EditError::InvalidTarget)?;
            set_node_value(tree, ht, value)
        }
        SK_HEADING_TEXT => {
            let s = value_spec_to_string(&value)?;
            let mut clean = s.replace(['\r', '\n'], " ");
            if !clean.is_empty()
                && !clean.starts_with([' ', '\t'])
                && let Ok((parent, slot)) = node_parent_and_slot(tree, nid)
                && tree
                    .node(parent)
                    .is_some_and(|n| n.syntax_kind() == SK_HEADING && (n.meta & (1 << 8)) == 0)
                && slot > 0
                && let Some(prev_tok) = tree.children_of(parent)[slot - 1].as_token()
                && !tree
                    .token_bytes(prev_tok)
                    .last()
                    .is_some_and(|&b| matches!(b, b' ' | b'\t'))
            {
                clean.insert(0, ' ');
            }
            if node_text_string(tree, nid) == clean {
                return Ok(());
            }
            replace_node_with_text(tree, nid, clean.as_bytes())
        }
        SK_SECTION => match value {
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    match k.as_str() {
                        "heading" | "title" | "@data-title" => {
                            let ht =
                                section_heading_text_node(tree, nid).ok_or(EditError::NotFound)?;
                            set_node_value(tree, ht, v)?;
                        }
                        "body" | "content" | "#text" => {
                            let bn = section_body_node(tree, nid).ok_or(EditError::NotFound)?;
                            set_section_body(tree, bn, &value_spec_to_string(&v)?)?;
                        }
                        _ => {}
                    }
                }
                Ok(())
            }
            other => {
                let bn = section_body_node(tree, nid).ok_or(EditError::InvalidTarget)?;
                set_section_body(tree, bn, &value_spec_to_string(&other)?)
            }
        },
        SK_SECTION_BODY => set_section_body(tree, nid, &value_spec_to_string(&value)?),
        SK_TABLE => match value {
            ValueSpec::Object(members) => apply_object_step_members(tree, nid, members),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_HEAD | SK_TABLE_BODY => match value {
            ValueSpec::Object(members) => apply_object_step_members(tree, nid, members),
            ValueSpec::Array(items) => set_direct_children_array(tree, nid, SK_TABLE_ROW, items),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_ROW => match value {
            ValueSpec::Object(members) => apply_object_step_members(tree, nid, members),
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_CELL => match value {
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => set_inline_container_object(tree, nid, members),
            other => {
                let s = value_spec_to_string(&other)?;
                let escaped = escape_table_cell(&s);
                if node_text_string(tree, nid).as_bytes() == escaped.as_slice() {
                    return Ok(());
                }
                replace_node_with_text(tree, nid, &escaped)
            }
        },
        SK_LIST => match value {
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    if k == "li"
                        && let Some(first_li) = first_direct_child_of_kind(tree, nid, SK_LIST_ITEM)
                    {
                        set_node_value(tree, first_li, v)?;
                    }
                }
                Ok(())
            }
            ValueSpec::Array(items) => set_direct_children_array(tree, nid, SK_LIST_ITEM, items),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TASK_CHECK => match value {
            ValueSpec::Object(members) => {
                let checked = members.iter().find_map(|(k, v)| {
                    matches!(k.as_str(), "@checked" | "checked" | "@data-task").then(|| {
                        if matches!(v, ValueSpec::String(s) if s.is_empty()) {
                            true
                        } else {
                            parse_task_bool(v).unwrap_or(true)
                        }
                    })
                });
                set_task_check_value(tree, nid, checked.unwrap_or(false))
            }
            other => set_task_check_value(tree, nid, parse_task_bool(&other)?),
        },
        SK_LIST_ITEM => match value {
            ValueSpec::Bool(b) => {
                let ck = find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?;
                set_task_check_value(tree, ck, b)
            }
            ValueSpec::String(ref s) if find_task_check(tree, nid).is_some() => {
                if let Some(b) = parse_task_bool_str(s, false) {
                    let ck = find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?;
                    set_task_check_value(tree, ck, b)
                } else {
                    set_list_item_text(tree, nid, s)
                }
            }
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => {
                let mut saw_checkbox = false;
                for (k, v) in &members {
                    match k.as_str() {
                        "checked" | "@checked" | "@data-task" => {
                            let ck = find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?;
                            set_task_check_value(tree, ck, parse_task_bool(v)?)?;
                            saw_checkbox = true;
                        }
                        "input" if !saw_checkbox => {
                            if let Some(ck) = find_task_check(tree, nid) {
                                set_node_value(tree, ck, v.clone())?;
                                saw_checkbox = true;
                            }
                        }
                        "a" => {
                            if let Some(ln) = first_descendant_of_kind(tree, nid, SK_LINK) {
                                set_node_value(tree, ln, v.clone())?;
                            }
                        }
                        _ => {}
                    }
                }
                for (k, v) in members {
                    if matches!(k.as_str(), "text" | "#text")
                        && first_descendant_of_kind(tree, nid, SK_LINK).is_none()
                    {
                        let want = value_spec_to_string(&v)?;
                        let cur_full = node_text_string(tree, nid);
                        let cur_body = cur_full
                            .split_once("] ")
                            .map_or(cur_full.as_str(), |(_, rest)| rest)
                            .trim_end_matches(['\r', '\n']);
                        if cur_body != want.trim_end_matches(['\r', '\n']) {
                            set_list_item_text(tree, nid, &want)?;
                        }
                    }
                }
                Ok(())
            }
            other => set_list_item_text(tree, nid, &value_spec_to_string(&other)?),
        },
        SK_LINK => match value {
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    match k.as_str() {
                        "href" | "@href" | "url" => {
                            let hn = find_link_child(tree, nid, SK_LINK_HREF)
                                .ok_or(EditError::NotFound)?;
                            set_node_value(tree, hn, v)?;
                        }
                        "text" | "#text" | "label" => {
                            let tn = find_link_child(tree, nid, SK_LINK_TEXT)
                                .ok_or(EditError::NotFound)?;
                            set_node_value(tree, tn, v)?;
                        }
                        "title" | "@title" => {
                            set_link_title(tree, nid, &value_spec_to_string(&v)?)?;
                        }
                        _ => {}
                    }
                }
                Ok(())
            }
            other => {
                if let Some(tn) = find_link_child(tree, nid, SK_LINK_TEXT) {
                    set_node_value(tree, tn, other)
                } else if let Some(hn) = find_link_child(tree, nid, SK_LINK_HREF) {
                    set_node_value(tree, hn, other)
                } else {
                    Err(EditError::InvalidTarget)
                }
            }
        },
        SK_LINK_TEXT => {
            let s = value_spec_to_string(&value)?;
            replace_first_token(tree, nid, escape_link_text(&s)?)
        }
        SK_LINK_HREF => {
            let s = value_spec_to_string(&value)?;
            let was_angle = tree.node(nid).is_some_and(|n| n.meta == 1);
            let is_autolink = tree
                .node(tree.parent_of(nid))
                .is_some_and(|n| n.syntax_kind() == SK_LINK && n.meta == 1);
            replace_first_token(tree, nid, format_link_href(&s, was_angle, is_autolink)?)
        }
        SK_LINK_TITLE => set_existing_link_title(tree, nid, &value_spec_to_string(&value)?),
        SK_PARAGRAPH => match value {
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => set_inline_container_object(tree, nid, members),
            other => {
                let s = value_spec_to_string(&other)?;
                if node_text_string(tree, nid) == s {
                    return Ok(());
                }
                replace_node_with_text(tree, nid, s.as_bytes())
            }
        },
        SK_CODE_LANG => {
            let s = value_spec_to_string(&value)?;
            let parent = tree.parent_of(nid);
            let fence_char = tree.node(parent).map_or(0, |n| n.meta as u8);
            if s.contains(['\n', '\r']) || (fence_char == b'`' && s.contains('`')) {
                return Err(EditError::UnspellableValue);
            }
            replace_first_token(tree, nid, s.into_bytes())
        }
        SK_CODE_BLOCK => {
            let body_nid = first_direct_child_of_kind(tree, nid, SK_CODE_BODY)
                .ok_or(EditError::InvalidTarget)?;
            set_node_value(tree, body_nid, value)
        }
        SK_CODE_BODY => {
            let raw_str = value_spec_to_string(&value)?;
            let eol = detect_eol(tree.source().as_bytes());
            let parent = tree.parent_of(nid);
            let fence_char = tree.node(parent).map_or(0, |n| n.meta as u8);
            if fence_char == b' ' {
                return replace_first_token(tree, nid, indent_code_body(&raw_str, eol));
            }
            let mut s = raw_str.into_bytes();
            if !s.is_empty() && !s.ends_with(b"\n") {
                s.extend_from_slice(eol);
            }
            let mut fence_updates = Vec::new();
            if matches!(fence_char, b'`' | b'~') {
                let max_close = max_run_len(&s, fence_char);
                if max_close >= 3 {
                    let parent_kids = tree.children_of(parent);
                    let open_tok = parent_kids.first().and_then(|c| c.as_token());
                    let close_tok = parent_kids
                        .last()
                        .and_then(|c| c.as_token())
                        .filter(|&ct| Some(ct) != open_tok);
                    let Some(ot) = open_tok else {
                        return Err(EditError::UnspellableValue);
                    };
                    let (open_len, new_open) =
                        replace_fence_run(tree.token_bytes(ot), fence_char, max_close + 1)
                            .ok_or(EditError::UnspellableValue)?;
                    if max_close >= open_len {
                        fence_updates.push((ot, new_open));
                        if let Some(ct) = close_tok {
                            let (_, new_close) =
                                replace_fence_run(tree.token_bytes(ct), fence_char, max_close + 1)
                                    .ok_or(EditError::UnspellableValue)?;
                            fence_updates.push((ct, new_close));
                        }
                    }
                }
            }
            let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
            BatchEditor::run(tree, |ed| {
                for (ft, nb) in fence_updates {
                    ed.replace_token_bytes_in(parent, ft, nb);
                }
                ed.replace_token_bytes_in(nid, tok, s);
                Ok(())
            })
        }
        _ => Err(EditError::InvalidTarget),
    }
}

pub(super) fn replace_node_raw(
    tree: &mut CstTree,
    nid: NodeId,
    raw: &str,
) -> Result<(), EditError> {
    let kind = tree.kind_of(nid).ok_or(EditError::InvalidTarget)?;
    if kind == SK_MD_DOC || kind == SK::ROOT {
        return Err(EditError::InvalidTarget);
    }
    replace_node_with_text(tree, nid, raw.as_bytes())
}

pub(crate) fn apply_md_delete(tree: &mut CstTree, target: MdTarget) -> Result<(), EditError> {
    match target {
        MdTarget::TaskAttr { check, attr } => {
            mutate_md_attr(tree, check, attr, None, true)?;
            Ok(())
        }
        MdTarget::LinkAttr { link, attr } => {
            mutate_md_attr(tree, link, attr, None, false)?;
            Ok(())
        }
        MdTarget::FmLang(_)
        | MdTarget::Sections(_)
        | MdTarget::Tables(_)
        | MdTarget::Tasks(_)
        | MdTarget::Links(_) => Err(EditError::InvalidTarget),
        MdTarget::ListItemText(li_nid) => set_list_item_text(tree, li_nid, ""),
        MdTarget::Node(nid) => delete_node(tree, nid),
    }
}

pub(super) fn delete_node(tree: &mut CstTree, nid: NodeId) -> Result<(), EditError> {
    let kind = tree.kind_of(nid).ok_or(EditError::InvalidTarget)?;
    match kind {
        SK::ROOT | SK_MD_DOC => Err(EditError::InvalidTarget),
        SK_TASK_CHECK => set_task_check_value(tree, nid, false),
        SK_LINK_TITLE => delete_link_title(tree, tree.parent_of(nid)),
        SK_SECTION_BODY => set_section_body(tree, nid, ""),
        SK_TABLE_CELL => set_node_value(tree, nid, ValueSpec::String(String::new())),
        _ => {
            let (parent, slot) =
                node_parent_and_slot(tree, nid).map_err(|_| EditError::InvalidTarget)?;
            let mut end_slot = slot + 1;
            if kind == SK_FRONTMATTER
                && let Some(next_tok) = tree
                    .children_of(parent)
                    .get(end_slot)
                    .and_then(|c| c.as_token())
                && tree
                    .token_bytes(next_tok)
                    .iter()
                    .all(|b| b.is_ascii_whitespace())
            {
                end_slot += 1;
            }
            BatchEditor::run(tree, |ed| {
                ed.splice_children(parent, slot..end_slot, Vec::new());
                Ok(())
            })
        }
    }
}

fn insert_table_row(
    tree: &mut CstTree,
    nid: NodeId,
    pos: Position,
    spec: InsertSpec,
) -> Result<NodeId, EditError> {
    let table_nid = if is_kind(tree, nid, SK_TABLE) {
        nid
    } else if is_kind(tree, nid, SK_TABLE_BODY) {
        tree.parent_of(nid)
    } else {
        return Err(EditError::InvalidTarget);
    };
    let head_nid = first_direct_child_of_kind(tree, table_nid, SK_TABLE_HEAD)
        .ok_or(EditError::InvalidTarget)?;
    let head_row =
        first_direct_child_of_kind(tree, head_nid, SK_TABLE_ROW).ok_or(EditError::InvalidTarget)?;
    let headers: Vec<String> = tree
        .children_of(head_row)
        .iter()
        .filter_map(|c| c.as_node())
        .filter(|&n| is_kind(tree, n, SK_TABLE_CELL))
        .map(|n| String::from(node_text_string(tree, n).trim()))
        .collect();
    if headers.is_empty() {
        return Err(EditError::InvalidTarget);
    }
    let cells: Vec<String> = match spec {
        InsertSpec::Item(ValueSpec::Array(items)) => {
            let mut out = Vec::with_capacity(headers.len());
            for i in 0..headers.len() {
                let s = items
                    .get(i)
                    .map(value_spec_to_string)
                    .transpose()?
                    .unwrap_or_default();
                out.push(s);
            }
            out
        }
        InsertSpec::Item(ValueSpec::Object(members)) => {
            let mut out = vec![String::new(); headers.len()];
            for (k, v) in members {
                let s = value_spec_to_string(&v)?;
                if let Some(idx) = headers
                    .iter()
                    .position(|h| h == &k || h.eq_ignore_ascii_case(&k))
                {
                    out[idx] = s;
                }
            }
            out
        }
        _ => return Err(EditError::UnspellableValue),
    };
    let eol = detect_eol(tree.source().as_bytes());
    let mut row_bytes = Vec::new();
    row_bytes.extend_from_slice(b"|");
    for c in &cells {
        row_bytes.extend_from_slice(b" ");
        row_bytes.extend_from_slice(&escape_table_cell(c));
        row_bytes.extend_from_slice(b" |");
    }

    let existing_body = first_direct_child_of_kind(tree, table_nid, SK_TABLE_BODY);
    let mut new_row = NodeId::NONE;
    if let Some(body_nid) = existing_body {
        let kids = tree.children_of(body_nid);
        let row_slots: Vec<usize> = kids
            .iter()
            .enumerate()
            .filter_map(|(i, c)| {
                c.as_node()
                    .filter(|&n| is_kind(tree, n, SK_TABLE_ROW))
                    .map(|_| i)
            })
            .collect();
        let mut insert_slot = resolve_insert_slot(kids, &row_slots, pos, false)?;
        let after_row = matches!(pos, Position::Last | Position::After(_))
            || (matches!(pos, Position::At(i) if i >= row_slots.len()));
        if after_row
            && let Some(next_tok) = kids.get(insert_slot).and_then(|c| c.as_token())
            && tree
                .token_bytes(next_tok)
                .iter()
                .all(|&b| matches!(b, b'\r' | b'\n'))
        {
            insert_slot += 1;
        }
        let needs_lead_eol = insert_slot > 0 && {
            let prev_ends_nl = match kids[insert_slot - 1].as_token() {
                Some(t) => tree.token_bytes(t).ends_with(b"\n"),
                None => kids[insert_slot - 1]
                    .as_node()
                    .is_some_and(|n| node_ends_with_nl(tree, n)),
            };
            !prev_ends_nl
        };
        let needs_trail_eol = insert_slot < kids.len() || !needs_lead_eol;
        BatchEditor::run(tree, |ed| {
            let mut spliced = Vec::with_capacity(3);
            if needs_lead_eol {
                spliced.push(ChildId::token(ed.alloc_synth_token(
                    TK::SCALAR,
                    0,
                    eol,
                    &[],
                    &[],
                )?)?);
            }
            let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &row_bytes, &[], &[])?)?;
            let rn = ed.alloc_synth_node(SK_TABLE_ROW, 0, 0, &[tok])?;
            spliced.push(ChildId::node(rn)?);
            if needs_trail_eol {
                spliced.push(ChildId::token(ed.alloc_synth_token(
                    TK::SCALAR,
                    0,
                    eol,
                    &[],
                    &[],
                )?)?);
            }
            ed.splice_children(body_nid, insert_slot..insert_slot, spliced);
            new_row = rn;
            Ok(())
        })?;
    } else {
        let head_slot = tree
            .children_of(table_nid)
            .iter()
            .position(|c| c.as_node() == Some(head_nid))
            .ok_or(EditError::InvalidTarget)?;
        let insert_slot = tree.children_of(table_nid).len();
        let needs_lead_eol = !node_ends_with_nl(tree, table_nid) && head_slot < insert_slot;
        BatchEditor::run(tree, |ed| {
            let mut body_children = Vec::with_capacity(3);
            if needs_lead_eol {
                body_children.push(ChildId::token(ed.alloc_synth_token(
                    TK::SCALAR,
                    0,
                    eol,
                    &[],
                    &[],
                )?)?);
            }
            let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &row_bytes, &[], &[])?)?;
            let rn = ed.alloc_synth_node(SK_TABLE_ROW, 0, 0, &[tok])?;
            body_children.push(ChildId::node(rn)?);
            body_children.push(ChildId::token(ed.alloc_synth_token(
                TK::SCALAR,
                0,
                eol,
                &[],
                &[],
            )?)?);
            let bn = ed.alloc_synth_node(SK_TABLE_BODY, 0, 0, &body_children)?;
            ed.splice_children(
                table_nid,
                insert_slot..insert_slot,
                vec![ChildId::node(bn)?],
            );
            new_row = rn;
            Ok(())
        })?;
    }
    Ok(new_row)
}

pub(crate) fn apply_md_insert(
    tree: &mut CstTree,
    target: MdTarget,
    pos: Position,
    spec: InsertSpec,
) -> Result<NodeId, EditError> {
    match target {
        MdTarget::Sections(scope) => insert_section(tree, scope, pos, spec),
        MdTarget::Node(nid) => {
            let kind = tree.kind_of(nid).ok_or(EditError::InvalidTarget)?;
            match kind {
                SK_MD_DOC => match &spec {
                    InsertSpec::Member { key, value } if key == "frontmatter" => {
                        let body = match value {
                            ValueSpec::String(s) | ValueSpec::Raw(s) => s.as_bytes().to_vec(),
                            ValueSpec::Object(ms) if ms.is_empty() => Vec::new(),
                            _ => return Err(EditError::UnspellableValue),
                        };
                        insert_new_frontmatter(tree, "yaml", body)
                    }
                    _ => insert_section(tree, nid, pos, spec),
                },
                SK_SECTION => insert_section(tree, nid, pos, spec),
                SK_TABLE | SK_TABLE_BODY => insert_table_row(tree, nid, pos, spec),
                SK_LINK | SK_TASK_CHECK | SK_LIST_ITEM => match spec {
                    InsertSpec::Member { key, value } => {
                        let attr = key.strip_prefix('@').unwrap_or(&key);
                        mutate_md_attr(tree, nid, attr, Some(value), false)
                    }
                    _ => Err(EditError::InvalidTarget),
                },
                _ => Err(EditError::InvalidTarget),
            }
        }
        _ => Err(EditError::InvalidTarget),
    }
}

pub(crate) fn apply_md_set_fact(
    tree: &mut CstTree,
    target: MdTarget,
    fact: FactEdit,
) -> Result<(), EditError> {
    let nid = md_target_node(tree, target)?;
    let FactEdit::XmlAttr { name, value } = fact else {
        return Err(EditError::InvalidTarget);
    };
    mutate_md_attr(tree, nid, &name, Some(ValueSpec::String(value)), false)?;
    Ok(())
}

pub(crate) fn apply_md_delete_fact(
    tree: &mut CstTree,
    target: MdTarget,
    selector: FactSelector,
) -> Result<(), EditError> {
    let nid = md_target_node(tree, target)?;
    let FactSelector::XmlAttr(name) = selector else {
        return Err(EditError::InvalidTarget);
    };
    mutate_md_attr(tree, nid, &name, None, false)?;
    Ok(())
}
