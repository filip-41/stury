//! CST-aware Go-to-Definition (`textDocument/definition`) and Rename
//! (`textDocument/prepareRename`, `textDocument/rename`) across YAML, JSON/JSONC/JSON5,
//! XML, and HCL.

#![forbid(unsafe_code)]

use std::collections::HashMap;

use stury::formats::hcl::{SK_ATTR, SK_BLOCK, SK_EXPR, SK_HEREDOC};
use stury::model::columnar::ScalarValue as SV;
use stury::model::cst::editor::TapeProvenance;
use stury::model::cst::tree::{CstTree, NodeId, TokenId};
use stury::model::cst::{SyntaxKind, TokenKind};
use stury::model::format::FormatId as F;
use stury::model::pointer::{decode_seg, encode_seg, lookup_tape};
use stury::model::{NodeKind, NodeRole, TreeTape};
use stury::ops::edit::EditSession;

use super::position::prov_byte_span;
use super::schema_ctx::quote_json_string;
use super::{DocEntry, PosEncoding, lsp_range};
use crate::cli::input::{s_obj, sf, ss};

type Span = (usize, usize);
type NamedDefMap = HashMap<String, (usize, String, Span, Span)>;
type RefOccList = Vec<(String, Span, Span)>;

#[derive(Clone, Debug)]
struct SymbolSite {
    /// Span used for hit-testing cursor clicks (e.g., `*alias`, `local.name`, `"#/$defs/Foo"`).
    hit_span: Span,
    /// Exact editable span replaced during rename (e.g., `alias` without `*`, `name` without `local.`).
    edit_span: Span,
    /// Target definition span for go-to-definition.
    def_span: Option<Span>,
    /// Current logical symbol name.
    name: String,
    /// Kind of rename group so edits are formatted appropriately.
    group_id: usize,
    kind: SiteKind,
    /// `false` for non-renameable sites (arbitrary JSON pointers or unsliceable escaped refs).
    renameable: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum SiteKind {
    YamlAnchorOrAlias,
    JsonDefKey,
    JsonAnchorValue,
    JsonRefPointer,
    JsonRefAnchor,
    XmlIdOrRef,
    HclLocal,
}

/// Resolves `textDocument/definition` at `byte_off`, returning an LSP `Location` or `None`.
pub(super) fn find_definition(
    uri: &str,
    doc: &DocEntry,
    byte_off: usize,
    enc: PosEncoding,
    session: Option<&EditSession>,
) -> Option<SV> {
    let sites = collect_symbol_sites(doc, session);
    let hit = find_hit(&sites, byte_off)?;
    let (ds, de) = hit.def_span?;
    let (sl, sc) = doc.line_index.to_position(&doc.text, ds, enc);
    let (el, ec) = doc.line_index.to_position(&doc.text, de, enc);
    Some(s_obj(vec![
        ss("uri", uri),
        sf("range", lsp_range(sl, sc, el, ec)),
    ]))
}

/// Resolves `textDocument/prepareRename` at `byte_off`, returning `{ range, placeholder }` or `None`.
pub(super) fn prepare_rename(
    doc: &DocEntry,
    byte_off: usize,
    enc: PosEncoding,
    session: Option<&EditSession>,
) -> Option<SV> {
    let sites = collect_symbol_sites(doc, session);
    let hit = find_hit(&sites, byte_off)?;
    if !group_is_renameable(&sites, hit) {
        return None;
    }
    let (es, ee) = hit.edit_span;
    let (sl, sc) = doc.line_index.to_position(&doc.text, es, enc);
    let (el, ec) = doc.line_index.to_position(&doc.text, ee, enc);
    Some(s_obj(vec![
        sf("range", lsp_range(sl, sc, el, ec)),
        ss("placeholder", hit.name.clone()),
    ]))
}

/// Resolves `textDocument/rename` at `byte_off` with `new_name`, returning a minimal LSP `WorkspaceEdit`.
pub(super) fn compute_rename(
    uri: &str,
    doc: &DocEntry,
    byte_off: usize,
    new_name: &str,
    enc: PosEncoding,
    session: Option<&EditSession>,
) -> Result<Option<SV>, &'static str> {
    let sites = collect_symbol_sites(doc, session);
    let Some(hit) = find_hit(&sites, byte_off) else {
        return Ok(None);
    };
    if !group_is_renameable(&sites, hit) {
        return Ok(None);
    }

    let sanitized = validate_new_name(hit.kind, new_name)?;
    let mut raw_edits: Vec<(usize, usize, String)> = sites
        .iter()
        .filter(|s| s.group_id == hit.group_id)
        .map(|site| {
            (
                site.edit_span.0,
                site.edit_span.1,
                format_site_replacement(site, sanitized),
            )
        })
        .collect();
    raw_edits.sort_by_key(|&(s, e, _)| (s, e));
    raw_edits.dedup_by(|a, b| a.0 == b.0 && a.1 == b.1);
    if raw_edits.windows(2).any(|w| w[0].1 > w[1].0) {
        return Err("Overlapping rename edit spans");
    }

