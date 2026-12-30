//! Byte-offset to document path and cursor-context resolution across all config/markup formats,
//! combining exact CST/tape provenance with lazy tolerant incomplete-line scanning.

#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use stury::model::cst::editor::TapeProvenance;
use stury::model::cst::tree::{ChildId, CstTree};
use stury::model::format::FormatId as F;
use stury::model::pointer::decode_seg;
use stury::model::{NodeKind, NodeRole, TreeTape};
use stury::ops::edit::EditStep;

/// Single segment in a logical document path.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(super) enum PathSeg {
    Key(String),
    Index(usize),
}

/// Cursor location semantics resolved at a UTF-8 byte offset inside a document.
#[derive(Clone, Default, Debug)]
pub(super) struct CursorContext {
    /// Path to the enclosing object/array/element container (used for property completions).
    pub(super) container_path: Vec<PathSeg>,
    /// Full path to the node under cursor (used for hover & value completions).
    pub(super) exact_path: Vec<PathSeg>,
    /// Property/attribute key on the current entry, if any.
    pub(super) current_key: Option<String>,
    /// `true` when cursor is in value position (after `:` / `=` / attribute value).
    pub(super) in_value: bool,
    /// `true` when cursor is inside a quoted string token.
    pub(super) in_quotes: bool,
    /// Partial identifier/value text typed immediately before cursor.
    pub(super) prefix: String,
    /// Keys already present in the enclosing object (to avoid duplicate completions).
    pub(super) existing_keys: BTreeSet<String>,
    /// Semantic kind of the node at cursor when available.
    pub(super) node_kind: Option<&'static str>,
    /// Byte length of the scalar node at cursor when available.
    pub(super) node_len: Option<usize>,
    /// Child count of the container node at cursor when available.
    pub(super) children_count: Option<usize>,
}

pub(super) fn format_path(path: &[PathSeg]) -> String {
    if path.is_empty() {
        return ".".into();
    }
    let mut out = String::new();
    for seg in path {
        match seg {
            PathSeg::Key(k) => {
                if !k.is_empty()
                    && k.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
                {
                    out.push('.');
                    out.push_str(k);
                } else {
                    out.push_str("[\"");
                    for ch in k.chars() {
                        if ch == '"' || ch == '\\' {
                            out.push('\\');
                        }
                        out.push(ch);
                    }
                    out.push_str("\"]");
                }
            }
            PathSeg::Index(i) => {
                out.push('[');
                out.push_str(&i.to_string());
                out.push(']');
            }
        }
    }
    out
}

/// Decodes an RFC 6901 JSON Pointer (`""` or `"/a/0/b"`) into [`PathSeg`]s, using `tape` when
/// available to distinguish array indices from numeric object keys.
pub(super) fn pointer_to_path(ptr: &str, tape: Option<&TreeTape<'_>>) -> Vec<PathSeg> {
    let trimmed = ptr.strip_prefix('/').unwrap_or(ptr);
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut segs = Vec::new();
    let mut cur_node: Option<usize> = tape.and_then(|t| (!t.nodes().is_empty()).then_some(0));
    let mut buf = Vec::new();

    for raw in trimmed.split('/') {
        let key = decode_seg(raw).unwrap_or_else(|| raw.to_owned());
        let as_array_idx = match (tape, cur_node) {
            (Some(t), Some(nid)) if t.nodes()[nid].kind() == Some(NodeKind::Array) => {
                key.parse::<usize>().ok()
            }
            _ => None,
        };
        if let Some(idx) = as_array_idx {
            segs.push(PathSeg::Index(idx));
            if let Some(t) = tape
                && let Some(nid) = cur_node
            {
                cur_node = find_array_elem(t, nid, idx);
            }
        } else {
            if let Some(t) = tape
                && let Some(nid) = cur_node
            {
                cur_node = find_object_member_val(t, nid, &key, &mut buf);
            }
            segs.push(PathSeg::Key(key));
        }
    }
    segs
}

pub(super) fn path_to_edit_steps<'a>(path: &'a [PathSeg]) -> Vec<EditStep<'a>> {
    path.iter()
        .map(|s| match s {
            PathSeg::Key(k) => EditStep::Key(k.as_str()),
            PathSeg::Index(i) => EditStep::Index(*i),
        })
        .collect()
}

pub(super) fn find_object_member_val(
    tape: &TreeTape<'_>,
    obj_idx: usize,
    target_key: &str,
    buf: &mut Vec<u8>,
) -> Option<usize> {
    let nodes = tape.nodes();
    if nodes.get(obj_idx)?.kind() != Some(NodeKind::Object) {
        return None;
    }
    let mut cur = obj_idx + 1;
    let end = tape.next_sibling(obj_idx).min(nodes.len());
    while cur < end {
        let kn = nodes[cur];
        let val_idx = tape.next_sibling(cur);
        if val_idx >= end {
            break;
        }
        if !kn.is_container() && tape.decode_key_bytes(kn, buf) == target_key.as_bytes() {
            return Some(val_idx);
        }
        cur = tape.next_sibling(val_idx);
    }
    None
}

