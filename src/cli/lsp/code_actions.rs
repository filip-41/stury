//! Lossless `textDocument/codeAction` provider backed by `EditSession` (`stury::ops::edit`),
//! emitting minimal comment-preserving LSP `WorkspaceEdit`s alongside strict JSON syntax fixes.

#![forbid(unsafe_code)]

use std::cmp::Ordering;
use std::collections::BTreeSet;

use stury::formats::dispatch::ReadOptions;
use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue as SV;
use stury::model::cst::TextEdit;
use stury::model::cst::editor::TapeProvenance;
use stury::model::format::FormatId as F;
use stury::model::{NodeKind, TreeTape};
use stury::ops::edit::{EditOptions, EditSession, EditTarget, InsertSpec, Position, ValueSpec};
use stury::ops::schema::{Decimal128, ValidateOptions, ValidateScratch};

use super::position::{
    PathSeg, collect_object_keys_at, format_path, path_to_edit_steps, pointer_to_path,
    prov_byte_span, resolve_tape_node,
};
use super::schema_ctx::{I64_MAX_PLUS_ONE_F64, LoadedSchema};
use super::{DocEntry, LineIndex, MAX_DIAGS, PosEncoding, code_action, lsp_range};
use crate::cli::input::{s_obj, sf, ss};

const MAX_CODE_ACTIONS: usize = 32;

/// Builds LSP `CodeAction[]` for `uri` / `doc` overlapping `req_range` (`start_byte..=end_byte`).
#[allow(clippy::too_many_arguments)]
pub(super) fn build_code_actions(
    uri: &str,
    doc: &DocEntry,
    req_range: Option<(usize, usize)>,
    only_kinds: Option<&[String]>,
    enc: PosEncoding,
    schema: Option<&LoadedSchema>,
    session: Option<&EditSession>,
    scratch: &mut ValidateScratch,
) -> Vec<SV> {
    let mut actions = Vec::new();
    let mut seen_titles = BTreeSet::new();
    let idx = &doc.line_index;

    let want_kind = |kind: &str| -> bool {
        match only_kinds {
            None | Some([]) => true,
            Some(list) => list.iter().any(|k| {
                kind == k
                    || kind.starts_with(&format!("{k}."))
                    || k.starts_with(&format!("{kind}."))
            }),
        }
    };

    // 1. Strict JSON single-span syntax quick-fixes (preserved for invalid JSON documents).
    if doc.format == F::Json && want_kind("quickfix") {
        if let Some(comma_off) = find_trailing_comma(&doc.text) {
            let mut patched = doc.text.clone();
            patched.remove(comma_off);
            if fjson::build_with_options(patched.as_bytes(), fjson::ParseOptions::default()).is_ok()
            {
                let (sl, sc) = idx.to_position(&doc.text, comma_off, enc);
                let (el, ec) = idx.to_position(&doc.text, comma_off + 1, enc);
                let edit = s_obj(vec![
                    sf("range", lsp_range(sl, sc, el, ec)),
                    ss("newText", ""),
                ]);
                push_action(
                    &mut actions,
                    &mut seen_titles,
                    "Remove trailing comma",
                    "quickfix",
                    uri,
                    vec![edit],
                );
            }
        }
        if let Some((start, end, replacement)) = find_unquoted_or_single_quoted_key(&doc.text) {
            let mut patched = doc.text.clone();
            patched.replace_range(start..end, &replacement);
            if fjson::build_with_options(patched.as_bytes(), fjson::ParseOptions::default()).is_ok()
            {
                let (sl, sc) = idx.to_position(&doc.text, start, enc);
                let (el, ec) = idx.to_position(&doc.text, end, enc);
                let edit = s_obj(vec![
                    sf("range", lsp_range(sl, sc, el, ec)),
                    ss("newText", replacement),
                ]);
                push_action(
                    &mut actions,
                    &mut seen_titles,
                    "Quote JSON object key",
                    "quickfix",
                    uri,
                    vec![edit],
                );
            }
        }
    }

    // 2. Lossless EditSession-backed schema quick-fixes & source/refactor actions.
    // Project tape ONCE per request and pass `(&tape, &prov)` into all sub-providers.
    let Some(base_session) = session else {
        return actions;
    };
    let Ok((tape, _facts, prov)) = base_session.project_tape() else {
        return actions;
    };

    // 2a. Schema quick-fixes (add missing required property, coerce scalar type, remove unknown key).
    if want_kind("quickfix")
        && let Some(loaded) = schema
    {
        add_schema_quick_fixes(
            uri,
            doc,
            idx,
            enc,
            req_range,
            loaded,
            base_session,
            &tape,
            &prov,
            scratch,
            &mut actions,
            &mut seen_titles,
        );
    }

    // 2b. Lossless sort-keys source action (preserves all comments via EditSession::reorder).
    if actions.len() < MAX_CODE_ACTIONS
        && (want_kind("source.fixAll") || want_kind("source.sortKeys") || want_kind("refactor"))
    {
        let sort_kind = match only_kinds {
            Some(list) if list.iter().any(|k| k == "source.sortKeys") => "source.sortKeys",
            Some(list)
                if list.iter().any(|k| k == "refactor")
                    && !list.iter().any(|k| k.starts_with("source")) =>
            {
                "refactor"
            }
            _ => "source.fixAll",
        };
        if let Some(lsp_edits) =
            build_lossless_sort_keys(base_session, &tape, &prov, &doc.text, idx, enc)
        {
            push_action(
                &mut actions,
                &mut seen_titles,
                "Sort object keys",
                sort_kind,
                uri,
                lsp_edits,
            );
        }
    }

    // 2c. Lossless flow <-> block reflow action where supported by the format's CST driver.
    if actions.len() < MAX_CODE_ACTIONS
        && want_kind("refactor.rewrite")
        && supports_flow_block_reflow(doc.format)
    {
        add_reflow_actions(
            uri,
            doc,
            idx,
            enc,
            req_range,
            base_session,
            &tape,
            &prov,
            &mut actions,
            &mut seen_titles,
        );
    }

    actions
}

