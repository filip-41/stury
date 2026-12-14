use axum::Json;
use axum::body::Bytes;
use axum::extract::{Path as AxumPath, Query, State};
use base64::Engine as _;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::ops::SelectorParams;
use crate::ops::mutate::{
    EditMutation, MutationContext, MutationRequest, SaveMutation, parse_overlay_ops_value,
};
use crate::ops::read::{self, DataReadParams};
use crate::workspace::WorkspaceError;

use super::{ApiError, AppState, blocking};

pub(super) async fn list_files(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let files = blocking(move || Ok(ws.list_files()?)).await?;
    Ok(Json(json!({ "files": files })))
}

#[derive(Debug, Deserialize)]
pub(super) struct DataQueryParams {
    #[serde(flatten)]
    sel: SelectorParams,
    offset: Option<u64>,
    limit: Option<u64>,
    raw: Option<bool>,
}

pub(super) async fn dispatch_file_get(
    State(state): State<AppState>,
    AxumPath(rest): AxumPath<String>,
    Query(params): Query<DataQueryParams>,
) -> Result<Json<Value>, ApiError> {
    if let Some(path) = rest.strip_suffix("/inspect") {
        return handle_inspect(state, path.to_string()).await;
    }
    if let Some(path) = rest.strip_suffix("/data") {
        return handle_data(state, path.to_string(), params).await;
    }
    if let Some(path) = rest.strip_suffix("/raw") {
        return handle_raw(state, path.to_string()).await;
    }
    Err(ApiError::not_found(format!("unknown file route: {rest}")))
}

#[derive(Debug, Deserialize)]
struct EditRequest {
    etag: Option<String>,
    #[serde(flatten)]
    sel: SelectorParams,
    ops: Option<Value>,
    jq_expr: Option<String>,
    reflow: Option<bool>,
    edit_anchors: Option<bool>,
    overwrite_formulas: Option<bool>,
}

pub(super) async fn dispatch_file_post(
    State(state): State<AppState>,
    AxumPath(rest): AxumPath<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let (path, commit, require_etag) = if let Some(p) = rest.strip_suffix("/edit/preview") {
        (p, false, true)
    } else if let Some(p) = rest.strip_suffix("/edit/commit") {
        (p, true, true)
    } else if let Some(p) = rest.strip_suffix("/edit") {
        (p, true, false)
    } else {
        return Err(ApiError::not_found(format!("unknown file route: {rest}")));
    };
    let req: EditRequest = serde_json::from_slice(&body)
        .map_err(|e| ApiError::bad_request(format!("invalid edit JSON body: {e}")))?;
    if require_etag && req.etag.as_deref().map(str::trim).is_none_or(str::is_empty) {
        return Err(ApiError::bad_request(
            "invalid edit JSON body: missing or empty field `etag`",
        ));
    }
    handle_edit(state, path.to_string(), req, commit).await
}

async fn handle_raw(state: AppState, path: String) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || Ok(read::read_raw(&ws, &path)?)).await?;
    Ok(Json(res))
}

async fn handle_inspect(state: AppState, path: String) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || Ok(read::inspect_file(&ws, &path)?)).await?;
    Ok(Json(res))
}

async fn handle_data(
    state: AppState,
    path: String,
    params: DataQueryParams,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        Ok(read::read_data(
            &ws,
            &path,
            DataReadParams {
                sel: params.sel,
                offset: params.offset,
                limit: params.limit,
                raw: params.raw,
            },
        )?)
    })
    .await?;
    Ok(Json(res))
}

#[derive(Debug, Deserialize)]
pub(super) struct SaveFileRequest {
    path: String,
    content: String,
    is_base64: Option<bool>,
    overwrite: Option<bool>,
}

pub(super) async fn save_file(
    State(state): State<AppState>,
    Json(req): Json<SaveFileRequest>,
) -> Result<Json<Value>, ApiError> {
    if state.workspace.is_read_only() {
        return Err(WorkspaceError::ReadOnly.into());
    }
    let ws = state.workspace.clone();
    let gate = state.mutation_gate.clone();
    let res = blocking(move || {
        // Perform potentially heavy base64 decoding on the blocking pool (never on async workers).
        let bytes = if req.is_base64.unwrap_or(false) {
            base64::engine::general_purpose::STANDARD
                .decode(req.content.trim())
                .map_err(|e| ApiError::bad_request(format!("invalid base64 content: {e}")))?
        } else {
            req.content.into_bytes()
        };
        let outcome = crate::ops::mutate::execute(
            &ws,
            MutationRequest::Save(SaveMutation {
                path: req.path,
                bytes,
                overwrite: req.overwrite.unwrap_or(false),
            }),
            MutationContext {
                actor: "studio",
                gate: gate.as_ref(),
                record_activity: true,
            },
        )?;
        Ok(json!({
            "path": outcome.path,
            "byte_len": outcome.bytes_len,
            "created": outcome.created,
            "format": outcome.format,
        }))
    })
    .await?;
    Ok(Json(res))
}

async fn handle_edit(
    state: AppState,
    path: String,
    req: EditRequest,
    commit: bool,
) -> Result<Json<Value>, ApiError> {
    if commit && state.workspace.is_read_only() {
        return Err(WorkspaceError::ReadOnly.into());
    }
    let ws = state.workspace.clone();
    let gate = state.mutation_gate.clone();
    let res = blocking(move || {
        let overlay_ops = parse_overlay_ops_value(req.ops.as_ref())?;
        let outcome = crate::ops::mutate::execute(
            &ws,
            MutationRequest::Edit(EditMutation {
                path,
                expected_etag: req.etag,
                sel: req.sel,
                ops: overlay_ops,
                jq_expr: req.jq_expr,
                reflow: req.reflow.unwrap_or(true),
                edit_anchors: req.edit_anchors.unwrap_or(false),
                overwrite_formulas: req.overwrite_formulas.unwrap_or(false),
                dry_run: !commit,
            }),
            MutationContext {
                actor: "studio",
                gate: gate.as_ref(),
                record_activity: true,
            },
        )?;

        if commit {
            Ok(json!({
                "ok": true,
                "path": outcome.path,
                "etag": outcome.new_etag,
                "bytes_written": outcome.bytes_len,
                "dropped_facts": outcome.dropped_facts,
                "diff": outcome.diff,
                "cell_diffs": outcome.cell_diffs,
            }))
        } else {
            Ok(json!({
                "path": outcome.path,
                "etag": outcome.etag,
                "new_etag": outcome.new_etag,
                "diff": outcome.diff,
                "cell_diffs": outcome.cell_diffs,
                "dropped_facts": outcome.dropped_facts,
                "preview_bytes_len": outcome.bytes_len,
            }))
        }
    })
    .await?;
    Ok(Json(res))
}
