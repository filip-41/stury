use base64::Engine as _;
use serde_json::{Value, json};

use crate::ffi::{self, SheetSelection};
use crate::workspace::Workspace;

use super::{
    OpError, SelectorParams, WriteOptsParams, check_read_access, effective_ndjson_bytes,
    parse_convert_target,
};

pub const MAX_RAW_TEXT_BYTES: usize = 1024 * 1024; // 1 MiB
pub const MAX_RAW_ENDPOINT_BYTES: usize = 512 * 1024; // 512 KiB
pub const MAX_PARSED_BYTES: usize = 2 * 1024 * 1024; // 2 MiB
pub const MAX_CONVERT_OUTPUT_BYTES: usize = 16 * 1024 * 1024; // 16 MiB
pub const MAX_MCP_RESOURCE_BYTES: usize = 4 * 1024 * 1024; // 4 MiB

/// Safely caps UTF-8 (or arbitrary) bytes to at most `max_bytes`, avoiding splitting valid
/// multi-byte UTF-8 characters AND avoiding scanning to 0 on invalid continuation byte runs.
pub fn cap_utf8_text(bytes: &[u8]) -> (String, bool) {
    cap_utf8_text_at(bytes, MAX_RAW_TEXT_BYTES)
}

pub fn cap_utf8_text_at(bytes: &[u8], max_bytes: usize) -> (String, bool) {
    if bytes.len() <= max_bytes {
        return (String::from_utf8_lossy(bytes).into_owned(), false);
    }
    let mut end = max_bytes;
    let min_end = max_bytes.saturating_sub(3);
    while end > min_end && (bytes[end] & 0xC0) == 0x80 {
        end -= 1;
    }
    if (bytes[end] & 0xC0) == 0x80 {
        end = max_bytes;
    }
    (String::from_utf8_lossy(&bytes[..end]).into_owned(), true)
}

pub fn inspect_file(ws: &Workspace, path: &str) -> Result<Value, OpError> {
    let decision = check_read_access(ws, path)?;
    Ok(ws.inspect_file_cached(&decision.virtual_path)?)
}

pub fn read_raw(ws: &Workspace, path: &str) -> Result<Value, OpError> {
    let decision = check_read_access(ws, path)?;
    let (bytes, fmt, _etag) = ws.read_file_with_meta(&decision.virtual_path)?;
    let fmt_str = if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&decision.virtual_path) {
        "ndjson"
    } else {
        ffi::format_name(fmt)
    };
    let lower = decision.virtual_path.to_ascii_lowercase();
    let binary_ext =
        lower.ends_with(".xlsm") || lower.ends_with(".zst") || lower.ends_with(".zstd");
    let utf8_res = if ffi::is_binary_format(fmt) || binary_ext || bytes.contains(&0) {
        Err(())
    } else {
        std::str::from_utf8(&bytes).map_err(|_| ())
    };
    match utf8_res {
        Ok(text) => {
            let line_count = if bytes.is_empty() {
                0
            } else {
                bytes.iter().filter(|&&b| b == b'\n').count()
                    + usize::from(!bytes.ends_with(b"\n"))
            };
            let (content, truncated) = if text.len() <= MAX_RAW_ENDPOINT_BYTES {
                (text.to_string(), false)
            } else {
                let mut end = MAX_RAW_ENDPOINT_BYTES;
                while end > 0 && !text.is_char_boundary(end) {
                    end -= 1;
                }
                (text[..end].to_string(), true)
            };
            Ok(json!({
                "path": path,
                "format": fmt_str,
                "size": bytes.len(),
                "is_binary": false,
                "content": content,
                "truncated": truncated,
                "line_count": line_count,
                "encoding": "utf-8",
            }))
        }
        Err(()) => Ok(json!({
            "path": path,
            "format": fmt_str,
            "size": bytes.len(),
            "is_binary": true,
            "content": Value::Null,
            "truncated": false,
            "line_count": Value::Null,
            "encoding": "binary",
        })),
    }
}

pub struct DataReadParams {
    pub sel: SelectorParams,
    pub offset: Option<u64>,
    pub limit: Option<u64>,
    pub raw: Option<bool>,
}