fn push_action(
    actions: &mut Vec<SV>,
    seen: &mut BTreeSet<String>,
    title: &str,
    kind: &str,
    uri: &str,
    edits: Vec<SV>,
) {
    if actions.len() >= MAX_CODE_ACTIONS || edits.is_empty() {
        return;
    }
    if seen.insert(title.to_owned()) {
        actions.push(code_action(title, kind, uri, edits));
    }
}

fn text_edits_to_lsp(
    doc_text: &str,
    idx: &LineIndex,
    enc: PosEncoding,
    edits: &[TextEdit],
) -> Option<Vec<SV>> {
    if edits.is_empty() {
        return None;
    }
    let mut out = Vec::with_capacity(edits.len());
    for e in edits {
        let new_text = String::from_utf8(e.replacement.clone()).ok()?;
        let (sl, sc) = idx.to_position(doc_text, e.start, enc);
        let (el, ec) = idx.to_position(doc_text, e.end, enc);
        out.push(s_obj(vec![
            sf("range", lsp_range(sl, sc, el, ec)),
            ss("newText", new_text),
        ]));
    }
    Some(out)
}

#[allow(clippy::too_many_arguments)]
fn add_schema_quick_fixes(
    uri: &str,
    doc: &DocEntry,
    idx: &LineIndex,
    enc: PosEncoding,
    req_range: Option<(usize, usize)>,
    loaded: &LoadedSchema,
    base_session: &EditSession,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    scratch: &mut ValidateScratch,
    actions: &mut Vec<SV>,
    seen_titles: &mut BTreeSet<String>,
) {
    let cancel_tok = crate::cli::cancel::token();
    let mut opts = ValidateOptions::default();
    opts.max_errors = MAX_DIAGS;
    let rep = crate::cli::schema::validate_doc_bytes(
        &loaded.doc,
        doc.format,
        doc.text.as_bytes(),
        &opts,
        &ReadOptions::default(),
        scratch,
        Some(cancel_tok),
    );
    if rep.valid || rep.cancelled {
        return;
    }

    for (finding, detail) in rep.result.findings.iter().zip(&rep.details) {
        if actions.len() >= MAX_CODE_ACTIONS {
            break;
        }
        let path = pointer_to_path(&detail.instance_path, Some(tape));

        // Check whether finding overlaps requested range (or shares its line / enclosing container).
        if let Some((rs, re)) = req_range {
            let f_off = finding.loc.as_ref().map_or(0, |l| l.offset);
            let f_end = f_off.saturating_add(finding.loc.as_ref().map_or(1, |l| l.length.max(1)));
            let span_from_cst = resolve_tape_node(tape, &path)
                .and_then(|nid| prov.get(nid).copied())
                .and_then(|p| prov_byte_span(base_session.tree(), p));
            let (s_lo, s_hi) = span_from_cst.unwrap_or((f_off, f_end));
            let overlaps = ranges_touch_or_same_line(idx, &doc.text, enc, (rs, re), (s_lo, s_hi))
                || ranges_touch_or_same_line(idx, &doc.text, enc, (rs, re), (f_off, f_end));
            if !overlaps {
                continue;
            }
        }

        match detail.rule_id {
            "required" | "dependentRequired" => {
                let Some(parent_nid) = resolve_tape_node(tape, &path) else {
                    continue;
                };
                let existing = collect_object_keys_at(tape, parent_nid);
                let Some(parent_schema) = loaded.view.resolve_path(&path) else {
                    continue;
                };
                let parent_steps = path_to_edit_steps(&path);
                let path_label = format_path(&path);
                for req_key in &parent_schema.required_keys {
                    if existing.contains(req_key) {
                        continue;
                    }
                    let mut child_path = path.clone();
                    child_path.push(PathSeg::Key(req_key.clone()));
                    let val_spec = loaded.view.resolve_path(&child_path).map_or_else(
                        || ValueSpec::String(String::new()),
                        |s| s.placeholder_value_spec(),
                    );

                    let mut session = base_session.clone();
                    let inserted = session
                        .insert(
                            EditTarget::Path(&parent_steps),
                            Position::Last,
                            InsertSpec::Member {
                                key: req_key.clone(),
                                value: val_spec,
                            },
                        )
                        .is_ok();
                    if inserted
                        && let Ok(commit) = session.commit(EditOptions::default())
                        && let Some(lsp_edits) =
                            text_edits_to_lsp(&doc.text, idx, enc, &commit.edits)
                    {
                        push_action(
                            actions,
                            seen_titles,
                            &format!("Add missing required property '{req_key}' at '{path_label}'"),
                            "quickfix",
                            uri,
                            lsp_edits,
                        );
                    }
                }
            }
            "type" => {
                let Some(target_nid) = resolve_tape_node(tape, &path) else {
                    continue;
                };
                let Some(expected) = loaded.view.resolve_path(&path) else {
                    continue;
                };
                let actual = tape.to_scalar(target_nid);
                let Some((coerced, target_ty)) =
                    coerce_unambiguous_scalar(&actual, &expected.types)
                else {
                    continue;
                };
                let steps = path_to_edit_steps(&path);
                let mut session = base_session.clone();
                if session.set(EditTarget::Path(&steps), coerced).is_ok()
                    && let Ok(commit) = session.commit(EditOptions::default())
                    && let Some(lsp_edits) = text_edits_to_lsp(&doc.text, idx, enc, &commit.edits)
                {
                    push_action(
                        actions,
                        seen_titles,
                        &format!("Coerce '{}' to {target_ty}", format_path(&path)),
                        "quickfix",
                        uri,
                        lsp_edits,
                    );
                }
            }
            "false" => {
                // Disallowed unknown property (`additionalProperties: false` / `unevaluatedProperties: false`).
                let Some(PathSeg::Key(key_name)) = path.last() else {
                    continue;
                };
                let parent_path = &path[..path.len() - 1];
                let is_disallowed_unknown =
                    loaded.view.resolve_path(parent_path).is_some_and(|ps| {
                        ps.additional_properties_allowed == Some(false)
                            && !ps.properties.contains_key(key_name)
                    });
                if !is_disallowed_unknown {
                    continue;
                }
                let steps = path_to_edit_steps(&path);
                let mut session = base_session.clone();
                if session.delete(EditTarget::Path(&steps)).is_ok()
                    && let Ok(commit) = session.commit(EditOptions::default())
                    && let Some(lsp_edits) = text_edits_to_lsp(&doc.text, idx, enc, &commit.edits)
                {
                    push_action(
                        actions,
                        seen_titles,
                        &format!(
                            "Remove disallowed property '{key_name}' at '{}'",
                            format_path(parent_path)
                        ),
                        "quickfix",
                        uri,
                        lsp_edits,
                    );
                }
            }
            _ => {}
        }
    }
}

