use axum::Json;
use axum::extract::State;
use serde::Deserialize;
use serde_json::Value;

use crate::ops::SelectorParams;
use crate::ops::query::{QueryExecParams, exec_query};

use super::{ApiError, AppState, blocking};

#[derive(Debug, Deserialize)]
pub(super) struct QueryRequest {
    lang: String,
    expr: String,
    path: Option<String>,
    #[serde(flatten)]
    sel: SelectorParams,
    #[serde(rename = "where")]
    where_flag: Option<bool>,
    limit: Option<usize>,
}

pub(super) async fn run_query(
    State(state): State<AppState>,
    Json(req): Json<QueryRequest>,
) -> Result<Json<Value>, ApiError> {
    let ws = state.workspace.clone();
    let res = blocking(move || {
        let (out, _) = exec_query(
            &ws,
            QueryExecParams {
                lang: &req.lang,
                expr: &req.expr,
                path: req.path.as_deref(),
                selection: req.sel.selection(),
                want_where: req.where_flag.unwrap_or(false),
                limit: req.limit.unwrap_or(500),
            },
        )?;
        Ok(out)
    })
    .await?;
    Ok(Json(res))
}
