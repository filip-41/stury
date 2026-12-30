//! Schema-backed `textDocument/completion` and `textDocument/hover` providers across all
//! supported config and markup formats.

#![forbid(unsafe_code)]

use std::collections::BTreeSet;
use std::fmt::Write as _;

use stury::formats::dispatch::{ReadOptions, with_doc_tape};
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::FormatId as F;
use stury::model::{NodeKind, SourceError, TreeTape, node_flags};
use stury::ops::edit::EditSession;

use super::DocEntry;
use super::position::{CursorContext, format_path, node_kind_str, resolve_cursor_context};
use super::schema_ctx::{
    LoadedSchema, ResolvedSchemaInfo, format_scalar_display, format_value_for_format,
    quote_json_string,
};
use crate::cli::input::{s_obj, sb, sf, ss};

const MAX_COMPLETION_ITEMS: usize = 120;

/// Builds LSP `CompletionItem[]` at `byte_off` in `doc`, combining schema properties/values with
/// document sibling-key fallback.
pub(super) fn build_completions(
    doc: &DocEntry,
    byte_off: usize,
    schema: Option<&LoadedSchema>,
    session: Option<&EditSession>,
) -> Vec<SV> {
    let projected = session.and_then(|s| {
        s.project_tape()
            .ok()
            .map(|(tape, _, prov)| (s.tree(), tape, prov))
    });
    let ctx = resolve_cursor_context(
        &doc.text,
        doc.format,
        byte_off,
        projected
            .as_ref()
            .map(|(tree, tape, prov)| (*tree, tape, prov.as_slice())),
    );
    let mut items = Vec::new();
    let mut emitted_labels = BTreeSet::new();

    if let Some(loaded) = schema {
        if ctx.in_value {
            if let Some(info) = loaded.view.resolve_path(&ctx.exact_path) {
                emit_value_completions(&info, doc.format, &ctx, &mut emitted_labels, &mut items);
            }
        } else if let Some(info) = loaded.view.resolve_path(&ctx.container_path) {
            emit_property_completions(&info, doc.format, &ctx, &mut emitted_labels, &mut items);
        }
    }

    // Sibling-key fallback when no schema is loaded or schema is open (allows extra keys).
    let allow_sibling_fallback = !ctx.in_value
        && schema.is_none_or(|s| {
            s.view
                .resolve_path(&ctx.container_path)
                .is_none_or(|info| info.additional_properties_allowed != Some(false))
        });

    if allow_sibling_fallback && items.len() < MAX_COMPLETION_ITEMS {
        let mut seen = BTreeSet::new();
        if let Some((_, ref tape, _)) = projected {
            collect_sibling_keys(tape, &mut seen);
        } else {
            let ro = ReadOptions::default();
            let _ =
                with_doc_tape::<_, SourceError>(doc.text.as_bytes(), doc.format, &ro, |tape, _| {
                    collect_sibling_keys(tape, &mut seen);
                    Ok(())
                });
        }
        let is_json_dialect = matches!(
            doc.format,
            F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464
        );
        for key in seen {
            if items.len() >= MAX_COMPLETION_ITEMS {
                break;
            }
            if emitted_labels.contains(&key) {
                continue;
            }
            if !ctx.prefix.is_empty()
                && !key
                    .to_ascii_lowercase()
                    .starts_with(&ctx.prefix.to_ascii_lowercase())
            {
                continue;
            }
            let insert_text = if is_json_dialect {
                quote_json_string(&key)
            } else {
                key.clone()
            };
            emitted_labels.insert(key.clone());
            items.push(s_obj(vec![
                ss("label", key),
                sf("kind", SV::Int64(10)), // Property
                ss("insertText", insert_text),
            ]));
        }
    }

    items
}