pub fn read_data(ws: &Workspace, path: &str, params: DataReadParams) -> Result<Value, OpError> {
    let decision = check_read_access(ws, path)?;
    let (bytes, fmt, etag) = ws.read_file_with_meta(&decision.virtual_path)?;
    let offset = params.offset.unwrap_or(0);
    let limit = params.limit.unwrap_or(100).clamp(1, 2000);
    let raw_only = params.raw.unwrap_or(false);
    let is_ndjson = fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&decision.virtual_path);
    let fmt_str = if is_ndjson {
        "ndjson"
    } else {
        ffi::format_name(fmt)
    };
    let selection = params.sel.selection();

    if is_ndjson && !raw_only {
        let ndjson_arr = ffi::ndjson_as_json_array(&bytes);
        let page = ffi::page_json(
            &ndjson_arr,
            ffi::STURY_FORMAT_JSON,
            SheetSelection::default(),
            false,
            offset,
            limit,
            false,
        )?;
        return Ok(json!({
            "kind": "table",
            "path": path,
            "format": "ndjson",
            "etag": etag,
            "size": bytes.len(),
            "page": page,
        }));
    }

    if ffi::is_tabular_format(fmt) && !raw_only {
        let infer = ffi::is_dsv_format(fmt);
        let include_facts = fmt == ffi::STURY_FORMAT_XLSX || fmt == ffi::STURY_FORMAT_ODS;
        let page = ffi::page_json(
            &bytes,
            fmt,
            selection,
            infer,
            offset,
            limit,
            include_facts,
        )?;
        return Ok(json!({
            "kind": "table",
            "path": path,
            "format": fmt_str,
            "etag": etag,
            "size": bytes.len(),
            "sheet": params.sel.sheet,
            "table": params.sel.table,
            "range": params.sel.range,
            "defined_name": params.sel.defined_name,
            "page": page,
        }));
    }

    if matches!(
        fmt,
        ffi::STURY_FORMAT_CBOR
            | ffi::STURY_FORMAT_CBOR_PREFERRED
            | ffi::STURY_FORMAT_CBOR_DETERMINISTIC
            | ffi::STURY_FORMAT_CBOR_LENGTH_FIRST
            | ffi::STURY_FORMAT_MSGPACK
            | ffi::STURY_FORMAT_MSGPACK_COMPACT
    ) {
        // Single-parse projection: build ONE stury_doc_t and emit both YAML and JSON.
        let include_parsed = bytes.len() <= MAX_PARSED_BYTES;
        let (yaml_bytes, parsed) = ffi::project_binary_yaml_and_json(&bytes, fmt, include_parsed)?;
        let (raw_text, truncated) = cap_utf8_text(&yaml_bytes);
        return Ok(json!({
            "kind": "binary_projected",
            "path": path,
            "format": fmt_str,
            "etag": etag,
            "size": bytes.len(),
            "projected_format": "yaml",
            "raw_text": raw_text,
            "truncated": truncated,
            "parsed": parsed,
        }));
    }

    let (raw_text, truncated) = cap_utf8_text(&bytes);
    let parsed = if !raw_only && fmt != ffi::STURY_FORMAT_PLAIN && bytes.len() <= MAX_PARSED_BYTES {
        if fmt == ffi::STURY_FORMAT_JSON && !is_ndjson {
            serde_json::from_slice::<Value>(&bytes).ok().or_else(|| {
                let compact_json = ffi::WriteOptions {
                    compact: true,
                    ..Default::default()
                };
                ffi::convert_bytes_ex(
                    &bytes,
                    fmt,
                    ffi::STURY_FORMAT_JSON,
                    selection,
                    false,
                    &compact_json,
                )
                .ok()
                .and_then(|(jb, _)| serde_json::from_slice::<Value>(&jb).ok())
            })
        } else {
            let compact_json = ffi::WriteOptions {
                compact: true,
                ..Default::default()
            };
            ffi::convert_bytes_ex(
                &bytes,
                fmt,
                ffi::STURY_FORMAT_JSON,
                selection,
                false,
                &compact_json,
            )
            .ok()
            .and_then(|(jb, _)| serde_json::from_slice::<Value>(&jb).ok())
        }
    } else {
        None
    };

    Ok(json!({
        "kind": "document",
        "path": path,
        "format": fmt_str,
        "etag": etag,
        "size": bytes.len(),
        "raw_text": raw_text,
        "truncated": truncated,
        "parsed": parsed,
    }))
}

pub fn format_convert_output(
    to_fmt: u32,
    to_label: String,
    out_bytes: Vec<u8>,
    dropped_facts: Vec<String>,
) -> Result<Value, OpError> {
    if out_bytes.len() > MAX_CONVERT_OUTPUT_BYTES {
        return Err(OpError::PayloadTooLarge(format!(
            "converted output ({} bytes) exceeds 16 MiB response limit",
            out_bytes.len()
        )));
    }
    if ffi::is_binary_format(to_fmt) {
        // Base64 expands by 4/3 — enforce the 16 MiB cap on the JSON payload too.
        let encoded_len = out_bytes.len().div_ceil(3).saturating_mul(4);
        if encoded_len > MAX_CONVERT_OUTPUT_BYTES {
            return Err(OpError::PayloadTooLarge(format!(
                "base64-encoded binary output ({encoded_len} bytes) exceeds 16 MiB response limit"
            )));
        }
        let b64 = base64::engine::general_purpose::STANDARD.encode(&out_bytes);
        Ok(json!({
            "to": to_label,
            "is_binary": true,
            "byte_len": out_bytes.len(),
            "base64": b64,
            "content": Value::Null,
            "dropped_facts": dropped_facts,
        }))
    } else {
        Ok(json!({
            "to": to_label,
            "is_binary": false,
            "byte_len": out_bytes.len(),
            "content": String::from_utf8_lossy(&out_bytes).into_owned(),
            "dropped_facts": dropped_facts,
        }))
    }
}

