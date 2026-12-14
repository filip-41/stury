use std::io::{self, BufRead, Write};
use std::sync::Arc;
use std::time::Instant;

use serde_json::{Value, json};

use crate::config::{ALL_MCP_TOOLS, AccessLevel, is_known_mcp_tool};
use crate::ffi::{self, SheetSelection};
use crate::ops::mutate::{
    AutoApprove, EditMutation, MutationContext, MutationGate, MutationRequest,
    parse_overlay_ops_value,
};
use crate::ops::query::{QueryExecParams, exec_query};
use crate::ops::read::{format_mime, read_mcp_resource};
use crate::ops::schema::{self, SchemaCheckParams};
use crate::ops::{OpError, SelectorParams, check_read_access, parse_schema_lang};
use crate::workspace::{Workspace, WorkspaceError};

pub const PROTOCOL_VERSION_LATEST: &str = "2025-03-26";
pub const PROTOCOL_VERSION_COMPAT: &str = "2024-11-05";
pub const MAX_STDIO_LINE_BYTES: usize = 4 * 1024 * 1024; // 4 MiB per JSON-RPC line
pub const MAX_JSONRPC_BATCH_LEN: usize = 64;

fn rpc_ok(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result,
    })
}

fn rpc_err(id: Value, code: i64, message: impl Into<String>) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message.into(),
        }
    })
}

fn tool_ok(payload: Value) -> Value {
    let text = serde_json::to_string_pretty(&payload).unwrap_or_else(|_| payload.to_string());
    json!({
        "content": [{ "type": "text", "text": text }],
        "isError": false,
    })
}

fn tool_err(message: impl Into<String>, details: Option<Value>) -> Value {
    let msg = message.into();
    let text = match details {
        Some(extra) => {
            let obj = json!({ "error": msg, "details": extra });
            serde_json::to_string_pretty(&obj).unwrap_or(msg)
        }
        None => msg,
    };
    json!({
        "content": [{ "type": "text", "text": text }],
        "isError": true,
    })
}

// ---- Tool definitions