pub(super) fn find_array_elem(tape: &TreeTape<'_>, arr_idx: usize, target: usize) -> Option<usize> {
    let nodes = tape.nodes();
    if nodes.get(arr_idx)?.kind() != Some(NodeKind::Array) {
        return None;
    }
    let mut cur = arr_idx + 1;
    let end = tape.next_sibling(arr_idx).min(nodes.len());
    let mut i = 0usize;
    while cur < end {
        if i == target {
            return Some(cur);
        }
        cur = tape.next_sibling(cur);
        i += 1;
    }
    None
}

pub(super) fn resolve_tape_node(tape: &TreeTape<'_>, path: &[PathSeg]) -> Option<usize> {
    if tape.nodes().is_empty() {
        return None;
    }
    let mut cur = 0usize;
    let mut buf = Vec::new();
    for seg in path {
        cur = match seg {
            PathSeg::Key(k) => find_object_member_val(tape, cur, k, &mut buf)?,
            PathSeg::Index(i) => find_array_elem(tape, cur, *i)?,
        };
    }
    Some(cur)
}

pub(super) fn collect_object_keys_at(tape: &TreeTape<'_>, obj_idx: usize) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    let nodes = tape.nodes();
    if nodes.get(obj_idx).and_then(|n| n.kind()) != Some(NodeKind::Object) {
        return out;
    }
    let mut cur = obj_idx + 1;
    let end = tape.next_sibling(obj_idx).min(nodes.len());
    let mut buf = Vec::new();
    while cur < end {
        let kn = nodes[cur];
        let val_idx = tape.next_sibling(cur);
        if val_idx >= end {
            break;
        }
        if !kn.is_container()
            && let Ok(ks) = core::str::from_utf8(tape.decode_key_bytes(kn, &mut buf))
        {
            out.insert(ks.to_owned());
        }
        cur = tape.next_sibling(val_idx);
    }
    out
}

/// Resolves full [`CursorContext`] at `byte_off` using a pre-projected `(tree, tape, prov)` when
/// available, running the full-file lexical fallback lazily only when CST resolution fails or lands
/// in container whitespace.
pub(super) fn resolve_cursor_context(
    text: &str,
    fmt: F,
    byte_off: usize,
    cst_tape: Option<(&CstTree, &TreeTape<'_>, &[TapeProvenance])>,
) -> CursorContext {
    let off = byte_off.min(text.len());
    if let Some((tree, tape, prov)) = cst_tape
        && let Some(mut cst_ctx) = resolve_via_cst_tape(tree, tape, prov, text, off)
    {
        if cst_ctx.exact_path == cst_ctx.container_path {
            // Cursor is in container whitespace / incomplete line: lazily consult lexical scan
            // for deeper empty-line nesting (e.g. indented YAML or TOML section) or `in_value`.
            let line_ctx = resolve_lexical_context(text, fmt, off);
            if line_ctx.container_path.len() > cst_ctx.container_path.len() {
                return line_ctx;
            }
            cst_ctx.in_quotes = line_ctx.in_quotes;
            if cst_ctx.prefix.is_empty() {
                cst_ctx.prefix = line_ctx.prefix;
            }
            if !cst_ctx.in_value
                && line_ctx.in_value
                && let Some(ref k) = line_ctx.current_key
            {
                cst_ctx.in_value = true;
                cst_ctx.current_key = Some(k.clone());
                cst_ctx.exact_path.push(PathSeg::Key(k.clone()));
            }
        } else {
            // Exact node hit: cheap current-line quote/prefix hint only (O(line_len)).
            let (before, _) = current_line_slice(text, off);
            cst_ctx.in_quotes = is_inside_quotes(before);
        }
        return cst_ctx;
    }

    resolve_lexical_context(text, fmt, off)
}

/// Resolves a [`TapeProvenance`] handle into a source byte span `(start, end)` in `tree`.
pub(super) fn prov_byte_span(tree: &CstTree, prov: TapeProvenance) -> Option<(usize, usize)> {
    let cid = match prov {
        TapeProvenance::Direct(c) => c,
        TapeProvenance::YamlAlias { alias_site, .. } => ChildId::node(alias_site).ok()?,
        TapeProvenance::YamlInherited { source_node, .. } => ChildId::node(source_node).ok()?,
    };
    if let Some(tid) = cid.as_token() {
        let tok = tree.token(tid)?;
        if tok.span.is_synth() {
            return None;
        }
        let s = tok.span.offset() as usize;
        return Some((s, s.saturating_add(tok.span.len() as usize)));
    }
    let nid = cid.as_node()?;
    let ft = tree.token(tree.first_token(nid)?)?;
    let lt = tree.token(tree.last_token(nid)?)?;
    if ft.span.is_synth() || lt.span.is_synth() {
        return None;
    }
    let s = ft.span.offset() as usize;
    let e = (lt.span.offset() as usize).saturating_add(lt.span.len() as usize);
    Some((s, e.max(s)))
}

pub(super) fn node_kind_str(k: Option<NodeKind>) -> &'static str {
    match k {
        Some(NodeKind::Object) => "object",
        Some(NodeKind::Array) => "array",
        Some(NodeKind::String) => "string",
        Some(NodeKind::Number | NodeKind::Int | NodeKind::Uint | NodeKind::Float) => "number",
        Some(NodeKind::True | NodeKind::False) => "boolean",
        Some(NodeKind::Null) => "null",
        Some(NodeKind::Element) => "element",
        Some(NodeKind::Document) => "document",
        _ => "value",
    }
}