pub struct ConvertParams {
    pub path: String,
    pub sel: SelectorParams,
    pub to: String,
    pub opts: WriteOptsParams,
    pub infer: Option<bool>,
}

pub fn convert_file(ws: &Workspace, req: ConvertParams) -> Result<Value, OpError> {
    let decision = check_read_access(ws, &req.path)?;
    let (to_fmt, framing, to_label) = parse_convert_target(&req.to)?;
    let write_opts = req.opts.to_ffi_write_opts(framing)?;

    let (bytes, from_fmt, _) = ws.read_file_with_meta(&decision.virtual_path)?;
    let effective = effective_ndjson_bytes(&decision.virtual_path, from_fmt, &bytes);
    let infer = req.infer.unwrap_or_else(|| ffi::is_dsv_format(from_fmt));
    let (out_bytes, dropped_facts) = ffi::convert_bytes_ex(
        effective.as_ref(),
        from_fmt,
        to_fmt,
        req.sel.selection(),
        infer,
        &write_opts,
    )?;
    format_convert_output(to_fmt, to_label, out_bytes, dropped_facts)
}

pub struct FormatParams {
    pub value: Value,
    pub to: String,
    pub opts: WriteOptsParams,
}

pub fn format_value(req: FormatParams) -> Result<Value, OpError> {
    let (to_fmt, framing, to_label) = parse_convert_target(&req.to)?;
    let write_opts = req.opts.to_ffi_write_opts(framing)?;
    let json_bytes = serde_json::to_vec(&req.value)
        .map_err(|e| OpError::BadRequest(format!("failed to encode value as JSON: {e}")))?;
    let (out_bytes, dropped_facts) = ffi::convert_bytes_ex(
        &json_bytes,
        ffi::STURY_FORMAT_JSON,
        to_fmt,
        SheetSelection::default(),
        false,
        &write_opts,
    )?;
    format_convert_output(to_fmt, to_label, out_bytes, dropped_facts)
}

pub fn format_mime(fmt: &str) -> &'static str {
    let base = fmt.split(':').next().unwrap_or(fmt);
    match base {
        "json" | "jsonc" | "json5" => "application/json",
        "ndjson" => "application/x-ndjson",
        "yaml" => "application/yaml",
        "toml" => "application/toml",
        "xml" => "application/xml",
        "html" => "text/html",
        "csv" => "text/csv",
        "tsv" => "text/tab-separated-values",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ods" => "application/vnd.oasis.opendocument.spreadsheet",
        "parquet" => "application/vnd.apache.parquet",
        "cbor" => "application/cbor",
        _ => "text/plain",
    }
}

pub fn read_mcp_resource(ws: &Workspace, uri: &str, path: &str) -> Result<Vec<Value>, String> {
    let decision = check_read_access(ws, path).map_err(|e| match e {
        OpError::Workspace(w) => w.to_string(),
        OpError::BadRequest(m) | OpError::PayloadTooLarge(m) => m,
        OpError::Stury(s) => s.message,
        OpError::SchemaGateFailed { schema_path, .. } => {
            format!("schema gate failed: {schema_path}")
        }
        OpError::MutationRejected { reason, .. } => reason,
    })?;
    let (bytes, fmt, _) = ws
        .read_file_with_meta(&decision.virtual_path)
        .map_err(|e| e.to_string())?;
    if bytes.len() > MAX_MCP_RESOURCE_BYTES {
        return Err(format!(
            "resource '{path}' ({} bytes) exceeds 4 MiB MCP resources/read limit; use stury_inspect or stury_query with LIMIT instead",
            bytes.len()
        ));
    }
    let fmt_str = if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&decision.virtual_path) {
        "ndjson"
    } else {
        ffi::format_name(fmt)
    };
    let mime = format_mime(fmt_str);
    if ffi::is_binary_format(fmt) {
        let encoded_len = bytes.len().div_ceil(3).saturating_mul(4);
        if encoded_len > MAX_MCP_RESOURCE_BYTES {
            return Err(format!(
                "base64-encoded binary resource '{path}' ({encoded_len} bytes) exceeds 4 MiB MCP resources/read limit; use stury_inspect or stury_query instead"
            ));
        }
        let blob = base64::engine::general_purpose::STANDARD.encode(bytes.as_ref());
        Ok(vec![json!({
            "uri": uri,
            "mimeType": mime,
            "blob": blob,
        })])
    } else {
        Ok(vec![json!({
            "uri": uri,
            "mimeType": mime,
            "text": String::from_utf8_lossy(&bytes),
        })])
    }
}
