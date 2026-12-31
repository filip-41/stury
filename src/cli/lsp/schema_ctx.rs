//! Schema introspection, jailed offline `$schema` / `stury.toml` resolution, and cycle-safe
//! path lookup for `stury lsp` completions, hover documentation, and lossless quick-fixes.

#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};

use stury::formats::yaml::cst::{QuotingPolicy, needs_quoting as yaml_needs_quoting};
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::FormatId as F;
use stury::ops::edit::ValueSpec;
use stury::ops::schema::{SchemaDoc, SchemaLiteral, SchemaPathInfo, SchemaPathStep};

use super::position::PathSeg;
use crate::cli::io::{json_quote, lexical_clean, percent_decode_utf8, strip_win_verbatim_path};
use crate::cli::jail::{JailPolicy, JailedWorkspace};

/// Exact `f64` value of `2^63` (`i64::MAX + 1`); any `f64` strictly less than this and
/// `>= i64::MIN as f64` with zero fractional part converts losslessly to `i64`.
pub(super) const I64_MAX_PLUS_ONE_F64: f64 = 9_223_372_036_854_775_808.0;

/// Resolves cycle-safe schema metadata directly on `doc` at `path`.
pub(super) fn resolve_schema_path(doc: &SchemaDoc, path: &[PathSeg]) -> Option<SchemaPathInfo> {
    let steps: Vec<SchemaPathStep<'_>> = path
        .iter()
        .map(|seg| match seg {
            PathSeg::Key(k) => SchemaPathStep::Prop(k.as_str()),
            PathSeg::Index(_) => SchemaPathStep::Elem,
        })
        .collect();
    doc.inspect_path(&steps)
}

pub(super) fn type_summary(info: &SchemaPathInfo) -> String {
    if !info.types.is_empty() {
        return info.types.join(" | ");
    }
    if !info.enum_vals.is_empty() {
        return "enum".to_owned();
    }
    if info.const_val.is_some() {
        return "const".to_owned();
    }
    if !info.properties.is_empty() {
        return "object".to_owned();
    }
    "any".to_owned()
}

pub(super) fn placeholder_value_spec(info: &SchemaPathInfo) -> ValueSpec {
    if let Some(ref d) = info.default {
        return ValueSpec::from_scalar(&d.to_scalar());
    }
    if let Some(ref c) = info.const_val {
        return ValueSpec::from_scalar(&c.to_scalar());
    }
    if let Some(first) = info.enum_vals.first() {
        return ValueSpec::from_scalar(&first.to_scalar());
    }
    match info.types.first().map(String::as_str) {
        Some("string") => ValueSpec::String(String::new()),
        Some("integer") => {
            let n = info
                .minimum
                .as_deref()
                .and_then(|s| s.parse::<i64>().ok())
                .or_else(|| {
                    info.exclusive_minimum
                        .as_deref()
                        .and_then(|s| s.parse::<i64>().ok())
                        .and_then(|v| v.checked_add(1))
                })
                .unwrap_or(0);
            ValueSpec::Int(n)
        }
        Some("number") => {
            let n = info
                .minimum
                .as_deref()
                .and_then(|s| s.parse::<f64>().ok())
                .filter(|v| v.is_finite())
                .unwrap_or(0.0);
            if n.fract() == 0.0 && n >= i64::MIN as f64 && n < I64_MAX_PLUS_ONE_F64 {
                ValueSpec::Int(n as i64)
            } else {
                ValueSpec::Float(n)
            }
        }
        Some("boolean") => ValueSpec::Bool(false),
        Some("array") => ValueSpec::Array(Vec::new()),
        Some("object") => ValueSpec::Object(Vec::new()),
        Some("null") => ValueSpec::Null,
        _ => {
            if !info.properties.is_empty() {
                ValueSpec::Object(Vec::new())
            } else {
                ValueSpec::String(String::new())
            }
        }
    }
}

/// Formats a `SchemaLiteral` for display in Markdown hover docs.
pub(super) fn format_lit_display(lit: &SchemaLiteral) -> String {
    format_scalar_display(&lit.to_scalar())
}