fn resolve_via_cst_tape(
    tree: &CstTree,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    text: &str,
    off: usize,
) -> Option<CursorContext> {
    let nodes = tape.nodes();
    if nodes.is_empty() || prov.len() < nodes.len() {
        return None;
    }

    let mut path: Vec<PathSeg> = Vec::new();
    let mut cur = 0usize;
    let mut container_path: Vec<PathSeg> = Vec::new();
    let mut existing_keys = BTreeSet::new();
    let mut current_key: Option<String> = None;
    let mut in_value = false;
    let mut buf = Vec::new();

    for _ in 0..128 {
        let node = nodes[cur];
        match node.kind() {
            Some(NodeKind::Object) => {
                container_path = path.clone();
                existing_keys = collect_object_keys_at(tape, cur);
                let mut child = cur + 1;
                let end = tape.next_sibling(cur).min(nodes.len());
                let mut descended = None;
                let mut matched_key_only = None;

                while child < end {
                    let kn = nodes[child];
                    let val_idx = tape.next_sibling(child);
                    if val_idx >= end {
                        break;
                    }
                    let key_str = (!kn.is_container())
                        .then(|| {
                            core::str::from_utf8(tape.decode_key_bytes(kn, &mut buf))
                                .ok()
                                .map(str::to_owned)
                        })
                        .flatten();
                    let k_span = prov_byte_span(tree, prov[child]);
                    let v_span = prov_byte_span(tree, prov[val_idx]);

                    if let (Some(ks), Some((vs, ve))) = (key_str.as_ref(), v_span)
                        && off >= vs
                        && off <= ve
                    {
                        descended = Some((ks.clone(), val_idx, true));
                        break;
                    }
                    if let (Some(ks), Some((k_start, k_end))) = (key_str.as_ref(), k_span)
                        && off >= k_start
                        && off <= k_end
                    {
                        matched_key_only = Some((ks.clone(), val_idx));
                        break;
                    }
                    if let (Some(ks), Some((_, k_end)), Some((vs, _))) =
                        (key_str.as_ref(), k_span, v_span)
                        && off > k_end
                        && off < vs
                    {
                        let between = &text[k_end.min(text.len())..off.min(text.len())];
                        if between.contains(':') || between.contains('=') {
                            descended = Some((ks.clone(), val_idx, true));
                            break;
                        }
                    }
                    child = tape.next_sibling(val_idx);
                }

                if let Some((ks, val_idx, is_val)) = descended {
                    current_key = Some(ks.clone());
                    in_value = is_val;
                    path.push(PathSeg::Key(ks));
                    cur = val_idx;
                    continue;
                }
                if let Some((ks, val_idx)) = matched_key_only {
                    let mut exact = path.clone();
                    exact.push(PathSeg::Key(ks.clone()));
                    let val_node = nodes[val_idx];
                    let val_len = prov_byte_span(tree, prov[val_idx]).map(|(s, e)| e - s);
                    return Some(CursorContext {
                        container_path: path,
                        exact_path: exact,
                        current_key: Some(ks),
                        in_value: false,
                        existing_keys,
                        node_kind: Some(node_kind_str(val_node.kind())),
                        node_len: val_len,
                        children_count: tape.container_len(val_idx as u32).map(|c| c as usize),
                        ..CursorContext::default()
                    });
                }
                let c_len = prov_byte_span(tree, prov[cur]).map(|(s, e)| e - s);
                return Some(CursorContext {
                    container_path: path.clone(),
                    exact_path: path,
                    existing_keys,
                    node_kind: Some("object"),
                    node_len: c_len,
                    children_count: tape.container_len(cur as u32).map(|c| c as usize),
                    ..CursorContext::default()
                });
            }
            Some(NodeKind::Array) => {
                let mut child = cur + 1;
                let end = tape.next_sibling(cur).min(nodes.len());
                let mut elem_i = 0usize;
                let mut hit = None;
                while child < end {
                    if let Some((s, e)) = prov_byte_span(tree, prov[child])
                        && off >= s
                        && off <= e
                    {
                        hit = Some((elem_i, child));
                        break;
                    }
                    child = tape.next_sibling(child);
                    elem_i += 1;
                }
                if let Some((idx, child_idx)) = hit {
                    path.push(PathSeg::Index(idx));
                    cur = child_idx;
                    in_value = true;
                    continue;
                }
                let c_len = prov_byte_span(tree, prov[cur]).map(|(s, e)| e - s);
                return Some(CursorContext {
                    container_path: path.clone(),
                    exact_path: path,
                    current_key,
                    in_value: true,
                    existing_keys,
                    node_kind: Some("array"),
                    node_len: c_len,
                    children_count: tape.container_len(cur as u32).map(|c| c as usize),
                    ..CursorContext::default()
                });
            }
            Some(NodeKind::Document | NodeKind::Element) => {
                let is_elem = node.kind() == Some(NodeKind::Element);
                if is_elem
                    && let Some(tag_node) = nodes.get(cur + 1)
                    && let Some(raw) = tape.raw_bytes(*tag_node)
                    && let Ok(name) = core::str::from_utf8(raw)
                    && !name.is_empty()
                {
                    path.push(PathSeg::Key(name.to_owned()));
                }
                let mut child = if is_elem { cur + 2 } else { cur + 1 };
                let end = tape.next_sibling(cur).min(nodes.len());
                let mut hit = None;
                let mut attr_hit = None;
                while child < end {
                    if is_elem
                        && nodes[child].role() == Some(NodeRole::Key)
                        && child + 1 < end
                        && nodes[child + 1].kind() == Some(NodeKind::Attr)
                    {
                        let attr_name = tape
                            .raw_bytes(nodes[child])
                            .and_then(|b| core::str::from_utf8(b).ok())
                            .map(str::to_owned);
                        let k_span = prov_byte_span(tree, prov[child]);
                        let v_span = prov_byte_span(tree, prov[child + 1]);
                        if let (Some(an), Some((vs, ve))) = (attr_name.as_ref(), v_span)
                            && off >= vs
                            && off <= ve
                        {
                            attr_hit = Some((an.clone(), true, ve - vs));
                            break;
                        }
                        if let (Some(an), Some((ks, ke))) = (attr_name.as_ref(), k_span)
                            && off >= ks
                            && off <= ke
                        {
                            attr_hit = Some((an.clone(), false, ke - ks));
                            break;
                        }
                        child += 2;
                        continue;
                    }
                    if let Some((s, e)) = prov_byte_span(tree, prov[child])
                        && off >= s
                        && off <= e
                    {
                        hit = Some(child);
                        break;
                    }
                    child = tape.next_sibling(child);
                }
                if let Some((an, is_val, len)) = attr_hit {
                    let mut exact = path.clone();
                    exact.push(PathSeg::Key(an.clone()));
                    return Some(CursorContext {
                        container_path: path,
                        exact_path: exact,
                        current_key: Some(an),
                        in_value: is_val,
                        existing_keys,
                        node_kind: Some("attribute"),
                        node_len: Some(len),
                        ..CursorContext::default()
                    });
                }
                if let Some(child_idx) = hit {
                    cur = child_idx;
                    continue;
                }
                let c_len = prov_byte_span(tree, prov[cur]).map(|(s, e)| e - s);
                return Some(CursorContext {
                    container_path: path.clone(),
                    exact_path: path,
                    current_key,
                    in_value,
                    existing_keys,
                    node_kind: Some(node_kind_str(node.kind())),
                    node_len: c_len,
                    children_count: tape.container_len(cur as u32).map(|c| c as usize),
                    ..CursorContext::default()
                });
            }
            other => {
                let len = prov_byte_span(tree, prov[cur]).map(|(s, e)| e - s);
                let mut prefix = String::new();
                if other == Some(NodeKind::String)
                    && let Some((s, e)) = prov_byte_span(tree, prov[cur])
                    && off > s
                    && off < e
                    && matches!(text.as_bytes().get(s), Some(b'"' | b'\''))
                    && text.is_char_boundary(s + 1)
                    && text.is_char_boundary(off)
                {
                    prefix = text[s + 1..off].to_owned();
                }
                return Some(CursorContext {
                    container_path,
                    exact_path: path,
                    current_key,
                    in_value,
                    prefix,
                    existing_keys,
                    node_kind: Some(node_kind_str(other)),
                    node_len: len,
                    ..CursorContext::default()
                });
            }
        }
    }
    None
}

