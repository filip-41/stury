//! Schema introspection, jailed offline `$schema` / `stury.toml` resolution, and cycle-safe
//! path lookup for `stury lsp` completions, hover documentation, and lossless quick-fixes.

#![forbid(unsafe_code)]

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::FormatId as F;
use stury::model::pointer::decode_seg;
use stury::model::write::write_json_escaped_str;
use stury::ops::edit::ValueSpec;
use stury::ops::schema::{CodegenOptions, CodegenTarget, SchemaDoc, codegen_emit};

use super::position::PathSeg;
use crate::cli::io::{lexical_clean, strip_win_verbatim_path};
use crate::cli::jail::{JailPolicy, JailedWorkspace};
use crate::cli::jsonrpc::s_get;

const MAX_SCHEMA_RESOLVE_DEPTH: usize = 32;
const MAX_ENUM_ITEMS: usize = 64;
/// Exact `f64` value of `2^63` (`i64::MAX + 1`); any `f64` strictly less than this and
/// `>= i64::MIN as f64` with zero fractional part converts losslessly to `i64`.
pub(super) const I64_MAX_PLUS_ONE_F64: f64 = 9_223_372_036_854_775_808.0;

/// Compiled `SchemaDoc` paired with a cycle-safe indexed `SchemaView` for O(V+E) completion,
/// hover, and quick-fix queries.
pub(super) struct LoadedSchema {
    pub(super) doc: SchemaDoc,
    pub(super) view: SchemaView,
}

impl LoadedSchema {
    pub(super) fn from_doc(doc: SchemaDoc) -> Self {
        let view = SchemaView::from_schema_doc(&doc);
        Self { doc, view }
    }
}

/// Read-only canonical JSON Schema view indexed for cycle-safe path resolution.
pub(super) struct SchemaView {
    root: SV,
}

impl SchemaView {
    pub(super) fn from_schema_doc(doc: &SchemaDoc) -> Self {
        let root = codegen_emit(
            doc,
            CodegenTarget::JsonSchema202012,
            &CodegenOptions::default(),
        )
        .ok()
        .and_then(|js| {
            fjson::build_with_options(js.as_bytes(), fjson::ParseOptions::default())
                .ok()
                .map(|tape| tape.to_scalar(0))
        })
        .unwrap_or(SV::Null);
        Self { root }
    }

    /// Resolves schema metadata at `path`, also reporting whether the final key is required
    /// by its parent object schema.
    pub(super) fn resolve_path(&self, path: &[PathSeg]) -> Option<ResolvedSchemaInfo> {
        if matches!(self.root, SV::Null) {
            return None;
        }
        let mut nodes = vec![&self.root];
        let mut required_in_parent: Option<bool> = None;

        for seg in path {
            let mut next_nodes = Vec::new();
            let mut is_req = false;
            let mut saw_parent_obj = false;
            for node in nodes {
                for sub in self.expand_node(node) {
                    match seg {
                        PathSeg::Key(k) => {
                            if let Some(SV::List(reqs)) = s_get(sub, "required") {
                                saw_parent_obj = true;
                                if reqs.iter().any(|r| matches!(r, SV::Utf8(s) if s == k)) {
                                    is_req = true;
                                }
                            }
                            if let Some(props) = s_get(sub, "properties") {
                                saw_parent_obj = true;
                                if let Some(prop_schema) = s_get(props, k) {
                                    next_nodes.push(prop_schema);
                                    continue;
                                }
                            }
                            if let Some(add @ (SV::Struct(_) | SV::Bool(true))) =
                                s_get(sub, "additionalProperties")
                            {
                                next_nodes.push(add);
                            }
                        }
                        PathSeg::Index(idx) => {
                            if let Some(SV::List(prefix)) = s_get(sub, "prefixItems")
                                && let Some(item) = prefix.get(*idx)
                            {
                                next_nodes.push(item);
                            } else if let Some(items) = s_get(sub, "items") {
                                match items {
                                    SV::List(arr) => {
                                        if let Some(item) = arr.get(*idx) {
                                            next_nodes.push(item);
                                        }
                                    }
                                    SV::Struct(_) | SV::Bool(true) => next_nodes.push(items),
                                    _ => {}
                                }
                            }
                        }
                    }
                }
            }
            if next_nodes.is_empty() {
                return None;
            }
            nodes = next_nodes;
            required_in_parent = match seg {
                PathSeg::Key(_) if saw_parent_obj => Some(is_req),
                _ => None,
            };
        }

        let mut info = ResolvedSchemaInfo {
            required: required_in_parent,
            ..ResolvedSchemaInfo::default()
        };
        let mut visited = Vec::new();
        for node in nodes {
            self.merge_into_info(node, &mut info, true, 0, &mut visited);
        }
        Some(info)
    }