    let mut lsp_edits = Vec::with_capacity(raw_edits.len());
    for (s, e, rep) in raw_edits {
        let (sl, sc) = doc.line_index.to_position(&doc.text, s, enc);
        let (el, ec) = doc.line_index.to_position(&doc.text, e, enc);
        lsp_edits.push(s_obj(vec![
            sf("range", lsp_range(sl, sc, el, ec)),
            ss("newText", rep),
        ]));
    }
    let changes = s_obj(vec![sf(uri, SV::List(lsp_edits))]);
    Ok(Some(s_obj(vec![sf("changes", changes)])))
}

fn group_is_renameable(sites: &[SymbolSite], hit: &SymbolSite) -> bool {
    hit.renameable
        && sites
            .iter()
            .filter(|s| s.group_id == hit.group_id)
            .all(|s| s.renameable)
}

fn find_hit(sites: &[SymbolSite], byte_off: usize) -> Option<&SymbolSite> {
    sites
        .iter()
        .filter(|s| byte_off >= s.hit_span.0 && byte_off <= s.hit_span.1)
        .min_by_key(|s| s.hit_span.1.saturating_sub(s.hit_span.0))
}

fn validate_new_name(kind: SiteKind, raw: &str) -> Result<&str, &'static str> {
    match kind {
        SiteKind::YamlAnchorOrAlias => {
            let trimmed = raw
                .strip_prefix('&')
                .or_else(|| raw.strip_prefix('*'))
                .unwrap_or(raw);
            if trimmed.is_empty()
                || trimmed.bytes().any(|b| {
                    b.is_ascii_whitespace() || matches!(b, b',' | b'[' | b']' | b'{' | b'}')
                })
            {
                return Err("Invalid YAML anchor name");
            }
            Ok(trimmed)
        }
        SiteKind::JsonDefKey
        | SiteKind::JsonAnchorValue
        | SiteKind::JsonRefPointer
        | SiteKind::JsonRefAnchor => {
            let trimmed = raw.strip_prefix('#').unwrap_or(raw);
            if trimmed.is_empty() {
                return Err("Empty rename target");
            }
            Ok(trimmed)
        }
        SiteKind::XmlIdOrRef => {
            let trimmed = raw.strip_prefix('#').unwrap_or(raw);
            if trimmed.is_empty()
                || trimmed.bytes().any(|b| {
                    b.is_ascii_whitespace() || matches!(b, b'<' | b'>' | b'"' | b'\'' | b'&')
                })
            {
                return Err("Invalid XML ID");
            }
            Ok(trimmed)
        }
        SiteKind::HclLocal => {
            let trimmed = raw.strip_prefix("local.").unwrap_or(raw);
            if !is_valid_hcl_ident(trimmed) {
                return Err("Invalid HCL local identifier");
            }
            Ok(trimmed)
        }
    }
}

fn format_site_replacement(site: &SymbolSite, new_name: &str) -> String {
    match site.kind {
        SiteKind::YamlAnchorOrAlias | SiteKind::XmlIdOrRef | SiteKind::HclLocal => {
            new_name.to_owned()
        }
        SiteKind::JsonDefKey | SiteKind::JsonAnchorValue | SiteKind::JsonRefAnchor => {
            escape_json_inner(new_name)
        }
        SiteKind::JsonRefPointer => escape_json_inner(&encode_seg(new_name)),
    }
}

fn escape_json_inner(s: &str) -> String {
    let q = quote_json_string(s);
    q[1..q.len().saturating_sub(1)].to_owned()
}

fn collect_symbol_sites(doc: &DocEntry, session: Option<&EditSession>) -> Vec<SymbolSite> {
    let Some(session) = session else {
        return Vec::new();
    };
    match doc.format {
        F::Yaml => collect_yaml_sites(session.tree()),
        F::Json | F::Jsonc | F::Json5 => collect_json_schema_sites(&doc.text, session),
        F::Xml | F::Html => collect_xml_sites(&doc.text, session.tree()),
        F::Hcl => collect_hcl_local_sites(session.tree()),
        _ => Vec::new(),
    }
}

// ============================================================================
// 1. YAML: `&anchor` <-> `*alias`
// ============================================================================

