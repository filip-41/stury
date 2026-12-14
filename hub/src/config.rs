use std::collections::VecDeque;
use std::fs;
use std::io::Write;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::ser::SerializeMap;
use serde::{Deserialize, Serialize, Serializer};

use crate::ffi;

pub const STATE_DIR_NAME: &str = ".stury-hub";
pub const CONFIG_FILE_NAME: &str = "config.toml";

const MAX_GLOB_PATTERN_BYTES: usize = 512;
const MAX_BRACE_DEPTH: usize = 3;
const MAX_BRACE_GROUPS: usize = 4;
const MAX_BRACE_EXPANSIONS: usize = 64;

pub const CASE_INSENSITIVE_FS: bool = cfg!(any(target_os = "macos", target_os = "windows"));

pub const ALL_MCP_TOOLS: &[(&str, &str)] = &[
    (
        "stury_list_sources",
        "List connected sources, file counts, formats, and sync status",
    ),
    (
        "stury_list_files",
        "List indexed workspace files with format, size, access, and sheet/table summary",
    ),
    (
        "stury_inspect",
        "Inspect metadata, sheets, tables, formulas, columns, and format facts",
    ),
    (
        "stury_query",
        "Run SQL, jq, JSONPath, XPath, or CSS queries across mounted sources",
    ),
    (
        "stury_check",
        "Validate files against JSON Schema, SQL DDL, XSD, or DTD",
    ),
    (
        "stury_diff",
        "Diff two files (value, shape, JSON Patch) or compare schemas",
    ),
    (
        "stury_edit",
        "Comment-safe lossless surgical edits with ETag & schema protection",
    ),
];

pub fn default_enabled_tools() -> Vec<String> {
    ALL_MCP_TOOLS.iter().map(|(id, _)| (*id).to_string()).collect()
}

