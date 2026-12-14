mod convert;
mod files;
mod mcp_http;
mod pool;
mod query;
mod schema;
mod sources;

use std::collections::VecDeque;
use std::convert::Infallible;
use std::net::SocketAddr;
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, RwLock};

use axum::extract::{DefaultBodyLimit, Request, State};
use axum::http::{HeaderValue, Method, StatusCode, Uri, header};
use axum::middleware::{self, Next};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use rust_embed::RustEmbed;
use serde_json::{Value, json};
use tokio::sync::{broadcast, mpsc, watch};
use tokio_stream::Stream;
use tokio_stream::wrappers::ReceiverStream;

use crate::config::ALL_MCP_TOOLS;
use crate::ffi::{self, SturyError};
use crate::ops::OpError;
use crate::ops::mutate::{AutoApprove, MutationGate};
use crate::workspace::{HubEvent, Workspace, WorkspaceError};

const SAVE_BODY_LIMIT: usize = 32 * 1024 * 1024; // 32 MiB
const MCP_BODY_LIMIT: usize = 4 * 1024 * 1024; // 4 MiB (matches stdio MAX_STDIO_LINE_BYTES)
const SCHEMA_AND_FORMAT_BODY_LIMIT: usize = 8 * 1024 * 1024; // 8 MiB

#[derive(RustEmbed)]
#[folder = "ui/dist"]
struct UiAssets;

#[derive(Clone)]
pub struct AppState {
    pub workspace: Arc<Workspace>,
    pub no_ui: bool,
    pub mutation_gate: Arc<dyn MutationGate>,
    allowed_hosts: Arc<Vec<String>>,
    extra_allowed_hosts: Arc<Vec<String>>,
    allow_any_host: bool,
    bound_port: u16,
    mcp_sessions: Arc<RwLock<VecDeque<(String, String)>>>,
    mcp_session_seq: Arc<AtomicU64>,
    shutdown_tx: watch::Sender<bool>,
}

impl AppState {
    pub fn new(
        workspace: Arc<Workspace>,
        no_ui: bool,
        bound_host: String,
        bound_addr: SocketAddr,
    ) -> Self {
        let mut hosts = vec![
            "127.0.0.1".to_string(),
            "localhost".to_string(),
            "[::1]".to_string(),
        ];
        let formatted = canonicalize_host(&bound_host);
        let allow_any_host =
            bound_addr.ip().is_unspecified() || formatted == "0.0.0.0" || formatted == "[::]";

        if !formatted.is_empty()
            && formatted != "0.0.0.0"
            && formatted != "[::]"
            && !hosts.contains(&formatted)
        {
            hosts.push(formatted);
        }
        let ip_host = match bound_addr.ip() {
            std::net::IpAddr::V4(v4) if !v4.is_unspecified() => Some(v4.to_string()),
            std::net::IpAddr::V6(v6) if !v6.is_unspecified() => Some(format!("[{v6}]")),
            _ => None,
        };
        if let Some(h) = ip_host
            && !hosts.contains(&h)
        {
            hosts.push(h);
        }
        let (shutdown_tx, _) = watch::channel(false);
        Self {
            workspace,
            no_ui,
            mutation_gate: Arc::new(AutoApprove),
            allowed_hosts: Arc::new(hosts),
            extra_allowed_hosts: Arc::new(Vec::new()),
            allow_any_host,
            bound_port: bound_addr.port(),
            mcp_sessions: Arc::new(RwLock::new(VecDeque::new())),
            mcp_session_seq: Arc::new(AtomicU64::new(1)),
            shutdown_tx,
        }
    }

    pub fn trigger_shutdown(&self) {
        let _ = self.shutdown_tx.send(true);
    }

    pub fn with_allowed_hosts(mut self, extra: Vec<String>) -> Self {
        let normalized: Vec<String> = extra
            .into_iter()
            .filter_map(|h| normalize_allowed_host_entry(&h))
            .collect();
        self.extra_allowed_hosts = Arc::new(normalized);
        self
    }