fn collect_yaml_sites(tree: &CstTree) -> Vec<SymbolSite> {
    let mut sites = Vec::new();
    // Tracks active anchor `(group_id, def_span)` per anchor name (reset across `---` / `...`).
    let mut active_anchors: HashMap<String, (usize, Span)> = HashMap::new();
    let mut next_group = 1usize;

    for idx in 0..tree.tokens().len() {
        let tid = TokenId(idx as u32);
        let Some(tok) = tree.token(tid) else {
            continue;
        };
        if tok.span.is_synth() {
            continue;
        }
        let kind = tok.token_kind();
        let raw = tree.token_bytes(tid);
        if kind == TokenKind::PUNCT && matches!(raw, b"---" | b"...") {
            active_anchors.clear();
            continue;
        }
        if kind != TokenKind::ANCHOR && kind != TokenKind::ALIAS {
            continue;
        }
        if raw.len() < 2 {
            continue;
        }
        let Ok(name) = core::str::from_utf8(&raw[1..]) else {
            continue;
        };
        let start = tok.span.offset() as usize;
        let end = start.saturating_add(tok.span.len() as usize);
        let name_span = (start + 1, end);

        if kind == TokenKind::ANCHOR {
            let gid = next_group;
            next_group += 1;
            active_anchors.insert(name.to_owned(), (gid, (start, end)));
            sites.push(SymbolSite {
                hit_span: (start, end),
                edit_span: name_span,
                def_span: Some((start, end)),
                name: name.to_owned(),
                group_id: gid,
                kind: SiteKind::YamlAnchorOrAlias,
                renameable: true,
            });
        } else {
            let (gid, def_span) = if let Some(&(g, ds)) = active_anchors.get(name) {
                (g, Some(ds))
            } else {
                let g = next_group;
                next_group += 1;
                (g, None)
            };
            sites.push(SymbolSite {
                hit_span: (start, end),
                edit_span: name_span,
                def_span,
                name: name.to_owned(),
                group_id: gid,
                kind: SiteKind::YamlAnchorOrAlias,
                renameable: true,
            });
        }
    }
    sites
}

// ============================================================================
// 2. JSON / JSONC / JSON5: `$ref` <-> `$defs` / `definitions` / `$anchor`
// ============================================================================

fn collect_json_schema_sites(text: &str, session: &EditSession) -> Vec<SymbolSite> {
    let Ok((tape, _facts, prov)) = session.project_tape() else {
        return Vec::new();
    };
    let tree = session.tree();
    let nodes = tape.nodes();
    if nodes.is_empty() || prov.len() < nodes.len() {
        return Vec::new();
    }

    let mut def_map: NamedDefMap = HashMap::new();
    let mut anchor_map: NamedDefMap = HashMap::new();
    let mut refs: RefOccList = Vec::new();
    let mut next_group = 1usize;

    collect_json_defs_and_refs(
        tree,
        &tape,
        &prov,
        0,
        &mut Vec::new(),
        &mut def_map,
        &mut anchor_map,
        &mut refs,
        &mut next_group,
    );

    let mut sites = Vec::new();

    for &(gid, ref name, hit_span, inner_span) in def_map.values() {
        sites.push(SymbolSite {
            hit_span,
            edit_span: inner_span,
            def_span: Some(hit_span),
            name: name.clone(),
            group_id: gid,
            kind: SiteKind::JsonDefKey,
            renameable: true,
        });
    }

    for &(gid, ref name, hit_span, inner_span) in anchor_map.values() {
        sites.push(SymbolSite {
            hit_span,
            edit_span: inner_span,
            def_span: Some(hit_span),
            name: name.clone(),
            group_id: gid,
            kind: SiteKind::JsonAnchorValue,
            renameable: true,
        });
    }

    for (ref_val, hit_span, inner_span) in refs {
        let Some(frag) = ref_val.strip_prefix('#') else {
            continue;
        };
        if frag.is_empty() {
            continue;
        }
        let raw_inner = text.get(inner_span.0..inner_span.1).unwrap_or("");
        if let Some(ptr) = frag.strip_prefix('/') {
            let parts: Vec<&str> = ptr.split('/').collect();
            if parts.len() >= 2 && matches!(parts[0], "$defs" | "definitions") {
                let container_prefix = format!("#/{}/", parts[0]);
                let raw_name = parts[1];
                let decoded_name = decode_seg(raw_name).unwrap_or_else(|| raw_name.to_owned());
                let canonical_key = format!("{container_prefix}{raw_name}");
                let alt_key = format!("{container_prefix}{decoded_name}");
                if let Some(&(gid, ref def_name, def_span, _)) = def_map
                    .get(&canonical_key)
                    .or_else(|| def_map.get(&alt_key))
                {
                    let (seg_edit_span, renameable) =
                        match json_raw_pointer_seg_span(raw_inner, inner_span.0, 1) {
                            Some(sp) => (sp, true),
                            None => (inner_span, false),
                        };
                    let exact_def_span = if parts.len() > 2 {
                        resolve_json_pointer_span(tree, &tape, &prov, ptr).unwrap_or(def_span)
                    } else {
                        def_span
                    };

                    sites.push(SymbolSite {
                        hit_span,
                        edit_span: seg_edit_span,
                        def_span: Some(exact_def_span),
                        name: def_name.clone(),
                        group_id: gid,
                        kind: SiteKind::JsonRefPointer,
                        renameable,
                    });
                    continue;
                }
            }
            // Arbitrary local JSON pointer: go-to-definition supported, rename disallowed.
            if let Some(target_span) = resolve_json_pointer_span(tree, &tape, &prov, ptr) {
                let gid = next_group;
                next_group += 1;
                sites.push(SymbolSite {
                    hit_span,
                    edit_span: inner_span,
                    def_span: Some(target_span),
                    name: ref_val,
                    group_id: gid,
                    kind: SiteKind::JsonRefPointer,
                    renameable: false,
                });
            }
        } else {
            let anchor_key = format!("#{frag}");
            if let Some(&(gid, ref aname, def_span, _)) = anchor_map.get(&anchor_key) {
                let (edit_span, renameable) =
                    match json_raw_after_hash_span(raw_inner, inner_span.0) {
                        Some(sp) => (sp, true),
                        None => (inner_span, false),
                    };
                sites.push(SymbolSite {
                    hit_span,
                    edit_span,
                    def_span: Some(def_span),
                    name: aname.clone(),
                    group_id: gid,
                    kind: SiteKind::JsonRefAnchor,
                    renameable,
                });
            }
        }
    }

    sites
}

