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
use crate::model::cst::helpers::canonical_decimal;
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};

use super::super::write::{push_escaped_cell_inner, push_escaped_title_quoted};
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
    node_text_string, parent_and_slot, set_frontmatter_body, validate_frontmatter_body,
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

fn parse_task_bool(value: &ValueSpec) -> Result<bool, EditError> {
    match value {
        ValueSpec::Bool(b) => Ok(*b),
        ValueSpec::String(s) => match s.trim().to_ascii_lowercase().as_str() {
            "true" | "x" | "checked" | "1" | "" => Ok(true),
            "false" | "unchecked" | "0" => Ok(false),
            _ => Err(EditError::UnspellableValue),
        },
        ValueSpec::Null => Ok(false),
        _ => Err(EditError::UnspellableValue),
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
    let mut backslashes = 0usize;
    for &b in bytes {
        match b {
            b'\\' => {
                out.push(b'\\');
                out.push(b'\\');
                backslashes += 1;
            }
            b'[' | b']' => {
                let _ = backslashes;
                out.push(b'\\');
                out.push(b);
                backslashes = 0;
            }
            _ => {
                out.push(b);
                backslashes = 0;
            }
        }
    }
    Ok(out)
}

fn max_closing_fence_run(body: &[u8], fence_char: u8) -> usize {
    let mut max_run = 0usize;
    let mut i = 0usize;
    while i < body.len() {
        let line_start = i;
        let line_end = body[i..]
            .iter()
            .position(|&b| b == b'\n' || b == b'\r')
            .map_or(body.len(), |r| i + r);
        let mut p = line_start;
        while p < line_end && body[p] == b' ' {
            p += 1;
        }
        let run_start = p;
        while p < line_end && body[p] == fence_char {
            p += 1;
        }
        let run = p - run_start;
        if run >= 3 && body[p..line_end].iter().all(|&b| matches!(b, b' ' | b'\t')) {
            max_run = max_run.max(run);
        }
        i = line_end;
        if i < body.len() {
            if body[i] == b'\r' && body.get(i + 1) == Some(&b'\n') {
                i += 2;
            } else {
                i += 1;
            }
        }
    }
    max_run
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

fn push_angle_dest_escaped(out: &mut Vec<u8>, url: &str) {
    let bytes = url.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if matches!(b, b'<' | b'>') {
            out.push(b'\\');
        } else if b == b'\\' {
            let next = bytes.get(i + 1).copied();
            if next.is_none() || matches!(next, Some(b'<' | b'>' | b'\\')) {
                out.push(b'\\');
            }
        }
        out.push(b);
    }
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
    let needs_angles = url.is_empty()
        || url.ends_with('\\')
        || url
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7F || matches!(b, b'(' | b')' | b'<' | b'>'));
    if was_angle_bracketed {
        let mut out = Vec::with_capacity(url.len());
        push_angle_dest_escaped(&mut out, url);
        Ok(out)
    } else if needs_angles {
        let mut out = Vec::with_capacity(url.len() + 2);
        out.push(b'<');
        push_angle_dest_escaped(&mut out, url);
        out.push(b'>');
        Ok(out)
    } else {
        Ok(url.as_bytes().to_vec())
    }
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

fn set_link_title(tree: &mut CstTree, link_nid: NodeId, title: &str) -> Result<(), EditError> {
    if let Some(tn) = find_link_child(tree, link_nid, SK_LINK_TITLE) {
        let qch = tree.node(tn).map_or(b'"', |n| (n.meta & 0xFF) as u8);
        let q = if matches!(qch, b'"' | b'\'' | b'(') {
            qch
        } else {
            b'"'
        };
        let tok = tree.first_token(tn).ok_or(EditError::InvalidTarget)?;
        let escaped = escape_link_title(title, q);
        return BatchEditor::run(tree, |ed| {
            ed.replace_token_bytes_in(tn, tok, escaped);
            Ok(())
        });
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
    let (_, slot) = parent_and_slot(tree, tn).ok_or(EditError::InvalidTarget)?;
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
    let has_following = if let Some((parent, slot)) = parent_and_slot(tree, sec_nid) {
        tree.children_of(parent)[slot + 1..].iter().any(|c| {
            c.as_node().is_some_and(|n| is_kind(tree, n, SK_SECTION))
                || c.as_token()
                    .is_some_and(|t| !tree.token_bytes(t).iter().all(|b| b.is_ascii_whitespace()))
        })
    } else {
        false
    };
    let bytes = frame_section_body(new_body, eol, has_following);
    let child_len = tree.children_of(body_nid).len();
    BatchEditor::run(tree, |ed| {
        let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &bytes, &[], &[])?)?;
        ed.splice_children(body_nid, 0..child_len, vec![tok]);
        Ok(())
    })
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
pub(crate) fn insert_section(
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

    let existing_secs: Vec<(usize, NodeId)> = tree
        .children_of(container)
        .iter()
        .enumerate()
        .filter_map(|(slot, c)| {
            c.as_node()
                .filter(|&n| is_kind(tree, n, SK_SECTION))
                .map(|n| (slot, n))
        })
        .collect();
    let total_children = tree.children_of(container).len();
    let insert_slot = match pos {
        Position::First => existing_secs.first().map_or(0, |&(s, _)| s),
        Position::Last => total_children,
        Position::At(i) => {
            if i < existing_secs.len() {
                existing_secs[i].0
            } else if i == existing_secs.len() {
                total_children
            } else {
                return Err(EditError::NotFound);
            }
        }
        Position::Before(cid) => {
            let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
            existing_secs
                .iter()
                .find(|&&(_, n)| n == nid)
                .map(|&(s, _)| s)
                .ok_or(EditError::NotFound)?
        }
        Position::After(cid) => {
            let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
            existing_secs
                .iter()
                .find(|&&(_, n)| n == nid)
                .map(|&(s, _)| s + 1)
                .ok_or(EditError::NotFound)?
        }
    };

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
// Minimal Surgical Frontmatter Fallback (ONLY when fmt-yaml or fmt-config is disabled)
// ---------------------------------------------------------------------------

#[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
mod fm_fallback {
    use super::*;
    use crate::formats::markdown::cst::FrontmatterInfo;
    use crate::kern::markdown as kern_md;
    use crate::model::cst::CstLimitError;

    pub(super) fn format_fm_scalar(lang: &str, value: &ValueSpec) -> Result<String, EditError> {
        match value {
            ValueSpec::Null => Ok(String::from(if lang == "toml" { "\"\"" } else { "null" })),
            ValueSpec::Bool(b) => Ok(String::from(if *b { "true" } else { "false" })),
            ValueSpec::Int(i) => Ok(format!("{i}")),
            ValueSpec::Float(f) if f.is_finite() => Ok(format!("{f}")),
            ValueSpec::String(s) => {
                let needs_quote = lang == "toml"
                    || lang == "json"
                    || s.is_empty()
                    || s.starts_with([
                        ' ', '\t', '-', '?', ':', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>',
                        '\'', '"', '%', '@', '`',
                    ])
                    || s.ends_with([' ', '\t', ':'])
                    || s.contains(['\n', '\r', '#'])
                    || s.contains(": ")
                    || matches!(
                        s.to_ascii_lowercase().as_str(),
                        "true"
                            | "false"
                            | "null"
                            | "~"
                            | "yes"
                            | "no"
                            | "on"
                            | "off"
                            | "---"
                            | "..."
                    );
                if needs_quote {
                    let mut out = String::with_capacity(s.len() + 2);
                    out.push('"');
                    for ch in s.chars() {
                        match ch {
                            '"' => out.push_str("\\\""),
                            '\\' => out.push_str("\\\\"),
                            '\n' => out.push_str("\\n"),
                            '\r' => out.push_str("\\r"),
                            '\t' => out.push_str("\\t"),
                            c => out.push(c),
                        }
                    }
                    out.push('"');
                    Ok(out)
                } else {
                    Ok(s.clone())
                }
            }
            ValueSpec::Array(items) => {
                let mut out = String::from("[");
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push_str(", ");
                    }
                    out.push_str(&format_fm_scalar(lang, item)?);
                }
                out.push(']');
                Ok(out)
            }
            _ => Err(EditError::UnspellableValue),
        }
    }

    fn find_kv_line(body: &str, key: &str, is_toml: bool) -> Option<(usize, usize, usize, usize)> {
        let sep = if is_toml { b'=' } else { b':' };
        let bytes = body.as_bytes();
        let mut pos = 0usize;
        while pos < bytes.len() {
            let ls = kern_md::scan_line_end(&bytes[pos..]);
            let line_end = pos + ls.content_len;
            let next_pos = pos + ls.total_len;
            let line = &body[pos..line_end];
            let trimmed = line.trim_start();
            if !trimmed.is_empty() && !trimmed.starts_with('#') && !line.starts_with([' ', '\t']) {
                if is_toml && trimmed.starts_with('[') {
                    break;
                }
                if let Some(sep_rel) = line.as_bytes().iter().position(|&b| b == sep) {
                    let raw_k = line[..sep_rel].trim();
                    let unq_k = raw_k
                        .strip_prefix('"')
                        .and_then(|s| s.strip_suffix('"'))
                        .or_else(|| raw_k.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                        .unwrap_or(raw_k);
                    if unq_k == key {
                        let mut vs = pos + sep_rel + 1;
                        while vs < line_end && matches!(bytes[vs], b' ' | b'\t') {
                            vs += 1;
                        }
                        let mut ve = line_end;
                        while ve > vs && matches!(bytes[ve - 1], b' ' | b'\t') {
                            ve -= 1;
                        }
                        return Some((pos, next_pos, vs, ve));
                    }
                }
            }
            if ls.total_len == 0 {
                break;
            }
            pos = next_pos;
        }
        None
    }

    pub(crate) fn surgical_fm_has_key(tree: &CstTree, info: FrontmatterInfo, key: &str) -> bool {
        if info.lang == "json" {
            return false;
        }
        let body = frontmatter_body_bytes(tree, info);
        core::str::from_utf8(&body)
            .is_ok_and(|s| find_kv_line(s, key, info.lang == "toml").is_some())
    }

    pub(crate) fn surgical_fm_set(
        tree: &mut CstTree,
        info: FrontmatterInfo,
        key: &str,
        value: &ValueSpec,
    ) -> Result<(), EditError> {
        if info.lang == "json" {
            return Err(EditError::InvalidTarget);
        }
        let body = frontmatter_body_bytes(tree, info);
        let body_str = core::str::from_utf8(&body)
            .map_err(|_| EditError::Limit(CstLimitError::InvalidUtf8))?;
        let (_, _, vs, ve) =
            find_kv_line(body_str, key, info.lang == "toml").ok_or(EditError::NotFound)?;
        let formatted = format_fm_scalar(info.lang, value)?;
        let mut next = Vec::with_capacity(body.len() + formatted.len());
        next.extend_from_slice(&body[..vs]);
        next.extend_from_slice(formatted.as_bytes());
        next.extend_from_slice(&body[ve..]);
        set_frontmatter_body(tree, info, next)
    }

    pub(crate) fn surgical_fm_insert(
        tree: &mut CstTree,
        info: FrontmatterInfo,
        key: &str,
        value: &ValueSpec,
    ) -> Result<(), EditError> {
        if info.lang == "json" {
            return Err(EditError::InvalidTarget);
        }
        let body = frontmatter_body_bytes(tree, info);
        let body_str = core::str::from_utf8(&body)
            .map_err(|_| EditError::Limit(CstLimitError::InvalidUtf8))?;
        let is_toml = info.lang == "toml";
        if find_kv_line(body_str, key, is_toml).is_some() {
            return surgical_fm_set(tree, info, key, value);
        }
        let formatted = format_fm_scalar(info.lang, value)?;
        let mut next = body;
        if !next.is_empty() && !next.ends_with(b"\n") {
            next.extend_from_slice(info.eol);
        }
        next.extend_from_slice(key.as_bytes());
        next.extend_from_slice(if is_toml { b" = " } else { b": " });
        next.extend_from_slice(formatted.as_bytes());
        next.extend_from_slice(info.eol);
        set_frontmatter_body(tree, info, next)
    }

    pub(crate) fn surgical_fm_delete(
        tree: &mut CstTree,
        info: FrontmatterInfo,
        key: &str,
    ) -> Result<(), EditError> {
        if info.lang == "json" {
            return Err(EditError::InvalidTarget);
        }
        let body = frontmatter_body_bytes(tree, info);
        let body_str = core::str::from_utf8(&body)
            .map_err(|_| EditError::Limit(CstLimitError::InvalidUtf8))?;
        let (ls, le, _, _) =
            find_kv_line(body_str, key, info.lang == "toml").ok_or(EditError::NotFound)?;
        let mut next = Vec::with_capacity(body.len());
        next.extend_from_slice(&body[..ls]);
        next.extend_from_slice(&body[le..]);
        set_frontmatter_body(tree, info, next)
    }
}

#[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
pub(crate) use fm_fallback::{
    surgical_fm_delete, surgical_fm_has_key, surgical_fm_insert, surgical_fm_set,
};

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
        (SK_LIST_ITEM | SK_TASK_CHECK, "checked" | "data-task", Some(v)) => {
            let ck = if kind == SK_TASK_CHECK {
                nid
            } else {
                find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?
            };
            let b = if attr == "checked" && matches!(&v, ValueSpec::String(s) if s.is_empty()) {
                true
            } else {
                parse_task_bool(&v)?
            };
            set_task_check_value(tree, ck, b)?;
            Ok(ck)
        }
        (SK_LIST_ITEM | SK_TASK_CHECK, "checked", None) => {
            let ck = if kind == SK_TASK_CHECK {
                nid
            } else {
                find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?
            };
            set_task_check_value(tree, ck, false)?;
            Ok(ck)
        }
        (SK_LIST_ITEM | SK_TASK_CHECK, "data-task", None) if allow_data_task_delete => {
            let ck = if kind == SK_TASK_CHECK {
                nid
            } else {
                find_task_check(tree, nid).ok_or(EditError::InvalidTarget)?
            };
            set_task_check_value(tree, ck, false)?;
            Ok(ck)
        }
        (SK_CODE_BLOCK, "lang" | "data-lang", Some(v)) => {
            let ln =
                first_direct_child_of_kind(tree, nid, SK_CODE_LANG).ok_or(EditError::NotFound)?;
            set_node_value(tree, ln, v)?;
            Ok(ln)
        }
        (SK_CODE_BLOCK, "lang" | "data-lang", None) => {
            let ln =
                first_direct_child_of_kind(tree, nid, SK_CODE_LANG).ok_or(EditError::NotFound)?;
            set_node_value(tree, ln, ValueSpec::String(String::new()))?;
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
                #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                ValueSpec::Object(members) => {
                    for (k, v) in members {
                        if k == "#text" {
                            set_frontmatter_body(
                                tree,
                                info,
                                value_spec_to_string(&v)?.into_bytes(),
                            )?;
                        } else if !k.starts_with('@') {
                            surgical_fm_insert(tree, info, &k, &v)?;
                        }
                    }
                    Ok(())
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
                && let Some((parent, slot)) = parent_and_slot(tree, nid)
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
            let len = tree.children_of(nid).len();
            BatchEditor::run(tree, |ed| {
                let tok = ChildId::token(ed.alloc_synth_token(
                    TK::TEXT,
                    0,
                    clean.as_bytes(),
                    &[],
                    &[],
                )?)?;
                ed.splice_children(nid, 0..len, vec![tok]);
                Ok(())
            })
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
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    if let Ok(MdTarget::Node(cn)) =
                        resolve_single_node_step(tree, nid, EditStep::Key(&k))
                    {
                        set_node_value(tree, cn, v)?;
                    }
                }
                Ok(())
            }
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_HEAD | SK_TABLE_BODY => match value {
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    if let Ok(MdTarget::Node(cn)) =
                        resolve_single_node_step(tree, nid, EditStep::Key(&k))
                    {
                        set_node_value(tree, cn, v)?;
                    }
                }
                Ok(())
            }
            ValueSpec::Array(items) => set_direct_children_array(tree, nid, SK_TABLE_ROW, items),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_ROW => match value {
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    if let Ok(MdTarget::Node(cn)) =
                        resolve_single_node_step(tree, nid, EditStep::Key(&k))
                    {
                        set_node_value(tree, cn, v)?;
                    }
                }
                Ok(())
            }
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            _ => Err(EditError::UnspellableValue),
        },
        SK_TABLE_CELL => match value {
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => {
                for (k, v) in members {
                    if k == "a"
                        && let Some(ln) = first_direct_child_of_kind(tree, nid, SK_LINK)
                    {
                        set_node_value(tree, ln, v)?;
                    } else if k == "#text"
                        && first_direct_child_of_kind(tree, nid, SK_LINK).is_none()
                    {
                        set_node_value(tree, nid, v)?;
                    }
                }
                Ok(())
            }
            other => {
                let s = value_spec_to_string(&other)?;
                let escaped = escape_table_cell(&s);
                if node_text_string(tree, nid).as_bytes() == escaped.as_slice() {
                    return Ok(());
                }
                let len = tree.children_of(nid).len();
                BatchEditor::run(tree, |ed| {
                    let tok =
                        ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &escaped, &[], &[])?)?;
                    ed.splice_children(nid, 0..len, vec![tok]);
                    Ok(())
                })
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
                if let Some(b) = match s.as_str() {
                    " " => Some(false),
                    _ => match s.trim().to_ascii_lowercase().as_str() {
                        "checked" | "x" | "true" => Some(true),
                        "unchecked" | "false" => Some(false),
                        _ => None,
                    },
                } {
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
            let escaped = escape_link_text(&s)?;
            let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
            if tree.token_bytes(tok) == escaped.as_slice() {
                return Ok(());
            }
            BatchEditor::run(tree, |ed| {
                ed.replace_token_bytes_in(nid, tok, escaped);
                Ok(())
            })
        }
        SK_LINK_HREF => {
            let s = value_spec_to_string(&value)?;
            let was_angle = tree.node(nid).is_some_and(|n| n.meta == 1);
            let is_autolink = tree
                .node(tree.parent_of(nid))
                .is_some_and(|n| n.syntax_kind() == SK_LINK && n.meta == 1);
            let formatted = format_link_href(&s, was_angle, is_autolink)?;
            let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
            if tree.token_bytes(tok) == formatted.as_slice() {
                return Ok(());
            }
            BatchEditor::run(tree, |ed| {
                ed.replace_token_bytes_in(nid, tok, formatted);
                Ok(())
            })
        }
        SK_LINK_TITLE => {
            let s = value_spec_to_string(&value)?;
            let qch = tree.node(nid).map_or(b'"', |n| (n.meta & 0xFF) as u8);
            let q = if matches!(qch, b'"' | b'\'' | b'(') {
                qch
            } else {
                b'"'
            };
            let escaped = escape_link_title(&s, q);
            let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
            BatchEditor::run(tree, |ed| {
                ed.replace_token_bytes_in(nid, tok, escaped);
                Ok(())
            })
        }
        SK_PARAGRAPH => match value {
            ValueSpec::Array(items) => set_siblings_array(tree, nid, items),
            ValueSpec::Object(members) => {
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
            other => {
                let s = value_spec_to_string(&other)?;
                if node_text_string(tree, nid) == s {
                    return Ok(());
                }
                let len = tree.children_of(nid).len();
                BatchEditor::run(tree, |ed| {
                    let tok = ChildId::token(ed.alloc_synth_token(
                        TK::TEXT,
                        0,
                        s.as_bytes(),
                        &[],
                        &[],
                    )?)?;
                    ed.splice_children(nid, 0..len, vec![tok]);
                    Ok(())
                })
            }
        },
        SK_CODE_LANG => {
            let s = value_spec_to_string(&value)?;
            let parent = tree.parent_of(nid);
            let fence_char = tree.node(parent).map_or(0, |n| n.meta as u8);
            if s.contains(['\n', '\r']) || (fence_char == b'`' && s.contains('`')) {
                return Err(EditError::UnspellableValue);
            }
            let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
            BatchEditor::run(tree, |ed| {
                ed.replace_token_bytes_in(nid, tok, s.into_bytes());
                Ok(())
            })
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
                let indented = indent_code_body(&raw_str, eol);
                let tok = tree.first_token(nid).ok_or(EditError::InvalidTarget)?;
                return BatchEditor::run(tree, |ed| {
                    ed.replace_token_bytes_in(nid, tok, indented);
                    Ok(())
                });
            }
            let mut s = raw_str.into_bytes();
            if !s.is_empty() && !s.ends_with(b"\n") {
                s.extend_from_slice(eol);
            }
            let mut fence_updates = Vec::new();
            if matches!(fence_char, b'`' | b'~') {
                let max_close = max_closing_fence_run(&s, fence_char);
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
    let len = tree.children_of(nid).len();
    BatchEditor::run(tree, |ed| {
        let tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, raw.as_bytes(), &[], &[])?)?;
        ed.splice_children(nid, 0..len, vec![tok]);
        Ok(())
    })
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
            let (parent, slot) = parent_and_slot(tree, nid).ok_or(EditError::InvalidTarget)?;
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
                            #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                            ValueSpec::Object(ms) => {
                                let eol = detect_eol(tree.source().as_bytes());
                                let mut out = Vec::new();
                                for (mk, mv) in ms {
                                    out.extend_from_slice(mk.as_bytes());
                                    out.extend_from_slice(b": ");
                                    out.extend_from_slice(
                                        fm_fallback::format_fm_scalar("yaml", mv)?.as_bytes(),
                                    );
                                    out.extend_from_slice(eol);
                                }
                                out
                            }
                            _ => return Err(EditError::UnspellableValue),
                        };
                        insert_new_frontmatter(tree, "yaml", body)
                    }
                    _ => insert_section(tree, nid, pos, spec),
                },
                SK_SECTION => insert_section(tree, nid, pos, spec),
                #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                SK_FRONTMATTER => {
                    let info = frontmatter_info(tree).ok_or(EditError::NotFound)?;
                    match spec {
                        InsertSpec::Member { key, value } => {
                            surgical_fm_insert(tree, info, &key, &value)?;
                            Ok(info.fm_node)
                        }
                        _ => Err(EditError::InvalidTarget),
                    }
                }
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
