use std::sync::atomic::Ordering;

use axum::Json;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};

use crate::mcp;

use super::{ApiError, AppState};

pub(super) async fn mcp_http(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let parsed: Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => {
            return (
                StatusCode::OK,
                Json(json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": {
                        "code": -32700,
                        "message": format!("Parse error: {e}"),
                    }
                })),
            )
                .into_response();
        }
    };

    let incoming_session_id = headers
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let header_actor = headers
        .get("mcp-client")
        .or_else(|| headers.get("x-mcp-client"))
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let mut actor = if let Some(h) = header_actor {
        h
    } else if let Some(ref sid) = incoming_session_id {
        state
            .mcp_sessions
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .rev()
            .find(|(k, _)| k == sid)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| "mcp".to_string())
    } else {
        "mcp".to_string()
    };

    let is_initialize = parsed
        .as_object()
        .is_some_and(|o| o.get("method").and_then(Value::as_str) == Some("initialize"));

    let ws = state.workspace.clone();
    let gate = state.mutation_gate.clone();
    let res = tokio::task::spawn_blocking(move || {
        let reply = mcp::handle_jsonrpc_payload_with_gate(&ws, parsed, &mut actor, gate.as_ref());
        (reply, actor)
    })
    .await;

    let Ok((reply_opt, updated_actor)) = res else {
        return ApiError::internal("MCP worker task failed").into_response();
    };

    let mut assigned_session: Option<String> = None;
    let init_succeeded = is_initialize
        && reply_opt
            .as_ref()
            .is_some_and(|r| r.get("result").is_some() && r.get("error").is_none());
    if init_succeeded {
        let seq = state.mcp_session_seq.fetch_add(1, Ordering::Relaxed);
        let sid = format!("stury-mcp-{}-{seq}", std::process::id());
        {
            let mut ring = state
                .mcp_sessions
                .write()
                .unwrap_or_else(|e| e.into_inner());
            while ring.len() >= 256 {
                ring.pop_front();
            }
            ring.push_back((sid.clone(), updated_actor));
        }
        assigned_session = Some(sid);
    }

    match reply_opt {
        None => StatusCode::ACCEPTED.into_response(),
        Some(payload) => {
            let mut resp = (StatusCode::OK, Json(payload)).into_response();
            if let Some(sid) = assigned_session
                && let Ok(hv) = HeaderValue::from_str(&sid)
            {
                resp.headers_mut().insert("mcp-session-id", hv);
            }
            resp
        }
    }
}

pub(super) async fn mcp_http_delete(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Some(sid) = headers
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let mut ring = state
            .mcp_sessions
            .write()
            .unwrap_or_else(|e| e.into_inner());
        ring.retain(|(k, _)| k != sid);
    }
    StatusCode::NO_CONTENT.into_response()
}
