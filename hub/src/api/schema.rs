use axum::Json;
use axum::extract::State;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::ops::SelectorParams;
use crate::ops::schema::{self, SchemaCheckParams, SchemaInferParams};

use super::{ApiError, AppState, blocking};

#[derive(Debug, Deserialize)]
pub(super) struct SchemaCheckRequest {
    path: String,
    schema_path: Option<String>,
    schema_text: Option<String>,
    schema_lang: Option<String>,
    #[serde(flatten)]
    sel: SelectorParams,
}

pub(super) async fn schema_check(
    State(state): State<AppState>,
    Json(req): Json<SchemaCheckRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        let outcome = schema::check(
            &ws,
            SchemaCheckParams {
                path: req.path,
                schema_path: req.schema_path,
                schema_text: req.schema_text,
                schema_lang: req.schema_lang,
                sel: req.sel,
                allow_rule_schema_fallback: false,
            },
        )?;
        Ok(json!({
            "valid": outcome.valid,
            "error_count": outcome.errors.len(),
            "errors": outcome.errors,
        }))
    })
    .await?;
    Ok(Json(res))
}

#[derive(Debug, Deserialize)]
pub(super) struct SchemaInferRequest {
    path: String,
    #[serde(flatten)]
    sel: SelectorParams,
    target_lang: Option<String>,
}

pub(super) async fn schema_infer(
    State(state): State<AppState>,
    Json(req): Json<SchemaInferRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        Ok(schema::infer(
            &ws,
            SchemaInferParams {
                path: req.path,
                sel: req.sel,
                target_lang: req.target_lang,
            },
        )?)
    })
    .await?;
    Ok(Json(res))
}

#[derive(Debug, Deserialize)]
pub(super) struct SchemaDiffRequest {
    old_schema: String,
    new_schema: String,
    schema_lang: Option<String>,
}

pub(super) async fn schema_diff(
    Json(req): Json<SchemaDiffRequest>,
) -> Result<Json<Value>, ApiError> {
    let res = blocking(move || {
        Ok(schema::diff_raw(
            req.old_schema.as_bytes(),
            req.new_schema.as_bytes(),
            req.schema_lang.as_deref(),
            None,
        )?)
    })
    .await?;
    Ok(Json(res))
}