    pub fn with_mutation_gate(mut self, gate: Arc<dyn MutationGate>) -> Self {
        self.mutation_gate = gate;
        self
    }

    fn matches_unported_extra_allowed_host(&self, canon_host: &str) -> bool {
        self.extra_allowed_hosts.iter().any(|allowed| {
            split_host_port(allowed).is_some_and(|(ah, ap)| ah == canon_host && ap.is_none())
        })
    }

    fn matches_extra_allowed_host(&self, host: &str, port: Option<u16>) -> bool {
        let canon_host = canonicalize_host(host);
        self.extra_allowed_hosts.iter().any(|allowed| {
            let Some((ah, ap)) = split_host_port(allowed) else {
                return false;
            };
            if ah != canon_host {
                return false;
            }
            match ap {
                Some(explicit_port) => {
                    port == Some(explicit_port)
                        || (port.is_none() && matches!(explicit_port, 80 | 443))
                }
                None => matches!(port, None | Some(80 | 443)) || port == Some(self.bound_port),
            }
        })
    }

    fn host_allowed(&self, raw: &str) -> bool {
        let raw_lower = raw.trim().to_ascii_lowercase();
        let Some((host, port)) = split_host_port(&raw_lower) else {
            return false;
        };
        if !is_valid_host_chars(host) {
            return false;
        }
        let canon_host = canonicalize_host(host);
        if self.matches_extra_allowed_host(&canon_host, port) {
            return true;
        }
        let port_ok = match port {
            Some(p) => p == self.bound_port,
            None => self.bound_port == 80 || self.bound_port == 443,
        };
        if !port_ok {
            return false;
        }
        if self.allow_any_host {
            return true;
        }
        self.allowed_hosts.iter().any(|h| h == &canon_host)
    }

    fn origin_allowed(&self, origin: &str, request_host: &str) -> bool {
        let trimmed = origin.trim();
        let (scheme_is_https, authority) = if let Some(rest) = trimmed.strip_prefix("http://") {
            (false, rest)
        } else if let Some(rest) = trimmed.strip_prefix("https://") {
            (true, rest)
        } else {
            return false;
        };
        if authority.is_empty() || authority.contains('/') || authority.contains('@') {
            return false;
        }
        let auth_lower = authority.to_ascii_lowercase();
        let req_lower = request_host.trim().to_ascii_lowercase();
        let (Some((ah, ap)), Some((rh, rp))) =
            (split_host_port(&auth_lower), split_host_port(&req_lower))
        else {
            return false;
        };
        let ah_canon = canonicalize_host(ah);
        let rh_canon = canonicalize_host(rh);
        let default_port = if scheme_is_https { 443 } else { 80 };
        let ap_eff = ap.unwrap_or(default_port);

        let rp_eff = match rp {
            Some(p) => p,
            None if self.matches_unported_extra_allowed_host(&rh_canon) => default_port,
            None => {
                if self.extra_allowed_hosts.iter().any(|allowed| {
                    split_host_port(allowed).is_some_and(|(h, p)| {
                        h == rh_canon && matches!(p, Some(80 | 443)) && p == Some(ap_eff)
                    })
                }) {
                    ap_eff
                } else {
                    self.bound_port
                }
            }
        };

        if ah_canon == rh_canon && ap_eff == rp_eff {
            return true;
        }
        // On loopback-bound servers, allow sibling loopback origins (e.g. localhost vs 127.0.0.1
        // or [::1] on the bound port) ONLY when both origin and request host are loopback on bound_port.
        if !self.allow_any_host
            && is_loopback_host(&ah_canon)
            && is_loopback_host(&rh_canon)
            && ap_eff == self.bound_port
            && rp_eff == self.bound_port
        {
            return true;
        }
        false
    }
}

fn canonicalize_host(host: &str) -> String {
    let norm = host.trim().to_ascii_lowercase();
    if let Some(inner) = norm.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if let Ok(v6) = inner.parse::<std::net::Ipv6Addr>() {
            return format!("[{v6}]");
        }
        return norm;
    }
    if let Ok(v6) = norm.parse::<std::net::Ipv6Addr>() {
        return format!("[{v6}]");
    }
    norm
}