/// Format-aware tolerant lexical scanner for partial/malformed lines while editing.
fn resolve_lexical_context(text: &str, fmt: F, off: usize) -> CursorContext {
    match fmt {
        F::Yaml => resolve_yaml_lexical(text, off),
        F::Toml | F::Ini | F::Dotenv | F::Properties => resolve_kv_lexical(text, off, fmt),
        F::Xml | F::Html => resolve_markup_lexical(text, off),
        _ => resolve_brace_lexical(text, off, fmt),
    }
}

fn current_line_slice(text: &str, off: usize) -> (&str, &str) {
    let before = &text[..off];
    let line_start = before.rfind(['\n', '\r']).map_or(0, |p| p + 1);
    let line_end = text[off..]
        .find(['\n', '\r'])
        .map_or(text.len(), |p| off + p);
    (&text[line_start..off], &text[line_start..line_end])
}

fn resolve_yaml_lexical(text: &str, off: usize) -> CursorContext {
    let (before_cursor, _) = current_line_slice(text, off);
    let cur_indent = before_cursor.bytes().take_while(|&b| b == b' ').count();
    let trimmed_before = before_cursor.trim_start();
    let is_seq_item = trimmed_before.starts_with("- ");
    let effective_before = trimmed_before.strip_prefix("- ").unwrap_or(trimmed_before);

    let line_start = text[..off].rfind(['\n', '\r']).map_or(0, |p| p + 1);
    let mut stack: Vec<(usize, String)> = Vec::new();
    let mut sibling_keys: Vec<(usize, String)> = Vec::new();

    for raw_line in text[..line_start].lines() {
        let stripped = raw_line.trim();
        if stripped.is_empty()
            || stripped.starts_with('#')
            || stripped == "---"
            || stripped == "..."
        {
            continue;
        }
        let indent = raw_line.bytes().take_while(|&b| b == b' ').count();
        let (line_body, line_is_seq) = match stripped.strip_prefix("- ") {
            Some(rest) => (rest, true),
            None => (stripped, false),
        };
        if let Some(colon) = find_unquoted_colon(line_body) {
            let key = line_body[..colon]
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .to_owned();
            let after_colon = line_body[colon + 1..]
                .split('#')
                .next()
                .unwrap_or("")
                .trim();
            while stack.last().is_some_and(|(ind, _)| *ind >= indent) {
                stack.pop();
            }
            if !key.is_empty() {
                sibling_keys.push((indent, key.clone()));
                if after_colon.is_empty() || after_colon.starts_with('&') {
                    stack.push((indent, key));
                }
            }
        } else if line_is_seq {
            while stack.last().is_some_and(|(ind, _)| *ind > indent) {
                stack.pop();
            }
        }
    }

    let pop_limit = if is_seq_item {
        cur_indent + 2
    } else {
        cur_indent
    };
    while stack.last().is_some_and(|(ind, _)| *ind >= pop_limit) {
        stack.pop();
    }

    let container_path: Vec<PathSeg> = stack.into_iter().map(|(_, k)| PathSeg::Key(k)).collect();
    let existing_keys: BTreeSet<String> = sibling_keys
        .into_iter()
        .filter(|(ind, _)| *ind == cur_indent)
        .map(|(_, k)| k)
        .collect();

    if let Some(colon) = find_unquoted_colon(effective_before) {
        let key = effective_before[..colon]
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .to_owned();
        let val_before = effective_before[colon + 1..].trim_start();
        let in_quotes = is_inside_quotes(val_before);
        let prefix = val_before.trim_matches('"').trim_matches('\'').to_owned();
        let mut exact_path = container_path.clone();
        if !key.is_empty() {
            exact_path.push(PathSeg::Key(key.clone()));
        }
        CursorContext {
            container_path,
            exact_path,
            current_key: (!key.is_empty()).then_some(key),
            in_value: true,
            in_quotes,
            prefix,
            existing_keys,
            ..CursorContext::default()
        }
    } else {
        let in_quotes = is_inside_quotes(effective_before);
        let prefix = effective_before
            .trim_matches('"')
            .trim_matches('\'')
            .to_owned();
        let mut exact_path = container_path.clone();
        if !prefix.is_empty() {
            exact_path.push(PathSeg::Key(prefix.clone()));
        }
        CursorContext {
            container_path,
            exact_path,
            current_key: (!prefix.is_empty()).then_some(prefix.clone()),
            in_value: false,
            in_quotes,
            prefix,
            existing_keys,
            ..CursorContext::default()
        }
    }
}

