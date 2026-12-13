use axum::Json;
use axum::body::Bytes;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use serde::{Deserialize, Deserializer};
use serde_json::{Value, json};

use crate::config::{ALL_MCP_TOOLS, AccessLevel, HubConfig, SourceKind};
use crate::workspace::{Workspace, WorkspaceError};

use super::{ApiError, AppState, blocking};

// ---- /api/v1/sources

pub(super) async fn list_sources(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let sources = blocking(move || Ok(ws.list_sources_info())).await?;
    Ok(Json(json!({ "sources": sources })))
}

#[derive(Debug, Deserialize)]
pub(super) struct CreateSourceRequest {
    path: String,
    name: Option<String>,
    id: Option<String>,
    kind: Option<SourceKind>,
    schema: Option<String>,
}

pub(super) async fn create_source(
    State(state): State<AppState>,
    Json(req): Json<CreateSourceRequest>,
) -> Result<(StatusCode, Json<Value>), ApiError> {
    let kind = req.kind.unwrap_or(SourceKind::Local);
    if kind != SourceKind::Local {
        return Err(ApiError {
            status: StatusCode::NOT_IMPLEMENTED,
            code: "connector_coming_soon",
            message: "Git and S3 connectors are coming soon — local folders are supported now"
                .to_string(),
            extra: None,
        });
    }
    let ws = state.workspace.clone();
    let (created, all) = blocking(move || {
        let created = ws.add_local_source(&req.path, req.name, req.id, req.schema)?;
        let all = ws.list_sources_info();
        Ok((created, all))
    })
    .await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({ "source": created, "sources": all })),
    ))
}

#[derive(Debug, Default, Deserialize)]
pub(super) struct UpdateSourceRequest {
    status: Option<String>,
    paused: Option<bool>,
}

pub(super) async fn update_source(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<UpdateSourceRequest>,
) -> Result<Json<Value>, ApiError> {
    let target_paused = if let Some(ref st) = req.status {
        match st.trim().to_ascii_lowercase().as_str() {
            "active" => Some(false),
            "paused" => Some(true),
            other => {
                return Err(ApiError::bad_request(format!(
                    "invalid source status '{other}': expected 'active' or 'paused'"
                )));
            }
        }
    } else {
        req.paused
    };
    let ws = state.workspace.clone();
    let source = blocking(move || {
        if let Some(p) = target_paused {
            Ok(ws.set_source_paused(&id, Some(p))?)
        } else {
            if ws.is_read_only() {
                return Err(WorkspaceError::ReadOnly.into());
            }
            ws.get_source_info(&id)
                .ok_or_else(|| WorkspaceError::NotFound(format!("source '{id}' not found")).into())
        }
    })
    .await?;
    Ok(Json(json!({ "source": source })))
}

pub(super) async fn delete_source(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let all = blocking(move || {
        ws.remove_source(&id)?;
        Ok(ws.list_sources_info())
    })
    .await?;
    Ok(Json(json!({ "ok": true, "sources": all })))
}

pub(super) async fn sync_all_sources(
    State(state): State<AppState>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let sources = blocking(move || Ok(ws.sync_all_sources()?)).await?;
    Ok(Json(json!({ "ok": true, "sources": sources })))
}

pub(super) async fn sync_one_source(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let source = blocking(move || Ok(ws.sync_source(&id)?)).await?;
    Ok(Json(json!({ "ok": true, "source": source })))
}

#[derive(Debug, Default, Deserialize)]
struct PauseSourceRequest {
    paused: Option<bool>,
}

pub(super) async fn pause_source(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let req: PauseSourceRequest = if body.is_empty() {
        PauseSourceRequest::default()
    } else {
        serde_json::from_slice(&body)
            .map_err(|e| ApiError::bad_request(format!("invalid pause body: {e}")))?
    };
    let ws = state.workspace.clone();
    let source = blocking(move || Ok(ws.set_source_paused(&id, req.paused)?)).await?;
    Ok(Json(json!({ "ok": true, "source": source })))
}

// ---- /api/v1/rules

pub(super) async fn list_rules(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let rules = blocking(move || Ok(ws.list_rules())).await?;
    Ok(Json(json!({ "rules": rules })))
}

#[derive(Debug, Deserialize)]
pub(super) struct CreateRuleRequest {
    pattern: String,
    source: Option<String>,
    source_id: Option<String>,
    access: AccessLevel,
    schema: Option<String>,
}

pub(super) async fn create_rule(
    State(state): State<AppState>,
    Json(req): Json<CreateRuleRequest>,
) -> Result<(StatusCode, Json<Value>), ApiError> {
    let ws = state.workspace.clone();
    let effective_source = req.source_id.or(req.source);
    let (rule, all) = blocking(move || {
        let rule = ws.add_rule(req.pattern, effective_source, req.access, req.schema)?;
        let all = ws.list_rules();
        Ok((rule, all))
    })
    .await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({ "rule": rule, "rules": all })),
    ))
}

fn deserialize_double_option<'de, D>(deserializer: D) -> Result<Option<Option<String>>, D::Error>
where
    D: Deserializer<'de>,
{
    Option::<String>::deserialize(deserializer).map(Some)
}