fn normalize_allowed_host_entry(raw: &str) -> Option<String> {
    let norm = raw.trim().to_ascii_lowercase();
    if norm.is_empty() {
        return None;
    }
    if !norm.starts_with('[') && norm.parse::<std::net::Ipv6Addr>().is_ok() {
        return Some(canonicalize_host(&norm));
    }
    if let Some((host, port)) = split_host_port(&norm) {
        let canon = canonicalize_host(host);
        return Some(match port {
            Some(p) => format!("{canon}:{p}"),
            None => canon,
        });
    }
    Some(canonicalize_host(&norm))
}

fn is_loopback_host(host: &str) -> bool {
    let canon = canonicalize_host(host);
    matches!(canon.as_str(), "127.0.0.1" | "localhost" | "[::1]")
}

fn is_valid_host_chars(host: &str) -> bool {
    !host.is_empty()
        && !host
            .bytes()
            .any(|b| b.is_ascii_whitespace() || matches!(b, b'/' | b'\\' | b'@' | b'?' | b'#'))
}

fn split_host_port(host_header: &str) -> Option<(&str, Option<u16>)> {
    if host_header.starts_with('[') {
        let end = host_header.find(']')?;
        let host = &host_header[..=end];
        let rest = &host_header[end + 1..];
        if rest.is_empty() {
            return Some((host, None));
        }
        let port = rest.strip_prefix(':')?.parse::<u16>().ok()?;
        return Some((host, Some(port)));
    }
    if host_header.contains(']') {
        return None;
    }
    if let Some((h, p)) = host_header.rsplit_once(':') {
        if h.contains(':') {
            return None;
        }
        let port = p.parse::<u16>().ok()?;
        return Some((h, Some(port)));
    }
    Some((host_header, None))
}

async fn host_origin_guard(
    State(state): State<AppState>,
    req: Request,
    next: Next,
) -> Response {
    let req_host = match req.headers().get(header::HOST).and_then(|v| v.to_str().ok()) {
        Some(h) if state.host_allowed(h) => h.to_string(),
        _ => {
            return ApiError::forbidden(
                "forbidden_host",
                "request Host header is missing or not allowed",
            )
            .into_response();
        }
    };
    let path = req.uri().path();
    if path.starts_with("/api/") || path == "/mcp" {
        if let Some(origin) = req.headers().get(header::ORIGIN) {
            match origin.to_str() {
                Ok(o) if state.origin_allowed(o, &req_host) => {}
                _ => {
                    return ApiError::forbidden(
                        "forbidden_origin",
                        "cross-origin API requests are blocked",
                    )
                    .into_response();
                }
            }
        }
        if let Some(sfs) = req.headers().get("sec-fetch-site")
            && sfs
                .to_str()
                .is_ok_and(|v| v.eq_ignore_ascii_case("cross-site"))
        {
            return ApiError::forbidden(
                "forbidden_origin",
                "cross-site API requests are blocked",
            )
            .into_response();
        }
    }
    next.run(req).await
}