/// Validates canonical RFC 8259 integer grammar `-?(0|[1-9][0-9]*)` (no whitespace, no `+`, no leading zeros).
fn is_rfc8259_int(s: &str) -> bool {
    let b = s.as_bytes();
    let rest = b.strip_prefix(b"-").unwrap_or(b);
    match rest {
        [b'0'] => true,
        [b'1'..=b'9', tail @ ..] => tail.iter().all(u8::is_ascii_digit),
        _ => false,
    }
}

/// Validates canonical RFC 8259 number grammar `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
fn is_rfc8259_number(s: &str) -> bool {
    let b = s.as_bytes();
    let mut i = usize::from(b.first() == Some(&b'-'));
    match b.get(i) {
        Some(b'0') => i += 1,
        Some(b'1'..=b'9') => {
            i += 1;
            while i < b.len() && b[i].is_ascii_digit() {
                i += 1;
            }
        }
        _ => return false,
    }
    if b.get(i) == Some(&b'.') {
        i += 1;
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i == start {
            return false;
        }
    }
    if matches!(b.get(i), Some(b'e' | b'E')) {
        i += 1;
        if matches!(b.get(i), Some(b'+' | b'-')) {
            i += 1;
        }
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i == start {
            return false;
        }
    }
    i == b.len()
}