/// Steps one atomic JSON string character unit (literal UTF-8 char, 2-byte escape like `\/`,
/// `\uXXXX`, or a surrogate pair `\uD800..\uDBFF\uDC00..\uDFFF`), returning `(next_offset, decoded_char)`.
/// Returns `None` on malformed/unsupported escapes so callers never slice mid-escape.
fn next_json_str_unit(raw: &str, i: usize) -> Option<(usize, Option<char>)> {
    let b = raw.as_bytes();
    let &first = b.get(i)?;
    if first != b'\\' {
        let ch = raw[i..].chars().next()?;
        return Some((i + ch.len_utf8(), Some(ch)));
    }
    let &esc = b.get(i + 1)?;
    match esc {
        b'"' => Some((i + 2, Some('"'))),
        b'\\' => Some((i + 2, Some('\\'))),
        b'/' => Some((i + 2, Some('/'))),
        b'b' => Some((i + 2, Some('\x08'))),
        b'f' => Some((i + 2, Some('\x0C'))),
        b'n' => Some((i + 2, Some('\n'))),
        b'r' => Some((i + 2, Some('\r'))),
        b't' => Some((i + 2, Some('\t'))),
        b'u' => {
            let u1 = u16::from_str_radix(raw.get(i + 2..i + 6)?, 16).ok()?;
            if (0xD800..=0xDBFF).contains(&u1) {
                if raw.get(i + 6..i + 8) != Some("\\u") {
                    return None;
                }
                let u2 = u16::from_str_radix(raw.get(i + 8..i + 12)?, 16).ok()?;
                if !(0xDC00..=0xDFFF).contains(&u2) {
                    return None;
                }
                Some((i + 12, None))
            } else if (0xDC00..=0xDFFF).contains(&u1) {
                None
            } else {
                Some((i + 6, char::from_u32(u32::from(u1))))
            }
        }
        _ => None,
    }
}

/// Computes the exact raw byte span of RFC 6901 pointer segment `target_seg` (0-indexed after `#/`)
/// inside a JSON string token body, stepping escapes atomically.
fn json_raw_pointer_seg_span(raw_inner: &str, base: usize, target_seg: usize) -> Option<Span> {
    let (i1, c0) = next_json_str_unit(raw_inner, 0)?;
    if c0 != Some('#') {
        return None;
    }
    let (mut i, c1) = next_json_str_unit(raw_inner, i1)?;
    if c1 != Some('/') {
        return None;
    }
    let mut seg_idx = 0usize;
    let mut seg_start = i;
    while i < raw_inner.len() {
        let cur = i;
        let (next_i, ch) = next_json_str_unit(raw_inner, cur)?;
        if ch == Some('/') {
            if seg_idx == target_seg {
                return Some((base + seg_start, base + cur));
            }
            seg_idx += 1;
            seg_start = next_i;
        }
        i = next_i;
    }
    (seg_idx == target_seg).then_some((base + seg_start, base + raw_inner.len()))
}

/// Computes the raw byte span after the leading `#` in a JSON `$ref` anchor string, validating
/// all escape sequences atomically.
fn json_raw_after_hash_span(raw_inner: &str, base: usize) -> Option<Span> {
    let (mut i, c0) = next_json_str_unit(raw_inner, 0)?;
    if c0 != Some('#') || i >= raw_inner.len() {
        return None;
    }
    let start = i;
    while i < raw_inner.len() {
        let (next_i, _) = next_json_str_unit(raw_inner, i)?;
        i = next_i;
    }
    Some((base + start, base + raw_inner.len()))
}