pub fn build_router(state: AppState) -> Router {
    let mut app = Router::new()
        .route("/healthz", get(healthz))
        .route(
            "/mcp",
            post(mcp_http::mcp_http)
                .delete(mcp_http::mcp_http_delete)
                .layer(DefaultBodyLimit::max(MCP_BODY_LIMIT)),
        )
        .route("/api/v1/workspace", get(get_workspace))
        .route("/api/v1/fs/browse", get(sources::browse_directories))
        .route("/api/v1/files", get(files::list_files))
        .route("/api/v1/events", get(sse_events))
        .route(
            "/api/v1/sources",
            get(pool::list_sources).post(pool::create_source),
        )
        .route("/api/v1/sources/sync", post(pool::sync_all_sources))
        .route(
            "/api/v1/sources/{id}",
            put(pool::update_source).delete(pool::delete_source),
        )
        .route("/api/v1/sources/{id}/sync", post(pool::sync_one_source))
        .route("/api/v1/sources/{id}/pause", post(pool::pause_source))
        .route(
            "/api/v1/rules",
            get(pool::list_rules).post(pool::create_rule),
        )
        .route(
            "/api/v1/rules/{id}",
            put(pool::update_rule).delete(pool::delete_rule),
        )
        .route(
            "/api/v1/queries",
            get(pool::list_saved_queries).post(pool::create_saved_query),
        )
        .route(
            "/api/v1/queries/{id}",
            put(pool::update_saved_query).delete(pool::delete_saved_query),
        )
        .route(
            "/api/v1/mcp/config",
            get(pool::get_mcp_config).put(pool::put_mcp_config),
        )
        .route("/api/v1/activity", get(pool::list_activity))
        .route("/api/v1/search", get(pool::search_index))
        .route(
            "/api/v1/files/save",
            post(files::save_file).layer(DefaultBodyLimit::max(SAVE_BODY_LIMIT)),
        )
        .route(
            "/api/v1/files/{*rest}",
            get(files::dispatch_file_get).post(files::dispatch_file_post),
        )
        .route("/api/v1/query", post(query::run_query))
        .route(
            "/api/v1/schema/check",
            post(schema::schema_check).layer(DefaultBodyLimit::max(SCHEMA_AND_FORMAT_BODY_LIMIT)),
        )
        .route(
            "/api/v1/schema/infer",
            post(schema::schema_infer).layer(DefaultBodyLimit::max(SCHEMA_AND_FORMAT_BODY_LIMIT)),
        )
        .route(
            "/api/v1/schema/diff",
            post(schema::schema_diff).layer(DefaultBodyLimit::max(SCHEMA_AND_FORMAT_BODY_LIMIT)),
        )
        .route("/api/v1/convert", post(convert::convert_file))
        .route(
            "/api/v1/format",
            post(convert::format_value).layer(DefaultBodyLimit::max(SCHEMA_AND_FORMAT_BODY_LIMIT)),
        );

    if !state.no_ui {
        app = app.fallback(serve_ui);
    }

    app.layer(middleware::from_fn_with_state(
        state.clone(),
        host_origin_guard,
    ))
    .with_state(state)
}

pub(crate) async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, ApiError> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| ApiError::internal(e.to_string()))?
}

// ---- Error mapping

#[derive(Debug)]
pub struct ApiError {
    pub(crate) status: StatusCode,
    pub(crate) code: &'static str,
    pub(crate) message: String,
    pub(crate) extra: Option<Value>,
}

impl ApiError {
    pub(crate) fn bad_request(msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            code: "bad_request",
            message: msg.into(),
            extra: None,
        }
    }

    pub(crate) fn forbidden(code: &'static str, msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::FORBIDDEN,
            code,
            message: msg.into(),
            extra: None,
        }
    }

    pub(crate) fn not_found(msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::NOT_FOUND,
            code: "not_found",
            message: msg.into(),
            extra: None,
        }
    }

    pub(crate) fn internal(msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::INTERNAL_SERVER_ERROR,
            code: "internal_error",
            message: msg.into(),
            extra: None,
        }
    }
}

impl From<WorkspaceError> for ApiError {
    fn from(e: WorkspaceError) -> Self {
        match e {
            WorkspaceError::ForbiddenPath(p) => {
                Self::forbidden("forbidden_path", format!("access denied: {p}"))
            }
            WorkspaceError::NotFound(p) => Self::not_found(format!("file not found: {p}")),
            WorkspaceError::ReadOnly => {
                Self::forbidden("read_only", "workspace is mounted in read-only mode")
            }
            WorkspaceError::AccessDenied(msg) => Self::forbidden("access_denied", msg),
            WorkspaceError::InvalidSource(msg) => Self::bad_request(msg),
            WorkspaceError::TooLarge(n) => Self {
                status: StatusCode::PAYLOAD_TOO_LARGE,
                code: "file_too_large",
                message: format!("file too large ({n} bytes)"),
                extra: None,
            },
            WorkspaceError::AlreadyExists(_) => Self {
                status: StatusCode::CONFLICT,
                code: "exists",
                message: "File already exists. Enable overwrite to replace it.".into(),
                extra: None,
            },
            WorkspaceError::Conflict { current_etag } => Self {
                status: StatusCode::CONFLICT,
                code: "etag_conflict",
                message: "file was modified on disk since you loaded it".into(),
                extra: Some(json!({ "current_etag": current_etag })),
            },
            WorkspaceError::Io(err) => Self::internal(format!("I/O error: {err}")),
        }
    }
}