fn emit_property_completions(
    info: &ResolvedSchemaInfo,
    fmt: F,
    ctx: &CursorContext,
    emitted: &mut BTreeSet<String>,
    items: &mut Vec<SV>,
) {
    let prefix_lc = ctx.prefix.to_ascii_lowercase();
    for (key, prop) in &info.properties {
        if items.len() >= MAX_COMPLETION_ITEMS {
            break;
        }
        // Skip keys already present in the enclosing object (unless currently typing that prefix).
        if ctx.existing_keys.contains(key) && key != &ctx.prefix {
            continue;
        }
        if !prefix_lc.is_empty() && !key.to_ascii_lowercase().starts_with(&prefix_lc) {
            continue;
        }
        let insert_text = format_key_insert_text(key, fmt, ctx.in_quotes);
        let is_req = prop.required == Some(true);
        let detail = format_property_detail(prop, is_req);
        let sort_text = format!("{}_{}", if is_req { '0' } else { '1' }, key);

        let mut fields = vec![
            ss("label", key.clone()),
            sf("kind", SV::Int64(10)), // Property
            ss("detail", detail),
            ss("insertText", insert_text),
            ss("sortText", sort_text),
        ];
        if let Some(doc_md) = format_property_doc(prop) {
            fields.push(sf(
                "documentation",
                s_obj(vec![ss("kind", "markdown"), ss("value", doc_md)]),
            ));
        }
        if prop.deprecated {
            fields.push(sb("deprecated", true));
        }
        emitted.insert(key.clone());
        items.push(s_obj(fields));
    }
}

fn emit_value_completions(
    info: &ResolvedSchemaInfo,
    fmt: F,
    ctx: &CursorContext,
    emitted: &mut BTreeSet<String>,
    items: &mut Vec<SV>,
) {
    let prefix_lc = ctx.prefix.to_ascii_lowercase();
    let mut push_val = |v: &SV, kind: i64, detail: &str, sort_pri: char| {
        if items.len() >= MAX_COMPLETION_ITEMS {
            return;
        }
        let label = format_scalar_display(v);
        let insert = format_value_for_format(v, fmt, ctx.in_quotes);
        if !prefix_lc.is_empty()
            && !label.to_ascii_lowercase().contains(&prefix_lc)
            && !insert.to_ascii_lowercase().starts_with(&prefix_lc)
        {
            return;
        }
        if !emitted.insert(insert.clone()) {
            return;
        }
        let mut fields = vec![
            ss("label", label.clone()),
            sf("kind", SV::Int64(kind)),
            ss("detail", detail),
            ss("insertText", insert),
            ss("sortText", format!("{sort_pri}_{label}")),
        ];
        if let Some(ref desc) = info.description {
            fields.push(sf(
                "documentation",
                s_obj(vec![ss("kind", "markdown"), ss("value", desc.clone())]),
            ));
        }
        items.push(s_obj(fields));
    };

    if let Some(ref c) = info.const_val {
        push_val(c, 21, "const", '0'); // Constant
    }
    for ev in &info.enum_vals {
        push_val(ev, 20, "enum", '1'); // EnumMember
    }
    if let Some(ref d) = info.default {
        push_val(d, 12, "default", '2'); // Value
    }
    if info.types.iter().any(|t| t == "boolean") {
        push_val(&SV::Bool(true), 12, "boolean", '3');
        push_val(&SV::Bool(false), 12, "boolean", '3');
    }
    if info.types.iter().any(|t| t == "null") {
        push_val(&SV::Null, 12, "null", '4');
    }
}

fn format_key_insert_text(key: &str, fmt: F, in_quotes: bool) -> String {
    match fmt {
        F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464 => {
            if in_quotes {
                let q = quote_json_string(key);
                q[1..q.len().saturating_sub(1)].to_owned()
            } else {
                format!("{}: ", quote_json_string(key))
            }
        }
        F::Yaml | F::Textproto => format!("{key}: "),
        F::Toml | F::Hcl | F::Ini | F::Lua => format!("{key} = "),
        F::Dotenv | F::Properties => format!("{key}="),
        _ => key.to_owned(),
    }
}

fn format_property_detail(prop: &ResolvedSchemaInfo, required: bool) -> String {
    let ty = prop.type_summary();
    let req = if required { "required" } else { "optional" };
    if prop.deprecated {
        format!("{ty} ({req}, deprecated)")
    } else {
        format!("{ty} ({req})")
    }
}