#[allow(clippy::too_many_arguments)]
fn collect_json_defs_and_refs(
    tree: &CstTree,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    nid: usize,
    ptr_stack: &mut Vec<String>,
    def_map: &mut NamedDefMap,
    anchor_map: &mut NamedDefMap,
    refs: &mut RefOccList,
    next_group: &mut usize,
) {
    if ptr_stack.len() > 64 {
        return;
    }
    let nodes = tape.nodes();
    let Some(node) = nodes.get(nid) else {
        return;
    };
    let mut buf = Vec::new();

    match node.kind() {
        Some(NodeKind::Object) => {
            let is_defs_container =
                ptr_stack.len() == 1 && matches!(ptr_stack[0].as_str(), "$defs" | "definitions");
            let mut cur = nid + 1;
            let end = tape.next_sibling(nid).min(nodes.len());
            while cur < end {
                let kn = nodes[cur];
                let val_idx = tape.next_sibling(cur);
                if val_idx >= end {
                    break;
                }
                if !kn.is_container()
                    && let Ok(key) = core::str::from_utf8(tape.decode_key_bytes(kn, &mut buf))
                {
                    let key_owned = key.to_owned();
                    if is_defs_container && let Some((ks, ke)) = prov_byte_span(tree, prov[cur]) {
                        let inner = strip_outer_quotes(tree.source().as_bytes(), (ks, ke));
                        let gid = *next_group;
                        *next_group += 1;
                        let enc_key = encode_seg(&key_owned);
                        let ptr = format!("#/{}/{enc_key}", ptr_stack[0]);
                        def_map.insert(ptr, (gid, key_owned.clone(), (ks, ke), inner));
                    }
                    if key_owned == "$anchor"
                        && nodes[val_idx].kind() == Some(NodeKind::String)
                        && let Some((vs, ve)) = prov_byte_span(tree, prov[val_idx])
                    {
                        let mut vbuf = Vec::new();
                        let aname = tape.decode_string_lossy(nodes[val_idx], &mut vbuf);
                        if !aname.is_empty() {
                            let inner = strip_outer_quotes(tree.source().as_bytes(), (vs, ve));
                            let gid = *next_group;
                            *next_group += 1;
                            anchor_map.insert(format!("#{aname}"), (gid, aname, (vs, ve), inner));
                        }
                    }
                    if key_owned == "$ref"
                        && nodes[val_idx].kind() == Some(NodeKind::String)
                        && let Some((vs, ve)) = prov_byte_span(tree, prov[val_idx])
                    {
                        let mut vbuf = Vec::new();
                        let rval = tape.decode_string_lossy(nodes[val_idx], &mut vbuf);
                        let inner = strip_outer_quotes(tree.source().as_bytes(), (vs, ve));
                        refs.push((rval, (vs, ve), inner));
                    }
                    ptr_stack.push(key_owned);
                    collect_json_defs_and_refs(
                        tree, tape, prov, val_idx, ptr_stack, def_map, anchor_map, refs, next_group,
                    );
                    ptr_stack.pop();
                }
                cur = tape.next_sibling(val_idx);
            }
        }
        Some(NodeKind::Array) => {
            let mut cur = nid + 1;
            let end = tape.next_sibling(nid).min(nodes.len());
            let mut i = 0usize;
            while cur < end {
                ptr_stack.push(i.to_string());
                collect_json_defs_and_refs(
                    tree, tape, prov, cur, ptr_stack, def_map, anchor_map, refs, next_group,
                );
                ptr_stack.pop();
                cur = tape.next_sibling(cur);
                i += 1;
            }
        }
        _ => {}
    }
}

fn resolve_json_pointer_span(
    tree: &CstTree,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    ptr: &str,
) -> Option<Span> {
    let full = format!("/{ptr}");
    let val_idx = lookup_tape(tape, &full)?;
    let target_idx = if val_idx > 0
        && tape.nodes().get(val_idx - 1).and_then(|n| n.role()) == Some(NodeRole::Key)
    {
        val_idx - 1
    } else {
        val_idx
    };
    prov_byte_span(tree, *prov.get(target_idx)?)
}

fn strip_outer_quotes(src: &[u8], span: Span) -> Span {
    let (s, e) = span;
    if e >= s + 2 && e <= src.len() {
        let first = src[s];
        let last = src[e - 1];
        if (first == b'"' && last == b'"') || (first == b'\'' && last == b'\'') {
            return (s + 1, e - 1);
        }
    }
    (s, e)
}

// ============================================================================
// 3. XML / HTML: `id="..."` / `xml:id="..."` <-> `#id` (ref attrs) / `idref` / `idrefs` / `for`
// ============================================================================

fn is_xml_hash_ref_attr(name_lc: &str) -> bool {
    matches!(name_lc, "href" | "xlink:href" | "src" | "usemap")
}

fn is_aria_idref_attr(name_lc: &str) -> bool {
    matches!(
        name_lc,
        "aria-activedescendant"
            | "aria-controls"
            | "aria-describedby"
            | "aria-details"
            | "aria-errormessage"
            | "aria-flowto"
            | "aria-labelledby"
            | "aria-owns"
    )
}