/// Unified lexical scanner for section-based (`TOML`, `INI`) and flat (`Dotenv`, `Properties`) KV formats.
fn resolve_kv_lexical(text: &str, off: usize, fmt: F) -> CursorContext {
    let has_sections = matches!(fmt, F::Toml | F::Ini);
    let is_toml = fmt == F::Toml;
    let allow_colon = fmt == F::Properties;
    let find_sep = |s: &str| {
        s.find('=')
            .or_else(|| allow_colon.then(|| s.find(':')).flatten())
    };
    let is_comment = |t: &str| {
        t.starts_with('#')
            || (fmt == F::Ini && t.starts_with(';'))
            || (allow_colon && t.starts_with('!'))
    };

    let (before_cursor, _) = current_line_slice(text, off);
    let scan_slice = if has_sections {
        let line_start = text[..off].rfind(['\n', '\r']).map_or(0, |p| p + 1);
        &text[..line_start]
    } else {
        text
    };

    let mut container_path: Vec<PathSeg> = Vec::new();
    let mut existing_keys = BTreeSet::new();
    for raw_line in scan_slice.lines() {
        let t = raw_line.trim();
        if t.is_empty() || is_comment(t) {
            continue;
        }
        if has_sections && t.starts_with('[') {
            let is_arr = is_toml && t.starts_with("[[");
            let inner = t
                .trim_start_matches('[')
                .split(']')
                .next()
                .unwrap_or("")
                .trim();
            container_path.clear();
            existing_keys.clear();
            for part in inner.split('.') {
                let p = part.trim().trim_matches('"').trim_matches('\'');
                if !p.is_empty() {
                    container_path.push(PathSeg::Key(p.to_owned()));
                }
            }
            if is_arr {
                container_path.push(PathSeg::Index(0));
            }
        } else if let Some(pos) = find_sep(t) {
            let k = t[..pos].trim().trim_matches('"').trim_matches('\'');
            if !k.is_empty() {
                existing_keys.insert(k.to_owned());
            }
        }
    }

    let trimmed = before_cursor.trim_start();
    if let Some(pos) = find_sep(trimmed) {
        let raw_key = trimmed[..pos].trim();
        let val_before = trimmed[pos + 1..].trim_start();
        let in_quotes = is_inside_quotes(val_before);
        let prefix = val_before.trim_matches('"').trim_matches('\'').to_owned();
        let mut exact_path = container_path.clone();
        let mut last_key = None;
        if has_sections {
            for part in raw_key.split('.') {
                let p = part.trim().trim_matches('"').trim_matches('\'');
                if !p.is_empty() {
                    exact_path.push(PathSeg::Key(p.to_owned()));
                    last_key = Some(p.to_owned());
                }
            }
        } else if !raw_key.is_empty() {
            exact_path.push(PathSeg::Key(raw_key.to_owned()));
            last_key = Some(raw_key.to_owned());
        }
        CursorContext {
            container_path,
            exact_path,
            current_key: last_key,
            in_value: true,
            in_quotes,
            prefix,
            existing_keys,
            ..CursorContext::default()
        }
    } else {
        let in_quotes = has_sections && is_inside_quotes(trimmed);
        let prefix = if has_sections {
            trimmed.trim_matches('"').trim_matches('\'').to_owned()
        } else {
            trimmed.to_owned()
        };
        CursorContext {
            container_path: container_path.clone(),
            exact_path: container_path,
            current_key: (!prefix.is_empty()).then_some(prefix.clone()),
            in_value: false,
            in_quotes,
            prefix,
            existing_keys,
            ..CursorContext::default()
        }
    }
}