    fn deref<'a>(&'a self, mut node: &'a SV) -> &'a SV {
        let mut seen = Vec::new();
        for _ in 0..MAX_SCHEMA_RESOLVE_DEPTH {
            let ptr = (node as *const SV) as usize;
            if seen.contains(&ptr) {
                break;
            }
            seen.push(ptr);
            let Some(SV::Utf8(ref_str)) = s_get(node, "$ref") else {
                break;
            };
            let Some(target) = self.resolve_ref(ref_str) else {
                break;
            };
            node = target;
        }
        node
    }

    fn resolve_ref<'a>(&'a self, ref_str: &str) -> Option<&'a SV> {
        let frag = ref_str.strip_prefix('#')?;
        if frag.is_empty() {
            return Some(&self.root);
        }
        let ptr = frag.strip_prefix('/')?;
        let mut cur = &self.root;
        for raw_seg in ptr.split('/') {
            let seg = decode_seg(raw_seg)?;
            cur = match cur {
                SV::Struct(_) => s_get(cur, &seg)?,
                SV::List(items) => items.get(seg.parse::<usize>().ok()?)?,
                _ => return None,
            };
        }
        Some(cur)
    }

    /// Expands `$ref`, `allOf`, `anyOf`, `oneOf` into a bounded, cycle-free list of schema nodes.
    fn expand_node<'a>(&'a self, node: &'a SV) -> Vec<&'a SV> {
        let mut out = Vec::new();
        let mut visited = Vec::new();
        self.expand_rec(node, 0, &mut visited, &mut out);
        out
    }

    fn expand_rec<'a>(
        &'a self,
        node: &'a SV,
        depth: usize,
        visited: &mut Vec<usize>,
        out: &mut Vec<&'a SV>,
    ) {
        if depth >= MAX_SCHEMA_RESOLVE_DEPTH || out.len() >= 64 {
            return;
        }
        let resolved = self.deref(node);
        let ptr = (resolved as *const SV) as usize;
        if visited.contains(&ptr) {
            return;
        }
        visited.push(ptr);
        out.push(resolved);
        for kw in ["allOf", "anyOf", "oneOf"] {
            if let Some(SV::List(branches)) = s_get(resolved, kw) {
                for b in branches.iter().take(16) {
                    self.expand_rec(b, depth + 1, visited, out);
                }
            }
        }
    }

    fn merge_into_info(
        &self,
        node: &SV,
        info: &mut ResolvedSchemaInfo,
        collect_properties: bool,
        depth: usize,
        visited: &mut Vec<usize>,
    ) {
        if depth >= MAX_SCHEMA_RESOLVE_DEPTH {
            return;
        }
        let resolved = self.deref(node);
        let ptr = (resolved as *const SV) as usize;
        if visited.contains(&ptr) {
            return;
        }
        visited.push(ptr);

        if let SV::Bool(b) = resolved {
            if !b {
                info.is_false = true;
            }
            return;
        }

        let str_opt = |k: &str| match s_get(resolved, k) {
            Some(SV::Utf8(s)) => Some(s.clone()),
            _ => None,
        };
        if info.title.is_none() {
            info.title = str_opt("title");
        }
        if info.description.is_none() {
            info.description = str_opt("description");
        }
        if info.default.is_none() {
            info.default = s_get(resolved, "default").cloned();
        }
        if info.const_val.is_none() {
            info.const_val = s_get(resolved, "const").cloned();
        }
        info.deprecated |= matches!(s_get(resolved, "deprecated"), Some(SV::Bool(true)));
        info.read_only |= matches!(s_get(resolved, "readOnly"), Some(SV::Bool(true)));
        info.write_only |= matches!(s_get(resolved, "writeOnly"), Some(SV::Bool(true)));

        match s_get(resolved, "type") {
            Some(SV::Utf8(t)) if !info.types.contains(t) => info.types.push(t.clone()),
            Some(SV::List(ts)) => {
                for tv in ts {
                    if let SV::Utf8(t) = tv
                        && !info.types.contains(t)
                    {
                        info.types.push(t.clone());
                    }
                }
            }
            _ => {}
        }
        if let Some(SV::List(enums)) = s_get(resolved, "enum") {
            for ev in enums.iter().take(MAX_ENUM_ITEMS) {
                if info.enum_vals.len() < MAX_ENUM_ITEMS && !info.enum_vals.contains(ev) {
                    info.enum_vals.push(ev.clone());
                }
            }
        }

        if info.minimum.is_none() {
            info.minimum = scalar_num_str(s_get(resolved, "minimum"));
        }
        if info.exclusive_minimum.is_none() {
            info.exclusive_minimum = scalar_num_str(s_get(resolved, "exclusiveMinimum"));
        }
        if info.maximum.is_none() {
            info.maximum = scalar_num_str(s_get(resolved, "maximum"));
        }
        if info.exclusive_maximum.is_none() {
            info.exclusive_maximum = scalar_num_str(s_get(resolved, "exclusiveMaximum"));
        }
        if info.multiple_of.is_none() {
            info.multiple_of = scalar_num_str(s_get(resolved, "multipleOf"));
        }
        if info.min_length.is_none() {
            info.min_length = scalar_u64(s_get(resolved, "minLength"));
        }
        if info.max_length.is_none() {
            info.max_length = scalar_u64(s_get(resolved, "maxLength"));
        }
        if info.pattern.is_none() {
            info.pattern = str_opt("pattern");
        }
        if info.format.is_none() {
            info.format = str_opt("format");
        }
        if info.min_items.is_none() {
            info.min_items = scalar_u64(s_get(resolved, "minItems"));
        }
        if info.max_items.is_none() {
            info.max_items = scalar_u64(s_get(resolved, "maxItems"));
        }
        info.unique_items |= matches!(s_get(resolved, "uniqueItems"), Some(SV::Bool(true)));
        if info.min_properties.is_none() {
            info.min_properties = scalar_u64(s_get(resolved, "minProperties"));
        }
        if info.max_properties.is_none() {
            info.max_properties = scalar_u64(s_get(resolved, "maxProperties"));
        }
        if let Some(SV::Bool(b)) = s_get(resolved, "additionalProperties") {
            info.additional_properties_allowed = Some(match info.additional_properties_allowed {
                Some(false) => false,
                _ => *b,
            });
        }
        if let Some(SV::List(reqs)) = s_get(resolved, "required") {
            for r in reqs {
                if let SV::Utf8(s) = r {
                    info.required_keys.insert(s.clone());
                }
            }
        }
        if collect_properties && let Some(SV::Struct(props)) = s_get(resolved, "properties") {
            for (k, prop_sv) in props {
                let entry = info.properties.entry(k.to_string()).or_default();
                let mut prop_visited = Vec::new();
                // Never recurse into grandchildren when summarizing direct child properties.
                self.merge_into_info(prop_sv, entry, false, depth + 1, &mut prop_visited);
            }
        }
        for kw in ["allOf", "anyOf", "oneOf"] {
            if let Some(SV::List(branches)) = s_get(resolved, kw) {
                for b in branches.iter().take(16) {
                    self.merge_into_info(b, info, collect_properties, depth + 1, visited);
                }
            }
        }
        if collect_properties {
            for req in &info.required_keys {
                let entry = info.properties.entry(req.clone()).or_default();
                entry.required = Some(true);
            }
        }
    }
}