pub(super) fn coerce_unambiguous_scalar(
    actual: &SV,
    expected_types: &[String],
) -> Option<(ValueSpec, &'static str)> {
    let expects = |t: &str| expected_types.iter().any(|e| e == t);
    match actual {
        SV::Utf8(s) => {
            if expects("integer")
                && is_rfc8259_int(s)
                && let Ok(n) = s.parse::<i64>()
            {
                return Some((ValueSpec::Int(n), "integer"));
            }
            if expects("number") {
                if is_rfc8259_int(s)
                    && let Ok(n) = s.parse::<i64>()
                {
                    return Some((ValueSpec::Int(n), "number"));
                }
                if is_rfc8259_number(s)
                    && let Ok(f) = s.parse::<f64>()
                    && f.is_finite()
                    && let Some(orig) = Decimal128::from_str_exact(s)
                    && let Some(rt) = Decimal128::from_str_exact(&f.to_string())
                    && orig.cmp_exact(rt) == Ordering::Equal
                {
                    return Some((ValueSpec::Float(f), "number"));
                }
            }
            if expects("boolean") {
                if s == "true" {
                    return Some((ValueSpec::Bool(true), "boolean"));
                }
                if s == "false" {
                    return Some((ValueSpec::Bool(false), "boolean"));
                }
            }
            if expects("null") && s == "null" {
                return Some((ValueSpec::Null, "null"));
            }
            None
        }
        SV::Int32(n) if expects("string") => Some((ValueSpec::String(n.to_string()), "string")),
        SV::Int64(n) if expects("string") => Some((ValueSpec::String(n.to_string()), "string")),
        SV::UInt64(n) if expects("string") => Some((ValueSpec::String(n.to_string()), "string")),
        SV::Float64(f) => {
            if expects("integer")
                && f.is_finite()
                && f.fract() == 0.0
                && *f >= i64::MIN as f64
                && *f < I64_MAX_PLUS_ONE_F64
            {
                return Some((ValueSpec::Int(*f as i64), "integer"));
            }
            if expects("string") && f.is_finite() {
                return Some((ValueSpec::String(f.to_string()), "string"));
            }
            None
        }
        SV::Bool(b) if expects("string") => Some((ValueSpec::String(b.to_string()), "string")),
        SV::Null if expects("string") => Some((ValueSpec::String("null".into()), "string")),
        _ => None,
    }
}