/// Formats a `ScalarValue` literal for display in Markdown hover docs.
pub(super) fn format_scalar_display(v: &SV) -> String {
    match v {
        SV::Null | SV::Absent => "null".into(),
        SV::Bool(b) => b.to_string(),
        SV::Int32(n) => n.to_string(),
        SV::Int64(n) => n.to_string(),
        SV::UInt64(n) => n.to_string(),
        SV::Int128(n) => n.to_string(),
        SV::Float64(f) => f.to_string(),
        SV::Decimal128 { value, scale, .. } => {
            let mut s = String::new();
            stury::model::write::format_decimal128(*value, *scale, &mut s);
            s
        }
        SV::Utf8(s) => json_quote(s),
        SV::List(xs) => {
            let inner: Vec<String> = xs.iter().take(8).map(format_scalar_display).collect();
            if xs.len() > 8 {
                format!("[{}, ...]", inner.join(", "))
            } else {
                format!("[{}]", inner.join(", "))
            }
        }
        SV::Struct(fs) => {
            let inner: Vec<String> = fs
                .iter()
                .take(6)
                .map(|(k, v)| format!("{}: {}", json_quote(k), format_scalar_display(v)))
                .collect();
            if fs.len() > 6 {
                format!("{{{}, ...}}", inner.join(", "))
            } else {
                format!("{{{}}}", inner.join(", "))
            }
        }
        _ => "null".into(),
    }
}

/// Formats a `ScalarValue` literal as `insertText` appropriate for `fmt` in value position.
pub(super) fn format_value_for_format(v: &SV, fmt: F, in_quotes: bool) -> String {
    match v {
        SV::Utf8(s) => {
            if in_quotes {
                return s.clone();
            }
            match fmt {
                F::Yaml => {
                    if yaml_needs_quoting(s, true, false, QuotingPolicy::Yaml11Safe) {
                        json_quote(s)
                    } else {
                        s.clone()
                    }
                }
                F::Ini | F::Dotenv | F::Properties | F::Xml | F::Html => s.clone(),
                _ => json_quote(s),
            }
        }
        SV::Null | SV::Absent => match fmt {
            F::Lua => "nil".into(),
            _ => "null".into(),
        },
        _ => format_scalar_display(v),
    }
}

/// Resolves an offline-only local `$schema` reference strictly inside the jailed workspace root(s)
/// using [`JailPolicy::SCHEMA_REF`], rejecting absolute paths, escaping `file://` URIs, `..`
/// traversal, sensitive dotfiles, and symlinks.
pub(super) fn resolve_jailed_schema_path(
    doc_uri: &str,
    raw_ref: &str,
    workspace_roots: &[PathBuf],
    fallback_root: Option<&Path>,
) -> Option<(JailedWorkspace, PathBuf)> {
    let trimmed = raw_ref.trim();
    if trimmed.is_empty() {
        return None;
    }
    let is_file_uri = trimmed.starts_with("file://");
    if !is_file_uri && trimmed.contains("://") {
        return None;
    }
    let doc_path = uri_to_local_path(doc_uri)?;
    let doc_dir = doc_path.parent()?;

    // Determine candidate jail roots: explicit LSP workspace roots > stury.toml root > doc parent dir.
    let owned_fallback;
    let roots: &[PathBuf] = if !workspace_roots.is_empty() {
        workspace_roots
    } else if let Some(fb) = fallback_root {
        owned_fallback = [fb.to_path_buf()];
        &owned_fallback
    } else {
        owned_fallback = [doc_dir.to_path_buf()];
        &owned_fallback
    };

    let file_target = if is_file_uri {
        Some(uri_to_local_path(trimmed)?)
    } else {
        None
    };

    for root in roots {
        let jail = JailedWorkspace::from_root(root);
        let canon = if let Some(ref target) = file_target {
            let raw_clean_root = lexical_clean(&strip_win_verbatim_path(root));
            let Ok(rel) = target
                .strip_prefix(jail.canon_root())
                .or_else(|_| target.strip_prefix(&raw_clean_root))
            else {
                continue;
            };
            let Some(rel_str) = rel.to_str() else {
                continue;
            };
            if rel_str.is_empty() {
                continue;
            }
            jail.resolve_existing(rel_str, JailPolicy::SCHEMA_REF).ok()
        } else {
            jail.resolve_existing_from(doc_dir, trimmed, JailPolicy::SCHEMA_REF)
                .ok()
        };
        if let Some(c) = canon
            && c.is_file()
        {
            return Some((jail, c));
        }
    }
    None
}