fn collect_xml_sites(text: &str, tree: &CstTree) -> Vec<SymbolSite> {
    let src = tree.source().as_bytes();
    let mut defs: HashMap<String, (usize, Span)> = HashMap::new();
    let mut def_list: Vec<(String, usize, Span)> = Vec::new();
    let mut refs: RefOccList = Vec::new();
    let mut next_group = 1usize;

    for idx in 0..tree.nodes().len() {
        let nid = NodeId(idx as u32);
        let Some(node) = tree.node(nid) else {
            continue;
        };
        if node.syntax_kind() != SyntaxKind::XML_ATTR {
            continue;
        }
        let mut attr_name: Option<String> = None;
        let mut val_span: Option<Span> = None;
        for &ch in tree.children_of(nid) {
            if let Some(tid) = ch.as_token() {
                let Some(tok) = tree.token(tid) else {
                    continue;
                };
                if tok.span.is_synth() {
                    continue;
                }
                let raw = tree.token_bytes(tid);
                if attr_name.is_none() && tok.token_kind() == TokenKind::IDENT {
                    if let Ok(s) = core::str::from_utf8(raw) {
                        attr_name = Some(s.to_owned());
                    }
                } else if attr_name.is_some()
                    && matches!(tok.token_kind(), TokenKind::STRING | TokenKind::SCALAR)
                {
                    let s = tok.span.offset() as usize;
                    let e = s.saturating_add(tok.span.len() as usize);
                    val_span = Some((s, e));
                }
            }
        }
        let (Some(name), Some(vspan)) = (attr_name, val_span) else {
            continue;
        };
        let inner = strip_outer_quotes(src, vspan);
        if inner.0 >= inner.1 || inner.1 > text.len() {
            continue;
        }
        let val = &text[inner.0..inner.1];
        let name_lc = name.to_ascii_lowercase();

        if name_lc == "id" || name_lc == "xml:id" {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                let lead = val.len() - val.trim_start().len();
                let sp = (inner.0 + lead, inner.0 + lead + trimmed.len());
                let gid = if let Some(&(g, _)) = defs.get(trimmed) {
                    g
                } else {
                    let g = next_group;
                    next_group += 1;
                    defs.insert(trimmed.to_owned(), (g, sp));
                    g
                };
                def_list.push((trimmed.to_owned(), gid, sp));
            }
        } else if matches!(name_lc.as_str(), "idref" | "for") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                let lead = val.len() - val.trim_start().len();
                let sp = (inner.0 + lead, inner.0 + lead + trimmed.len());
                refs.push((trimmed.to_owned(), sp, sp));
            }
        } else if name_lc == "idrefs" || is_aria_idref_attr(&name_lc) {
            let mut offset = 0usize;
            for tok in val.split_ascii_whitespace() {
                if let Some(rel) = val[offset..].find(tok) {
                    let s = inner.0 + offset + rel;
                    let e = s + tok.len();
                    refs.push((tok.to_owned(), (s, e), (s, e)));
                    offset += rel + tok.len();
                }
            }
        } else if is_xml_hash_ref_attr(&name_lc)
            && let Some(target_id) = val.strip_prefix('#')
            && !target_id.is_empty()
            && !target_id.contains(['/', '?', '&'])
        {
            let edit_span = (inner.0 + 1, inner.1);
            refs.push((target_id.to_owned(), inner, edit_span));
        }
    }

    let mut sites = Vec::new();
    for (name, gid, sp) in def_list {
        sites.push(SymbolSite {
            hit_span: sp,
            edit_span: sp,
            def_span: Some(sp),
            name,
            group_id: gid,
            kind: SiteKind::XmlIdOrRef,
            renameable: true,
        });
    }
    for (name, hit_span, edit_span) in refs {
        let (gid, def_span) = if let Some(&(g, ds)) = defs.get(&name) {
            (g, Some(ds))
        } else {
            let g = next_group;
            next_group += 1;
            (g, None)
        };
        sites.push(SymbolSite {
            hit_span,
            edit_span,
            def_span,
            name,
            group_id: gid,
            kind: SiteKind::XmlIdOrRef,
            renameable: true,
        });
    }
    sites
}

// ============================================================================
// 4. HCL: `locals { name = ... }` <-> `local.name`
// ============================================================================

fn has_hcl_template(s: &str) -> bool {
    s.contains("${") || s.contains("%{")
}