fn build_lossless_sort_keys(
    base_session: &EditSession,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    doc_text: &str,
    idx: &LineIndex,
    enc: PosEncoding,
) -> Option<Vec<SV>> {
    let nodes = tape.nodes();
    if prov.len() < nodes.len() {
        return None;
    }

    // Collect every object container needing key sorting (post-order: deepest first).
    let mut plan: Vec<(TapeProvenance, Vec<usize>)> = Vec::new();
    let mut key_buf = Vec::new();
    for (nid, n) in nodes.iter().enumerate().rev() {
        if n.kind() != Some(NodeKind::Object) {
            continue;
        }
        let mut keys: Vec<(usize, Vec<u8>)> = Vec::new();
        let mut cur = nid + 1;
        let end = tape.next_sibling(nid).min(nodes.len());
        let mut member_i = 0usize;
        let mut unsorted = false;
        while cur < end {
            let kb = tape.decode_key_bytes(nodes[cur], &mut key_buf).to_vec();
            if let Some((_, prev)) = keys.last() {
                match prev.cmp(&kb) {
                    Ordering::Greater => unsorted = true,
                    Ordering::Equal => {
                        // Duplicate keys: skip sorting this object safely.
                        unsorted = false;
                        keys.clear();
                        break;
                    }
                    Ordering::Less => {}
                }
            }
            keys.push((member_i, kb));
            member_i += 1;
            let val_idx = tape.next_sibling(cur);
            if val_idx >= end {
                break;
            }
            cur = tape.next_sibling(val_idx);
        }
        if !unsorted || keys.len() < 2 {
            continue;
        }
        keys.sort_by(|a, b| a.1.cmp(&b.1));
        if keys.windows(2).any(|w| w[0].1 == w[1].1) {
            continue;
        }
        let perm: Vec<usize> = keys.into_iter().map(|(orig_i, _)| orig_i).collect();
        plan.push((prov[nid], perm));
    }

    if plan.is_empty() {
        return None;
    }

    let mut session = base_session.clone();
    let mut any_applied = false;
    for (obj_prov, perm) in plan {
        if let Ok(cid) = session.resolve_provenance(obj_prov)
            && session.reorder(EditTarget::Node(cid), &perm).is_ok()
        {
            any_applied = true;
        }
    }
    if !any_applied {
        return None;
    }
    let commit = session.commit(EditOptions::default()).ok()?;
    if commit.bytes == doc_text.as_bytes() {
        return None;
    }
    text_edits_to_lsp(doc_text, idx, enc, &commit.edits)
}

const fn supports_flow_block_reflow(fmt: F) -> bool {
    matches!(fmt, F::Json | F::Jsonc | F::Json5 | F::Yaml | F::Xml)
}

#[allow(clippy::too_many_arguments)]
fn add_reflow_actions(
    uri: &str,
    doc: &DocEntry,
    idx: &LineIndex,
    enc: PosEncoding,
    req_range: Option<(usize, usize)>,
    base_session: &EditSession,
    tape: &TreeTape<'_>,
    prov: &[TapeProvenance],
    actions: &mut Vec<SV>,
    seen_titles: &mut BTreeSet<String>,
) {
    let nodes = tape.nodes();
    if nodes.is_empty() || prov.len() < nodes.len() {
        return;
    }

    // Pick deepest container covering cursor start offset (fallback to root container 0).
    let target_off = req_range.map_or(0, |(s, _)| s);
    let mut target_prov = prov[0];
    let mut best_span_len = usize::MAX;
    for (nid, n) in nodes.iter().enumerate() {
        if !matches!(
            n.kind(),
            Some(NodeKind::Object | NodeKind::Array | NodeKind::Element)
        ) {
            continue;
        }
        if let Some((s, e)) = prov_byte_span(base_session.tree(), prov[nid])
            && target_off >= s
            && target_off <= e
            && e.saturating_sub(s) <= best_span_len
        {
            best_span_len = e.saturating_sub(s);
            target_prov = prov[nid];
        }
    }

    // Try flow -> block.
    {
        let mut session = base_session.clone();
        if let Ok(cid) = session.resolve_provenance(target_prov)
            && session
                .flow_to_block(EditTarget::Node(cid), 2, false)
                .is_ok()
            && let Ok(commit) = session.commit(EditOptions::default())
            && commit.bytes != doc.text.as_bytes()
            && let Some(lsp_edits) = text_edits_to_lsp(&doc.text, idx, enc, &commit.edits)
        {
            push_action(
                actions,
                seen_titles,
                "Convert flow to block style",
                "refactor.rewrite",
                uri,
                lsp_edits,
            );
        }
    }

    // Try block -> flow.
    {
        let mut session = base_session.clone();
        if let Ok(cid) = session.resolve_provenance(target_prov)
            && session.block_to_flow(EditTarget::Node(cid)).is_ok()
            && let Ok(commit) = session.commit(EditOptions::default())
            && commit.bytes != doc.text.as_bytes()
            && let Some(lsp_edits) = text_edits_to_lsp(&doc.text, idx, enc, &commit.edits)
        {
            push_action(
                actions,
                seen_titles,
                "Convert block to flow style",
                "refactor.rewrite",
                uri,
                lsp_edits,
            );
        }
    }
}

