pub mod mutate;
pub mod query;
pub mod read;
pub mod schema;

use std::borrow::Cow;
use std::sync::Arc;

use serde::Deserialize;
use serde_json::Value;

use crate::config::AccessLevel;
use crate::ffi::{self, SheetSelection, SturyError, WriteOptions};
use crate::workspace::{FileAccessDecision, Workspace, WorkspaceError};

#[derive(Debug)]
pub enum OpError {
    BadRequest(String),
    PayloadTooLarge(String),
    Workspace(WorkspaceError),
    Stury(SturyError),
    SchemaGateFailed {
        schema_path: String,
        errors: Vec<Value>,
    },
    MutationRejected {
        code: String,
        reason: String,
        details: Option<Value>,
    },
}

impl From<WorkspaceError> for OpError {
    fn from(e: WorkspaceError) -> Self {
        Self::Workspace(e)
    }
}

impl From<SturyError> for OpError {
    fn from(e: SturyError) -> Self {
        Self::Stury(e)
    }
}

#[derive(Debug, Default, Clone, Deserialize)]
pub struct SelectorParams {
    pub sheet: Option<String>,
    pub table: Option<String>,
    pub range: Option<String>,
    pub defined_name: Option<String>,
}

impl SelectorParams {
    pub fn selection(&self) -> SheetSelection<'_> {
        SheetSelection::from_params(
            self.sheet.as_deref(),
            self.table.as_deref(),
            self.range.as_deref(),
            self.defined_name.as_deref(),
        )
    }
}

#[derive(Debug, Default, Clone, Deserialize)]
pub struct WriteOptsParams {
    pub compact: Option<bool>,
    pub indent: Option<u8>,
    pub tab: Option<bool>,
    pub sort_keys: Option<bool>,
    pub ascii: Option<bool>,
    pub delim: Option<String>,
    pub no_header: Option<bool>,
    pub crlf: Option<bool>,
    pub grow_header: Option<bool>,
    pub yaml_dialect: Option<String>,
    pub xml_root: Option<String>,
    pub allow_mixed: Option<bool>,
    pub out_sheet: Option<String>,
}

impl WriteOptsParams {
    pub fn to_ffi_write_opts(&self, framing: u8) -> Result<WriteOptions, OpError> {
        let delim = parse_delim_byte(self.delim.as_deref())?;
        let yaml_dialect = parse_yaml_dialect(self.yaml_dialect.as_deref())?;
        Ok(WriteOptions {
            compact: self.compact.unwrap_or(false),
            indent: self.indent,
            tab: self.tab.unwrap_or(false),
            sort_keys: self.sort_keys.unwrap_or(false),
            ascii: self.ascii.unwrap_or(false),
            framing,
            delim,
            no_header: self.no_header.unwrap_or(false),
            crlf: self.crlf.unwrap_or(false),
            grow_header: self.grow_header.unwrap_or(false),
            yaml_dialect,
            xml_root: self.xml_root.clone(),
            allow_mixed: self.allow_mixed.unwrap_or(false),
            out_sheet: self.out_sheet.clone(),
        })
    }
}

pub fn parse_convert_target(raw: &str) -> Result<(u32, u8, String), OpError> {
    let trimmed = raw.trim();
    let lower = trimmed.to_ascii_lowercase();
    match lower.as_str() {
        "ndjson" | "jsonl" | "ldjson" | "jsonlines" => Ok((
            ffi::STURY_FORMAT_JSON,
            ffi::STURY_FRAMING_LINES,
            "ndjson".to_string(),
        )),
        "json-seq" | "jsonseq" | "rfc7464" => Ok((
            ffi::STURY_FORMAT_JSON,
            ffi::STURY_FRAMING_SEQ,
            "json-seq".to_string(),
        )),
        _ => {
            let fmt = ffi::format_by_name(trimmed);
            if fmt == ffi::STURY_FORMAT_UNKNOWN {
                return Err(OpError::BadRequest(format!(
                    "unknown target format: {trimmed}"
                )));
            }
            let label = match lower.as_str() {
                "toml1.1" | "toml-1.1" | "toml_1_1" | "toml:1.1" => "toml1.1".to_string(),
                "toml1.0" | "toml-1.0" | "toml_1_0" | "toml:1.0" => "toml1.0".to_string(),
                _ => ffi::format_name(fmt).to_string(),
            };
            Ok((fmt, ffi::STURY_FRAMING_NONE, label))
        }
    }
}