fn format_property_doc(prop: &ResolvedSchemaInfo) -> Option<String> {
    let mut md = String::new();
    if let Some(ref title) = prop.title {
        let _ = writeln!(md, "**{title}**\n");
    }
    if let Some(ref desc) = prop.description {
        let _ = writeln!(md, "{desc}");
    }
    if let Some(ref d) = prop.default {
        if !md.is_empty() {
            md.push('\n');
        }
        let _ = write!(md, "Default: `{}`", format_scalar_display(d));
    }
    if !prop.enum_vals.is_empty() {
        if !md.is_empty() {
            md.push('\n');
        }
        let vals: Vec<String> = prop
            .enum_vals
            .iter()
            .take(12)
            .map(format_scalar_display)
            .collect();
        let _ = write!(md, "Allowed values: {}", vals.join(", "));
    }
    let trimmed = md.trim().to_owned();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// Builds Markdown `Hover` content at `byte_off` in `doc`.
pub(super) fn build_hover(
    doc: &DocEntry,
    byte_off: usize,
    schema: Option<&LoadedSchema>,
    session: Option<&EditSession>,
) -> Option<String> {
    let projected = session.and_then(|s| {
        s.project_tape()
            .ok()
            .map(|(tape, _, prov)| (s.tree(), tape, prov))
    });
    let ctx = resolve_cursor_context(
        &doc.text,
        doc.format,
        byte_off,
        projected
            .as_ref()
            .map(|(tree, tape, prov)| (*tree, tape, prov.as_slice())),
    );
    let path_str = format_path(&ctx.exact_path);

    if let Some(loaded) = schema
        && let Some(info) = loaded.view.resolve_path(&ctx.exact_path)
    {
        return Some(render_schema_hover(&path_str, &info, &ctx));
    }

    // Fallback to CST/tape structural hover when no schema matches.
    if let Some(kind) = ctx.node_kind {
        let mut md = format!("**{kind}** at `{path_str}`");
        if let Some(len) = ctx.node_len {
            let _ = write!(md, " ({len} bytes)");
        }
        if let Some(clen) = ctx.children_count {
            let _ = write!(md, " — {clen} children");
        }
        return Some(md);
    }

    let format_tape_hit = |tape: &TreeTape<'_>| {
        find_node_at_offset(tape, byte_off).map(|(nid, path, kind, val_len)| {
            let mut md = format!("**{kind}** at `{path}`");
            if let Some(len) = val_len {
                let _ = write!(md, " ({len} bytes)");
            }
            if let Some(clen) = tape.container_len(nid as u32) {
                let _ = write!(md, " — {clen} children");
            }
            md
        })
    };
    if let Some((_, ref tape, _)) = projected {
        return format_tape_hit(tape);
    }

    let ro = ReadOptions::default();
    with_doc_tape::<_, SourceError>(doc.text.as_bytes(), doc.format, &ro, |tape, _| {
        Ok(format_tape_hit(tape))
    })
    .ok()
    .flatten()
}