fn resolve_markup_lexical(text: &str, off: usize) -> CursorContext {
    let bytes = &text.as_bytes()[..off];
    let mut stack: Vec<String> = Vec::new();
    let mut i = 0;
    let mut in_open_tag = false;
    let mut open_tag_start = 0;

    while i < bytes.len() {
        if bytes[i] == b'<' {
            if bytes[i..].starts_with(b"<!--") {
                if let Some(end) = text[i + 4..off].find("-->") {
                    i += 4 + end + 3;
                    continue;
                }
                break;
            }
            if bytes.get(i + 1) == Some(&b'/') {
                let name_start = i + 2;
                let mut j = name_start;
                while j < bytes.len() && !matches!(bytes[j], b'>' | b' ' | b'\t' | b'\r' | b'\n') {
                    j += 1;
                }
                if j < bytes.len() && text[j..off].contains('>') {
                    let close_name = &text[name_start..j];
                    if let Some(pos) = stack.iter().rposition(|n| n == close_name) {
                        stack.truncate(pos);
                    }
                    i = j + text[j..off].find('>').map_or(0, |p| p + 1);
                    continue;
                }
                break;
            }
            if bytes.get(i + 1).is_some_and(|&b| b == b'?' || b == b'!') {
                if let Some(end) = text[i + 2..off].find('>') {
                    i += 2 + end + 1;
                    continue;
                }
                break;
            }
            let name_start = i + 1;
            let mut j = name_start;
            while j < bytes.len() && !matches!(bytes[j], b'>' | b'/' | b' ' | b'\t' | b'\r' | b'\n')
            {
                j += 1;
            }
            let tag_name = text[name_start..j].to_owned();
            let mut k = j;
            let mut q: Option<u8> = None;
            let mut closed = false;
            let mut self_close = false;
            while k < bytes.len() {
                let b = bytes[k];
                if let Some(qc) = q {
                    if b == qc {
                        q = None;
                    }
                } else if b == b'"' || b == b'\'' {
                    q = Some(b);
                } else if b == b'>' {
                    self_close = k > j && bytes[k - 1] == b'/';
                    closed = true;
                    k += 1;
                    break;
                }
                k += 1;
            }
            if closed {
                if !self_close && !tag_name.is_empty() {
                    stack.push(tag_name);
                }
                i = k;
                continue;
            }
            in_open_tag = true;
            open_tag_start = i;
            if !tag_name.is_empty() {
                stack.push(tag_name);
            }
            break;
        }
        i += 1;
    }

    let container_path: Vec<PathSeg> = stack.into_iter().map(PathSeg::Key).collect();
    if in_open_tag {
        let tag_tail = &text[open_tag_start..off];
        let in_quotes = is_inside_quotes(tag_tail);
        if let Some(eq) = tag_tail.rfind('=') {
            let after_eq = tag_tail[eq + 1..].trim_start();
            let before_eq = tag_tail[..eq].trim_end();
            let attr = before_eq
                .rsplit(|c: char| c.is_ascii_whitespace() || c == '<')
                .next()
                .unwrap_or("")
                .to_owned();
            let prefix = after_eq.trim_matches('"').trim_matches('\'').to_owned();
            let mut exact_path = container_path.clone();
            if !attr.is_empty() {
                exact_path.push(PathSeg::Key(attr.clone()));
            }
            return CursorContext {
                container_path,
                exact_path,
                current_key: (!attr.is_empty()).then_some(attr),
                in_value: true,
                in_quotes,
                prefix,
                ..CursorContext::default()
            };
        }
    }

    CursorContext {
        container_path: container_path.clone(),
        exact_path: container_path,
        ..CursorContext::default()
    }
}