pub fn parse_delim_byte(raw: Option<&str>) -> Result<Option<u8>, OpError> {
    let Some(s) = raw else {
        return Ok(None);
    };
    if s.is_empty() {
        return Ok(None);
    }
    if s == "\\t" {
        return Ok(Some(b'\t'));
    }
    let bytes = s.as_bytes();
    if bytes.len() == 1 && bytes[0] < 0x80 {
        return Ok(Some(bytes[0]));
    }
    Err(OpError::BadRequest(
        "delim must be a single ASCII byte (e.g. \"|\", \";\", \"\\t\")".to_string(),
    ))
}

pub fn parse_yaml_dialect(raw: Option<&str>) -> Result<u8, OpError> {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(ffi::STURY_YAML_CORE);
    };
    match s.to_ascii_lowercase().as_str() {
        "core" | "1.2" | "yaml1.2" | "yaml_1_2" => Ok(ffi::STURY_YAML_CORE),
        "json" => Ok(ffi::STURY_YAML_JSON),
        "failsafe" => Ok(ffi::STURY_YAML_FAILSAFE),
        "1.1" | "yaml1.1" | "yaml_1_1" => Ok(ffi::STURY_YAML_1_1),
        _ => Err(OpError::BadRequest(format!(
            "unknown yaml_dialect: {s} (expected core, json, failsafe, or 1.1)"
        ))),
    }
}

pub fn parse_schema_lang(lang: Option<&str>, path_hint: Option<&str>) -> Result<u32, OpError> {
    if let Some(l) = lang
        && !l.trim().is_empty()
    {
        return match l.trim().to_ascii_lowercase().as_str() {
            "json" | "jsonschema" | "json-schema" => Ok(ffi::STURY_SCHEMA_JSON),
            "ddl" | "sql" => Ok(ffi::STURY_SCHEMA_DDL),
            "xsd" => Ok(ffi::STURY_SCHEMA_XSD),
            "dtd" => Ok(ffi::STURY_SCHEMA_DTD),
            other => Err(OpError::BadRequest(format!(
                "unsupported schema_lang: {other}"
            ))),
        };
    }
    if let Some(p) = path_hint {
        let lower = p.to_ascii_lowercase();
        if lower.ends_with(".sql") || lower.ends_with(".ddl") {
            return Ok(ffi::STURY_SCHEMA_DDL);
        }
        if lower.ends_with(".xsd") {
            return Ok(ffi::STURY_SCHEMA_XSD);
        }
        if lower.ends_with(".dtd") {
            return Ok(ffi::STURY_SCHEMA_DTD);
        }
    }
    Ok(ffi::STURY_SCHEMA_JSON)
}

/// Normalizes NDJSON/JSONL bytes into a single JSON array when `path` is NDJSON; otherwise borrows.
pub fn effective_ndjson_bytes<'a>(path: &str, fmt: u32, bytes: &'a [u8]) -> Cow<'a, [u8]> {
    if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(path) {
        Cow::Owned(ffi::ndjson_as_json_array(bytes))
    } else {
        Cow::Borrowed(bytes)
    }
}

/// Unified read access check enforced across ALL content-reading HTTP & MCP endpoints.
pub fn check_read_access(ws: &Workspace, path: &str) -> Result<FileAccessDecision, OpError> {
    let decision = ws.evaluate_file_access(path)?;
    if decision.access == AccessLevel::Excluded {
        return Err(OpError::Workspace(WorkspaceError::AccessDenied(format!(
            "access denied: file '{path}' is excluded by exposure rules"
        ))));
    }
    Ok(decision)
}

pub fn resolve_rule_schema(
    ws: &Workspace,
    source_id: &str,
    schema_path: &str,
) -> Result<(Arc<[u8]>, String), WorkspaceError> {
    match ws.read_file_with_meta(schema_path) {
        Ok((bytes, _, _)) => Ok((bytes, schema_path.to_string())),
        Err(WorkspaceError::NotFound(_)) if source_id != "primary" => {
            let scoped = format!("{source_id}/{schema_path}");
            let (bytes, _, _) = ws.read_file_with_meta(&scoped)?;
            Ok((bytes, scoped))
        }
        Err(e) => Err(e),
    }
}