#[derive(Clone, Default, Debug)]
pub(super) struct ResolvedSchemaInfo {
    pub(super) required: Option<bool>,
    pub(super) is_false: bool,
    pub(super) types: Vec<String>,
    pub(super) title: Option<String>,
    pub(super) description: Option<String>,
    pub(super) default: Option<SV>,
    pub(super) const_val: Option<SV>,
    pub(super) enum_vals: Vec<SV>,
    pub(super) properties: BTreeMap<String, ResolvedSchemaInfo>,
    pub(super) required_keys: BTreeSet<String>,
    pub(super) additional_properties_allowed: Option<bool>,
    pub(super) minimum: Option<String>,
    pub(super) exclusive_minimum: Option<String>,
    pub(super) maximum: Option<String>,
    pub(super) exclusive_maximum: Option<String>,
    pub(super) multiple_of: Option<String>,
    pub(super) min_length: Option<u64>,
    pub(super) max_length: Option<u64>,
    pub(super) pattern: Option<String>,
    pub(super) format: Option<String>,
    pub(super) min_items: Option<u64>,
    pub(super) max_items: Option<u64>,
    pub(super) unique_items: bool,
    pub(super) min_properties: Option<u64>,
    pub(super) max_properties: Option<u64>,
    pub(super) deprecated: bool,
    pub(super) read_only: bool,
    pub(super) write_only: bool,
}

impl ResolvedSchemaInfo {
    pub(super) fn type_summary(&self) -> String {
        if !self.types.is_empty() {
            return self.types.join(" | ");
        }
        if !self.enum_vals.is_empty() {
            return "enum".to_owned();
        }
        if self.const_val.is_some() {
            return "const".to_owned();
        }
        if !self.properties.is_empty() {
            return "object".to_owned();
        }
        "any".to_owned()
    }