#[derive(Clone, Default, Debug)]
struct BraceFrame {
    is_array: bool,
    array_idx: usize,
    pending_key: Option<String>,
    expecting_value: bool,
    seen_keys: BTreeSet<String>,
}

fn resolve_brace_lexical(text: &str, off: usize, fmt: F) -> CursorContext {
    let bytes = &text.as_bytes()[..off];
    let allow_hash_comment = matches!(fmt, F::Hcl | F::Textproto);
    let allow_slash_comment = matches!(fmt, F::Jsonc | F::Json5 | F::Hcl);
    let allow_lua_comment = fmt == F::Lua;
    let sep_is_eq = matches!(fmt, F::Hcl | F::Lua);

    let mut stack: Vec<BraceFrame> = vec![BraceFrame::default()];
    let mut i = 0usize;
    let mut in_quotes = false;
    let mut last_ident_or_str: Option<String> = None;
    let mut unclosed_prefix = String::new();

    while i < bytes.len() {
        let b = bytes[i];
        if (allow_slash_comment && b == b'/' && bytes.get(i + 1) == Some(&b'/'))
            || (allow_hash_comment && b == b'#')
            || (allow_lua_comment && b == b'-' && bytes.get(i + 1) == Some(&b'-'))
        {
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if allow_slash_comment && b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
            i += 1;
            continue;
        }
        if b == b'"' || (matches!(fmt, F::Json5 | F::Lua | F::Textproto) && b == b'\'') {
            let q = b;
            i += 1;
            let s_start = i;
            let mut esc = false;
            let mut closed = false;
            while i < bytes.len() {
                if esc {
                    esc = false;
                } else if bytes[i] == b'\\' {
                    esc = true;
                } else if bytes[i] == q {
                    closed = true;
                    break;
                }
                i += 1;
            }
            let content = &text[s_start..i];
            if closed {
                last_ident_or_str = Some(content.to_owned());
                i += 1;
            } else {
                in_quotes = true;
                unclosed_prefix = content.to_owned();
                break;
            }
            continue;
        }
        match b {
            b'{' => {
                if let Some(top) = stack.last_mut()
                    && !top.is_array
                    && top.pending_key.is_none()
                    && let Some(k) = last_ident_or_str.take()
                {
                    top.seen_keys.insert(k.clone());
                    top.pending_key = Some(k);
                    top.expecting_value = true;
                }
                last_ident_or_str = None;
                stack.push(BraceFrame::default());
                i += 1;
            }
            b'[' => {
                last_ident_or_str = None;
                stack.push(BraceFrame {
                    is_array: true,
                    expecting_value: true,
                    ..BraceFrame::default()
                });
                i += 1;
            }
            b'}' | b']' => {
                if stack.len() > 1 {
                    stack.pop();
                }
                if let Some(top) = stack.last_mut() {
                    if top.is_array {
                        top.expecting_value = true;
                    } else {
                        top.pending_key = None;
                        top.expecting_value = false;
                    }
                }
                last_ident_or_str = None;
                i += 1;
            }
            b':' if !sep_is_eq => {
                if let Some(top) = stack.last_mut()
                    && !top.is_array
                {
                    if let Some(k) = last_ident_or_str.take() {
                        top.seen_keys.insert(k.clone());
                        top.pending_key = Some(k);
                    }
                    top.expecting_value = true;
                }
                i += 1;
            }
            b'=' if sep_is_eq => {
                if let Some(top) = stack.last_mut()
                    && !top.is_array
                {
                    if let Some(k) = last_ident_or_str.take() {
                        top.seen_keys.insert(k.clone());
                        top.pending_key = Some(k);
                    }
                    top.expecting_value = true;
                }
                i += 1;
            }
            b',' | b';' => {
                if let Some(top) = stack.last_mut() {
                    if top.is_array {
                        top.array_idx += 1;
                        top.expecting_value = true;
                    } else {
                        top.pending_key = None;
                        top.expecting_value = false;
                    }
                }
                last_ident_or_str = None;
                i += 1;
            }
            _ => {
                let start = i;
                while i < bytes.len()
                    && !matches!(
                        bytes[i],
                        b' ' | b'\t'
                            | b'\r'
                            | b'\n'
                            | b'{'
                            | b'}'
                            | b'['
                            | b']'
                            | b':'
                            | b'='
                            | b','
                            | b';'
                            | b'"'
                            | b'\''
                    )
                {
                    i += 1;
                }
                let tok = &text[start..i];
                if !tok.is_empty() {
                    last_ident_or_str = Some(tok.to_owned());
                    if i == bytes.len() {
                        unclosed_prefix = tok.to_owned();
                    }
                }
            }
        }
    }

    if matches!(fmt, F::Hcl | F::Textproto)
        && let Some(top) = stack.last_mut()
        && !top.is_array
        && top.expecting_value
    {
        let (before_cur, _) = current_line_slice(text, off);
        let sep = if fmt == F::Hcl { '=' } else { ':' };
        if !before_cur.contains(sep) {
            top.pending_key = None;
            top.expecting_value = false;
        }
    }

    let mut container_path = Vec::new();
    let start_frame = if matches!(fmt, F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464)
        && stack.len() > 1
        && stack[0].pending_key.is_none()
    {
        1
    } else {
        0
    };
    for frame in &stack[start_frame..stack.len().saturating_sub(1)] {
        if frame.is_array {
            container_path.push(PathSeg::Index(frame.array_idx));
        } else if let Some(ref k) = frame.pending_key {
            container_path.push(PathSeg::Key(k.clone()));
        }
    }

    let top = stack.last().unwrap();
    let existing_keys = top.seen_keys.clone();
    let in_value = top.expecting_value;
    let current_key = (!top.is_array).then(|| top.pending_key.clone()).flatten();
    let mut exact_path = container_path.clone();
    if top.is_array {
        exact_path.push(PathSeg::Index(top.array_idx));
    } else if let Some(ref k) = top.pending_key {
        exact_path.push(PathSeg::Key(k.clone()));
    } else if !unclosed_prefix.is_empty() && !in_value {
        let rest_bytes = &text.as_bytes()[off..];
        let extra = rest_bytes
            .iter()
            .take_while(|&&b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            .count();
        let full_key = if extra > 0 {
            format!("{unclosed_prefix}{}", &text[off..off + extra])
        } else {
            unclosed_prefix.clone()
        };
        exact_path.push(PathSeg::Key(full_key));
    }

    CursorContext {
        container_path,
        exact_path,
        current_key,
        in_value,
        in_quotes,
        prefix: unclosed_prefix,
        existing_keys,
        ..CursorContext::default()
    }
}

/// Scans `s` tracking single/double quote state (with `\"` escape inside double quotes).
/// When `stop_at_yaml_colon` is `true`, returns `(false, Some(pos))` at the first unquoted
/// YAML key-value `:` followed by whitespace or end-of-slice.
fn scan_unquoted_state(s: &str, stop_at_yaml_colon: bool) -> (bool, Option<usize>) {
    let b = s.as_bytes();
    let mut q: Option<u8> = None;
    let mut i = 0;
    while i < b.len() {
        if let Some(qc) = q {
            if b[i] == b'\\' && qc == b'"' {
                i += 2;
                continue;
            }
            if b[i] == qc {
                q = None;
            }
        } else if b[i] == b'"' || b[i] == b'\'' {
            q = Some(b[i]);
        } else if stop_at_yaml_colon
            && b[i] == b':'
            && (i + 1 == b.len() || matches!(b[i + 1], b' ' | b'\t' | b'\r' | b'\n'))
        {
            return (false, Some(i));
        }
        i += 1;
    }
    (q.is_some(), None)
}

fn find_unquoted_colon(s: &str) -> Option<usize> {
    scan_unquoted_state(s, true).1
}

fn is_inside_quotes(s: &str) -> bool {
    scan_unquoted_state(s, false).0
}