fn ranges_touch_or_same_line(
    idx: &LineIndex,
    text: &str,
    enc: PosEncoding,
    a: (usize, usize),
    b: (usize, usize),
) -> bool {
    if a.0 <= b.1 && b.0 <= a.1 {
        return true;
    }
    let (al0, _) = idx.to_position(text, a.0, enc);
    let (al1, _) = idx.to_position(text, a.1, enc);
    let (bl0, _) = idx.to_position(text, b.0, enc);
    let (bl1, _) = idx.to_position(text, b.1, enc);
    al0 <= bl1 && bl0 <= al1
}

pub(super) fn find_trailing_comma(text: &str) -> Option<usize> {
    let b = text.as_bytes();
    let mut i = 0;
    let mut in_str = false;
    let mut esc = false;
    while i < b.len() {
        let c = b[i];
        if in_str {
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if c == b'"' {
            in_str = true;
            i += 1;
            continue;
        }
        if c == b',' {
            let mut j = i + 1;
            while j < b.len() && matches!(b[j], b' ' | b'\t' | b'\r' | b'\n') {
                j += 1;
            }
            if j < b.len() && matches!(b[j], b'}' | b']') {
                return Some(i);
            }
        }
        i += 1;
    }
    None
}

fn rewrite_single_quoted_key(inner: &str) -> String {
    let mut out = String::with_capacity(inner.len() + 2);
    out.push('"');
    let mut chars = inner.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '\\' => match chars.next() {
                Some('\'') => out.push('\''),
                Some('"') => out.push_str("\\\""),
                Some('\\') => out.push_str("\\\\"),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            },
            '"' => out.push_str("\\\""),
            other => out.push(other),
        }
    }
    out.push('"');
    out
}

pub(super) fn find_unquoted_or_single_quoted_key(text: &str) -> Option<(usize, usize, String)> {
    let b = text.as_bytes();
    let mut i = 0;
    let mut in_str = false;
    let mut esc = false;
    while i < b.len() {
        let c = b[i];
        if in_str {
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if c == b'"' {
            in_str = true;
            i += 1;
            continue;
        }
        if matches!(c, b'{' | b',') {
            let mut j = i + 1;
            while j < b.len() && matches!(b[j], b' ' | b'\t' | b'\r' | b'\n') {
                j += 1;
            }
            if j >= b.len() {
                break;
            }
            if b[j] == b'\'' {
                let mut k = j + 1;
                while k < b.len() && b[k] != b'\'' && b[k] != b'\n' && b[k] != b'\r' {
                    if b[k] == b'\\' {
                        k += 1;
                        if k >= b.len() {
                            break;
                        }
                    }
                    k += 1;
                }
                if k < b.len() && b[k] == b'\'' {
                    let mut m = k + 1;
                    while m < b.len() && matches!(b[m], b' ' | b'\t' | b'\r' | b'\n') {
                        m += 1;
                    }
                    if m < b.len() && b[m] == b':' {
                        let inner = &text[j + 1..k];
                        return Some((j, k + 1, rewrite_single_quoted_key(inner)));
                    }
                }
            } else if b[j].is_ascii_alphabetic() || b[j] == b'_' {
                let mut k = j + 1;
                while k < b.len() && (b[k].is_ascii_alphanumeric() || matches!(b[k], b'_' | b'-')) {
                    k += 1;
                }
                let mut m = k;
                while m < b.len() && matches!(b[m], b' ' | b'\t' | b'\r' | b'\n') {
                    m += 1;
                }
                if m < b.len() && b[m] == b':' {
                    let key = &text[j..k];
                    return Some((j, k, format!("\"{key}\"")));
                }
            }
        }
        i += 1;
    }
    None
}