impl From<SturyError> for ApiError {
    fn from(e: SturyError) -> Self {
        let (status, code) = match e.code {
            ffi::STURY_ERR_INVALID_ARG => (StatusCode::BAD_REQUEST, "invalid_arg"),
            ffi::STURY_ERR_SYNTAX => (StatusCode::BAD_REQUEST, "syntax_error"),
            ffi::STURY_ERR_BUDGET => (StatusCode::UNPROCESSABLE_ENTITY, "budget_exceeded"),
            ffi::STURY_ERR_UNSPELLABLE => (StatusCode::UNPROCESSABLE_ENTITY, "unspellable"),
            ffi::STURY_ERR_EDIT_REFUSED => (StatusCode::UNPROCESSABLE_ENTITY, "edit_refused"),
            ffi::STURY_ERR_QUERY_RUNTIME => (StatusCode::BAD_REQUEST, "query_runtime"),
            ffi::STURY_ERR_UNSUPPORTED => (StatusCode::BAD_REQUEST, "unsupported"),
            ffi::STURY_ERR_HALTED => (StatusCode::BAD_REQUEST, "query_halted"),
            ffi::STURY_ERR_NO_MEMORY => (StatusCode::SERVICE_UNAVAILABLE, "no_memory"),
            _ => (StatusCode::BAD_REQUEST, "stury_error"),
        };
        let mut extra_map = serde_json::Map::new();
        if let Some(at) = e.at {
            extra_map.insert("at".into(), json!(at));
        }
        if e.code == ffi::STURY_ERR_EDIT_REFUSED
            && e.message.to_ascii_lowercase().contains("formula")
        {
            extra_map.insert("formula_protected".into(), json!(true));
        }
        Self {
            status,
            code,
            message: e.message,
            extra: (!extra_map.is_empty()).then_some(Value::Object(extra_map)),
        }
    }
}

impl From<OpError> for ApiError {
    fn from(e: OpError) -> Self {
        match e {
            OpError::BadRequest(m) => Self::bad_request(m),
            OpError::PayloadTooLarge(m) => Self {
                status: StatusCode::PAYLOAD_TOO_LARGE,
                code: "payload_too_large",
                message: m,
                extra: None,
            },
            OpError::Workspace(w) => w.into(),
            OpError::Stury(s) => s.into(),
            OpError::SchemaGateFailed {
                schema_path,
                errors,
            } => Self {
                status: StatusCode::UNPROCESSABLE_ENTITY,
                code: "schema_gate_failed",
                message: format!(
                    "write refused: content failed schema gate '{schema_path}' ({} error(s))",
                    errors.len()
                ),
                extra: Some(json!({
                    "schema_path": schema_path,
                    "error_count": errors.len(),
                    "errors": errors,
                })),
            },
            OpError::MutationRejected {
                code,
                reason,
                details,
            } => Self {
                status: StatusCode::FORBIDDEN,
                code: "mutation_rejected",
                message: reason,
                extra: Some(json!({
                    "gate_code": code,
                    "details": details,
                })),
            },
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut body = json!({
            "error": self.code,
            "message": self.message,
        });
        if let Some(Value::Object(map)) = self.extra
            && let Some(obj) = body.as_object_mut()
        {
            for (k, v) in map {
                obj.insert(k, v);
            }
        }
        (self.status, Json(body)).into_response()
    }
}

// ---- Health, Workspace, SSE, Embedded UI

async fn healthz() -> Json<Value> {
    Json(json!({
        "ok": true,
        "stury_version": ffi::version(),
        "abi_version": ffi::abi_version(),
    }))
}

async fn get_workspace(State(state): State<AppState>) -> Json<Value> {
    let cfg = state.workspace.config_snapshot();
    let last_synced_at = state.workspace.last_synced_at_iso();
    let mcp_enabled_tools = cfg.mcp.enabled_tools.len();
    let mcp_total_tools = ALL_MCP_TOOLS.len();
    Json(json!({
        "name": state.workspace.root_name(),
        "root_path": state.workspace.root_path().display().to_string(),
        "read_only": state.workspace.is_read_only(),
        "auto_sync": cfg.auto_sync,
        "mcp_endpoint": "/mcp",
        "stury_version": ffi::version(),
        "last_synced_at": last_synced_at,
        "mcp_enabled_tools": mcp_enabled_tools,
        "mcp_total_tools": mcp_total_tools,
        "capabilities": {
            "inspect": true,
            "query_langs": ["sql", "jq", "jsonpath", "xpath", "css"],
            "schema_langs": ["json", "ddl", "xsd", "dtd"],
            "schema_infer_langs": ["json", "ddl"],
            "edit": !state.workspace.is_read_only(),
            "sse": true,
            "mcp": true
        }
    }))
}

async fn sse_events(
    State(state): State<AppState>,
) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let mut rx = state.workspace.subscribe();
    let mut shutdown_rx = state.shutdown_tx.subscribe();
    let (tx, out_rx) = mpsc::channel::<Result<Event, Infallible>>(64);