fn collect_hcl_local_sites(tree: &CstTree) -> Vec<SymbolSite> {
    let mut defs: HashMap<String, (usize, Span)> = HashMap::new();
    let mut sites = Vec::new();
    let mut next_group = 1usize;

    for idx in 0..tree.nodes().len() {
        let nid = NodeId(idx as u32);
        let Some(node) = tree.node(nid) else {
            continue;
        };
        if node.syntax_kind() != SK_BLOCK {
            continue;
        }
        let Some(first_tid) = tree.first_token(nid) else {
            continue;
        };
        if tree.token_bytes(first_tid) != b"locals" {
            continue;
        }
        collect_hcl_block_local_attrs(tree, nid, &mut defs, &mut sites, &mut next_group);
    }

    for idx in 0..tree.nodes().len() {
        let nid = NodeId(idx as u32);
        let Some(node) = tree.node(nid) else {
            continue;
        };
        let sk = node.syntax_kind();
        if sk == SK_EXPR {
            for &ch in tree.children_of(nid) {
                let Some(tid) = ch.as_token() else { continue };
                let Some(tok) = tree.token(tid) else { continue };
                if tok.span.is_synth() {
                    continue;
                }
                if let Ok(expr_s) = core::str::from_utf8(tree.token_bytes(tid)) {
                    let base = tok.span.offset() as usize;
                    scan_expr_for_local_refs(expr_s, base, &defs, &mut sites, &mut next_group);
                }
            }
        } else if sk == SK_HEREDOC {
            for &ch in tree.children_of(nid) {
                let Some(tid) = ch.as_token() else { continue };
                let Some(tok) = tree.token(tid) else { continue };
                if tok.span.is_synth() {
                    continue;
                }
                if let Ok(raw_s) = core::str::from_utf8(tree.token_bytes(tid))
                    && has_hcl_template(raw_s)
                {
                    let base = tok.span.offset() as usize;
                    scan_hcl_template_locals(raw_s, base, &defs, &mut sites, &mut next_group);
                }
            }
        }
    }

    let tokens = tree.tokens();
    let mut i = 0usize;
    while i < tokens.len() {
        let tid = TokenId(i as u32);
        let tok = tokens[i];
        if tok.span.is_synth() {
            i += 1;
            continue;
        }
        let raw = tree.token_bytes(tid);
        if tok.token_kind() == TokenKind::STRING
            && let Ok(raw_s) = core::str::from_utf8(raw)
            && has_hcl_template(raw_s)
        {
            let tok_off = tok.span.offset() as usize;
            scan_hcl_template_locals(raw_s, tok_off, &defs, &mut sites, &mut next_group);
        } else if tok.token_kind() == TokenKind::IDENT && raw == b"local" {
            let prev_is_dot = i > 0 && tree.token_bytes(TokenId((i - 1) as u32)) == b".";
            if !prev_is_dot
                && i + 2 < tokens.len()
                && tree.token_bytes(TokenId((i + 1) as u32)) == b"."
                && tokens[i + 2].token_kind() == TokenKind::IDENT
                && !tokens[i + 2].span.is_synth()
            {
                let name_tid = TokenId((i + 2) as u32);
                if let Ok(name) = core::str::from_utf8(tree.token_bytes(name_tid)) {
                    let local_s = tok.span.offset() as usize;
                    let name_s = tokens[i + 2].span.offset() as usize;
                    let name_e = name_s.saturating_add(tokens[i + 2].span.len() as usize);
                    let (gid, def_span) = if let Some(&(g, ds)) = defs.get(name) {
                        (g, Some(ds))
                    } else {
                        let g = next_group;
                        next_group += 1;
                        (g, None)
                    };
                    sites.push(SymbolSite {
                        hit_span: (local_s, name_e),
                        edit_span: (name_s, name_e),
                        def_span,
                        name: name.to_owned(),
                        group_id: gid,
                        kind: SiteKind::HclLocal,
                        renameable: true,
                    });
                    i += 3;
                    continue;
                }
            }
        }
        i += 1;
    }

    sites
}

fn collect_hcl_block_local_attrs(
    tree: &CstTree,
    block_nid: NodeId,
    defs: &mut HashMap<String, (usize, Span)>,
    sites: &mut Vec<SymbolSite>,
    next_group: &mut usize,
) {
    let mut stack = vec![block_nid];
    while let Some(cur) = stack.pop() {
        for &ch in tree.children_of(cur) {
            let Some(cn) = ch.as_node() else { continue };
            let Some(node) = tree.node(cn) else { continue };
            if node.syntax_kind() == SK_ATTR {
                if let Some(ktid) = tree.first_token(cn)
                    && let Some(ktok) = tree.token(ktid)
                    && !ktok.span.is_synth()
                    && let Ok(name) = core::str::from_utf8(tree.token_bytes(ktid))
                {
                    let s = ktok.span.offset() as usize;
                    let e = s.saturating_add(ktok.span.len() as usize);
                    let gid = if let Some(&(g, _)) = defs.get(name) {
                        g
                    } else {
                        let g = *next_group;
                        *next_group += 1;
                        defs.insert(name.to_owned(), (g, (s, e)));
                        g
                    };
                    sites.push(SymbolSite {
                        hit_span: (s, e),
                        edit_span: (s, e),
                        def_span: Some((s, e)),
                        name: name.to_owned(),
                        group_id: gid,
                        kind: SiteKind::HclLocal,
                        renameable: true,
                    });
                }
            } else if node.syntax_kind() != SK_BLOCK {
                stack.push(cn);
            }
        }
    }
}

