use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use serde_json::{Value, json};

use crate::ffi::{self, SheetSelection};
use crate::workspace::{Workspace, WorkspaceError};

use super::{OpError, check_read_access};

pub struct QueryExecParams<'a> {
    pub lang: &'a str,
    pub expr: &'a str,
    pub path: Option<&'a str>,
    pub selection: SheetSelection<'a>,
    pub want_where: bool,
    pub limit: usize,
}

/// Executes a query (SQL, jq, JSONPath, XPath, or CSS) shared across BOTH HTTP `/api/v1/query`
/// and MCP `stury_query`, uniformly enforcing exposure rules (`Excluded` -> 403 / access denied)
/// on both the primary file and every resolved cross-file reference.
pub fn exec_query(ws: &Workspace, params: QueryExecParams<'_>) -> Result<(Value, usize), OpError> {
    let t0 = Instant::now();
    let lang = params.lang.trim().to_ascii_lowercase();
    let expr = params.expr.trim();
    if expr.is_empty() {
        return Err(OpError::BadRequest(
            "query expression cannot be empty".to_string(),
        ));
    }
    let limit = params.limit.clamp(1, 10_000);
    let eval_flags = if params.want_where {
        ffi::STURY_EVAL_WHERE
    } else {
        0
    };

    let primary: Option<(Arc<[u8]>, u32, String)> =
        match params.path.map(str::trim).filter(|s| !s.is_empty()) {
            Some(p) => {
                let decision = check_read_access(ws, p)?;
                let (mut bytes, fmt, etag) = ws.read_file_with_meta(&decision.virtual_path)?;
                if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&decision.virtual_path) {
                    bytes = Arc::from(ffi::ndjson_as_json_array(&bytes));
                }
                Some((bytes, fmt, etag))
            }
            None => None,
        };

    enum RefDenial {
        AccessDenied(String),
        ForbiddenPath(String),
    }

    let denied_ref: Mutex<Option<RefDenial>> = Mutex::new(None);
    let resolver = |name: &str| match ws.read_file_canonical_checked(name) {
        Ok(res) => Some(res),
        Err(WorkspaceError::AccessDenied(msg)) => {
            let mut slot = denied_ref.lock().unwrap_or_else(|e| e.into_inner());
            if slot.is_none() {
                *slot = Some(RefDenial::AccessDenied(msg));
            }
            None
        }
        Err(WorkspaceError::ForbiddenPath(p)) => {
            let mut slot = denied_ref.lock().unwrap_or_else(|e| e.into_inner());
            if slot.is_none() {
                *slot = Some(RefDenial::ForbiddenPath(p));
            }
            None
        }
        Err(_) => None,
    };

    let eval_result = match lang.as_str() {
        "sql" => {
            let (bytes_opt, fmt) = match &primary {
                Some((b, f, _)) => (Some(b.as_ref()), *f),
                None => (None, ffi::STURY_FORMAT_UNKNOWN),
            };
            ffi::eval_sql(
                expr,
                bytes_opt,
                fmt,
                params.selection,
                limit,
                eval_flags,
                &resolver,
            )
        }
        "jq" => {
            let (bytes, fmt) = match &primary {
                Some((b, f, _)) => (b.as_ref(), *f),
                None => (b"{}".as_slice(), ffi::STURY_FORMAT_JSON),
            };
            ffi::eval_jq(
                expr,
                bytes,
                fmt,
                params.selection,
                limit,
                eval_flags,
                &resolver,
            )
        }
        "css" => {
            let (bytes, fmt) = primary
                .as_ref()
                .map(|(b, f, _)| (b.as_ref(), *f))
                .ok_or_else(|| {
                    OpError::BadRequest("css queries require a target file path".to_string())
                })?;
            let wrapped = format!(
                "~css({})",
                serde_json::to_string(expr).unwrap_or_else(|_| "\"*\"".to_string())
            );
            ffi::eval_jq(
                &wrapped,
                bytes,
                fmt,
                params.selection,
                limit,
                eval_flags,
                &resolver,
            )
        }
        "jsonpath" => {
            let (bytes, fmt) = primary
                .as_ref()
                .map(|(b, f, _)| (b.as_ref(), *f))
                .ok_or_else(|| {
                    OpError::BadRequest("jsonpath queries require a target file path".to_string())
                })?;
            ffi::eval_jsonpath(expr, bytes, fmt, limit)
        }
        "xpath" => {
            let (bytes, fmt) = primary
                .as_ref()
                .map(|(b, f, _)| (b.as_ref(), *f))
                .ok_or_else(|| {
                    OpError::BadRequest("xpath queries require a target file path".to_string())
                })?;
            ffi::eval_xpath(expr, bytes, fmt, limit)
        }
        other => {
            return Err(OpError::BadRequest(format!(
                "unsupported query language: {other} (expected sql, jq, jsonpath, xpath, or css)"
            )));
        }
    };

    let output = match eval_result {
        Ok(out) => out,
        Err(e) => {
            if let Some(denial) = denied_ref.lock().unwrap_or_else(|e| e.into_inner()).take() {
                return Err(OpError::Workspace(match denial {
                    RefDenial::AccessDenied(msg) => {
                        WorkspaceError::AccessDenied(format!("access denied in query: {msg}"))
                    }
                    RefDenial::ForbiddenPath(p) => WorkspaceError::ForbiddenPath(p),
                }));
            }
            return Err(OpError::Stury(e));
        }
    };

    let elapsed_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 100.0).round() / 100.0;
    let columns = extract_row_columns(&output.rows);
    let count = output.rows.len();
    Ok((
        json!({
            "lang": lang,
            "count": count,
            "truncated": output.truncated,
            "elapsed_ms": elapsed_ms,
            "columns": columns,
            "rows": output.rows,
        }),
        count,
    ))
}

fn extract_row_columns(rows: &[Value]) -> Vec<String> {
    let mut cols = Vec::new();
    let mut seen: HashSet<&str> = HashSet::new();
    for row in rows.iter().take(64) {
        if let Some(obj) = row.as_object() {
            for k in obj.keys() {
                if seen.insert(k.as_str()) {
                    cols.push(k.clone());
                }
            }
        }
    }
    cols
}