    if !*shutdown_rx.borrow() {
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    res = shutdown_rx.changed() => {
                        if res.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    _ = tx.closed() => {
                        break;
                    }
                    msg = rx.recv() => {
                        let ev = match msg {
                            Ok(HubEvent::Fs(ev)) => {
                                let payload = serde_json::to_string(&ev)
                                    .unwrap_or_else(|_| "{}".to_string());
                                Event::default().event("fs").data(payload)
                            }
                            Ok(HubEvent::Activity(act)) => {
                                let payload = serde_json::to_string(&act)
                                    .unwrap_or_else(|_| "{}".to_string());
                                Event::default().event("activity").data(payload)
                            }
                            Err(broadcast::error::RecvError::Lagged(_)) => {
                                Event::default().event("resync").data("{}")
                            }
                            Err(broadcast::error::RecvError::Closed) => break,
                        };
                        tokio::select! {
                            biased;
                            res = shutdown_rx.changed() => {
                                if res.is_err() || *shutdown_rx.borrow() {
                                    break;
                                }
                            }
                            send_res = tx.send(Ok(ev)) => {
                                if send_res.is_err() {
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        });
    }

    Sse::new(ReceiverStream::new(out_rx)).keep_alive(KeepAlive::default())
}

fn mime_for_path(path: &str) -> &'static str {
    match path.rsplit('.').next().unwrap_or("") {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "ico" => "image/x-icon",
        "woff2" => "font/woff2",
        "woff" => "font/woff",
        "wasm" => "application/wasm",
        _ => "application/octet-stream",
    }
}

async fn serve_ui(method: Method, uri: Uri) -> Response {
    let raw_path = uri.path().trim_start_matches('/');
    if raw_path.starts_with("api/") {
        return ApiError::not_found(format!("API endpoint not found: /{raw_path}")).into_response();
    }
    if method != Method::GET && method != Method::HEAD {
        return StatusCode::METHOD_NOT_ALLOWED.into_response();
    }

    let asset_path = if raw_path.is_empty() {
        "index.html"
    } else {
        raw_path
    };

    if let Some(file) = UiAssets::get(asset_path) {
        let mut resp = (StatusCode::OK, file.data.into_owned()).into_response();
        resp.headers_mut().insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static(mime_for_path(asset_path)),
        );
        return resp;
    }

    if let Some(index) = UiAssets::get("index.html") {
        let mut resp = (StatusCode::OK, index.data.into_owned()).into_response();
        resp.headers_mut().insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("text/html; charset=utf-8"),
        );
        return resp;
    }

    (StatusCode::NOT_FOUND, "UI assets not embedded").into_response()
}