    pub(super) fn placeholder_value_spec(&self) -> ValueSpec {
        if let Some(ref d) = self.default {
            return ValueSpec::from_scalar(d);
        }
        if let Some(ref c) = self.const_val {
            return ValueSpec::from_scalar(c);
        }
        if let Some(first) = self.enum_vals.first() {
            return ValueSpec::from_scalar(first);
        }
        match self.types.first().map(String::as_str) {
            Some("string") => ValueSpec::String(String::new()),
            Some("integer") => {
                let n = self
                    .minimum
                    .as_deref()
                    .and_then(|s| s.parse::<i64>().ok())
                    .or_else(|| {
                        self.exclusive_minimum
                            .as_deref()
                            .and_then(|s| s.parse::<i64>().ok())
                            .and_then(|v| v.checked_add(1))
                    })
                    .unwrap_or(0);
                ValueSpec::Int(n)
            }
            Some("number") => {
                let n = self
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
                if !self.properties.is_empty() {
                    ValueSpec::Object(Vec::new())
                } else {
                    ValueSpec::String(String::new())
                }
            }
        }
    }
}

fn scalar_num_str(v: Option<&SV>) -> Option<String> {
    match v? {
        SV::Int32(n) => Some(n.to_string()),
        SV::Int64(n) => Some(n.to_string()),
        SV::UInt64(n) => Some(n.to_string()),
        SV::Int128(n) => Some(n.to_string()),
        SV::Float64(f) => Some(f.to_string()),
        SV::Decimal128 { value, scale, .. } => {
            let mut s = String::new();
            stury::model::write::format_decimal128(*value, *scale, &mut s);
            Some(s)
        }
        _ => None,
    }
}

fn scalar_u64(v: Option<&SV>) -> Option<u64> {
    match v? {
        SV::Int32(n) => u64::try_from(*n).ok(),
        SV::Int64(n) => u64::try_from(*n).ok(),
        SV::UInt64(n) => Some(*n),
        _ => None,
    }
}

/// Formats a `ScalarValue` literal for display in Markdown hover docs.
pub(super) fn format_scalar_display(v: &SV) -> String {
    match v {
        SV::Null | SV::Absent => "null".into(),
        SV::Bool(b) => b.to_string(),
        SV::Int32(_)
        | SV::Int64(_)
        | SV::UInt64(_)
        | SV::Int128(_)
        | SV::Float64(_)
        | SV::Decimal128 { .. } => scalar_num_str(Some(v)).unwrap_or_else(|| "null".into()),
        SV::Utf8(s) => quote_json_string(s),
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
                .map(|(k, v)| format!("{}: {}", quote_json_string(k), format_scalar_display(v)))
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
                    if needs_yaml_quoting(s) {
                        quote_json_string(s)
                    } else {
                        s.clone()
                    }
                }
                F::Ini | F::Dotenv | F::Properties | F::Xml | F::Html => s.clone(),
                _ => quote_json_string(s),
            }
        }
        SV::Null | SV::Absent => match fmt {
            F::Lua => "nil".into(),
            _ => "null".into(),
        },
        _ => format_scalar_display(v),
    }
}

pub(super) fn quote_json_string(s: &str) -> String {
    let mut escaped = Vec::with_capacity(s.len() + 2);
    write_json_escaped_str(s.as_bytes(), false, &mut escaped);
    String::from_utf8(escaped).unwrap_or_else(|_| format!("\"{s}\""))
}

fn needs_yaml_quoting(s: &str) -> bool {
    s.is_empty()
        || matches!(
            s.to_ascii_lowercase().as_str(),
            "true" | "false" | "null" | "~" | "yes" | "no" | "on" | "off"
        )
        || s.bytes().any(|b| {
            matches!(
                b,
                b':' | b'#'
                    | b'\n'
                    | b'\r'
                    | b'\t'
                    | b'"'
                    | b'\''
                    | b'{'
                    | b'}'
                    | b'['
                    | b']'
                    | b','
                    | b'&'
                    | b'*'
                    | b'!'
                    | b'|'
                    | b'>'
                    | b'%'
                    | b'@'
                    | b'`'
            )
        })
        || s.starts_with(' ')
        || s.ends_with(' ')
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
        let bytes = path_part.as_bytes();
        let mut decoded = Vec::with_capacity(bytes.len());
        let mut i = 0;
        while i < bytes.len() {
            if bytes[i] == b'%'
                && i + 2 < bytes.len()
                && let Ok(hex) = core::str::from_utf8(&bytes[i + 1..i + 3])
                && let Ok(b) = u8::from_str_radix(hex, 16)
            {
                if b == 0 {
                    return None;
                }
                decoded.push(b);
                i += 3;
                continue;
            }
            if bytes[i] == 0 {
                return None;
            }
            decoded.push(bytes[i]);
            i += 1;
        }
        let s = String::from_utf8(decoded).ok()?;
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