fn tool_schema(name: &str) -> Value {
    match name {
        "stury_list_sources" => json!({
            "type": "object",
            "properties": {},
            "additionalProperties": false
        }),
        "stury_list_files" => json!({
            "type": "object",
            "properties": {
                "source": { "type": "string", "description": "Filter by source ID (e.g. 'primary' or mounted folder slug)" },
                "format": { "type": "string", "description": "Filter by format name (e.g. 'xlsx', 'csv', 'yaml', 'json', 'toml')" },
                "search": { "type": "string", "description": "Substring search across file paths, sheets, tables, columns, and keys" },
                "limit": { "type": "integer", "minimum": 1, "maximum": 2000, "description": "Maximum files to return (default 200)" }
            }
        }),
        "stury_inspect" => json!({
            "type": "object",
            "required": ["path"],
            "properties": {
                "path": { "type": "string", "description": "Virtual file path (e.g. 'budget.xlsx' or 'finance/q4.csv')" }
            }
        }),
        "stury_query" => json!({
            "type": "object",
            "required": ["expr"],
            "properties": {
                "lang": { "type": "string", "enum": ["sql", "jq", "jsonpath", "xpath", "css"], "default": "sql" },
                "expr": { "type": "string", "description": "Query expression (SQL can reference any exposed file via FROM 'path')" },
                "path": { "type": "string", "description": "Optional primary target file path" },
                "sheet": { "type": "string", "description": "Optional spreadsheet worksheet name" },
                "table": { "type": "string", "description": "Optional Excel table name" },
                "range": { "type": "string", "description": "Optional A1 cell range (e.g. 'A1:D10')" },
                "where": { "type": "boolean", "default": false, "description": "Include source provenance coordinates (STURY_EVAL_WHERE)" },
                "limit": { "type": "integer", "minimum": 1, "maximum": 10000, "description": "Maximum emitted rows (default 500)" }
            }
        }),
        "stury_check" => json!({
            "type": "object",
            "required": ["path"],
            "properties": {
                "path": { "type": "string", "description": "Target file path to validate" },
                "schema_path": { "type": "string", "description": "Workspace path to JSON Schema, DDL, XSD, or DTD file" },
                "schema_text": { "type": "string", "description": "Inline schema text" },
                "schema_lang": { "type": "string", "enum": ["json", "ddl", "xsd", "dtd"] },
                "sheet": { "type": "string" },
                "table": { "type": "string" }
            }
        }),
        "stury_diff" => json!({
            "type": "object",
            "properties": {
                "path_a": { "type": "string", "description": "First file path for document diff" },
                "path_b": { "type": "string", "description": "Second file path for document diff" },
                "mode": { "type": "string", "enum": ["value", "shape", "json_patch"], "default": "value" },
                "sheet": { "type": "string" },
                "table": { "type": "string" },
                "old_schema": { "type": "string", "description": "Old schema text or workspace file path for schema compatibility diff" },
                "new_schema": { "type": "string", "description": "New schema text or workspace file path for schema compatibility diff" },
                "schema_lang": { "type": "string", "enum": ["json", "ddl", "xsd", "dtd"] }
            }
        }),
        "stury_edit" => json!({
            "type": "object",
            "required": ["path"],
            "properties": {
                "path": { "type": "string", "description": "Virtual path of file to edit" },
                "etag": { "type": "string", "description": "Optional SHA-256 ETag for optimistic concurrency check" },
                "sheet": { "type": "string" },
                "table": { "type": "string" },
                "range": { "type": "string" },
                "ops": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "required": ["op", "pointer"],
                        "properties": {
                            "op": { "type": "string", "enum": ["set", "del"] },
                            "pointer": { "type": "string", "description": "RFC 6901 JSON Pointer (e.g. '/replicas' or '/0/Price')" },
                            "value": { "description": "Replacement JSON value for 'set' op" }
                        }
                    }
                },
                "jq_expr": { "type": "string", "description": "Optional jq update filter applied to the overlay" },
                "overwrite_formulas": { "type": "boolean", "default": false },
                "dry_run": { "type": "boolean", "default": false, "description": "Preview diff & schema check without writing to disk" }
            }
        }),
        _ => json!({ "type": "object" }),
    }
}

// ---- Core JSON-RPC 2.0 dispatcher (single request & batch arrays)

/// Processes a JSON-RPC 2.0 payload using the default `AutoApprove` mutation gate.
pub fn handle_jsonrpc_payload(
    ws: &Arc<Workspace>,
    payload: Value,
    actor: &mut String,
) -> Option<Value> {
    handle_jsonrpc_payload_with_gate(ws, payload, actor, &AutoApprove)
}

/// Processes a JSON-RPC 2.0 payload (single request object OR batch array) with an explicit `MutationGate`.
pub fn handle_jsonrpc_payload_with_gate(
    ws: &Arc<Workspace>,
    payload: Value,
    actor: &mut String,
    gate: &dyn MutationGate,
) -> Option<Value> {
    match payload {
        Value::Array(items) => {
            if items.is_empty() {
                return Some(rpc_err(
                    Value::Null,
                    -32600,
                    "Invalid Request: empty JSON-RPC batch",
                ));
            }
            if items.len() > MAX_JSONRPC_BATCH_LEN {
                return Some(rpc_err(
                    Value::Null,
                    -32600,
                    format!(
                        "Invalid Request: batch size exceeds maximum ({MAX_JSONRPC_BATCH_LEN})"
                    ),
                ));
            }
            let mut replies = Vec::new();
            for item in items {
                if let Some(reply) = handle_jsonrpc_value_with_gate(ws, item, actor, gate) {
                    replies.push(reply);
                }
            }
            if replies.is_empty() {
                None
            } else {
                Some(Value::Array(replies))
            }
        }
        other => handle_jsonrpc_value_with_gate(ws, other, actor, gate),
    }
}