#[cfg(test)]
pub(super) fn extract_local_schema_path(
    doc_uri: &str,
    text: &str,
    fmt: F,
    workspace_roots: &[PathBuf],
) -> Option<PathBuf> {
    let raw = extract_schema_ref_string(head_slice_4k(text), fmt)?;
    resolve_jailed_schema_path(doc_uri, &raw, workspace_roots, None).map(|(_, p)| p)
}

/// Returns a UTF-8 char-boundary-aligned prefix of `text` up to 4 KiB.
pub(super) fn head_slice_4k(text: &str) -> &str {
    let mut end = text.len().min(4096);
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// Decodes a `file://` URI (UTF-8 percent-encoded bytes) or raw filesystem path to a [`PathBuf`].
pub(super) fn uri_to_local_path(uri: &str) -> Option<PathBuf> {
    if let Some(rest) = uri.strip_prefix("file://") {
        let path_part = if rest.starts_with('/') {
            rest
        } else if let Some((auth, _)) = rest.split_once('/')
            && auth.eq_ignore_ascii_case("localhost")
        {
            &rest[auth.len()..]
        } else {
            return None;
        };
        let path_part = path_part
            .split_once(['?', '#'])
            .map_or(path_part, |(p, _)| p);
        let s = percent_decode_utf8(path_part, false).ok()?;
        let sb = s.as_bytes();
        let normalized = if sb.len() >= 3
            && sb[0] == b'/'
            && sb[1].is_ascii_alphabetic()
            && sb[2] == b':'
            && (sb.len() == 3 || matches!(sb[3], b'/' | b'\\'))
        {
            &s[1..]
        } else {
            &s
        };
        return Some(PathBuf::from(normalized));
    }
    if !uri.contains("://") && !uri.contains('\0') {
        return Some(PathBuf::from(uri));
    }
    None
}

/// Extracts a `$schema` reference string from the leading slice of a document.
pub(super) fn extract_schema_ref_string(head: &str, fmt: F) -> Option<String> {
    // Check modeline comments for YAML (`# yaml-language-server: $schema=...`) and TOML (`#:schema ...`).
    if matches!(fmt, F::Yaml | F::Toml) {
        for line in head.lines().take(8) {
            if let Some(rest) = line.trim().strip_prefix('#') {
                let r = rest.trim();
                if let Some(after) = r.strip_prefix(":schema") {
                    let s = after.trim();
                    if !s.is_empty() {
                        return Some(s.to_owned());
                    }
                }
                if let Some(pos) = r.find("$schema=") {
                    let s = r[pos + 8..].split_whitespace().next().unwrap_or("");
                    if !s.is_empty() {
                        return Some(s.to_owned());
                    }
                }
            }
        }
    }

    match fmt {
        F::Json | F::Jsonc | F::Json5 => {
            let pos = head.find("\"$schema\"")?;
            let after = &head[pos + 9..];
            let colon = after.find(':')?;
            let rest = after[colon + 1..].trim_start().strip_prefix('"')?;
            let end = rest.find('"')?;
            Some(rest[..end].to_owned())
        }
        F::Yaml => {
            for line in head.lines().take(24) {
                let t = line.trim_start();
                if let Some(rest) = t
                    .strip_prefix("$schema:")
                    .or_else(|| t.strip_prefix("\"$schema\":"))
                    .or_else(|| t.strip_prefix("'$schema':"))
                {
                    let val = rest
                        .split('#')
                        .next()
                        .unwrap_or("")
                        .trim()
                        .trim_matches('"')
                        .trim_matches('\'');
                    if !val.is_empty() {
                        return Some(val.to_owned());
                    }
                }
            }
            None
        }
        F::Toml => {
            for line in head.lines().take(24) {
                let t = line.trim_start();
                if let Some(rest) = t
                    .strip_prefix("\"$schema\"")
                    .or_else(|| t.strip_prefix("'$schema'"))
                {
                    let eq = rest.trim_start().strip_prefix('=')?;
                    let val = eq
                        .split('#')
                        .next()
                        .unwrap_or("")
                        .trim()
                        .trim_matches('"')
                        .trim_matches('\'');
                    if !val.is_empty() {
                        return Some(val.to_owned());
                    }
                }
            }
            None
        }
        _ => None,
    }
}