fn render_schema_hover(path: &str, info: &ResolvedSchemaInfo, ctx: &CursorContext) -> String {
    let mut md = String::new();
    let ty = info.type_summary();
    let _ = write!(md, "**`{path}`** (`{ty}`)");
    if let Some(req) = info.required {
        md.push_str(if req {
            " — *required*"
        } else {
            " — *optional*"
        });
    }
    if info.deprecated {
        md.push_str(" *(deprecated)*");
    }
    if info.read_only {
        md.push_str(" *(readOnly)*");
    }
    if info.write_only {
        md.push_str(" *(writeOnly)*");
    }

    if let Some(ref title) = info.title {
        let _ = write!(md, "\n\n*{title}*");
    }
    if let Some(ref desc) = info.description {
        let _ = write!(md, "\n\n{desc}");
    }

    let mut constraints: Vec<String> = Vec::new();
    for (label, val) in [
        ("minimum", &info.minimum),
        ("exclusiveMinimum", &info.exclusive_minimum),
        ("maximum", &info.maximum),
        ("exclusiveMaximum", &info.exclusive_maximum),
        ("multipleOf", &info.multiple_of),
        ("pattern", &info.pattern),
        ("format", &info.format),
    ] {
        if let Some(v) = val {
            constraints.push(format!("`{label}`: `{v}`"));
        }
    }
    for (label, val) in [
        ("minLength", info.min_length),
        ("maxLength", info.max_length),
        ("minItems", info.min_items),
        ("maxItems", info.max_items),
        ("minProperties", info.min_properties),
        ("maxProperties", info.max_properties),
    ] {
        if let Some(v) = val {
            constraints.push(format!("`{label}`: `{v}`"));
        }
    }
    if info.unique_items {
        constraints.push("`uniqueItems`: `true`".into());
    }
    if let Some(ref c) = info.const_val {
        constraints.push(format!("`const`: `{}`", format_scalar_display(c)));
    }
    if !info.enum_vals.is_empty() {
        let vals: Vec<String> = info
            .enum_vals
            .iter()
            .take(16)
            .map(|v| format!("`{}`", format_scalar_display(v)))
            .collect();
        constraints.push(format!("`enum`: {}", vals.join(" | ")));
    }
    if !constraints.is_empty() {
        let _ = write!(md, "\n\n**Constraints:** {}", constraints.join(", "));
    }

    if let Some(ref d) = info.default {
        let _ = write!(md, "\n\n**Default:** `{}`", format_scalar_display(d));
    }

    if let Some(kind) = ctx.node_kind {
        let _ = write!(md, "\n\n*Value:* `{kind}`");
        if let Some(clen) = ctx.children_count {
            let _ = write!(md, " ({clen} children)");
        }
    }

    md
}

pub(super) fn find_node_at_offset(
    tape: &TreeTape<'_>,
    byte_off: usize,
) -> Option<(usize, String, &'static str, Option<usize>)> {
    let nodes = tape.nodes();
    if nodes.is_empty() {
        return None;
    }
    let mut best: Option<(usize, &'static str, Option<usize>)> = None;
    for (idx, n) in nodes.iter().enumerate() {
        let kind_enum = n.kind();
        let kind = node_kind_str(kind_enum);
        let is_inline_typed = kind_enum.is_some_and(NodeKind::is_inline_typed);
        if !n.is_container() && (n.flags() & node_flags::IN_ARENA) == 0 && !is_inline_typed {
            let start = (n.lo() & ((1u64 << 40) - 1)) as usize;
            let len = n.n() as usize;
            let skip_zero_len = len == 0
                && matches!(
                    kind_enum,
                    Some(NodeKind::True | NodeKind::False | NodeKind::Null | NodeKind::Number)
                );
            if !skip_zero_len && byte_off >= start && byte_off <= start.saturating_add(len) {
                best = Some((idx, kind, Some(len)));
            }
        }
        if best.is_none() && idx == 0 {
            best = Some((idx, kind, None));
        }
    }
    let (idx, kind, len) = best?;
    let path = if idx == 0 {
        ".".into()
    } else {
        format!("node#{idx}")
    };
    Some((idx, path, kind, len))
}

pub(super) fn collect_sibling_keys(tape: &TreeTape<'_>, out: &mut BTreeSet<String>) {
    let nodes = tape.nodes();
    let mut buf = Vec::new();
    for (idx, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Object) {
            let mut cur = idx + 1;
            let end = tape.next_sibling(idx).min(nodes.len());
            while cur < end {
                let kn = nodes[cur];
                if !kn.is_container() {
                    let key_bytes = tape.decode_key_bytes(kn, &mut buf);
                    if let Ok(ks) = core::str::from_utf8(key_bytes) {
                        out.insert(ks.to_owned());
                    }
                }
                let val_idx = tape.next_sibling(cur);
                if val_idx >= end {
                    break;
                }
                cur = tape.next_sibling(val_idx);
            }
        }
    }
}