pub fn is_known_mcp_tool(name: &str) -> bool {
    ALL_MCP_TOOLS.iter().any(|(id, _)| *id == name)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SourceKind {
    Local,
    Git,
    S3,
}

impl SourceKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Git => "git",
            Self::S3 => "s3",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccessLevel {
    ReadWrite,
    ReadOnly,
    Excluded,
}

impl AccessLevel {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::ReadWrite => "read_write",
            Self::ReadOnly => "read_only",
            Self::Excluded => "excluded",
        }
    }

    pub fn strictness_rank(self) -> u8 {
        match self {
            Self::ReadWrite => 0,
            Self::ReadOnly => 1,
            Self::Excluded => 2,
        }
    }

    pub fn stricter(a: Self, b: Self) -> Self {
        if a.strictness_rank() >= b.strictness_rank() {
            a
        } else {
            b
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SourceConfig {
    pub id: String,
    pub name: String,
    #[serde(default = "default_source_kind")]
    pub kind: SourceKind,
    pub path: String,
    #[serde(default)]
    pub paused: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<String>,
    #[serde(default, skip_serializing_if = "serde_json::Value::is_null")]
    pub options: serde_json::Value,
}

fn default_source_kind() -> SourceKind {
    SourceKind::Local
}

pub const VALID_QUERY_LANGS: &[&str] = &["jq", "sql", "jsonpath", "xpath", "css"];

pub fn is_valid_query_lang(lang: &str) -> bool {
    let lower = lang.trim().to_ascii_lowercase();
    VALID_QUERY_LANGS.contains(&lower.as_str())
}

pub fn format_iso8601_millis(ms: u64) -> String {
    let secs = (ms / 1000) as i64;
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;

    // Howard Hinnant's civil-from-days algorithm (UTC Gregorian calendar).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

pub fn now_iso8601() -> String {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    format_iso8601_millis(ms)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SavedQuery {
    pub id: String,
    pub name: String,
    pub lang: String,
    pub expr: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub updated_at: String,
}

#[derive(Debug, Clone)]
enum CompiledSegment {
    DoubleStar,
    AnySingle,
    Literal(String),
    Wildcard(String),
}

#[derive(Debug, Clone)]
pub struct CompiledGlob {
    patterns: Vec<Vec<CompiledSegment>>,
}

impl CompiledGlob {
    pub fn compile(pattern: &str) -> Self {
        let mut patterns = Vec::new();
        for sub in split_top_level_commas(pattern) {
            let trimmed = sub.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut expanded = Vec::new();
            expand_braces_bounded(trimmed, &mut expanded, MAX_BRACE_EXPANSIONS);
            for pat in expanded {
                let norm_pat = normalize_slashes_and_dot(&pat);
                let segs: Vec<CompiledSegment> = norm_pat
                    .split('/')
                    .filter(|s| !s.is_empty())
                    .map(|seg| {
                        if seg == "**" {
                            CompiledSegment::DoubleStar
                        } else if seg == "*" {
                            CompiledSegment::AnySingle
                        } else if seg.contains('*') || seg.contains('?') {
                            CompiledSegment::Wildcard(seg.to_string())
                        } else {
                            CompiledSegment::Literal(seg.to_string())
                        }
                    })
                    .collect();
                patterns.push(segs);
            }
        }
        Self { patterns }
    }

    pub fn matches(&self, path: &str) -> bool {
        if path.contains('\\') {
            let norm = normalize_slashes_and_dot(path);
            self.matches_normalized(&norm)
        } else {
            let mut slice = path;
            while let Some(rest) = slice.strip_prefix("./") {
                slice = rest;
            }
            self.matches_normalized(slice)
        }
    }

    fn matches_normalized(&self, norm_path: &str) -> bool {
        let mut stack_segs: [&str; 16] = [""; 16];
        let mut count = 0usize;
        let mut overflow: Option<Vec<&str>> = None;

        for seg in norm_path.split('/').filter(|s| !s.is_empty()) {
            if let Some(ref mut v) = overflow {
                v.push(seg);
            } else if count < stack_segs.len() {
                stack_segs[count] = seg;
                count += 1;
            } else {
                let mut v = Vec::with_capacity(24);
                v.extend_from_slice(&stack_segs);
                v.push(seg);
                overflow = Some(v);
            }
        }

        let t_segs: &[&str] = match overflow {
            Some(ref v) => v.as_slice(),
            None => &stack_segs[..count],
        };

        self.patterns
            .iter()
            .any(|p_segs| match_compiled_segments(p_segs, t_segs))
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct ExposureRule {
    pub id: String,
    pub pattern: String,
    #[serde(default, alias = "source")]
    pub source_id: Option<String>,
    pub access: AccessLevel,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<String>,
    #[serde(skip)]
    compiled: Option<Arc<CompiledGlob>>,
}

impl Serialize for ExposureRule {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let eff = self.effective_source_id();
        let len = 5 + usize::from(self.schema.is_some());
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("id", &self.id)?;
        map.serialize_entry("pattern", &self.pattern)?;
        map.serialize_entry("source", eff.unwrap_or("*"))?;
        map.serialize_entry("source_id", &eff)?;
        map.serialize_entry("access", &self.access)?;
        if let Some(ref schema) = self.schema {
            map.serialize_entry("schema", schema)?;
        }
        map.end()
    }
}

impl ExposureRule {
    pub fn new(
        id: String,
        pattern: String,
        source_id: Option<String>,
        access: AccessLevel,
        schema: Option<String>,
    ) -> Self {
        let mut rule = Self {
            id,
            pattern,
            source_id,
            access,
            schema,
            compiled: None,
        };
        rule.normalize_source_fields();
        rule.recompile();
        rule
    }

    pub fn recompile(&mut self) {
        self.compiled = Some(Arc::new(CompiledGlob::compile(&self.pattern)));
    }

    pub fn matches_path(&self, path: &str) -> bool {
        if let Some(ref compiled) = self.compiled {
            compiled.matches(path)
        } else {
            glob_match(&self.pattern, path)
        }
    }

    pub fn normalize_source_fields(&mut self) {
        self.source_id = self
            .source_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "*")
            .map(ToOwned::to_owned);
    }

    pub fn effective_source_id(&self) -> Option<&str> {
        self.source_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "*")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct McpConfig {
    #[serde(default = "default_enabled_tools")]
    pub enabled_tools: Vec<String>,
}

impl Default for McpConfig {
    fn default() -> Self {
        Self {
            enabled_tools: default_enabled_tools(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubConfig {
    #[serde(default = "default_true")]
    pub auto_sync: bool,
    #[serde(default)]
    pub sources: Vec<SourceConfig>,
    #[serde(default)]
    pub rules: Vec<ExposureRule>,
    #[serde(default)]
    pub saved_queries: Vec<SavedQuery>,
    #[serde(default)]
    pub mcp: McpConfig,
}

fn default_true() -> bool {
    true
}

static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

pub fn atomic_write_file(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let parent = target.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".tmp-{}-{seq}", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = fs::rename(&tmp, target) {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    Ok(())
}

pub fn ensure_state_dir(state_dir: &Path) -> std::io::Result<()> {
    fs::create_dir_all(state_dir)?;
    let gitignore = state_dir.join(".gitignore");
    if !gitignore.exists() {
        atomic_write_file(&gitignore, b"*\n")?;
    }
    Ok(())
}

impl HubConfig {
    pub fn default_for_workspace(primary_name: &str, read_only: bool) -> Self {
        Self {
            auto_sync: true,
            sources: vec![SourceConfig {
                id: "primary".to_string(),
                name: primary_name.to_string(),
                kind: SourceKind::Local,
                path: ".".to_string(),
                paused: false,
                schema: None,
                options: serde_json::Value::Null,
            }],
            rules: vec![
                ExposureRule::new(
                    "rule-secrets".to_string(),
                    "**/.env*, **/*.key".to_string(),
                    None,
                    AccessLevel::Excluded,
                    None,
                ),
                ExposureRule::new(
                    "rule-all".to_string(),
                    "**/*".to_string(),
                    None,
                    if read_only {
                        AccessLevel::ReadOnly
                    } else {
                        AccessLevel::ReadWrite
                    },
                    None,
                ),
            ],
            saved_queries: Vec::new(),
            mcp: McpConfig::default(),
        }
    }

    /// Loads `<state_dir>/config.toml` if present, or creates defaults when missing.
    /// Fails closed (returns `InvalidData` without overwriting) if an existing non-empty
    /// `config.toml` fails to parse.
    pub fn load_or_init(
        state_dir: &Path,
        primary_name: &str,
        read_only: bool,
    ) -> std::io::Result<Self> {
        ensure_state_dir(state_dir)?;
        let config_path = state_dir.join(CONFIG_FILE_NAME);
        if config_path.exists() {
            let bytes = fs::read(&config_path)?;
            if !bytes.is_empty() {
                let mut cfg = Self::from_toml_bytes(&bytes).map_err(|e| {
                    std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!("failed to parse {}: {e}", config_path.display()),
                    )
                })?;
                cfg.normalize(primary_name, read_only);
                return Ok(cfg);
            }
        }
        let cfg = Self::default_for_workspace(primary_name, read_only);
        cfg.save(state_dir)?;
        Ok(cfg)
    }

    /// Loads `<state_dir>/config.toml` if present without creating any directories or files.
    /// Fails closed if an existing non-empty `config.toml` fails to parse.
    pub fn load_read_only(
        state_dir: &Path,
        primary_name: &str,
        read_only: bool,
    ) -> std::io::Result<Self> {
        let config_path = state_dir.join(CONFIG_FILE_NAME);
        if config_path.exists() {
            let bytes = fs::read(&config_path)?;
            if !bytes.is_empty() {
                let mut cfg = Self::from_toml_bytes(&bytes).map_err(|e| {
                    std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!("failed to parse {}: {e}", config_path.display()),
                    )
                })?;
                cfg.normalize(primary_name, read_only);
                return Ok(cfg);
            }
        }
        Ok(Self::default_for_workspace(primary_name, read_only))
    }

    fn normalize(&mut self, primary_name: &str, read_only: bool) {
        if !self.sources.iter().any(|s| s.id == "primary") {
            self.sources.insert(
                0,
                SourceConfig {
                    id: "primary".to_string(),
                    name: primary_name.to_string(),
                    kind: SourceKind::Local,
                    path: ".".to_string(),
                    paused: false,
                    schema: None,
                    options: serde_json::Value::Null,
                },
            );
        } else if let Some(primary) = self.sources.iter_mut().find(|s| s.id == "primary") {
            primary.kind = SourceKind::Local;
            primary.path = ".".to_string();
            if primary.name.trim().is_empty() {
                primary.name = primary_name.to_string();
            }
        }
        if self.rules.is_empty() {
            let def = Self::default_for_workspace(primary_name, read_only);
            self.rules = def.rules;
        }
        for rule in &mut self.rules {
            rule.normalize_source_fields();
            rule.recompile();
        }
        let mut seen = Vec::new();
        for t in &self.mcp.enabled_tools {
            if is_known_mcp_tool(t) && !seen.contains(t) {
                seen.push(t.clone());
            }
        }
        self.mcp.enabled_tools = seen;
    }

    pub fn from_toml_bytes(bytes: &[u8]) -> Result<Self, String> {
        let json_bytes =
            ffi::convert(bytes, ffi::STURY_FORMAT_TOML_1_1, ffi::STURY_FORMAT_JSON)
                .map_err(|e| format!("TOML parse error: {e}"))?;
        let mut val: serde_json::Value = serde_json::from_slice(&json_bytes)
            .map_err(|e| format!("config JSON error: {e}"))?;
        // Backwards compatibility: legacy config.toml wrote both `source` and `source_id` on rules.
        if let Some(rules) = val.get_mut("rules").and_then(serde_json::Value::as_array_mut) {
            for r in rules {
                if let Some(obj) = r.as_object_mut()
                    && obj.contains_key("source_id")
                {
                    obj.remove("source");
                }
            }
        }
        let mut cfg = serde_json::from_value::<Self>(val)
            .map_err(|e| format!("config schema error: {e}"))?;
        for rule in &mut cfg.rules {
            rule.normalize_source_fields();
            rule.recompile();
        }
        Ok(cfg)
    }

    pub fn to_toml_string(&self) -> String {
        let mut out = String::new();
        out.push_str("# stury-hub workspace configuration\n");
        out.push_str(&format!("auto_sync = {}\n", self.auto_sync));

        out.push_str("\n[mcp]\n");
        let tools_rendered: Vec<String> = self
            .mcp
            .enabled_tools
            .iter()
            .map(|t| toml_quote(t))
            .collect();
        out.push_str(&format!(
            "enabled_tools = [{}]\n",
            tools_rendered.join(", ")
        ));

        for src in &self.sources {
            out.push_str("\n[[sources]]\n");
            out.push_str(&format!("id = {}\n", toml_quote(&src.id)));
            out.push_str(&format!("name = {}\n", toml_quote(&src.name)));
            out.push_str(&format!("kind = {}\n", toml_quote(src.kind.as_str())));
            out.push_str(&format!("path = {}\n", toml_quote(&src.path)));
            out.push_str(&format!("paused = {}\n", src.paused));
            if let Some(ref schema) = src.schema
                && !schema.trim().is_empty()
            {
                out.push_str(&format!("schema = {}\n", toml_quote(schema)));
            }
            if let Some(rendered_opts) = toml_inline_value(&src.options) {
                out.push_str(&format!("options = {rendered_opts}\n"));
            }
        }

        for rule in &self.rules {
            out.push_str("\n[[rules]]\n");
            out.push_str(&format!("id = {}\n", toml_quote(&rule.id)));
            out.push_str(&format!("pattern = {}\n", toml_quote(&rule.pattern)));
            if let Some(sid) = rule.effective_source_id() {
                out.push_str(&format!("source_id = {}\n", toml_quote(sid)));
            }
            out.push_str(&format!("access = {}\n", toml_quote(rule.access.as_str())));
            if let Some(ref schema) = rule.schema
                && !schema.trim().is_empty()
            {
                out.push_str(&format!("schema = {}\n", toml_quote(schema)));
            }
        }

        for q in &self.saved_queries {
            out.push_str("\n[[saved_queries]]\n");
            out.push_str(&format!("id = {}\n", toml_quote(&q.id)));
            out.push_str(&format!("name = {}\n", toml_quote(&q.name)));
            out.push_str(&format!("lang = {}\n", toml_quote(&q.lang)));
            out.push_str(&format!("expr = {}\n", toml_quote(&q.expr)));
            if let Some(ref file) = q.file
                && !file.trim().is_empty()
            {
                out.push_str(&format!("file = {}\n", toml_quote(file)));
            }
            out.push_str(&format!("description = {}\n", toml_quote(&q.description)));
            out.push_str(&format!("updated_at = {}\n", toml_quote(&q.updated_at)));
        }

        out
    }

    pub fn save(&self, state_dir: &Path) -> std::io::Result<()> {
        ensure_state_dir(state_dir)?;
        let content = self.to_toml_string();
        atomic_write_file(&state_dir.join(CONFIG_FILE_NAME), content.as_bytes())
    }

    pub fn is_tool_enabled(&self, tool_name: &str) -> bool {
        self.mcp.enabled_tools.iter().any(|t| t == tool_name)
    }

    /// Evaluates exposure rules for a file. First matching rule wins.
    /// Global `--read-only` downgrades `ReadWrite` to `ReadOnly` (while keeping `Excluded`).
    /// Returns `(effective_access, optional_schema_path)`.
    pub fn evaluate_access(
        &self,
        virtual_path: &str,
        source_id: &str,
        rel_path: &str,
        global_read_only: bool,
    ) -> (AccessLevel, Option<String>) {
        let mut matched_access = AccessLevel::ReadOnly;
        let mut matched_schema: Option<String> = None;

        for rule in &self.rules {
            let rule_scope = rule.effective_source_id();
            let source_matches = match rule_scope {
                None => true,
                Some(sid) => sid == source_id,
            };
            if !source_matches {
                continue;
            }
            let path_matches = rule.matches_path(virtual_path)
                || (rule_scope.is_some() && rule.matches_path(rel_path));
            if path_matches {
                matched_access = rule.access;
                matched_schema = rule.schema.clone().filter(|s| !s.trim().is_empty());
                break;
            }
        }

        if matched_schema.is_none() {
            matched_schema = self
                .sources
                .iter()
                .find(|s| s.id == source_id)
                .and_then(|s| s.schema.clone())
                .filter(|s| !s.trim().is_empty());
        }

        let effective = if global_read_only && matched_access == AccessLevel::ReadWrite {
            AccessLevel::ReadOnly
        } else {
            matched_access
        };

        (effective, matched_schema)
    }
}

fn toml_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 || c == '\u{007f}' => {
                out.push_str(&format!("\\u{:04x}", c as u32))
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn toml_inline_value(val: &serde_json::Value) -> Option<String> {
    match val {
        serde_json::Value::Null => None,
        serde_json::Value::Bool(b) => Some(b.to_string()),
        serde_json::Value::Number(n) => Some(n.to_string()),
        serde_json::Value::String(s) => Some(toml_quote(s)),
        serde_json::Value::Array(items) => {
            let parts: Vec<String> = items.iter().filter_map(toml_inline_value).collect();
            Some(format!("[{}]", parts.join(", ")))
        }
        serde_json::Value::Object(map) => {
            if map.is_empty() {
                return None;
            }
            let parts: Vec<String> = map
                .iter()
                .filter_map(|(k, v)| {
                    toml_inline_value(v).map(|rv| format!("{} = {rv}", toml_quote(k)))
                })
                .collect();
            if parts.is_empty() {
                None
            } else {
                Some(format!("{{ {} }}", parts.join(", ")))
            }
        }
    }
}

fn normalize_slashes_and_dot(s: &str) -> String {
    let replaced = s.replace('\\', "/");
    let mut slice = replaced.as_str();
    while let Some(rest) = slice.strip_prefix("./") {
        slice = rest;
    }
    slice.to_string()
}

pub fn is_exact_path_pattern(pattern: &str) -> bool {
    let trimmed = pattern.trim();
    !trimmed.is_empty()
        && !trimmed
            .chars()
            .any(|c| matches!(c, '*' | '?' | '{' | '}' | ','))
}

/// Validates a glob pattern before saving it to exposure rules.
/// Prevents stack overflow, unbounded brace expansion, and oversized patterns.
pub fn validate_glob_pattern(pattern: &str) -> Result<(), String> {
    let trimmed = pattern.trim();
    if trimmed.is_empty() {
        return Err("rule pattern cannot be empty".to_string());
    }
    if trimmed.len() > MAX_GLOB_PATTERN_BYTES {
        return Err(format!(
            "rule pattern exceeds maximum length of {MAX_GLOB_PATTERN_BYTES} bytes"
        ));
    }

    let subs = split_top_level_commas(trimmed);
    let mut has_non_empty = false;
    for sub in subs {
        let s = sub.trim();
        if s.is_empty() {
            continue;
        }
        has_non_empty = true;
        validate_braces(s)?;
    }
    if !has_non_empty {
        return Err("rule pattern cannot be empty".to_string());
    }
    Ok(())
}

fn validate_braces(pat: &str) -> Result<(), String> {
    let mut depth = 0usize;
    let mut groups = 0usize;
    for ch in pat.chars() {
        match ch {
            '{' => {
                depth += 1;
                groups += 1;
                if depth > MAX_BRACE_DEPTH {
                    return Err(format!(
                        "brace nesting depth exceeds limit ({MAX_BRACE_DEPTH})"
                    ));
                }
                if groups > MAX_BRACE_GROUPS {
                    return Err(format!(
                        "too many brace groups in pattern (max {MAX_BRACE_GROUPS})"
                    ));
                }
            }
            '}' => {
                if depth == 0 {
                    return Err("unmatched '}' in glob pattern".to_string());
                }
                depth -= 1;
            }
            _ => {}
        }
    }
    if depth != 0 {
        return Err("unclosed '{' in glob pattern".to_string());
    }

    // Check exact expanded count iteratively without exceeding MAX_BRACE_EXPANSIONS
    let mut expanded = Vec::new();
    if !expand_braces_bounded(pat, &mut expanded, MAX_BRACE_EXPANSIONS) {
        return Err(format!(
            "brace expansion exceeds limit of {MAX_BRACE_EXPANSIONS} combinations"
        ));
    }
    Ok(())
}

/// Glob matcher supporting `*`, `?`, `**`, `{a,b}` brace groups, and comma-separated patterns
/// (e.g. `**/.env*, **/*.key`, `**/*.{yaml,yml,json}`).
pub fn glob_match(pattern: &str, path: &str) -> bool {
    let norm_path = normalize_slashes_and_dot(path);
    for sub in split_top_level_commas(pattern) {
        let trimmed = sub.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut expanded = Vec::new();
        expand_braces_bounded(trimmed, &mut expanded, MAX_BRACE_EXPANSIONS);
        for pat in expanded {
            let norm_pat = normalize_slashes_and_dot(&pat);
            if match_single_glob(&norm_pat, &norm_path) {
                return true;
            }
        }
    }
    false
}

fn split_top_level_commas(s: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut depth = 0usize;
    let mut start = 0usize;
    for (i, ch) in s.char_indices() {
        match ch {
            '{' => depth += 1,
            '}' => depth = depth.saturating_sub(1),
            ',' if depth == 0 => {
                parts.push(&s[start..i]);
                start = i + 1;
            }
            _ => {}
        }
    }
    parts.push(&s[start..]);
    parts
}

/// Iterative (non-recursive) brace expansion bounded to `limit` combinations.
/// Returns `true` if expansion completed within `limit`, or `false` if truncated.
fn expand_braces_bounded(pat: &str, out: &mut Vec<String>, limit: usize) -> bool {
    let mut queue: VecDeque<String> = VecDeque::new();
    queue.push_back(pat.to_string());
    let mut steps = 0usize;
    let max_steps = limit.saturating_mul(8).max(64);

    while let Some(cur) = queue.pop_front() {
        if out.len() >= limit {
            return false;
        }
        steps += 1;
        if steps > max_steps {
            return false;
        }

        let Some(open) = cur.find('{') else {
            out.push(cur);
            continue;
        };

        let mut depth = 0usize;
        let mut close = None;
        let mut split_positions = Vec::new();
        for (rel_idx, ch) in cur[open..].char_indices() {
            match ch {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if depth == 0 {
                        close = Some(open + rel_idx);
                        break;
                    }
                }
                ',' if depth == 1 => split_positions.push(open + rel_idx),
                _ => {}
            }
        }

        let Some(close_idx) = close else {
            out.push(cur);
            continue;
        };

        let prefix = &cur[..open];
        let suffix = &cur[close_idx + 1..];
        let mut prev = open + 1;
        let mut alts = Vec::new();
        for pos in split_positions {
            alts.push(&cur[prev..pos]);
            prev = pos + 1;
        }
        alts.push(&cur[prev..close_idx]);

        if out.len() + queue.len() + alts.len() > limit {
            for alt in alts {
                if out.len() + queue.len() >= limit {
                    return false;
                }
                queue.push_back(format!("{prefix}{alt}{suffix}"));
            }
            return false;
        }
        for alt in alts {
            queue.push_back(format!("{prefix}{alt}{suffix}"));
        }
    }
    true
}

fn match_compiled_segments(p: &[CompiledSegment], t: &[&str]) -> bool {
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < p.len() && matches!(p[pi], CompiledSegment::DoubleStar) {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if pi < p.len() && match_compiled_segment(&p[pi], t[ti]) {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pi < p.len() && matches!(p[pi], CompiledSegment::DoubleStar) {
        pi += 1;
    }
    pi == p.len()
}

fn match_compiled_segment(seg: &CompiledSegment, text: &str) -> bool {
    match seg {
        CompiledSegment::AnySingle => true,
        CompiledSegment::DoubleStar => true,
        CompiledSegment::Literal(lit) => {
            if CASE_INSENSITIVE_FS {
                lit.eq_ignore_ascii_case(text)
            } else {
                lit == text
            }
        }
        CompiledSegment::Wildcard(pat) => match_segment(pat, text),
    }
}

fn match_single_glob(pat: &str, path: &str) -> bool {
    let p_segs: Vec<&str> = pat.split('/').filter(|s| !s.is_empty()).collect();
    let t_segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    match_segments(&p_segs, &t_segs)
}

fn match_segments(p: &[&str], t: &[&str]) -> bool {
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < p.len() && p[pi] == "**" {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if pi < p.len() && match_segment(p[pi], t[ti]) {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pi < p.len() && p[pi] == "**" {
        pi += 1;
    }
    pi == p.len()
}

fn chars_match(a: char, b: char) -> bool {
    if CASE_INSENSITIVE_FS {
        a.eq_ignore_ascii_case(&b)
    } else {
        a == b
    }
}

fn match_segment(pat: &str, text: &str) -> bool {
    if pat == "*" {
        return true;
    }
    if pat.is_ascii() && text.is_ascii() {
        return match_segment_ascii(pat.as_bytes(), text.as_bytes());
    }
    match_segment_utf8(pat, text)
}

fn match_segment_ascii(pb: &[u8], tb: &[u8]) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < tb.len() {
        if pi < pb.len()
            && (pb[pi] == b'?'
                || if CASE_INSENSITIVE_FS {
                    pb[pi].eq_ignore_ascii_case(&tb[ti])
                } else {
                    pb[pi] == tb[ti]
                })
        {
            pi += 1;
            ti += 1;
        } else if pi < pb.len() && pb[pi] == b'*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pi < pb.len() && pb[pi] == b'*' {
        pi += 1;
    }
    pi == pb.len()
}

fn match_segment_utf8(pat: &str, text: &str) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < text.len() {
        let tc = text[ti..].chars().next().unwrap();
        let pc_opt = pat[pi..].chars().next();
        if let Some(pc) = pc_opt
            && (pc == '?' || chars_match(pc, tc))
        {
            pi += pc.len_utf8();
            ti += tc.len_utf8();
        } else if pc_opt == Some('*') {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            let stc = text[star_ti..].chars().next().unwrap();
            star_ti += stc.len_utf8();
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pat.as_bytes().get(pi) == Some(&b'*') {
        pi += 1;
    }
    pi == pat.len()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn glob_match_wildcards_double_star_commas_and_braces() {
        assert!(glob_match("*.csv", "users.csv"));
        assert!(!glob_match("*.csv", "dir/users.csv"));
        assert!(glob_match("user?.csv", "users.csv"));
        assert!(!glob_match("user?.csv", "user12.csv"));

        assert!(glob_match("**/*.csv", "users.csv"));
        assert!(glob_match("**/*.csv", "a/b/c/users.csv"));
        assert!(glob_match("**/*", "budget.xlsx"));
        assert!(glob_match("**/*", "finance/q4/budget.xlsx"));
        assert!(glob_match("deploy/**/*.yaml", "deploy/services.yaml"));
        assert!(glob_match("deploy/**/*.yaml", "deploy/prod/k8s/services.yaml"));
        assert!(!glob_match("deploy/**/*.yaml", "other/services.yaml"));

        assert!(glob_match("**/.env*, **/*.key", ".env"));
        assert!(glob_match("**/.env*, **/*.key", ".env.local"));
        assert!(glob_match("**/.env*, **/*.key", "finance/.env.prod"));
        assert!(glob_match("**/.env*, **/*.key", "certs/server.key"));
        assert!(!glob_match("**/.env*, **/*.key", "config.yaml"));

        assert!(glob_match("**/*.{yaml,yml,json}, *.toml", "deploy/app.yml"));
        assert!(glob_match("**/*.{yaml,yml,json}, *.toml", "config.toml"));
        assert!(!glob_match("**/*.{yaml,yml,json}, *.toml", "sub/config.toml"));

        // Backslash-prefixed paths normalize before `./` stripping
        assert!(glob_match("**/.env*", ".\\.env"));
        assert!(glob_match("**/.env*", ".\\.\\.env.local"));
        assert!(glob_match(".\\.env*", ".env"));

        if CASE_INSENSITIVE_FS {
            assert!(glob_match("**/*.key", "CERTS/SERVER.KEY"));
            assert!(glob_match("**/.env*", ".ENV.LOCAL"));
        }
    }

    #[test]
    fn validate_glob_pattern_rejects_pathological_braces() {
        assert!(validate_glob_pattern("**/*.{yaml,yml,json}").is_ok());
        assert!(validate_glob_pattern("").is_err());

        // Pathological brace repetition (no stack overflow, cleanly rejected)
        let huge = "{a}".repeat(500);
        assert!(validate_glob_pattern(&huge).is_err());
        // Even calling glob_match directly on pathological input terminates safely
        assert!(!glob_match(&huge, "foo.txt"));

        // Unbalanced braces
        assert!(validate_glob_pattern("*.{yaml,yml").is_err());
        assert!(validate_glob_pattern("*.yaml}").is_err());

        // Too many combinations (3^4 = 81 > 64)
        assert!(validate_glob_pattern("{a,b,c}{d,e,f}{g,h,i}{j,k,l}").is_err());
    }

    #[test]
    fn corrupt_config_toml_fails_closed_without_overwriting() {
        let dir = TempDir::new().unwrap();
        let state_dir = dir.path().join(STATE_DIR_NAME);
        fs::create_dir_all(&state_dir).unwrap();
        let corrupt = b"this = [is not valid toml!!!\n";
        fs::write(state_dir.join(CONFIG_FILE_NAME), corrupt).unwrap();

        let err = HubConfig::load_or_init(&state_dir, "demo", false).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
        // Must NOT overwrite the existing file
        assert_eq!(fs::read(state_dir.join(CONFIG_FILE_NAME)).unwrap(), corrupt);

        // Read-only loader also fails closed
        let err_ro = HubConfig::load_read_only(&state_dir, "demo", true).unwrap_err();
        assert_eq!(err_ro.kind(), std::io::ErrorKind::InvalidData);
    }

    #[test]
    fn config_toml_roundtrip_via_libstury_and_gitignore() {
        let dir = TempDir::new().unwrap();
        let state_dir = dir.path().join(STATE_DIR_NAME);

        let mut cfg = HubConfig::load_or_init(&state_dir, "demo", false).unwrap();
        assert!(state_dir.join(".gitignore").exists());
        assert_eq!(fs::read_to_string(state_dir.join(".gitignore")).unwrap(), "*\n");
        assert!(state_dir.join(CONFIG_FILE_NAME).exists());
        assert!(cfg.auto_sync);
        assert_eq!(cfg.sources.len(), 1);
        assert_eq!(cfg.sources[0].id, "primary");
        assert_eq!(cfg.mcp.enabled_tools.len(), ALL_MCP_TOOLS.len());

        let (acc_env, _) = cfg.evaluate_access(".env", "primary", ".env", false);
        assert_eq!(acc_env, AccessLevel::Excluded);
        let (acc_yaml, _) = cfg.evaluate_access("config.yaml", "primary", "config.yaml", false);
        assert_eq!(acc_yaml, AccessLevel::ReadWrite);
        let (acc_yaml_ro, _) = cfg.evaluate_access("config.yaml", "primary", "config.yaml", true);
        assert_eq!(acc_yaml_ro, AccessLevel::ReadOnly);

        cfg.auto_sync = false;
        cfg.sources.push(SourceConfig {
            id: "finance".into(),
            name: "Finance Data".into(),
            kind: SourceKind::Local,
            path: "/tmp/finance \"quoted\"".into(),
            paused: true,
            schema: Some("schemas/finance.json".into()),
            options: serde_json::json!({ "region": "us-east-1", "depth": 3 }),
        });
        cfg.rules.insert(
            1,
            ExposureRule::new(
                "rule-finance-ro".into(),
                "*.xlsx".into(),
                Some("finance".into()),
                AccessLevel::ReadOnly,
                Some("schemas/budget.json".into()),
            ),
        );
        cfg.saved_queries.push(SavedQuery {
            id: "q-1".into(),
            name: "Top Cities".into(),
            lang: "sql".into(),
            expr: "SELECT city, population\nFROM 'cities.csv'\nORDER BY population DESC".into(),
            file: Some("cities.csv".into()),
            description: "Largest cities".into(),
            updated_at: "2026-12-13T17:00:00Z".into(),
        });
        cfg.mcp.enabled_tools.retain(|t| t != "stury_edit");
        cfg.save(&state_dir).unwrap();

        let reloaded = HubConfig::load_or_init(&state_dir, "demo", false).unwrap();
        assert!(!reloaded.auto_sync);
        assert_eq!(reloaded.sources.len(), 2);
        assert_eq!(reloaded.sources[1].id, "finance");
        assert_eq!(reloaded.sources[1].path, "/tmp/finance \"quoted\"");
        assert!(reloaded.sources[1].paused);
        assert_eq!(
            reloaded.sources[1].schema.as_deref(),
            Some("schemas/finance.json")
        );
        assert_eq!(reloaded.sources[1].options["region"], "us-east-1");
        assert_eq!(reloaded.sources[1].options["depth"], 3);
        assert_eq!(reloaded.saved_queries.len(), 1);
        assert_eq!(reloaded.saved_queries[0].name, "Top Cities");
        assert_eq!(reloaded.saved_queries[0].file.as_deref(), Some("cities.csv"));
        assert_eq!(reloaded.rules[1].source_id.as_deref(), Some("finance"));
        assert!(!reloaded.is_tool_enabled("stury_edit"));
        assert!(reloaded.is_tool_enabled("stury_query"));

        let (acc, sch) =
            reloaded.evaluate_access("finance/q4.xlsx", "finance", "q4.xlsx", false);
        assert_eq!(acc, AccessLevel::ReadOnly);
        assert_eq!(sch.as_deref(), Some("schemas/budget.json"));
        // Scoped finance rule must NOT match primary workspace files
        let (acc_prim, _) = reloaded.evaluate_access("q4.xlsx", "primary", "q4.xlsx", false);
        assert_eq!(acc_prim, AccessLevel::ReadWrite);
    }

    #[test]
    fn toml_quote_escapes_ascii_del_and_roundtrips() {
        let quoted = toml_quote("hello\u{007f}world");
        assert_eq!(quoted, "\"hello\\u007fworld\"");

        let mut cfg = HubConfig::default_for_workspace("del\u{007f}ws", false);
        cfg.saved_queries.push(SavedQuery {
            id: "q-del".into(),
            name: "DEL\u{007f}Test".into(),
            lang: "sql".into(),
            expr: "SELECT 1".into(),
            file: None,
            description: "has\u{007f}del".into(),
            updated_at: "2026-12-13T17:00:00Z".into(),
        });
        let toml = cfg.to_toml_string();
        assert!(!toml.contains('\u{007f}'));
        assert!(toml.contains("\\u007f"));
        let parsed = HubConfig::from_toml_bytes(toml.as_bytes()).unwrap();
        assert_eq!(parsed.saved_queries[0].name, "DEL\u{007f}Test");
        assert_eq!(parsed.saved_queries[0].description, "has\u{007f}del");
    }

    #[test]
    fn compiled_glob_matches_utf8_deep_paths_and_empty_rules_default_read_only() {
        let cg = CompiledGlob::compile("café/**/*.yaml, données/item?.csv, **/*.{json,toml}");
        assert!(cg.matches("café/menu.yaml"));
        assert!(cg.matches("café/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/deep.yaml"));
        assert!(cg.matches("données/item1.csv"));
        assert!(!cg.matches("données/item12.csv"));
        assert!(cg.matches("nested/config.toml"));
        assert!(!cg.matches("nested/config.xml"));

        // ExposureRule JSON serialization must remain unchanged (no compiled field leaked)
        let rule = ExposureRule::new(
            "r1".into(),
            "*.yaml".into(),
            None,
            AccessLevel::ReadOnly,
            None,
        );
        let serialized = serde_json::to_value(&rule).unwrap();
        assert!(serialized.get("compiled").is_none());
        assert_eq!(serialized["pattern"], "*.yaml");
        assert_eq!(serialized["source"], "*");

        // Empty rules fail safe to ReadOnly (not ReadWrite)
        let mut cfg = HubConfig::default_for_workspace("demo", false);
        cfg.rules.clear();
        let (acc, _) = cfg.evaluate_access("data.yaml", "primary", "data.yaml", false);
        assert_eq!(acc, AccessLevel::ReadOnly);
    }
}