/// Processes a single JSON-RPC 2.0 request or notification object.
pub fn handle_jsonrpc_value_with_gate(
    ws: &Arc<Workspace>,
    raw_msg: Value,
    actor: &mut String,
    gate: &dyn MutationGate,
) -> Option<Value> {
    let Some(obj) = raw_msg.as_object() else {
        return Some(rpc_err(
            Value::Null,
            -32600,
            "Invalid Request: expected JSON object",
        ));
    };

    let is_notification = !obj.contains_key("id");
    let id = obj.get("id").cloned().unwrap_or(Value::Null);

    if obj.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
        return Some(rpc_err(
            id,
            -32600,
            "Invalid Request: jsonrpc must be \"2.0\"",
        ));
    }

    let Some(method) = obj.get("method").and_then(Value::as_str) else {
        return Some(rpc_err(
            id,
            -32600,
            "Invalid Request: missing string method",
        ));
    };

    let params = obj.get("params").cloned().unwrap_or(Value::Null);

    // Notifications NEVER emit a JSON-RPC response per JSON-RPC 2.0 spec.
    if is_notification {
        if method == "initialize"
            && let Some(name) = params
                .get("clientInfo")
                .and_then(|c| c.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            *actor = name.to_string();
        }
        return None;
    }

    match method {
        "initialize" => {
            let client_proto = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or(PROTOCOL_VERSION_LATEST);
            let negotiated = if client_proto == PROTOCOL_VERSION_COMPAT {
                PROTOCOL_VERSION_COMPAT
            } else {
                PROTOCOL_VERSION_LATEST
            };
            if let Some(name) = params
                .get("clientInfo")
                .and_then(|c| c.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                *actor = name.to_string();
            }
            let result = json!({
                "protocolVersion": negotiated,
                "capabilities": {
                    "tools": { "listChanged": false },
                    "resources": { "listChanged": false }
                },
                "serverInfo": {
                    "name": "stury-hub",
                    "version": env!("CARGO_PKG_VERSION")
                }
            });
            Some(rpc_ok(id, result))
        }
        "notifications/initialized" | "initialized" => Some(rpc_ok(id, json!({}))),
        "ping" => Some(rpc_ok(id, json!({}))),
        "tools/list" => {
            let cfg = ws.config_snapshot();
            let tools: Vec<Value> = ALL_MCP_TOOLS
                .iter()
                .filter(|(name, _)| cfg.is_tool_enabled(name))
                .map(|(name, desc)| {
                    json!({
                        "name": name,
                        "description": desc,
                        "inputSchema": tool_schema(name),
                    })
                })
                .collect();
            Some(rpc_ok(id, json!({ "tools": tools })))
        }
        "tools/call" => {
            let t0 = Instant::now();
            let Some(tool_name) = params.get("name").and_then(Value::as_str) else {
                return Some(rpc_err(id, -32602, "missing required params.name"));
            };
            let args = match params.get("arguments") {
                None | Some(Value::Null) => json!({}),
                Some(v @ Value::Object(_)) => v.clone(),
                Some(_) => {
                    return Some(rpc_err(
                        id,
                        -32602,
                        "invalid params: arguments must be an object",
                    ));
                }
            };

            let cfg = ws.config_snapshot();
            if !is_known_mcp_tool(tool_name) {
                let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
                ws.record_activity(
                    actor.as_str(),
                    tool_name,
                    None,
                    format!("Unknown MCP tool '{tool_name}'"),
                    "error",
                    elapsed,
                );
                return Some(rpc_err(id, -32602, format!("unknown tool: {tool_name}")));
            }
            if !cfg.is_tool_enabled(tool_name) {
                let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
                let target = extract_target_hint(&args);
                ws.record_activity(
                    actor.as_str(),
                    tool_name,
                    target,
                    format!("Refused disabled tool '{tool_name}'"),
                    "error",
                    elapsed,
                );
                return Some(rpc_err(
                    id,
                    -32602,
                    format!("tool '{tool_name}' is disabled in MCP gateway configuration"),
                ));
            }

            let target = extract_target_hint(&args);
            let outcome = dispatch_tool(ws, tool_name, &args, actor.as_str(), gate);
            let elapsed = t0.elapsed().as_secs_f64() * 1000.0;

            match outcome {
                Ok((payload, summary)) => {
                    ws.record_activity(
                        actor.as_str(),
                        tool_name,
                        target,
                        summary,
                        "ok",
                        elapsed,
                    );
                    Some(rpc_ok(id, tool_ok(payload)))
                }
                Err(ToolExecError { message, details }) => {
                    ws.record_activity(
                        actor.as_str(),
                        tool_name,
                        target,
                        message.clone(),
                        "error",
                        elapsed,
                    );
                    Some(rpc_ok(id, tool_err(message, details)))
                }
            }
        }
        "resources/list" => {
            let entries = ws.list_files().unwrap_or_default();
            let resources: Vec<Value> = entries
                .into_iter()
                .filter(|f| f.access != AccessLevel::Excluded)
                .map(|f| {
                    json!({
                        "uri": format!("stury:///{}", percent_encode_uri_path(&f.path)),
                        "name": f.path,
                        "mimeType": format_mime(&f.format),
                        "description": format!("{} ({} bytes, {})", f.format, f.size, f.access.as_str()),
                    })
                })
                .collect();
            Some(rpc_ok(id, json!({ "resources": resources })))
        }
        "resources/read" => {
            let Some(uri) = params.get("uri").and_then(Value::as_str) else {
                return Some(rpc_err(id, -32602, "missing required params.uri"));
            };
            let raw_path = uri.strip_prefix("stury:///").unwrap_or(uri);
            let path = match percent_decode_uri_path(raw_path) {
                Ok(p) => p,
                Err(msg) => return Some(rpc_err(id, -32602, msg)),
            };
            match read_mcp_resource(ws, uri, &path) {
                Ok(contents) => Some(rpc_ok(id, json!({ "contents": contents }))),
                Err(msg) => Some(rpc_err(id, -32002, msg)),
            }
        }
        other => Some(rpc_err(id, -32601, format!("method not found: {other}"))),
    }
}