#[derive(Debug, Deserialize)]
pub(super) struct UpdateRuleRequest {
    pattern: Option<String>,
    source: Option<String>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    source_id: Option<Option<String>>,
    access: Option<AccessLevel>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    schema: Option<Option<String>>,
}

pub(super) async fn update_rule(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<UpdateRuleRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let effective_source = match req.source_id {
        Some(opt) => Some(opt),
        None => req.source.map(Some),
    };
    let (rule, all) = blocking(move || {
        let rule = ws.update_rule(&id, req.pattern, effective_source, req.access, req.schema)?;
        let all = ws.list_rules();
        Ok((rule, all))
    })
    .await?;
    Ok(Json(json!({ "rule": rule, "rules": all })))
}

pub(super) async fn delete_rule(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let all = blocking(move || {
        ws.delete_rule(&id)?;
        Ok(ws.list_rules())
    })
    .await?;
    Ok(Json(json!({ "ok": true, "rules": all })))
}

// ---- /api/v1/queries (Saved Queries)

pub(super) async fn list_saved_queries(
    State(state): State<AppState>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let queries = blocking(move || Ok(ws.list_saved_queries())).await?;
    Ok(Json(json!({ "queries": queries })))
}

#[derive(Debug, Deserialize)]
pub(super) struct CreateSavedQueryRequest {
    name: String,
    lang: String,
    expr: String,
    file: Option<String>,
    description: Option<String>,
}

pub(super) async fn create_saved_query(
    State(state): State<AppState>,
    Json(req): Json<CreateSavedQueryRequest>,
) -> Result<(StatusCode, Json<Value>), ApiError> {
    let ws = state.workspace.clone();
    let query = blocking(move || {
        Ok(ws.create_saved_query(req.name, req.lang, req.expr, req.file, req.description)?)
    })
    .await?;
    Ok((StatusCode::CREATED, Json(json!({ "query": query }))))
}

#[derive(Debug, Deserialize)]
pub(super) struct UpdateSavedQueryRequest {
    name: Option<String>,
    lang: Option<String>,
    expr: Option<String>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    file: Option<Option<String>>,
    description: Option<String>,
}

pub(super) async fn update_saved_query(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<UpdateSavedQueryRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let query = blocking(move || {
        Ok(ws.update_saved_query(
            &id,
            req.name,
            req.lang,
            req.expr,
            req.file,
            req.description,
        )?)
    })
    .await?;
    Ok(Json(json!({ "query": query })))
}

pub(super) async fn delete_saved_query(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let id_clone = id.clone();
    blocking(move || {
        ws.delete_saved_query(&id_clone)?;
        Ok(())
    })
    .await?;
    Ok(Json(json!({ "deleted": true, "id": id })))
}

// ---- /api/v1/mcp/config

fn format_mcp_config_json(ws: &Workspace, cfg: &HubConfig) -> Value {
    let tools: Vec<Value> = ALL_MCP_TOOLS
        .iter()
        .map(|(id, desc)| {
            json!({
                "id": id,
                "description": desc,
                "enabled": cfg.is_tool_enabled(id),
            })
        })
        .collect();
    json!({
        "auto_sync": cfg.auto_sync,
        "enabled_tools": cfg.mcp.enabled_tools,
        "tools": tools,
        "endpoint_path": "/mcp",
        "stdio_command": format!("stury-hub mcp {}", ws.root_path().display()),
    })
}

pub(super) async fn get_mcp_config(State(state): State<AppState>) -> Json<Value> {
    let cfg = state.workspace.config_snapshot();
    Json(format_mcp_config_json(&state.workspace, &cfg))
}

#[derive(Debug, Deserialize)]
pub(super) struct PutMcpConfigRequest {
    auto_sync: Option<bool>,
    enabled_tools: Option<Vec<String>>,
}

pub(super) async fn put_mcp_config(
    State(state): State<AppState>,
    Json(req): Json<PutMcpConfigRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        let updated = ws.update_mcp_config(req.auto_sync, req.enabled_tools)?;
        Ok(format_mcp_config_json(&ws, &updated))
    })
    .await?;
    Ok(Json(res))
}

// ---- /api/v1/activity & /api/v1/search

#[derive(Debug, Deserialize)]
pub(super) struct ActivityParams {
    limit: Option<usize>,
}

pub(super) async fn list_activity(
    State(state): State<AppState>,
    Query(params): Query<ActivityParams>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let limit = params.limit.unwrap_or(100).clamp(1, 200);
    let activity = blocking(move || Ok(ws.list_activity(limit))).await?;
    Ok(Json(json!({ "activity": activity })))
}

#[derive(Debug, Deserialize)]
pub(super) struct SearchParams {
    q: Option<String>,
    limit: Option<usize>,
}

pub(super) async fn search_index(
    State(state): State<AppState>,
    Query(params): Query<SearchParams>,
) -> Result<Json<Value>, ApiError> {
    let q = params.q.unwrap_or_default();
    let limit = params.limit.unwrap_or(24).clamp(1, 100);
    let ws = state.workspace.clone();
    let q_clone = q.clone();
    let results = blocking(move || Ok(ws.search(&q_clone, limit, true))).await?;
    Ok(Json(json!({ "query": q, "results": results })))
}