fn scan_hcl_template_locals(
    raw: &str,
    base_off: usize,
    defs: &HashMap<String, (usize, Span)>,
    sites: &mut Vec<SymbolSite>,
    next_group: &mut usize,
) {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i + 2 < bytes.len() {
        // Skip escaped `$${` and `%%{`.
        if (bytes[i] == b'$' && bytes[i + 1] == b'$' && bytes[i + 2] == b'{')
            || (bytes[i] == b'%' && bytes[i + 1] == b'%' && bytes[i + 2] == b'{')
        {
            i += 3;
            continue;
        }
        if (bytes[i] == b'$' || bytes[i] == b'%') && bytes[i + 1] == b'{' {
            let expr_start = i + 2;
            let mut depth = 1usize;
            let mut j = expr_start;
            let mut in_str = false;
            let mut esc = false;
            while j < bytes.len() && depth > 0 {
                if in_str {
                    if esc {
                        esc = false;
                    } else if bytes[j] == b'\\' {
                        esc = true;
                    } else if bytes[j] == b'"' {
                        in_str = false;
                    }
                    j += 1;
                } else if bytes[j] == b'#' || (bytes[j] == b'/' && bytes.get(j + 1) == Some(&b'/'))
                {
                    while j < bytes.len() && bytes[j] != b'\n' {
                        j += 1;
                    }
                } else if bytes[j] == b'/' && bytes.get(j + 1) == Some(&b'*') {
                    j += 2;
                    while j + 1 < bytes.len() && !(bytes[j] == b'*' && bytes[j + 1] == b'/') {
                        j += 1;
                    }
                    j = (j + 2).min(bytes.len());
                } else {
                    match bytes[j] {
                        b'"' => in_str = true,
                        b'{' => depth += 1,
                        b'}' => depth -= 1,
                        _ => {}
                    }
                    j += 1;
                }
            }
            let expr_end = if depth == 0 { j - 1 } else { j };
            scan_expr_for_local_refs(
                &raw[expr_start..expr_end],
                base_off + expr_start,
                defs,
                sites,
                next_group,
            );
            i = j;
            continue;
        }
        i += 1;
    }
}

fn scan_expr_for_local_refs(
    expr: &str,
    base_off: usize,
    defs: &HashMap<String, (usize, Span)>,
    sites: &mut Vec<SymbolSite>,
    next_group: &mut usize,
) {
    let b = expr.as_bytes();
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b'#' || (b[i] == b'/' && b.get(i + 1) == Some(&b'/')) {
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b[i] == b'/' && b.get(i + 1) == Some(&b'*') {
            i += 2;
            while i + 1 < b.len() && !(b[i] == b'*' && b[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(b.len());
            continue;
        }
        if b[i] == b'"' {
            let s_start = i;
            i += 1;
            let mut esc = false;
            while i < b.len() {
                if esc {
                    esc = false;
                } else if b[i] == b'\\' {
                    esc = true;
                } else if b[i] == b'"' {
                    i += 1;
                    break;
                }
                i += 1;
            }
            let lit = &expr[s_start..i];
            if has_hcl_template(lit) {
                scan_hcl_template_locals(lit, base_off + s_start, defs, sites, next_group);
            }
            continue;
        }
        if b[i..].starts_with(b"local.") {
            let prev_ok = i == 0
                || !(b[i - 1].is_ascii_alphanumeric() || matches!(b[i - 1], b'_' | b'-' | b'.'));
            if prev_ok {
                let name_start = i + 6;
                if name_start < b.len()
                    && (b[name_start].is_ascii_alphabetic() || b[name_start] == b'_')
                {
                    let mut name_end = name_start + 1;
                    while name_end < b.len()
                        && (b[name_end].is_ascii_alphanumeric()
                            || matches!(b[name_end], b'_' | b'-'))
                    {
                        name_end += 1;
                    }
                    let name = &expr[name_start..name_end];
                    let (gid, def_span) = if let Some(&(g, ds)) = defs.get(name) {
                        (g, Some(ds))
                    } else {
                        let g = *next_group;
                        *next_group += 1;
                        (g, None)
                    };
                    sites.push(SymbolSite {
                        hit_span: (base_off + i, base_off + name_end),
                        edit_span: (base_off + name_start, base_off + name_end),
                        def_span,
                        name: name.to_owned(),
                        group_id: gid,
                        kind: SiteKind::HclLocal,
                        renameable: true,
                    });
                    i = name_end;
                    continue;
                }
            }
        }
        i += 1;
    }
}

fn is_valid_hcl_ident(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}