/// RFC 3986 percent-encoding for URI path segments, keeping `/` separators unencoded.
fn percent_encode_uri_path(path: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(path.len());
    for &b in path.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~' | b'/') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Decodes RFC 3986 percent-encoded bytes in a resource URI path, rejecting malformed `%` sequences.
fn percent_decode_uri_path(input: &str) -> Result<String, String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err("invalid URI percent-encoding: truncated '%' escape".to_string());
            }
            let Some(hi) = hex_nibble(bytes[i + 1]) else {
                return Err("invalid URI percent-encoding: non-hex digit".to_string());
            };
            let Some(lo) = hex_nibble(bytes[i + 2]) else {
                return Err("invalid URI percent-encoding: non-hex digit".to_string());
            };
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out)
        .map_err(|_| "invalid URI percent-encoding: decoded path is not valid UTF-8".to_string())
}

fn extract_target_hint(args: &Value) -> Option<String> {
    args.get("path")
        .or_else(|| args.get("path_a"))
        .or_else(|| args.get("source"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

// ---- Tool Execution

struct ToolExecError {
    message: String,
    details: Option<Value>,
}

impl ToolExecError {
    fn msg(m: impl Into<String>) -> Self {
        Self {
            message: m.into(),
            details: None,
        }
    }

    fn with_details(m: impl Into<String>, details: Value) -> Self {
        Self {
            message: m.into(),
            details: Some(details),
        }
    }
}

impl From<WorkspaceError> for ToolExecError {
    fn from(e: WorkspaceError) -> Self {
        match e {
            WorkspaceError::Conflict { current_etag } => Self::with_details(
                "file changed on disk (ETag conflict)",
                json!({ "current_etag": current_etag }),
            ),
            other => Self::msg(other.to_string()),
        }
    }
}

impl From<ffi::SturyError> for ToolExecError {
    fn from(e: ffi::SturyError) -> Self {
        Self::msg(e.message)
    }
}

impl From<OpError> for ToolExecError {
    fn from(e: OpError) -> Self {
        match e {
            OpError::BadRequest(m) | OpError::PayloadTooLarge(m) => Self::msg(m),
            OpError::Workspace(w) => w.into(),
            OpError::Stury(s) => s.into(),
            OpError::SchemaGateFailed {
                schema_path,
                errors,
            } => Self::with_details(
                format!(
                    "edit refused: patched file failed schema gate '{schema_path}' ({} error(s))",
                    errors.len()
                ),
                json!({
                    "schema_path": schema_path,
                    "error_count": errors.len(),
                    "errors": errors,
                }),
            ),
            OpError::MutationRejected {
                code,
                reason,
                details,
            } => Self::with_details(
                reason,
                json!({
                    "code": code,
                    "details": details,
                }),
            ),
        }
    }
}

fn dispatch_tool(
    ws: &Workspace,
    tool: &str,
    args: &Value,
    actor: &str,
    gate: &dyn MutationGate,
) -> Result<(Value, String), ToolExecError> {
    match tool {
        "stury_list_sources" => tool_list_sources(ws),
        "stury_list_files" => tool_list_files(ws, args),
        "stury_inspect" => tool_inspect(ws, args),
        "stury_query" => tool_query(ws, args),
        "stury_check" => tool_check(ws, args),
        "stury_diff" => tool_diff(ws, args),
        "stury_edit" => tool_edit(ws, args, actor, gate),
        _ => Err(ToolExecError::msg(format!("unknown tool: {tool}"))),
    }
}

fn tool_list_sources(ws: &Workspace) -> Result<(Value, String), ToolExecError> {
    // Filter Excluded files out of MCP source counts & formats!
    let sources = ws.list_sources_info_for_mcp();
    let count = sources.len();
    Ok((
        json!({
            "workspace": ws.root_name(),
            "read_only": ws.is_read_only(),
            "sources": sources,
        }),
        format!("Listed {count} connected source(s)"),
    ))
}

fn tool_list_files(ws: &Workspace, args: &Value) -> Result<(Value, String), ToolExecError> {
    let source_filter = args
        .get("source")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let format_filter = args
        .get("format")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty());
    let search_filter = args
        .get("search")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty());
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .unwrap_or(200)
        .clamp(1, 2000) as usize;

    let cfg = ws.config_snapshot();
    let mut exposed = Vec::new();
    ws.index().visit_entries(&mut |e| {
        let (access, _) =
            cfg.evaluate_access(&e.path, &e.source_id, &e.rel_path, ws.is_read_only());
        if access == AccessLevel::Excluded {
            return;
        }
        if let Some(sf) = source_filter
            && e.source_id != sf
        {
            return;
        }
        if let Some(ref ff) = format_filter {
            let base = e.format.split(':').next().unwrap_or(&e.format);
            if e.format.to_ascii_lowercase() != *ff && base.to_ascii_lowercase() != *ff {
                return;
            }
        }
        if let Some(ref q) = search_filter {
            let matched = e.path.to_ascii_lowercase().contains(q)
                || e.sheets.iter().any(|s| s.to_ascii_lowercase().contains(q))
                || e.tables.iter().any(|t| t.to_ascii_lowercase().contains(q))
                || e.columns.iter().any(|c| c.to_ascii_lowercase().contains(q))
                || e.keys.iter().any(|k| k.to_ascii_lowercase().contains(q));
            if !matched {
                return;
            }
        }
        exposed.push(json!({
            "path": e.path,
            "source_id": e.source_id,
            "format": e.format,
            "size": e.size,
            "access": access,
            "row_count": e.row_count,
            "sheets": e.sheets,
            "tables": e.tables,
            "has_formulas": e.has_formulas,
        }));
    });

    let total_exposed = exposed.len();
    exposed.truncate(limit);
    let shown = exposed.len();
    Ok((
        json!({
            "count": shown,
            "total_exposed": total_exposed,
            "files": exposed,
        }),
        format!("Listed {shown} exposed file(s)"),
    ))
}

fn tool_inspect(ws: &Workspace, args: &Value) -> Result<(Value, String), ToolExecError> {
    let path = args
        .get("path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ToolExecError::msg("missing required argument: path"))?;

    let info = crate::ops::read::inspect_file(ws, path)?;
    Ok((info, format!("Inspected {path}")))
}

fn tool_query(ws: &Workspace, args: &Value) -> Result<(Value, String), ToolExecError> {
    let lang = args.get("lang").and_then(Value::as_str).unwrap_or("sql");
    let expr = args
        .get("expr")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ToolExecError::msg("missing required argument: expr"))?;
    let selection = SheetSelection::from_params(
        args.get("sheet").and_then(Value::as_str),
        args.get("table").and_then(Value::as_str),
        args.get("range").and_then(Value::as_str),
        None,
    );
    let (result, count) = exec_query(
        ws,
        QueryExecParams {
            lang,
            expr,
            path: args.get("path").and_then(Value::as_str),
            selection,
            want_where: args.get("where").and_then(Value::as_bool).unwrap_or(false),
            limit: args.get("limit").and_then(Value::as_u64).unwrap_or(500) as usize,
        },
    )?;
    let short_expr: String = expr.chars().take(64).collect();
    Ok((
        result,
        format!("{} ({count} rows): {short_expr}", lang.to_ascii_uppercase()),
    ))
}

fn tool_check(ws: &Workspace, args: &Value) -> Result<(Value, String), ToolExecError> {
    let path = args
        .get("path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ToolExecError::msg("missing required argument: path"))?;

    let outcome = schema::check(
        ws,
        SchemaCheckParams {
            path: path.to_string(),
            schema_path: args
                .get("schema_path")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            schema_text: args
                .get("schema_text")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            schema_lang: args
                .get("schema_lang")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            sel: SelectorParams {
                sheet: args.get("sheet").and_then(Value::as_str).map(ToOwned::to_owned),
                table: args.get("table").and_then(Value::as_str).map(ToOwned::to_owned),
                range: None,
                defined_name: None,
            },
            allow_rule_schema_fallback: true,
        },
    )?;

    let err_count = outcome.errors.len();
    let summary = if outcome.valid {
        format!("Schema check passed for {path}")
    } else {
        format!("Schema check failed for {path} ({err_count} error(s))")
    };
    Ok((
        json!({
            "path": path,
            "valid": outcome.valid,
            "error_count": err_count,
            "errors": outcome.errors,
        }),
        summary,
    ))
}

fn tool_diff(ws: &Workspace, args: &Value) -> Result<(Value, String), ToolExecError> {
    let path_a = args
        .get("path_a")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let path_b = args
        .get("path_b")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if let (Some(pa), Some(pb)) = (path_a, path_b) {
        let dec_a = check_read_access(ws, pa)?;
        let dec_b = check_read_access(ws, pb)?;

        let (bytes_a, fmt_a, _) = ws.read_file_with_meta(&dec_a.virtual_path)?;
        let (bytes_b, fmt_b, _) = ws.read_file_with_meta(&dec_b.virtual_path)?;

        let mode_str = args
            .get("mode")
            .and_then(Value::as_str)
            .unwrap_or("value")
            .trim()
            .to_ascii_lowercase();
        let mode_id = match mode_str.as_str() {
            "value" => ffi::STURY_DIFF_VALUE,
            "shape" => ffi::STURY_DIFF_SHAPE,
            "json_patch" | "json-patch" => ffi::STURY_DIFF_JSON_PATCH,
            other => {
                return Err(ToolExecError::msg(format!(
                    "unsupported diff mode: {other} (expected value, shape, or json_patch)"
                )));
            }
        };

        let selection = SheetSelection::from_params(
            args.get("sheet").and_then(Value::as_str),
            args.get("table").and_then(Value::as_str),
            None,
            None,
        );
        let eff_a = crate::ops::effective_ndjson_bytes(&dec_a.virtual_path, fmt_a, &bytes_a);
        let eff_b = crate::ops::effective_ndjson_bytes(&dec_b.virtual_path, fmt_b, &bytes_b);
        let diff = ffi::diff_docs_ex(
            eff_a.as_ref(),
            fmt_a,
            eff_b.as_ref(),
            fmt_b,
            selection,
            mode_id,
        )?;
        return Ok((
            json!({
                "path_a": pa,
                "path_b": pb,
                "mode": mode_str,
                "diff": diff,
            }),
            format!("Diffed {pa} vs {pb} ({mode_str})"),
        ));
    }

    let old_schema = args
        .get("old_schema")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let new_schema = args
        .get("new_schema")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if let (Some(os), Some(ns)) = (old_schema, new_schema) {
        let (old_bytes, old_hint) = resolve_schema_arg(ws, os)?;
        let (new_bytes, _) = resolve_schema_arg(ws, ns)?;
        let lang = parse_schema_lang(args.get("schema_lang").and_then(Value::as_str), old_hint)?;
        let diff = ffi::schema_diff(&old_bytes, &new_bytes, lang)?;
        return Ok((
            json!({
                "mode": "schema",
                "diff": diff,
            }),
            "Compared schema compatibility".to_string(),
        ));
    }

    Err(ToolExecError::msg(
        "provide either (path_a, path_b) or (old_schema, new_schema)",
    ))
}

fn resolve_schema_arg<'a>(
    ws: &Workspace,
    input: &'a str,
) -> Result<(Arc<[u8]>, Option<&'a str>), ToolExecError> {
    if !input.contains('\n')
        && !input.starts_with('{')
        && !input.starts_with('<')
        && let Ok(decision) = ws.evaluate_file_access(input)
    {
        if decision.access == AccessLevel::Excluded {
            return Err(ToolExecError::msg(format!(
                "access denied: schema '{input}' is excluded by exposure rules"
            )));
        }
        if let Ok((bytes, _, _)) = ws.read_file_with_meta(&decision.virtual_path) {
            return Ok((bytes, Some(input)));
        }
    }
    Ok((Arc::from(input.as_bytes().to_vec()), None))
}

fn tool_edit(
    ws: &Workspace,
    args: &Value,
    actor: &str,
    gate: &dyn MutationGate,
) -> Result<(Value, String), ToolExecError> {
    let path = args
        .get("path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ToolExecError::msg("missing required argument: path"))?;

    let overlay_ops = parse_overlay_ops_value(args.get("ops"))?;
    let outcome = crate::ops::mutate::execute(
        ws,
        MutationRequest::Edit(EditMutation {
            path: path.to_string(),
            expected_etag: args.get("etag").and_then(Value::as_str).map(ToOwned::to_owned),
            sel: SelectorParams {
                sheet: args.get("sheet").and_then(Value::as_str).map(ToOwned::to_owned),
                table: args.get("table").and_then(Value::as_str).map(ToOwned::to_owned),
                range: args.get("range").and_then(Value::as_str).map(ToOwned::to_owned),
                defined_name: None,
            },
            ops: overlay_ops,
            jq_expr: args
                .get("jq_expr")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            reflow: true,
            edit_anchors: false,
            overwrite_formulas: args
                .get("overwrite_formulas")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            dry_run: args.get("dry_run").and_then(Value::as_bool).unwrap_or(false),
        }),
        MutationContext {
            actor,
            gate,
            // tools/call already records activity uniformly (for both Ok and Err)
            record_activity: false,
        },
    )?;

    if outcome.dry_run {
        Ok((
            json!({
                "ok": true,
                "dry_run": true,
                "path": outcome.path,
                "etag": outcome.etag,
                "new_etag": outcome.new_etag,
                "diff": outcome.diff,
                "cell_diffs": outcome.cell_diffs,
                "dropped_facts": outcome.dropped_facts,
            }),
            outcome.summary,
        ))
    } else {
        Ok((
            json!({
                "ok": true,
                "dry_run": false,
                "path": outcome.path,
                "new_etag": outcome.new_etag,
                "bytes_written": outcome.bytes_len,
                "diff": outcome.diff,
                "cell_diffs": outcome.cell_diffs,
                "dropped_facts": outcome.dropped_facts,
            }),
            outcome.summary,
        ))
    }
}

// ---- Stdio MCP Transport (`stury-hub mcp [DIR]`)

pub fn handle_stdio_line(
    ws: &Arc<Workspace>,
    line: &str,
    actor: &mut String,
) -> Option<String> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let val: Value = match serde_json::from_str(trimmed) {
        Ok(v) => v,
        Err(e) => {
            let err = rpc_err(Value::Null, -32700, format!("Parse error: {e}"));
            return Some(serde_json::to_string(&err).unwrap_or_default());
        }
    };
    handle_jsonrpc_payload(ws, val, actor).and_then(|resp| serde_json::to_string(&resp).ok())
}

pub fn handle_stdio_bytes(
    ws: &Arc<Workspace>,
    raw_line: &[u8],
    actor: &mut String,
) -> Option<String> {
    if raw_line.iter().all(|b| b.is_ascii_whitespace()) {
        return None;
    }
    match std::str::from_utf8(raw_line) {
        Ok(s) => handle_stdio_line(ws, s, actor),
        Err(e) => {
            let err = rpc_err(Value::Null, -32700, format!("Parse error: invalid UTF-8: {e}"));
            serde_json::to_string(&err).ok()
        }
    }
}

enum BoundedLine {
    Eof,
    Line(Vec<u8>),
    TooLong,
}

fn read_bounded_line<R: BufRead>(reader: &mut R, max_bytes: usize) -> io::Result<BoundedLine> {
    let mut buf = Vec::new();
    let mut exceeded = false;
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            if buf.is_empty() && !exceeded {
                return Ok(BoundedLine::Eof);
            }
            return Ok(if exceeded {
                BoundedLine::TooLong
            } else {
                BoundedLine::Line(buf)
            });
        }
        if let Some(nl_pos) = available.iter().position(|&b| b == b'\n') {
            let chunk = &available[..nl_pos];
            if !exceeded {
                if buf.len() + chunk.len() > max_bytes {
                    exceeded = true;
                } else {
                    buf.extend_from_slice(chunk);
                }
            }
            reader.consume(nl_pos + 1);
            return Ok(if exceeded {
                BoundedLine::TooLong
            } else {
                BoundedLine::Line(buf)
            });
        } else {
            let len = available.len();
            if !exceeded {
                if buf.len() + len > max_bytes {
                    exceeded = true;
                } else {
                    buf.extend_from_slice(available);
                }
            }
            reader.consume(len);
        }
    }
}

pub fn run_stdio_server(ws: Arc<Workspace>) -> io::Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = stdin.lock();
    let mut out = stdout.lock();
    let mut actor = "mcp-stdio".to_string();

    loop {
        match read_bounded_line(&mut reader, MAX_STDIO_LINE_BYTES)? {
            BoundedLine::Eof => break,
            BoundedLine::TooLong => {
                let err = rpc_err(
                    Value::Null,
                    -32700,
                    format!("Parse error: line exceeds {MAX_STDIO_LINE_BYTES} byte limit"),
                );
                if let Ok(s) = serde_json::to_string(&err) {
                    writeln!(out, "{s}")?;
                    out.flush()?;
                }
            }
            BoundedLine::Line(bytes) => {
                if let Some(resp_line) = handle_stdio_bytes(&ws, &bytes, &mut actor) {
                    writeln!(out, "{resp_line}")?;
                    out.flush()?;
                }
            }
        }
    }
    Ok(())
}
