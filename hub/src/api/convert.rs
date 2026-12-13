use axum::Json;
use axum::extract::State;
use serde::Deserialize;
use serde_json::Value;

use crate::ops::read::{self, ConvertParams, FormatParams};
use crate::ops::{SelectorParams, WriteOptsParams};

use super::{ApiError, AppState, blocking};

#[derive(Debug, Deserialize)]
pub(super) struct ConvertRequest {
    path: String,
    #[serde(flatten)]
    sel: SelectorParams,
    to: String,
    #[serde(flatten)]
    opts: WriteOptsParams,
    infer: Option<bool>,
}

pub(super) async fn convert_file(
    State(state): State<AppState>,
    Json(req): Json<ConvertRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        Ok(read::convert_file(
            &ws,
            ConvertParams {
                path: req.path,
                sel: req.sel,
                to: req.to,
                opts: req.opts,
                infer: req.infer,
            },
        )?)
    })
    .await?;
    Ok(Json(res))
}

#[derive(Debug, Deserialize)]
pub(super) struct FormatRequest {
    value: Value,
    to: String,
    #[serde(flatten)]
    opts: WriteOptsParams,
}

pub(super) async fn format_value(Json(req): Json<FormatRequest>) -> Result<Json<Value>, ApiError> {
    let res = blocking(move || {
        Ok(read::format_value(FormatParams {
            value: req.value,
            to: req.to,
            opts: req.opts,
        })?)
    })
    .await?;
    Ok(Json(res))
}
