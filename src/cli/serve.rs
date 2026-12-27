//! Persistent NDJSON / JSON-RPC 2.0 daemon (`stury serve --stdio|--socket`) and
//! Model Context Protocol (`stury mcp` / `stury --mcp`) stdio server.

#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use stury::formats::detect::sniff_bytes_with_eof;
use stury::formats::dispatch::{validate_bytes, with_doc_tape};
use stury::formats::json as fjson;
use stury::host::{CancelToken, InlineExecutor, MonotonicClock};
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::model::write::WriteOptions;
use stury::ops::diff::{
    ConflictStrategy, DEFAULT_MAX_DEPTH, DiffOptions, DiffValue, MergeOptions, MergeResult,
    apply_patch_to_session, diff_to_json_patch, diff_values, merge_cst, parse_json_patch,
};
use stury::ops::edit::{EditOptions, EditSession};
use stury::ops::query::{QueryEngine, SqRunOptions};
use stury::ops::schema::codegen::CodegenTarget;
use stury::ops::schema::{
    CompatMode, CompatVerdict, EmptyResolver, SchemaDoc, SchemaLoadOptions, SubsumptionOptions,
    SubsumptionVerdict, ValidateOptions, ValidateScratch, analyze_impact, load_json_schema,
    load_xsd_schema, parse_ddl_schema_with_options, validate_json_bytes, validate_tape,
};
use stury::ops::store::{DbEngine, SearchOptions, TableDef, attach_db_tables};
use stury::{VERSION, kern};

use super::RunExit;
use super::args::{CliOptions, QueryLang};
use super::cancel;
use super::diag::{CliError as E, EXIT_OK, format_unified_diff};
use super::edit::{
    apply_edit_script_to_session, format_sheet_summary, is_dot_edit_script,
    patch_sheet_with_diff_ops, patch_sheet_with_script,
};
use super::eval::{
    CompiledQuery, EvalError, QueryInput, compile_query, decode_doc_bytes, eval_compiled,
    infer_schema_str, parse_json_tape, parse_query_lang, write_scalars_to_format,
};
use super::input::{
    ReadLineOutcome, Res, StrErr, read_bounded_line, read_opts_from_cli, s_obj, sb, sf, ss, su,
};
use super::io::{detect_format_from_path, write_in_place_atomic};
use super::out::compact_json_scalar;
use super::parity::merge_patch_to_diff_ops;

const DEFAULT_MAX_CACHE_ENTRIES: usize = 128;
const DEFAULT_MAX_CACHE_BYTES: usize = 16 * 1024 * 1024;
const DEFAULT_MAX_REQUEST_BYTES: usize = 4 * 1024 * 1024;
const DEFAULT_MAX_FILE_BYTES: usize = 64 * 1024 * 1024;
const DEFAULT_SOCKET_TIMEOUT: Duration = Duration::from_secs(30);
const SENSITIVE_DIR_COMPONENTS: &[&str] = &[".ssh", ".gnupg", ".aws", ".kube", ".git"];
const DEFAULT_MAX_CONNS: usize = 64;
const MAX_MCP_HEADERS: usize = 64;
const SUPPORTED_MCP_VERSIONS: &[&str] = &["2025-03-26", "2024-11-05"];
const DEFAULT_MCP_VERSION: &str = "2024-11-05";
#[cfg(unix)]
#[rustfmt::skip]
const HTTP_PREFIXES: &[&[u8]] = &[b"GET ", b"POST ", b"PUT ", b"HEAD ", b"DELETE ", b"PATCH ", b"OPTIONS ", b"HTTP/"];

const RPC_PARSE_ERROR: i64 = -32700;
const RPC_INVALID_REQUEST: i64 = -32600;
const RPC_METHOD_NOT_FOUND: i64 = -32601;
const RPC_INVALID_PARAMS: i64 = -32602;
const RPC_INTERNAL_ERROR: i64 = -32603;
const RPC_SERVER_OVERLOADED: i64 = -32000;
const RPC_REQUEST_TIMEOUT: i64 = -32001;

/// Connection concurrency and timeout limits for `stury serve`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ServeLimits {
    pub conn_timeout: Option<Duration>,
    pub idle_timeout: Option<Duration>,
    pub request_timeout: Option<Duration>,
    pub max_conns: usize,
}

impl Default for ServeLimits {
    fn default() -> Self {
        Self {
            conn_timeout: None,
            idle_timeout: Some(DEFAULT_SOCKET_TIMEOUT),
            request_timeout: None,
            max_conns: DEFAULT_MAX_CONNS,
        }
    }
}

struct ConnGuard(Arc<AtomicUsize>);
impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}
#[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
fn try_acquire_conn(active: &Arc<AtomicUsize>, max: usize) -> Option<ConnGuard> {
    let ok = active.fetch_update(Ordering::AcqRel, Ordering::Acquire, |c| {
        (c < max).then_some(c + 1)
    });
    ok.ok().map(|_| ConnGuard(Arc::clone(active)))
}

struct DeadlineToken(Option<Instant>);
impl CancelToken for DeadlineToken {
    #[inline]
    fn is_cancelled(&self) -> bool {
        cancel::is_cancelled() || self.0.is_some_and(|d| Instant::now() >= d)
    }
}

fn effective_io_timeout(idle: Option<Duration>, deadline: Option<Instant>) -> Option<Duration> {
    let rem = deadline.map(|d| {
        d.saturating_duration_since(Instant::now())
            .max(Duration::from_millis(1))
    });
    idle.zip(rem).map(|(a, b)| a.min(b)).or(idle).or(rem)
}

fn format_overload_reply(is_http: bool) -> String {
    let msg = "server overloaded: max connections reached";
    let body = rpc_err(SV::Null, RPC_SERVER_OVERLOADED, msg);
    if !is_http {
        return format!("{body}\n");
    }
    let len = body.len();
    format!(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {len}\r\n\r\n{body}"
    )
}

fn obj<const N: usize>(fs: [(Box<str>, SV); N]) -> SV {
    s_obj(fs.into())
}
fn j_obj<const N: usize>(fs: [(Box<str>, SV); N]) -> String {
    compact_json_scalar(&obj(fs))
}
fn s_get<'a>(v: &'a SV, key: &str) -> Option<&'a SV> {
    let SV::Struct(fs) = v else { return None };
    fs.iter()
        .rev()
        .find_map(|(k, v)| (k.as_ref() == key).then_some(v))
}
fn s_str<'a>(v: &'a SV, key: &str) -> Option<&'a str> {
    match s_get(v, key)? {
        SV::Utf8(s) => Some(s),
        _ => None,
    }
}
fn s_bool(v: &SV, key: &str) -> bool {
    matches!(s_get(v, key), Some(SV::Bool(true)))
}
fn s_u64(v: &SV, key: &str) -> Result<Option<u64>, OpError> {
    match s_get(v, key) {
        None | Some(SV::Null) => Ok(None),
        Some(SV::UInt64(n)) => Ok(Some(*n)),
        Some(SV::Int64(n)) if *n >= 0 => Ok(Some(*n as u64)),
        Some(SV::Int32(n)) if *n >= 0 => Ok(Some(*n as u64)),
        Some(_) => Err(OpError::invalid(format!(
            "'{key}' must be a non-negative integer"
        ))),
    }
}
fn str_or_json(v: &SV) -> String {
    match v {
        SV::Utf8(s) => s.clone(),
        other => compact_json_scalar(other),
    }
}
fn opt_obj<'a>(v: &'a SV, k: &str, empty: &'a SV, id: &SV, msg: &str) -> Result<&'a SV, String> {
    match s_get(v, k) {
        None | Some(SV::Null) => Ok(empty),
        Some(o @ SV::Struct(_)) => Ok(o),
        Some(_) => Err(rpc_err(id.clone(), RPC_INVALID_PARAMS, msg)),
    }
}
fn serve_err(id: Option<SV>, code: &str, msg: impl Into<String>) -> String {
    let mut fs = id.map_or_else(Vec::new, |v| vec![sf("id", v)]);
    fs.extend([
        sb("ok", false),
        sf("error", obj([ss("code", code), ss("message", msg)])),
    ]);
    compact_json_scalar(&s_obj(fs))
}
fn rpc_ok(id: SV, result: SV) -> String {
    j_obj([ss("jsonrpc", "2.0"), sf("id", id), sf("result", result)])
}
fn rpc_err(id: SV, code: i64, msg: &str) -> String {
    let err = obj([sf("code", SV::Int64(code)), ss("message", msg)]);
    j_obj([ss("jsonrpc", "2.0"), sf("id", id), sf("error", err)])
}
fn mcp_text(id: SV, text: String, is_err: bool) -> String {
    let item = obj([ss("type", "text"), ss("text", text)]);
    rpc_ok(
        id,
        obj([sf("content", SV::List(vec![item])), sb("isError", is_err)]),
    )
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum CacheKey {
    Query(u8, String),
    Schema(u8, String),
}
enum CacheVal {
    Query(CompiledQuery),
    Schema(Arc<SchemaDoc>),
}
#[derive(Default)]
struct ServeCache {
    entries: HashMap<CacheKey, (CacheVal, u64, usize)>,
    max_entries: usize,
    max_bytes: usize,
    cur_bytes: usize,
    tick: u64,
    hits: u64,
    misses: u64,
    evictions: u64,
}

impl ServeCache {
    fn get(&mut self, key: &CacheKey) -> Option<&CacheVal> {
        if self.max_entries == 0 {
            return None;
        }
        self.tick = self.tick.wrapping_add(1);
        if let Some(e) = self.entries.get_mut(key) {
            e.1 = self.tick;
            self.hits += 1;
            return Some(&e.0);
        }
        self.misses += 1;
        None
    }
    fn insert(&mut self, key: CacheKey, val: CacheVal, est: usize) {
        if self.max_entries == 0 || est > self.max_bytes {
            return;
        }
        if let Some(old) = self.entries.remove(&key) {
            self.cur_bytes = self.cur_bytes.saturating_sub(old.2);
        }
        while !self.entries.is_empty()
            && (self.entries.len() >= self.max_entries
                || self.cur_bytes.saturating_add(est) > self.max_bytes)
        {
            let Some(k) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.1)
                .map(|(k, _)| k.clone())
            else {
                break;
            };
            if let Some(rem) = self.entries.remove(&k) {
                self.cur_bytes = self.cur_bytes.saturating_sub(rem.2);
                self.evictions += 1;
            }
        }
        self.tick = self.tick.wrapping_add(1);
        self.cur_bytes = self.cur_bytes.saturating_add(est);
        self.entries.insert(key, (val, self.tick, est));
    }
}

struct OpError(&'static str, i64, String);
impl OpError {
    fn invalid(m: impl Into<String>) -> Self {
        Self("INVALID_REQUEST", RPC_INVALID_PARAMS, m.into())
    }
    fn compile(m: impl Into<String>) -> Self {
        Self("COMPILE_ERROR", RPC_INVALID_PARAMS, m.into())
    }
    fn rt(m: impl std::fmt::Display) -> Self {
        Self("RUNTIME_ERROR", RPC_INTERNAL_ERROR, m.to_string())
    }
    fn timeout() -> Self {
        Self(
            "REQUEST_TIMEOUT",
            RPC_REQUEST_TIMEOUT,
            "request timed out".into(),
        )
    }
    fn from_eval(e: EvalError) -> Self {
        match e {
            EvalError::Compile(m, _) => Self::compile(m),
            EvalError::Runtime(m) => Self::rt(m),
            EvalError::Cancelled => Self::rt("cancelled"),
        }
    }
}

type JailedFileRef = (String, PathBuf);
type ResolvedDocInput = (Vec<u8>, F, Option<JailedFileRef>);
type ResolvedBranchInput = (Vec<u8>, Option<F>, Option<JailedFileRef>);

struct ServerState {
    opts: CliOptions,
    cache: ServeCache,
    max_request_bytes: usize,
    max_file_bytes: usize,
    workspace_root: PathBuf,
    total_requests: u64,
    db: Option<Arc<DbEngine>>,
    db_path: Option<String>,
}

impl Drop for ServerState {
    fn drop(&mut self) {
        if let Some(db) = self.db.take() {
            let _ = db.close();
        }
    }
}

impl ServerState {
    fn new(opts: &CliOptions) -> Self {
        let max_req = opts
            .serve_max_request_bytes
            .unwrap_or(DEFAULT_MAX_REQUEST_BYTES);
        let cache = ServeCache {
            max_entries: opts.serve_max_cache.unwrap_or(DEFAULT_MAX_CACHE_ENTRIES),
            max_bytes: opts.max_memory.map_or(DEFAULT_MAX_CACHE_BYTES, |m| m / 4),
            ..ServeCache::default()
        };
        let raw_root = opts
            .baseline_root
            .as_deref()
            .map(PathBuf::from)
            .or_else(|| std::env::current_dir().ok())
            .unwrap_or_else(|| PathBuf::from("."));
        let workspace_root = fs::canonicalize(&raw_root).unwrap_or(raw_root);
        Self {
            opts: opts.clone(),
            cache,
            max_request_bytes: opts.max_memory.map_or(max_req, |m| max_req.min(m)),
            max_file_bytes: opts.max_memory.unwrap_or(DEFAULT_MAX_FILE_BYTES),
            workspace_root,
            total_requests: 0,
            db: None,
            db_path: None,
        }
    }

    fn open_warm_db(&mut self, path: &str) -> Result<(), E> {
        let db = super::db::open_db(path, true, false)?;
        self.db = Some(db);
        self.db_path = Some(path.to_owned());
        Ok(())
    }

    fn req_db(&self) -> Result<(Arc<DbEngine>, String), OpError> {
        match (&self.db, &self.db_path) {
            (Some(db), Some(p)) => Ok((Arc::clone(db), p.clone())),
            _ => Err(OpError::invalid(
                "no database attached (start server with 'stury serve --db <DB_DIR>')",
            )),
        }
    }

    fn coerce_pk_vals(def: &TableDef, p: &SV) -> Result<Vec<SV>, OpError> {
        let raw = s_get(p, "pk")
            .or_else(|| s_get(p, "key"))
            .ok_or_else(|| OpError::invalid("missing required field 'pk' (or 'key')"))?;
        let vals: Vec<SV> = match raw {
            SV::List(xs) => xs.clone(),
            single if def.pk_cols.len() == 1 => vec![single.clone()],
            _ => {
                return Err(OpError::invalid(format!(
                    "'pk' must be an array of {} values",
                    def.pk_cols.len()
                )));
            }
        };
        if vals.len() != def.pk_cols.len() {
            return Err(OpError::invalid(format!(
                "'pk' length {} does not match primary key length {}",
                vals.len(),
                def.pk_cols.len()
            )));
        }
        vals.into_iter()
            .zip(&def.pk_cols)
            .map(|(v, &ci)| {
                let col = &def.columns[ci];
                super::db::coerce_import_scalar(v, &col.logical_type, &col.name)
                    .map_err(|e| OpError::invalid(e.message))
            })
            .collect()
    }

    fn scalar_to_row_vec(def: &TableDef, row_val: &SV) -> Result<Vec<SV>, OpError> {
        match row_val {
            SV::List(xs) => {
                if xs.len() != def.columns.len() {
                    return Err(OpError::invalid(format!(
                        "row length {} does not match column count {}",
                        xs.len(),
                        def.columns.len()
                    )));
                }
                xs.iter()
                    .zip(&def.columns)
                    .map(|(v, col)| {
                        super::db::coerce_import_scalar(v.clone(), &col.logical_type, &col.name)
                            .map_err(|e| OpError::invalid(e.message))
                    })
                    .collect()
            }
            SV::Struct(fields) => {
                let mut out = Vec::with_capacity(def.columns.len());
                for col in &def.columns {
                    let found = fields
                        .iter()
                        .rev()
                        .find(|(k, _)| k.as_ref() == col.name)
                        .or_else(|| {
                            fields
                                .iter()
                                .rev()
                                .find(|(k, _)| k.eq_ignore_ascii_case(&col.name))
                        })
                        .map(|(_, v)| v.clone());
                    let val = match found {
                        Some(v) => v,
                        None if col.nullable => SV::Null,
                        None => {
                            return Err(OpError::invalid(format!(
                                "missing non-nullable column '{}'",
                                col.name
                            )));
                        }
                    };
                    out.push(
                        super::db::coerce_import_scalar(val, &col.logical_type, &col.name)
                            .map_err(|e| OpError::invalid(e.message))?,
                    );
                }
                Ok(out)
            }
            _ => Err(OpError::invalid("'row' must be a JSON object or array")),
        }
    }

    fn row_vec_to_obj(def: &TableDef, row: Vec<SV>) -> SV {
        s_obj(
            def.columns
                .iter()
                .zip(row)
                .map(|(c, v)| sf(&c.name, v))
                .collect(),
        )
    }

    fn has_sensitive_component(path: &Path) -> bool {
        path.components().any(|c| match c {
            Component::Normal(os) => os.to_str().is_some_and(|s| {
                SENSITIVE_DIR_COMPONENTS
                    .iter()
                    .any(|&b| s.eq_ignore_ascii_case(b))
            }),
            _ => false,
        })
    }

    fn resolve_jailed_path(&self, raw: &str) -> Result<PathBuf, OpError> {
        if raw.is_empty() || raw.contains('\0') {
            return Err(OpError::invalid("invalid empty or NUL file path"));
        }
        let req = Path::new(raw);
        if Self::has_sensitive_component(req) {
            return Err(OpError::invalid(format!(
                "path '{raw}' references a blocked sensitive directory"
            )));
        }
        let root =
            fs::canonicalize(&self.workspace_root).unwrap_or_else(|_| self.workspace_root.clone());
        let candidate = if req.is_absolute() {
            req.to_path_buf()
        } else {
            root.join(req)
        };
        // Reject lexical traversal outside workspace root before touching the filesystem
        // so existence of files outside the jail is never disclosed.
        let mut norm = PathBuf::new();
        for comp in candidate.components() {
            match comp {
                Component::Prefix(p) => norm.push(p.as_os_str()),
                Component::RootDir => norm.push(comp.as_os_str()),
                Component::CurDir => {}
                Component::ParentDir => {
                    if !norm.pop() {
                        return Err(OpError::invalid(format!(
                            "path '{raw}' escapes workspace root '{}'",
                            root.display()
                        )));
                    }
                }
                Component::Normal(s) => norm.push(s),
            }
        }
        if !norm.starts_with(&root) {
            return Err(OpError::invalid(format!(
                "path '{raw}' escapes workspace root '{}'",
                root.display()
            )));
        }
        let canon = fs::canonicalize(&candidate)
            .map_err(|e| OpError::rt(format!("cannot resolve path '{raw}': {e}")))?;
        if !canon.starts_with(&root) {
            return Err(OpError::invalid(format!(
                "path '{raw}' escapes workspace root '{}'",
                root.display()
            )));
        }
        if let Ok(rel) = canon.strip_prefix(&root)
            && Self::has_sensitive_component(rel)
        {
            return Err(OpError::invalid(format!(
                "path '{raw}' resolves into a blocked sensitive directory"
            )));
        }
        Ok(canon)
    }

    fn read_jailed_file(&self, raw: &str) -> Result<(PathBuf, Vec<u8>), OpError> {
        let canon = self.resolve_jailed_path(raw)?;
        let meta =
            fs::metadata(&canon).map_err(|e| OpError::rt(format!("cannot stat '{raw}': {e}")))?;
        if !meta.is_file() {
            return Err(OpError::invalid(format!(
                "path '{raw}' is not a regular file"
            )));
        }
        if meta.len() as usize > self.max_file_bytes {
            return Err(OpError::rt(format!(
                "file '{raw}' ({} bytes) exceeds max file size ({} bytes)",
                meta.len(),
                self.max_file_bytes
            )));
        }
        let f =
            fs::File::open(&canon).map_err(|e| OpError::rt(format!("cannot open '{raw}': {e}")))?;
        let mut buf = Vec::with_capacity((meta.len() as usize).min(64 * 1024));
        f.take((self.max_file_bytes as u64).saturating_add(1))
            .read_to_end(&mut buf)
            .map_err(|e| OpError::rt(format!("cannot read '{raw}': {e}")))?;
        if buf.len() > self.max_file_bytes {
            return Err(OpError::rt(format!(
                "file '{raw}' exceeds max file size ({} bytes)",
                self.max_file_bytes
            )));
        }
        Ok((canon, buf))
    }

    fn resolve_doc_input(
        &self,
        p: &SV,
        path_key: &str,
        fmt_key: &str,
        raw_text: bool,
        allow_null_fallback: bool,
    ) -> Result<ResolvedDocInput, OpError> {
        if let Some(path_str) = s_str(p, path_key) {
            let (canon, bytes) = self.read_jailed_file(path_str)?;
            let fmt = if s_get(p, fmt_key).is_some() {
                Self::parse_fmt(p, fmt_key, F::Json)?
            } else {
                detect_format_from_path(Some(path_str))
                    .or_else(|| sniff_bytes_with_eof(&bytes, true).format)
                    .unwrap_or(F::Json)
            };
            return Ok((bytes, fmt, Some((path_str.to_owned(), canon))));
        }
        let fmt = Self::parse_fmt(p, fmt_key, F::Json)?;
        let val = if allow_null_fallback {
            s_get(p, "data").unwrap_or(&SV::Null)
        } else {
            Self::req_data(p)?
        };
        Ok((Self::extract_bytes(p, val, fmt, raw_text), fmt, None))
    }

    fn req_data(p: &SV) -> Result<&SV, OpError> {
        ["data", "raw", "input"]
            .into_iter()
            .find_map(|k| s_get(p, k))
            .ok_or_else(|| OpError::invalid("missing required field 'data' (or 'path')"))
    }

    fn parse_fmt(p: &SV, key: &str, def: F) -> Result<F, OpError> {
        s_str(p, key).map_or(Ok(def), |n| {
            F::from_name(n)
                .ok_or_else(|| OpError::invalid(format!("unknown format '{n}' for '{key}'")))
        })
    }

    fn extract_bytes(p: &SV, val: &SV, fmt: F, raw_text: bool) -> Vec<u8> {
        if let Some(s) = s_str(p, "raw").or_else(|| s_str(p, "input")) {
            return s.as_bytes().to_vec();
        }
        match val {
            SV::Utf8(s) if raw_text || fmt != F::Json => s.as_bytes().to_vec(),
            other => compact_json_scalar(other).into_bytes(),
        }
    }

    fn parse_dialect(p: &SV, allow_xsd: bool) -> Result<u8, OpError> {
        let raw = s_str(p, "dialect").unwrap_or("json-schema");
        match raw.to_ascii_lowercase().as_str() {
            "json-schema" | "json" => Ok(0),
            "sql-ddl" | "sql" | "ddl" => Ok(1),
            "xsd" if allow_xsd => Ok(2),
            _ => Err(OpError::invalid(format!("unknown schema dialect '{raw}'"))),
        }
    }

    fn dispatch(&mut self, op: &str, p: &SV, req_timeout: Option<Duration>) -> Result<SV, OpError> {
        let deadline = req_timeout.map(|d| Instant::now() + d);
        if deadline.is_some_and(|d| Instant::now() >= d) {
            return Err(OpError::timeout());
        }
        self.total_requests += 1;
        let tok = DeadlineToken(deadline);
        let res = match op {
            "ping" | "version" => Ok(obj([
                ss("version", VERSION),
                ss("isa", kern::detect_tier().as_str()),
            ])),
            "stats" => {
                let c = &self.cache;
                let cs = obj([
                    su("entries", c.entries.len() as u64),
                    su("max", c.max_entries as u64),
                    su("bytes", c.cur_bytes as u64),
                    su("hits", c.hits),
                    su("misses", c.misses),
                    su("evictions", c.evictions),
                ]);
                Ok(obj([su("requests", self.total_requests), sf("cache", cs)]))
            }
            "query" => self.op_query(p),
            "validate" | "check" => self.op_validate(p, &tok),
            "convert" | "fmt" => self.op_convert(p),
            "diff" => self.op_diff(p),
            "edit" => self.op_edit(p, &tok),
            "patch" => self.op_patch(p),
            "merge" => self.op_merge(p),
            "inspect" => self.op_inspect(p),
            "schema.check" => self.op_schema_check(p),
            "schema.infer" => self.op_schema_infer(p),
            "schema.impact" => self.op_schema_impact(p),
            "db_status" | "db_query" | "db_get" | "db_put" | "db_delete" | "db_search"
            | "db_compact" => {
                let (db, db_path) = self.req_db()?;
                dispatch_db_op(&db, &db_path, self.max_file_bytes, op, p, &tok)
            }
            o => Err(OpError(
                "UNKNOWN_OP",
                RPC_METHOD_NOT_FOUND,
                format!("unknown operation '{o}'"),
            )),
        };
        if deadline.is_some_and(|d| Instant::now() >= d) {
            Err(OpError::timeout())
        } else {
            res
        }
    }

    fn op_query(&mut self, p: &SV) -> Result<SV, OpError> {
        let filter = s_str(p, "filter")
            .ok_or_else(|| OpError::invalid("missing required string field 'filter'"))?;
        let lang = match s_str(p, "lang") {
            Some(ls) => parse_query_lang(ls).ok_or_else(|| {
                OpError::invalid(format!(
                    "unsupported lang '{ls}' (expected jq, sq, sql, jsonpath, xpath, css)"
                ))
            })?,
            None if self.opts.lang != QueryLang::Peg => self.opts.lang,
            None => QueryLang::Jq,
        };
        let (raw, fmt, _) = self.resolve_doc_input(p, "path", "format", false, true)?;
        let mut custom_ns: Vec<(String, String)> = Vec::new();
        if let Some(ns_val) = s_get(p, "xpath_ns") {
            let SV::Struct(entries) = ns_val else {
                return Err(OpError::invalid(
                    "'xpath_ns' must be an object mapping prefix strings to namespace URIs",
                ));
            };
            for (k, v) in entries {
                let SV::Utf8(uri) = v else {
                    return Err(OpError::invalid(format!(
                        "'xpath_ns.{k}' must be a string URI"
                    )));
                };
                custom_ns.push((k.as_ref().to_owned(), uri.clone()));
            }
        }
        let eff_opts = if custom_ns.is_empty() {
            None
        } else {
            let mut o = self.opts.clone();
            o.xpath_ns.extend(custom_ns);
            Some(o)
        };
        let opts_ref = eff_opts.as_ref().unwrap_or(&self.opts);
        let cacheable = lang != QueryLang::Sql && eff_opts.is_none();
        let key = CacheKey::Query(lang as u8, filter.to_owned());
        let (compiled, cached) = if cacheable && let Some(CacheVal::Query(c)) = self.cache.get(&key)
        {
            (c.clone(), true)
        } else {
            let c = compile_query(lang, filter, opts_ref).map_err(OpError::from_eval)?;
            if cacheable {
                self.cache
                    .insert(key, CacheVal::Query(c.clone()), filter.len() * 16 + 1024);
            }
            (c, false)
        };
        let (eng, clk) = (QueryEngine::new(), MonotonicClock::new());
        let inp = QueryInput::raw(&raw, fmt, false);
        let vals =
            eval_compiled(&compiled, inp, opts_ref, &eng, &clk).map_err(OpError::from_eval)?;
        let out_f = if let Some(to_n) = s_str(p, "to") {
            let tf = F::from_name(to_n)
                .ok_or_else(|| OpError::invalid(format!("unknown output format '{to_n}'")))?;
            let buf =
                write_scalars_to_format(&vals, tf, WriteOptions::default()).map_err(OpError::rt)?;
            ss("output", String::from_utf8_lossy(&buf))
        } else {
            sf("results", SV::List(vals))
        };
        Ok(obj([out_f, sb("cached", cached)]))
    }

    fn op_validate(&mut self, p: &SV, tok: &dyn CancelToken) -> Result<SV, OpError> {
        if s_get(p, "schema").is_some() || s_str(p, "schema_path").is_some() {
            return self.op_schema_check(p);
        }
        let (raw, fmt, _) = self.resolve_doc_input(p, "path", "format", true, false)?;
        let ro = read_opts_from_cli(&self.opts);
        let mut fs = vec![sb("valid", true), ss("format", fmt.name())];
        if let Err(e) = validate_bytes(&raw, fmt, &ro, &InlineExecutor, tok) {
            fs[0] = sb("valid", false);
            fs.push(ss("error", e.to_string()));
        }
        Ok(s_obj(fs))
    }

    fn op_convert(&self, p: &SV) -> Result<SV, OpError> {
        let tf = Self::parse_fmt(p, "to", F::Json)?;
        let (raw, ff, _) = self.resolve_doc_input(p, "path", "from", false, false)?;
        let wo = WriteOptions {
            compact: s_bool(p, "compact"),
            sort_keys: s_bool(p, "sort_keys"),
            ..Default::default()
        };
        let ro = read_opts_from_cli(&self.opts);
        let out = stury::convert_with_read_options(&raw, ff, tf, &ro, &wo).map_err(OpError::rt)?;
        Ok(obj([
            ss("output", String::from_utf8_lossy(&out)),
            ss("from", ff.name()),
            ss("to", tf.name()),
        ]))
    }

    fn op_diff(&self, p: &SV) -> Result<SV, OpError> {
        let fk = if s_get(p, "format").is_some() {
            "format"
        } else {
            "from"
        };
        let explicit_fmt = s_get(p, fk)
            .map(|_| Self::parse_fmt(p, fk, F::Json))
            .transpose()?;
        let load_side = |val_k1: &str, val_k2: &str, path_k: &str| -> Result<DiffValue, OpError> {
            let (raw, fmt) = if let Some(ps) = s_str(p, path_k) {
                let (_, bytes) = self.read_jailed_file(ps)?;
                let f = explicit_fmt
                    .or_else(|| detect_format_from_path(Some(ps)))
                    .or_else(|| sniff_bytes_with_eof(&bytes, true).format)
                    .unwrap_or(F::Json);
                (bytes, f)
            } else {
                let v = s_get(p, val_k1)
                    .or_else(|| s_get(p, val_k2))
                    .ok_or_else(|| {
                        OpError::invalid(format!(
                            "missing required field '{val_k1}' (or '{path_k}')"
                        ))
                    })?;
                let f = explicit_fmt.unwrap_or(F::Json);
                let b = match v {
                    SV::Utf8(s) if f != F::Json => s.as_bytes().to_vec(),
                    o => compact_json_scalar(o).into_bytes(),
                };
                (b, f)
            };
            decode_doc_bytes(&raw, fmt, &self.opts)
                .map(|(s, _)| DiffValue::from_scalar(&s))
                .map_err(OpError::rt)
        };
        let dop = DiffOptions {
            array_key: s_str(p, "key"),
            ..Default::default()
        };
        let ops = diff_values(
            &load_side("old", "a", "old_path")?,
            &load_side("new", "b", "new_path")?,
            &dop,
        )
        .map_err(OpError::rt)?;
        let pj = diff_to_json_patch(&ops).map_err(OpError::rt)?;
        let pt = fjson::build(pj.as_bytes()).map_err(OpError::rt)?;
        let mut fs = vec![sb("equal", ops.is_empty()), sf("ops", pt.to_scalar(0))];
        if s_bool(p, "emit_patch") {
            fs.push(ss("patch", pj));
        }
        Ok(s_obj(fs))
    }

    fn finish_edit_reply(
        &self,
        raw: &[u8],
        out: &[u8],
        fmt: F,
        file: Option<(String, PathBuf)>,
        in_place: bool,
        dry_run: bool,
    ) -> Result<SV, OpError> {
        if in_place && file.is_none() {
            return Err(OpError::invalid(
                "'in_place' requires a workspace 'path' parameter",
            ));
        }
        let is_sheet = matches!(fmt, F::Xlsx | F::Ods);
        let (changed, diff_text) = if is_sheet {
            let old_s = format_sheet_summary(raw);
            let new_s = format_sheet_summary(out);
            let ch = match (&old_s, &new_s) {
                (Some(a), Some(b)) => a != b,
                _ => out != raw,
            };
            let d = if ch {
                match (&old_s, &new_s) {
                    (Some(a), Some(b)) => {
                        let lbl = file.as_ref().map_or("workbook", |(s, _)| s.as_str());
                        format_unified_diff(lbl, a.as_bytes(), b.as_bytes(), false)
                    }
                    _ => String::new(),
                }
            } else {
                String::new()
            };
            (ch, d)
        } else {
            let ch = out != raw;
            let d = if ch && (dry_run || in_place || file.is_some()) {
                let lbl = file.as_ref().map_or("document", |(s, _)| s.as_str());
                format_unified_diff(lbl, raw, out, false)
            } else {
                String::new()
            };
            (ch, d)
        };
        let mut written = false;
        if in_place
            && !dry_run
            && changed
            && let Some((_, ref canon)) = file
        {
            write_in_place_atomic(&canon.to_string_lossy(), out)
                .map_err(|e| OpError::rt(e.message))?;
            written = true;
        }
        let mut fs = Vec::with_capacity(5);
        if !in_place && !dry_run && !is_sheet {
            fs.push(ss("output", String::from_utf8_lossy(out)));
        }
        fs.push(sb("changed", changed));
        if let Some((req_path, _)) = file {
            fs.push(ss("path", req_path));
            fs.push(sb("written", written));
        }
        if dry_run || in_place || is_sheet {
            fs.push(ss("diff", diff_text));
        }
        Ok(s_obj(fs))
    }

    fn apply_patch_bytes(
        &self,
        raw: &[u8],
        fmt: F,
        label: &str,
        p: &SV,
        eo: EditOptions,
    ) -> Result<Vec<u8>, OpError> {
        let is_sheet = matches!(fmt, F::Xlsx | F::Ods);
        if let Some(pv) = s_get(p, "patch") {
            let ops = parse_json_patch(str_or_json(pv).as_bytes())
                .map_err(|e| OpError::compile(format!("invalid JSON Patch: {e}")))?;
            if is_sheet {
                return patch_sheet_with_diff_ops(
                    raw,
                    label,
                    &ops,
                    s_str(p, "sheet"),
                    self.opts.max_memory,
                )
                .map_err(|e| OpError::rt(e.message));
            }
            let mut sess = EditSession::parse_encoded(raw, None, fmt).map_err(OpError::rt)?;
            sess.set_edit_anchors(eo.edit_anchors);
            apply_patch_to_session(&mut sess, &ops).map_err(OpError::rt)?;
            return Ok(sess.commit(eo).map_err(OpError::rt)?.bytes);
        }
        if let Some(mp) = s_get(p, "merge_patch") {
            if is_sheet {
                return Err(OpError::invalid(
                    "merge_patch is not supported on spreadsheet workbooks (use 'patch' or 'filter')",
                ));
            }
            let mp_str = str_or_json(mp);
            let tape = fjson::build(mp_str.as_bytes())
                .map_err(|e| OpError::compile(format!("invalid JSON Merge Patch: {e}")))?;
            let patch_val = DiffValue::from_tape(&tape, 0);
            let mut sess = EditSession::parse_encoded(raw, None, fmt).map_err(OpError::rt)?;
            sess.set_edit_anchors(eo.edit_anchors);
            let cur = {
                let (t, _, _) = sess.project_tape().map_err(OpError::rt)?;
                DiffValue::from_tape(&t, 0)
            };
            let ops = merge_patch_to_diff_ops(&cur, &patch_val);
            apply_patch_to_session(&mut sess, &ops).map_err(OpError::rt)?;
            return Ok(sess.commit(eo).map_err(OpError::rt)?.bytes);
        }
        Err(OpError::invalid(
            "patch requires either 'patch' (RFC 6902 JSON Patch) or 'merge_patch' (RFC 7396 JSON Merge Patch)",
        ))
    }

    fn op_patch(&self, p: &SV) -> Result<SV, OpError> {
        let (raw, fmt, file) = self.resolve_doc_input(p, "path", "format", true, false)?;
        if !matches!(fmt, F::Html | F::Xlsx | F::Ods) && !fmt.caps().flags.contains(C::HAS_CST) {
            return Err(OpError::invalid(format!(
                "format '{}' does not support lossless patching",
                fmt.name()
            )));
        }
        let eo = EditOptions {
            verify: s_bool(p, "verify"),
            edit_anchors: s_bool(p, "edit_anchors"),
            ..Default::default()
        };
        let label = file.as_ref().map_or("document", |(s, _)| s.as_str());
        let out = self.apply_patch_bytes(&raw, fmt, label, p, eo)?;
        self.finish_edit_reply(
            &raw,
            &out,
            fmt,
            file,
            s_bool(p, "in_place"),
            s_bool(p, "dry_run"),
        )
    }

    fn op_edit(&self, p: &SV, tok: &dyn CancelToken) -> Result<SV, OpError> {
        let (raw, fmt, file) = self.resolve_doc_input(p, "path", "format", true, false)?;
        if !matches!(fmt, F::Html | F::Xlsx | F::Ods) && !fmt.caps().flags.contains(C::HAS_CST) {
            return Err(OpError::invalid(format!(
                "format '{}' does not support lossless CST editing",
                fmt.name()
            )));
        }
        let eo = EditOptions {
            verify: s_bool(p, "verify"),
            edit_anchors: s_bool(p, "edit_anchors"),
            ..Default::default()
        };
        let label = file.as_ref().map_or("document", |(s, _)| s.as_str());
        let out = if s_get(p, "patch").is_some() || s_get(p, "merge_patch").is_some() {
            self.apply_patch_bytes(&raw, fmt, label, p, eo)?
        } else if let Some(filter) = s_str(p, "filter") {
            if matches!(fmt, F::Xlsx | F::Ods) {
                patch_sheet_with_script(
                    &raw,
                    label,
                    filter,
                    s_str(p, "sheet"),
                    self.opts.max_memory,
                )
                .map_err(|e| OpError::rt(e.message))?
            } else if is_dot_edit_script(filter) {
                let mut sess = EditSession::parse_encoded(&raw, None, fmt).map_err(OpError::rt)?;
                sess.set_edit_anchors(eo.edit_anchors);
                apply_edit_script_to_session(&mut sess, label, filter, s_bool(p, "create"))
                    .map_err(|e| OpError::rt(e.message))?;
                sess.commit(eo).map_err(OpError::rt)?.bytes
            } else {
                let clk = MonotonicClock::new();
                let mut ro = SqRunOptions {
                    clock: Some(&clk),
                    cancel: Some(tok),
                    ..Default::default()
                };
                ro.compile.wrap_mode = stury::lang::sq::SqWrapMode::Edit;
                ro.compile.shadowing_policy = self.opts.sq_shadowing;
                ro.compile.max_depth = self.opts.max_depth.unwrap_or(ro.compile.max_depth);
                ro.max_steps = self.opts.max_steps.unwrap_or(ro.max_steps);
                ro.max_mem_bytes = self.opts.max_memory.unwrap_or(ro.max_mem_bytes);
                QueryEngine::new()
                    .update_doc_sq(filter, &raw, fmt, eo, &ro)
                    .map_err(OpError::rt)?
                    .bytes
            }
        } else {
            return Err(OpError::invalid(
                "edit requires 'filter' (dot-path edit or sq update script), 'patch' (RFC 6902), or 'merge_patch' (RFC 7396)",
            ));
        };
        self.finish_edit_reply(
            &raw,
            &out,
            fmt,
            file,
            s_bool(p, "in_place"),
            s_bool(p, "dry_run"),
        )
    }

    fn op_merge(&self, p: &SV) -> Result<SV, OpError> {
        let explicit_fmt = s_get(p, "format")
            .map(|_| Self::parse_fmt(p, "format", F::Json))
            .transpose()?;
        let load_branch = |val_k: &str, path_k: &str| -> Result<ResolvedBranchInput, OpError> {
            if let Some(ps) = s_str(p, path_k) {
                let (canon, bytes) = self.read_jailed_file(ps)?;
                let f = detect_format_from_path(Some(ps))
                    .or_else(|| sniff_bytes_with_eof(&bytes, true).format);
                Ok((bytes, f, Some((ps.to_owned(), canon))))
            } else {
                let v = s_get(p, val_k).ok_or_else(|| {
                    OpError::invalid(format!("missing required field '{val_k}' (or '{path_k}')"))
                })?;
                let b = match v {
                    SV::Utf8(s) => s.as_bytes().to_vec(),
                    o => compact_json_scalar(o).into_bytes(),
                };
                let f = sniff_bytes_with_eof(&b, true).format;
                Ok((b, f, None))
            }
        };
        let (base, bf, _) = load_branch("base", "base_path")?;
        let (ours, of, ours_file) = load_branch("ours", "ours_path")?;
        let (theirs, tf, _) = load_branch("theirs", "theirs_path")?;
        let fmt = explicit_fmt.or(of).or(bf).or(tf).unwrap_or(F::Json);
        if !fmt.caps().flags.contains(C::HAS_CST) {
            return Err(OpError::invalid(format!(
                "format '{}' does not support lossless 3-way CST merge",
                fmt.name()
            )));
        }
        let strategy = match s_str(p, "strategy").unwrap_or("strict") {
            "strict" | "fail" => ConflictStrategy::Fail,
            "ours" => ConflictStrategy::Ours,
            "theirs" => ConflictStrategy::Theirs,
            "conflict-markers" | "markers" => ConflictStrategy::Markers,
            other => {
                return Err(OpError::invalid(format!(
                    "unknown merge strategy '{other}' (expected strict, ours, theirs, conflict-markers)"
                )));
            }
        };
        let mopts = MergeOptions {
            strategy,
            diff3: s_bool(p, "diff3"),
            array_key: s_str(p, "key"),
            max_depth: self.opts.max_depth.unwrap_or(DEFAULT_MAX_DEPTH),
            ..Default::default()
        };
        let in_place = s_bool(p, "in_place");
        let dry_run = s_bool(p, "dry_run");
        if in_place && ours_file.is_none() {
            return Err(OpError::invalid(
                "'in_place' requires 'ours_path' parameter",
            ));
        }
        match merge_cst(&base, &ours, &theirs, fmt, &mopts).map_err(OpError::rt)? {
            MergeResult::Clean(out) => {
                let changed = out != ours;
                let mut written = false;
                if in_place
                    && !dry_run
                    && changed
                    && let Some((_, ref canon)) = ours_file
                {
                    write_in_place_atomic(&canon.to_string_lossy(), &out)
                        .map_err(|e| OpError::rt(e.message))?;
                    written = true;
                }
                let mut fs = vec![
                    sb("clean", true),
                    su("conflict_count", 0),
                    sf("conflicts", SV::List(Vec::new())),
                    sb("changed", changed),
                ];
                if !in_place && !dry_run {
                    fs.push(ss("output", String::from_utf8_lossy(&out)));
                }
                if let Some((ref rp, _)) = ours_file {
                    fs.push(ss("path", rp.as_str()));
                    fs.push(sb("written", written));
                }
                if dry_run || in_place {
                    let lbl = ours_file.as_ref().map_or("ours", |(s, _)| s.as_str());
                    fs.push(ss("diff", format_unified_diff(lbl, &ours, &out, false)));
                }
                Ok(s_obj(fs))
            }
            MergeResult::Conflicts { output, conflicts } => {
                let mut written = false;
                if in_place
                    && !dry_run
                    && strategy == ConflictStrategy::Markers
                    && let Some((_, ref canon)) = ours_file
                {
                    write_in_place_atomic(&canon.to_string_lossy(), &output)
                        .map_err(|e| OpError::rt(e.message))?;
                    written = true;
                }
                let cs: Vec<SV> = conflicts
                    .iter()
                    .map(|c| {
                        obj([
                            ss("path", c.path.as_str()),
                            ss("kind", format!("{:?}", c.kind)),
                        ])
                    })
                    .collect();
                let mut fs = vec![
                    sb("clean", false),
                    su("conflict_count", cs.len() as u64),
                    sf("conflicts", SV::List(cs)),
                    sb("changed", output != ours),
                ];
                if !in_place && !dry_run {
                    fs.push(ss("output", String::from_utf8_lossy(&output)));
                }
                if let Some((ref rp, _)) = ours_file {
                    fs.push(ss("path", rp.as_str()));
                    fs.push(sb("written", written));
                }
                if dry_run || in_place {
                    let lbl = ours_file.as_ref().map_or("ours", |(s, _)| s.as_str());
                    fs.push(ss("diff", format_unified_diff(lbl, &ours, &output, false)));
                }
                Ok(s_obj(fs))
            }
        }
    }

    fn op_inspect(&self, p: &SV) -> Result<SV, OpError> {
        let (raw, fmt) = if s_str(p, "path").is_some() {
            let (bytes, f, _) = self.resolve_doc_input(p, "path", "format", false, false)?;
            (bytes, f)
        } else {
            let dv = Self::req_data(p)?;
            if s_get(p, "format").is_some() {
                let f = Self::parse_fmt(p, "format", F::Json)?;
                (Self::extract_bytes(p, dv, f, false), f)
            } else if let Some(s) = s_str(p, "raw").or_else(|| s_str(p, "input")) {
                let f = sniff_bytes_with_eof(s.as_bytes(), true)
                    .format
                    .unwrap_or(F::Json);
                (s.as_bytes().to_vec(), f)
            } else if let SV::Utf8(s) = dv
                && let Some(f) = sniff_bytes_with_eof(s.as_bytes(), true)
                    .format
                    .filter(|&f| f != F::Json)
            {
                (s.as_bytes().to_vec(), f)
            } else {
                (compact_json_scalar(dv).into_bytes(), F::Json)
            }
        };
        let (sc, _) = decode_doc_bytes(&raw, fmt, &self.opts).map_err(OpError::rt)?;
        let (kind, len) = match &sc {
            SV::Struct(fs) => ("object", Some(fs.len() as u64)),
            SV::List(xs) => ("array", Some(xs.len() as u64)),
            SV::Utf8(_) => ("string", None),
            SV::Int64(_) | SV::UInt64(_) | SV::Float64(_) => ("number", None),
            SV::Bool(_) => ("boolean", None),
            SV::Null => ("null", None),
            _ => ("other", None),
        };
        let mut fs = vec![
            ss("format", fmt.name()),
            su("bytes", raw.len() as u64),
            ss("root_kind", kind),
        ];
        if let Some(n) = len {
            fs.push(su("len", n));
        }
        if let SV::Struct(kvs) = &sc {
            let ks: Vec<_> = kvs
                .iter()
                .map(|(k, _)| SV::Utf8(k.as_ref().into()))
                .collect();
            fs.push(sf("keys", SV::List(ks)));
        }
        Ok(s_obj(fs))
    }

    fn load_schema_from_param(
        &mut self,
        p: &SV,
        val_k: &str,
        alt_k: Option<&str>,
        path_k: &str,
        dtag: u8,
    ) -> Result<(Arc<SchemaDoc>, bool), OpError> {
        let (sstr, from_inline) = if let Some(ps) = s_str(p, path_k) {
            let (_, bytes) = self.read_jailed_file(ps)?;
            (
                String::from_utf8(bytes).map_err(|_| {
                    OpError::compile(format!("schema file '{ps}' is not valid UTF-8"))
                })?,
                false,
            )
        } else {
            let sv = s_get(p, val_k)
                .or_else(|| alt_k.and_then(|k| s_get(p, k)))
                .ok_or_else(|| {
                    OpError::invalid(format!("missing required field '{val_k}' (or '{path_k}')"))
                })?;
            (str_or_json(sv), true)
        };
        let key = CacheKey::Schema(dtag, sstr.clone());
        if let Some(CacheVal::Schema(s)) = self.cache.get(&key) {
            return Ok((Arc::clone(s), true));
        }
        let mut lo = SchemaLoadOptions::default();
        lo.max_depth = self.opts.max_depth.unwrap_or(lo.max_depth);
        lo.max_nodes = self.opts.max_nodes.unwrap_or(lo.max_nodes);
        let loaded = match dtag {
            0 => load_json_schema(sstr.as_bytes(), &lo, &EmptyResolver),
            1 => parse_ddl_schema_with_options(&sstr, &lo),
            _ => load_xsd_schema(sstr.as_bytes(), &lo, &EmptyResolver),
        }
        .map_err(|e| {
            let trimmed = sstr.trim();
            let looks_like_path = from_inline
                && !trimmed.contains('\n')
                && !trimmed.starts_with('{')
                && !trimmed.starts_with('<')
                && !trimmed.to_ascii_uppercase().starts_with("CREATE ")
                && (trimmed.contains('/')
                    || trimmed.ends_with(".json")
                    || trimmed.ends_with(".xsd")
                    || trimmed.ends_with(".sql")
                    || trimmed.ends_with(".ddl")
                    || trimmed.ends_with(".schema"));
            if looks_like_path {
                OpError::compile(format!(
                    "schema error: {e} (hint: '{val_k}' expects inline schema content; pass '{path_k}' to load a schema file from the workspace)"
                ))
            } else {
                OpError::compile(format!("schema error: {e}"))
            }
        })?;
        let arc = Arc::new(loaded);
        self.cache.insert(
            key,
            CacheVal::Schema(Arc::clone(&arc)),
            sstr.len() * 8 + 2048,
        );
        Ok((arc, false))
    }

    fn op_schema_check(&mut self, p: &SV) -> Result<SV, OpError> {
        let dtag = Self::parse_dialect(p, true)?;
        let (doc, cached) = self.load_schema_from_param(p, "schema", None, "schema_path", dtag)?;
        let (raw, fmt, _) = self.resolve_doc_input(p, "path", "format", false, false)?;
        let mut vo = ValidateOptions::default();
        vo.max_depth = self.opts.max_depth.unwrap_or(vo.max_depth);
        vo.max_steps = self
            .opts
            .max_steps
            .and_then(|v| usize::try_from(v).ok())
            .unwrap_or(vo.max_steps);
        vo.max_errors = self.opts.max_errors.unwrap_or(vo.max_errors);
        let mut sc = ValidateScratch::new();
        let rep =
            if fmt == F::Json && self.opts.max_depth.is_none() && self.opts.max_nodes.is_none() {
                validate_json_bytes(&doc, &raw, &vo, &mut sc)
            } else {
                let mut r = None;
                let ro = read_opts_from_cli(&self.opts);
                with_doc_tape::<(), StrErr>(&raw, fmt, &ro, |t, _| {
                    r = Some(validate_tape(&doc, t, &vo, &mut sc));
                    Ok(())
                })
                .map_err(|e| OpError::rt(e.0))?;
                r.ok_or_else(|| OpError::rt("empty document"))?
            };
        let findings = &rep.result.findings;
        let errs: Vec<SV> = rep
            .details
            .iter()
            .enumerate()
            .map(|(i, d)| {
                let msg = findings
                    .get(i)
                    .map_or("validation failed", |f| f.message.as_str());
                obj([
                    ss("instance_path", d.instance_path.as_str()),
                    ss("schema_path", d.schema_path.as_str()),
                    ss("rule", d.rule_id),
                    ss("message", msg),
                ])
            })
            .collect();
        Ok(obj([
            sb("valid", rep.valid),
            su("error_count", errs.len() as u64),
            sf("errors", SV::List(errs)),
            sb("cached", cached),
        ]))
    }

    fn op_schema_infer(&self, p: &SV) -> Result<SV, OpError> {
        let tgt = match Self::parse_dialect(p, false)? {
            0 => CodegenTarget::JsonSchema202012,
            _ => CodegenTarget::SqlDdl,
        };
        let (raw, fmt, _) = self.resolve_doc_input(p, "path", "format", false, false)?;
        let out = infer_schema_str(&raw, fmt, tgt, &self.opts).map_err(OpError::rt)?;
        let val = match (tgt, fjson::build(out.as_bytes())) {
            (CodegenTarget::JsonSchema202012, Ok(t)) => t.to_scalar(0),
            _ => SV::Utf8(out),
        };
        Ok(obj([sf("schema", val)]))
    }

    fn op_schema_impact(&mut self, p: &SV) -> Result<SV, OpError> {
        let dtag = Self::parse_dialect(p, true)?;
        let (mode, mode_s) = match s_str(p, "mode").unwrap_or("backward") {
            "backward" => (CompatMode::Backward, "backward"),
            "forward" => (CompatMode::Forward, "forward"),
            "full" => (CompatMode::Full, "full"),
            other => {
                return Err(OpError::invalid(format!(
                    "unknown impact mode '{other}' (expected backward, forward, full)"
                )));
            }
        };
        let (old_doc, _) =
            self.load_schema_from_param(p, "old_schema", Some("old"), "old_path", dtag)?;
        let (new_doc, _) =
            self.load_schema_from_param(p, "new_schema", Some("new"), "new_path", dtag)?;
        let rep = analyze_impact(&old_doc, &new_doc, mode, &SubsumptionOptions::default());
        let vstr = |v: CompatVerdict| match v {
            CompatVerdict::Compatible => "compatible",
            CompatVerdict::Breaking => "breaking",
            CompatVerdict::ReviewRequired => "review-required",
        };
        let findings: Vec<SV> = rep
            .findings
            .iter()
            .map(|f| {
                let mut fs = vec![
                    ss("pointer", f.pointer.as_str()),
                    ss("change_kind", f.change_kind.as_str()),
                    ss("classification", vstr(f.classification)),
                    ss("summary", f.summary.as_str()),
                ];
                if let SubsumptionVerdict::No(ce) = &f.verdict {
                    fs.push(ss("witness", ce.witness_json.as_str()));
                    fs.push(ss("violated_rule", ce.violated_rule.as_str()));
                    fs.push(ss("failing_path", ce.failing_path.as_str()));
                }
                s_obj(fs)
            })
            .collect();
        Ok(obj([
            ss("mode", mode_s),
            ss("verdict", vstr(rep.verdict)),
            sb("requires_data_scan", rep.migration.requires_data_scan),
            sf("findings", SV::List(findings)),
        ]))
    }
}

fn is_db_op(op: &str) -> bool {
    matches!(
        op,
        "db_status" | "db_query" | "db_get" | "db_put" | "db_delete" | "db_search" | "db_compact"
    )
}

fn dispatch_db_op(
    db: &Arc<DbEngine>,
    db_path: &str,
    max_response_bytes: usize,
    op: &str,
    p: &SV,
    tok: &dyn CancelToken,
) -> Result<SV, OpError> {
    match op {
        "db_status" => Ok(super::db::status_to_scalar(db_path, &db.status(), false)),
        "db_query" => op_db_query(db, max_response_bytes, p, tok),
        "db_get" => op_db_get(db, p),
        "db_put" => op_db_put(db, p),
        "db_delete" => op_db_delete(db, p),
        "db_search" => op_db_search(db, p),
        "db_compact" => op_db_compact(db, p),
        _ => Err(OpError(
            "UNKNOWN_OP",
            RPC_METHOD_NOT_FOUND,
            format!("unknown operation '{op}'"),
        )),
    }
}

fn estimate_scalar_bytes(v: &SV) -> usize {
    match v {
        SV::Utf8(s) => s.len() + 2,
        SV::Binary(b) => b.len() * 2 + 2,
        SV::List(xs) => {
            xs.iter()
                .map(|x| estimate_scalar_bytes(x) + 1)
                .sum::<usize>()
                + 2
        }
        SV::Struct(fs) => {
            fs.iter()
                .map(|(k, x)| k.len() + estimate_scalar_bytes(x) + 4)
                .sum::<usize>()
                + 2
        }
        SV::Variant(b) => b.len() + 4,
        _ => 16,
    }
}

fn op_db_query(
    db: &Arc<DbEngine>,
    max_response_bytes: usize,
    p: &SV,
    tok: &dyn CancelToken,
) -> Result<SV, OpError> {
    let sql = s_str(p, "sql")
        .or_else(|| s_str(p, "query"))
        .ok_or_else(|| OpError::invalid("missing required string field 'sql'"))?;
    let mut qe = attach_db_tables(QueryEngine::new(), Arc::clone(db)).map_err(OpError::rt)?;
    if let Some(pv) = s_get(p, "params") {
        match pv {
            SV::Null => {}
            SV::Struct(entries) => {
                for (k, v) in entries {
                    let name = k.strip_prefix('$').unwrap_or(k.as_ref());
                    qe = qe.with_param(name, v.clone());
                }
            }
            _ => {
                return Err(OpError::invalid(
                    "'params' must be a JSON object mapping parameter names to values",
                ));
            }
        }
    }
    let clk = MonotonicClock::new();
    let res = qe
        .query_sql(sql, &InlineExecutor, tok, &clk)
        .map_err(OpError::rt)?;
    let cols: Vec<SV> = res
        .column_names
        .iter()
        .map(|c| SV::Utf8(c.clone()))
        .collect();
    let mut est_bytes = cols.iter().map(estimate_scalar_bytes).sum::<usize>();
    let mut rows = Vec::new();
    for r in res.rows() {
        if tok.is_cancelled() {
            return Err(OpError::timeout());
        }
        let row_obj = s_obj(
            res.column_names
                .iter()
                .zip(r)
                .map(|(c, v)| sf(c, v))
                .collect(),
        );
        est_bytes = est_bytes.saturating_add(estimate_scalar_bytes(&row_obj));
        if est_bytes > max_response_bytes {
            return Err(OpError::rt(format!(
                "db_query result exceeds max response size ({max_response_bytes} bytes)"
            )));
        }
        rows.push(row_obj);
    }
    let count = rows.len() as u64;
    Ok(obj([
        sf("columns", SV::List(cols)),
        sf("rows", SV::List(rows)),
        su("row_count", count),
    ]))
}

fn op_db_get(db: &Arc<DbEngine>, p: &SV) -> Result<SV, OpError> {
    let table = s_str(p, "table")
        .ok_or_else(|| OpError::invalid("missing required string field 'table'"))?;
    let tx = db.begin_read().map_err(OpError::rt)?;
    let def = tx
        .table_def(table)
        .ok_or_else(|| OpError::rt(format!("table '{table}' not found")))?;
    let pk = ServerState::coerce_pk_vals(&def, p)?;
    match tx.get(table, &pk).map_err(OpError::rt)? {
        Some(row) => Ok(obj([
            sb("found", true),
            sf("row", ServerState::row_vec_to_obj(&def, row)),
        ])),
        None => Ok(obj([sb("found", false), sf("row", SV::Null)])),
    }
}

fn op_db_put(db: &Arc<DbEngine>, p: &SV) -> Result<SV, OpError> {
    let table = s_str(p, "table")
        .ok_or_else(|| OpError::invalid("missing required string field 'table'"))?;
    let row_field = s_get(p, "row");
    let rows_field = s_get(p, "rows");
    if row_field.is_some() && rows_field.is_some() {
        return Err(OpError::invalid("specify either 'row' or 'rows', not both"));
    }
    if row_field.is_none() && rows_field.is_none() {
        return Err(OpError::invalid(
            "missing required field 'row' (or 'rows' array)",
        ));
    }
    let mut tx = db.begin_write().map_err(OpError::rt)?;
    let def = tx
        .table_def(table)
        .ok_or_else(|| OpError::rt(format!("table '{table}' not found")))?;
    let mut rows = Vec::new();
    if let Some(rv) = row_field {
        rows.push(ServerState::scalar_to_row_vec(&def, rv)?);
    } else if let Some(rv) = rows_field {
        let SV::List(list) = rv else {
            return Err(OpError::invalid("'rows' must be a JSON array of rows"));
        };
        if list.is_empty() {
            tx.abort();
            let seq = db.status().published_commit_seq;
            return Ok(obj([su("commit_seq", seq), su("written", 0)]));
        }
        for item in list {
            rows.push(ServerState::scalar_to_row_vec(&def, item)?);
        }
    }
    let written = rows.len() as u64;
    for row in rows {
        tx.put(table, row).map_err(OpError::rt)?;
    }
    let seq = tx.commit().map_err(OpError::rt)?;
    Ok(obj([su("commit_seq", seq), su("written", written)]))
}

fn op_db_delete(db: &Arc<DbEngine>, p: &SV) -> Result<SV, OpError> {
    let table = s_str(p, "table")
        .ok_or_else(|| OpError::invalid("missing required string field 'table'"))?;
    let mut tx = db.begin_write().map_err(OpError::rt)?;
    let def = tx
        .table_def(table)
        .ok_or_else(|| OpError::rt(format!("table '{table}' not found")))?;
    let pk = ServerState::coerce_pk_vals(&def, p)?;
    let existed = tx.get(table, &pk).map_err(OpError::rt)?.is_some();
    if !existed {
        tx.abort();
        let seq = db.status().published_commit_seq;
        return Ok(obj([su("commit_seq", seq)]));
    }
    tx.delete(table, &pk).map_err(OpError::rt)?;
    let seq = tx.commit().map_err(OpError::rt)?;
    Ok(obj([su("commit_seq", seq)]))
}

fn op_db_search(db: &Arc<DbEngine>, p: &SV) -> Result<SV, OpError> {
    let table = s_str(p, "table")
        .ok_or_else(|| OpError::invalid("missing required string field 'table'"))?;
    let index = s_str(p, "index")
        .ok_or_else(|| OpError::invalid("missing required string field 'index'"))?;
    let query = s_str(p, "query")
        .ok_or_else(|| OpError::invalid("missing required string field 'query'"))?;
    let mut sopts = SearchOptions::default();
    if let Some(lim) = s_u64(p, "limit")? {
        sopts.limit =
            Some(usize::try_from(lim).map_err(|_| OpError::invalid("'limit' is out of range"))?);
    }
    let tx = db.begin_read().map_err(OpError::rt)?;
    let def = tx
        .table_def(table)
        .ok_or_else(|| OpError::rt(format!("table '{table}' not found")))?;
    let hits = tx
        .search(table, index, query, &sopts)
        .map_err(OpError::rt)?;
    let count = hits.len() as u64;
    let hit_vals: Vec<SV> = hits
        .into_iter()
        .map(|h| {
            obj([
                sf("pk", SV::List(h.pk)),
                sf("score", SV::Float64(h.score)),
                sf("row", ServerState::row_vec_to_obj(&def, h.row)),
            ])
        })
        .collect();
    Ok(obj([sf("hits", SV::List(hit_vals)), su("count", count)]))
}

fn op_db_compact(db: &Arc<DbEngine>, p: &SV) -> Result<SV, OpError> {
    let stats = if let Some(b) = s_u64(p, "budget_bytes")? {
        let budget =
            usize::try_from(b).map_err(|_| OpError::invalid("'budget_bytes' is out of range"))?;
        db.step_maintenance(budget).map_err(OpError::rt)?
    } else {
        db.compact_all().map_err(OpError::rt)?
    };
    Ok(obj([
        su("flushed_rows", stats.flushed_rows),
        su("merged_segments", stats.merged_segments as u64),
        su("reclaimed_pages", stats.reclaimed_pages),
        su("vlog_relocated_bytes", stats.vlog_relocated_bytes),
        su("unlinked_files", stats.unlinked_files as u64),
    ]))
}

fn parse_req_obj(opts: &CliOptions, payload: &[u8], rpc: bool) -> Result<Option<SV>, String> {
    let t = payload.trim_ascii();
    if t.is_empty() {
        return Ok(None);
    }
    let req = parse_json_tape(t, opts)
        .map_err(|e| {
            if rpc {
                rpc_err(SV::Null, RPC_PARSE_ERROR, &format!("Parse error: {e}"))
            } else {
                serve_err(None, "PARSE_ERROR", format!("invalid JSON request: {e}"))
            }
        })?
        .to_scalar(0);
    if matches!(req, SV::Struct(_)) {
        return Ok(Some(req));
    }
    Err(if rpc {
        rpc_err(
            SV::Null,
            RPC_INVALID_REQUEST,
            "Invalid Request: expected JSON object",
        )
    } else {
        serve_err(None, "INVALID_REQUEST", "request must be a JSON object")
    })
}

fn parse_rpc_envelope<'a>(
    req: &'a SV,
    empty: &'a SV,
) -> Result<(Option<SV>, &'a str, &'a SV), String> {
    let inv = |id, m| Err(rpc_err(id, RPC_INVALID_REQUEST, m));
    if s_str(req, "jsonrpc") != Some("2.0") {
        return inv(SV::Null, "Invalid Request: 'jsonrpc' must be \"2.0\"");
    }
    let id = s_get(req, "id").cloned();
    let bad_id = |v: &SV| {
        !matches!(
            v,
            SV::Utf8(_) | SV::Int64(_) | SV::UInt64(_) | SV::Float64(_)
        )
    };
    if id.as_ref().is_some_and(bad_id) {
        return inv(SV::Null, "Invalid Request: 'id' must be a string or number");
    }
    let id0 = id.clone().unwrap_or(SV::Null);
    let Some(method) = s_str(req, "method") else {
        return inv(id0, "Invalid Request: missing string 'method'");
    };
    let params = opt_obj(
        req,
        "params",
        empty,
        &id0,
        "Invalid params: expected object",
    )?;
    Ok((id, method, params))
}

fn handle_serve_line_locked(
    srv: &Mutex<ServerState>,
    opts: &CliOptions,
    line: &[u8],
    req_timeout: Option<Duration>,
) -> Option<String> {
    let req = match parse_req_obj(opts, line, false) {
        Ok(Some(r)) => r,
        Ok(None) => return None,
        Err(e) => return Some(e),
    };
    let is_rpc = s_get(&req, "jsonrpc").is_some() || s_get(&req, "method").is_some();
    if is_rpc {
        let empty = s_obj(Vec::new());
        let (id, method, params) = match parse_rpc_envelope(&req, &empty) {
            Ok(v) => v,
            Err(e) => return Some(e),
        };
        let id0 = id.clone().unwrap_or(SV::Null);
        let res = if is_db_op(method) {
            let deadline = req_timeout.map(|d| Instant::now() + d);
            let ctx = {
                let mut g = srv.lock().unwrap_or_else(|e| e.into_inner());
                g.total_requests += 1;
                g.req_db().map(|(db, p)| (db, p, g.max_file_bytes))
            };
            let tok = DeadlineToken(deadline);
            match ctx {
                Ok((db, db_path, max_resp)) => {
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        Err(OpError::timeout())
                    } else {
                        let out = dispatch_db_op(&db, &db_path, max_resp, method, params, &tok);
                        if deadline.is_some_and(|d| Instant::now() >= d) {
                            Err(OpError::timeout())
                        } else {
                            out
                        }
                    }
                }
                Err(e) => Err(e),
            }
        } else {
            let mut g = srv.lock().unwrap_or_else(|e| e.into_inner());
            g.dispatch(method, params, req_timeout)
        };
        let resp = match res {
            Ok(val) => rpc_ok(id0, val),
            Err(e) => rpc_err(id0, e.1, &e.2),
        };
        return id.map(|_| resp);
    }
    let id = s_get(&req, "id").cloned();
    let Some(op) = s_str(&req, "op") else {
        return Some(serve_err(
            id,
            "INVALID_REQUEST",
            "missing required string field 'op'",
        ));
    };
    let res = if is_db_op(op) {
        let deadline = req_timeout.map(|d| Instant::now() + d);
        let ctx = {
            let mut g = srv.lock().unwrap_or_else(|e| e.into_inner());
            g.total_requests += 1;
            g.req_db().map(|(db, p)| (db, p, g.max_file_bytes))
        };
        let tok = DeadlineToken(deadline);
        match ctx {
            Ok((db, db_path, max_resp)) => {
                if deadline.is_some_and(|d| Instant::now() >= d) {
                    Err(OpError::timeout())
                } else {
                    let out = dispatch_db_op(&db, &db_path, max_resp, op, &req, &tok);
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        Err(OpError::timeout())
                    } else {
                        out
                    }
                }
            }
            Err(e) => Err(e),
        }
    } else {
        let mut g = srv.lock().unwrap_or_else(|e| e.into_inner());
        g.dispatch(op, &req, req_timeout)
    };
    Some(match res {
        Ok(res) => {
            let mut fs = id.map_or_else(Vec::new, |v| vec![sf("id", v)]);
            fs.push(sb("ok", true));
            match res {
                SV::Struct(r) => fs.extend(r),
                other => fs.push(sf("result", other)),
            }
            compact_json_scalar(&s_obj(fs))
        }
        Err(e) => serve_err(id, e.0, e.2),
    })
}

fn serve_stream_loop<R: Read, W: Write>(
    srv: &Mutex<ServerState>,
    r: R,
    mut w: W,
    limits: ServeLimits,
    mut on_before_read: impl FnMut(Option<Duration>),
) -> io::Result<()> {
    let deadline = limits.conn_timeout.map(|d| Instant::now() + d);
    let (max_req, opts) = {
        let g = srv.lock().unwrap_or_else(|e| e.into_inner());
        (g.max_request_bytes, g.opts.clone())
    };
    let mut br = BufReader::new(r);
    while !cancel::is_cancelled() && deadline.is_none_or(|d| Instant::now() < d) {
        on_before_read(effective_io_timeout(limits.idle_timeout, deadline));
        let resp = match read_bounded_line(&mut br, max_req, true) {
            Ok(ReadLineOutcome::Eof) => break,
            Ok(ReadLineOutcome::TooLarge) => {
                let msg = format!("request exceeds --max-request-bytes ({max_req})");
                Some(serve_err(None, "REQUEST_TOO_LARGE", msg))
            }
            Ok(ReadLineOutcome::Line(line)) => {
                if deadline.is_some_and(|d| Instant::now() >= d) {
                    break;
                }
                handle_serve_line_locked(srv, &opts, &line, limits.request_timeout)
            }
            Err(e) => {
                use io::ErrorKind as K;
                if matches!(e.kind(), K::Interrupted | K::WouldBlock | K::TimedOut) {
                    break;
                }
                return Err(e);
            }
        };
        if let Some(resp) = resp {
            writeln!(w, "{resp}")?;
            w.flush()?;
        }
    }
    Ok(())
}

#[cfg(unix)]
struct SocketCleanupGuard(PathBuf);
#[cfg(unix)]
impl Drop for SocketCleanupGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

#[cfg(unix)]
fn bind_unix_socket(
    sock_path: &str,
) -> Result<(std::os::unix::net::UnixListener, SocketCleanupGuard), E> {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    use std::os::unix::net::{UnixListener, UnixStream};

    const MAX_SUN_PATH: usize = if cfg!(target_os = "linux") { 107 } else { 103 };
    let serr = |m: String| E::usage(format!("stury: {sock_path}: {m}"));
    if sock_path.len() > MAX_SUN_PATH {
        return Err(serr(format!(
            "Unix socket path exceeds platform sun_path limit ({MAX_SUN_PATH} bytes)"
        )));
    }
    let path = Path::new(sock_path);
    if let Ok(meta) = std::fs::symlink_metadata(path) {
        if !meta.file_type().is_socket() {
            return Err(serr("path already exists and is not a Unix socket".into()));
        }
        if UnixStream::connect(path).is_ok() {
            return Err(serr(
                "Unix socket is already in use by a live server".into(),
            ));
        }
        std::fs::remove_file(path)
            .map_err(|e| serr(format!("failed to remove stale Unix socket: {e}")))?;
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut bound = None;
    for attempt in 1u64..=8 {
        let t = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos() as u64);
        let mut z =
            t ^ (u64::from(std::process::id()) << 32) ^ attempt.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        let n = z ^ (z >> 31);
        let mut tmp = parent.join(format!(".s{:08x}", n as u32));
        if tmp.as_os_str().as_bytes().len() > MAX_SUN_PATH {
            tmp = parent.join(format!(".{:04x}", n as u16));
        }
        if tmp.as_os_str().as_bytes().len() > MAX_SUN_PATH {
            return Err(serr(format!(
                "parent path too long for Unix socket temp bind (limit {MAX_SUN_PATH} bytes)"
            )));
        }
        match UnixListener::bind(&tmp) {
            Ok(l) => {
                bound = Some((l, tmp));
                break;
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(E::usage(format!(
                    "stury: failed to bind Unix socket '{sock_path}': {e}"
                )));
            }
        }
    }
    let (listener, tmp) = bound.ok_or_else(|| {
        E::usage(format!(
            "stury: failed to allocate temp socket for '{sock_path}'"
        ))
    })?;
    let mut guard = SocketCleanupGuard(tmp.clone());
    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))
        .map_err(|e| E::rt_at(sock_path, e))?;
    std::fs::rename(&tmp, path).map_err(|e| {
        E::usage(format!(
            "stury: failed to publish Unix socket '{sock_path}': {e}"
        ))
    })?;
    guard.0 = path.to_path_buf();
    listener
        .set_nonblocking(true)
        .map_err(|e| E::rt_at(sock_path, e))?;
    Ok((listener, guard))
}

#[cfg(unix)]
fn run_serve_unix_socket(o: &CliOptions, sock_path: &str, limits: ServeLimits) -> Res {
    let mut state = ServerState::new(o);
    if let Some(ref db_dir) = o.serve_db {
        state.open_warm_db(db_dir)?;
    }
    let (listener, _cleanup) = bind_unix_socket(sock_path)?;
    let (srv, active) = (Arc::new(Mutex::new(state)), Arc::new(AtomicUsize::new(0)));
    while !cancel::is_cancelled() {
        match listener.accept() {
            Ok((mut stream, _)) => {
                let Some(guard) = try_acquire_conn(&active, limits.max_conns) else {
                    let _ = stream.set_nonblocking(true);
                    let mut peek = [0u8; 8];
                    let is_http = stream
                        .read(&mut peek)
                        .ok()
                        .is_some_and(|n| HTTP_PREFIXES.iter().any(|m| peek[..n].starts_with(m)));
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
                    let reply = format_overload_reply(is_http);
                    let _ = stream
                        .write_all(reply.as_bytes())
                        .and_then(|()| stream.flush());
                    continue;
                };
                let srv_c = Arc::clone(&srv);
                let run = move || {
                    let _g = guard;
                    let _ = stream.set_nonblocking(false);
                    if let Ok(writer) = stream.try_clone() {
                        let ctrl = stream.try_clone().ok();
                        let _ = serve_stream_loop(&srv_c, stream, writer, limits, |t| {
                            if let Some(ref s) = ctrl {
                                let _ = s.set_read_timeout(t);
                                let _ = s.set_write_timeout(t);
                            }
                        });
                    }
                };
                if limits.max_conns <= 1 {
                    run();
                } else {
                    let _ = std::thread::Builder::new()
                        .name("stury-serve-conn".into())
                        .spawn(run);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(15))
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => break,
            Err(e) => return Err(E::rt_at(sock_path, e)),
        }
    }
    Ok(RunExit::Code(EXIT_OK))
}

#[cfg(not(unix))]
fn run_serve_unix_socket(_o: &CliOptions, _sock_path: &str, _limits: ServeLimits) -> Res {
    Err(E::usage(
        "stury: --socket is only supported on Unix (use --stdio on this platform)",
    ))
}

pub(crate) fn run_serve(o: &CliOptions) -> Res {
    let def = ServeLimits::default();
    let limits = ServeLimits {
        conn_timeout: o
            .serve_conn_timeout
            .map(Duration::from_secs)
            .or(def.conn_timeout),
        idle_timeout: match o.serve_idle_timeout {
            Some(0) => None,
            Some(s) => Some(Duration::from_secs(s)),
            None => def.idle_timeout,
        },
        request_timeout: o
            .serve_request_timeout
            .map(Duration::from_secs)
            .or(def.request_timeout),
        max_conns: o.serve_max_conns.unwrap_or(def.max_conns),
    };
    run_serve_with_limits(o, limits)
}

pub(crate) fn run_serve_with_limits(o: &CliOptions, limits: ServeLimits) -> Res {
    if let Some(ref sock) = o.serve_socket {
        return run_serve_unix_socket(o, sock, limits);
    }
    let (active, stdin, stdout) = (Arc::new(AtomicUsize::new(0)), io::stdin(), io::stdout());
    let mut out = stdout.lock();
    let Some(_guard) = try_acquire_conn(&active, limits.max_conns) else {
        let _ = out
            .write_all(format_overload_reply(false).as_bytes())
            .and_then(|()| out.flush());
        return Ok(RunExit::Code(EXIT_OK));
    };
    let mut state = ServerState::new(o);
    if let Some(ref db_dir) = o.serve_db {
        state.open_warm_db(db_dir)?;
    }
    let srv = Mutex::new(state);
    match serve_stream_loop(&srv, stdin.lock(), out, limits, |_| {}) {
        Ok(()) => Ok(RunExit::Code(EXIT_OK)),
        Err(e) if e.kind() == io::ErrorKind::BrokenPipe => Ok(RunExit::BrokenPipe),
        Err(e) => Err(E::rt_at("serve", e)),
    }
}

// ============================================================================
// Model Context Protocol (MCP) JSON-RPC 2.0 Server (`stury mcp` / `--mcp`)
// ============================================================================

const MCP_TOOLS_JSON: &str = r#"{"tools":[
{"name":"stury_query","description":"Query structured or tabular data (JSON, YAML, TOML, XML, CSV, Parquet, NDJSON, etc.) using jq, sq, sql, jsonpath, xpath, or css.","inputSchema":{"type":"object","properties":{"filter":{"type":"string","description":"Query expression (in sql, primary input is table '_' or 'input'; in sq, root is 'input'; in jq, exact 64-bit ints are preserved)"},"lang":{"type":"string","enum":["jq","sq","sql","jsonpath","xpath","css"],"description":"Query language (default: jq, or defaults.query_lang in stury.toml)"},"data":{"description":"Inline input document (JSON value or raw formatted text)"},"raw":{"type":"string","description":"Optional inline raw formatted document text"},"path":{"type":"string","description":"Workspace-jailed file path to read (format auto-detected from extension/content; supports JSON, YAML, TOML, XML, CSV, Parquet, NDJSON, etc.)"},"format":{"type":"string","description":"Input format name (default: json or inferred from path)"},"xpath_ns":{"type":"object","additionalProperties":{"type":"string"},"description":"Optional XML namespace bindings for xpath/css queries (e.g. {\"a\": \"http://www.w3.org/2005/Atom\"})"},"to":{"type":"string","description":"Optional output format name (e.g. 'json' to return formatted string preserving exact 64-bit integers in JS clients)"}},"required":["filter"]}},
{"name":"stury_validate","description":"Validate structured data syntax (JSON, YAML, TOML, JSONC, XML, CSV, etc.) inline or from a workspace path. For JSON Schema / DDL / XSD validation, use stury_schema_check (with schema_path for files).","inputSchema":{"type":"object","properties":{"data":{"description":"Inline input document text or JSON value"},"path":{"type":"string","description":"Workspace-jailed file path to validate"},"format":{"type":"string","description":"Format name (default: json or inferred from path)"}}}},
{"name":"stury_convert","description":"Convert structured data between formats (JSON, YAML, TOML, XML, CSV, etc.) inline or from a workspace path.","inputSchema":{"type":"object","properties":{"data":{"description":"Inline input document text or JSON value"},"path":{"type":"string","description":"Workspace-jailed source file path"},"from":{"type":"string","description":"Source format name (default: json or inferred from path)"},"to":{"type":"string","description":"Target format name (default: json)"},"compact":{"type":"boolean","description":"Compact single-line output"},"sort_keys":{"type":"boolean","description":"Sort object keys alphabetically"}},"required":["to"]}},
{"name":"stury_diff","description":"Compute semantic structural diff or RFC 6902 JSON Patch between two inline documents or workspace paths.","inputSchema":{"type":"object","properties":{"old":{"description":"Original inline document"},"new":{"description":"Updated inline document"},"old_path":{"type":"string","description":"Workspace-jailed path to original document"},"new_path":{"type":"string","description":"Workspace-jailed path to updated document"},"format":{"type":"string","description":"Document format (default: json or inferred from paths)"},"key":{"type":"string","description":"Primary-key field for object array matching"},"emit_patch":{"type":"boolean","description":"Include RFC 6902 JSON Patch string"}}}},
{"name":"stury_edit","description":"Losslessly edit configs, markup, or spreadsheets (YAML, TOML, JSON/JSONC/JSON5, HCL, XML, HTML, INI, Dotenv, Properties, Lua, XLSX, ODS) preserving comments and untouched formatting.","inputSchema":{"type":"object","properties":{"data":{"description":"Inline source document text"},"path":{"type":"string","description":"Workspace-jailed file path to edit"},"format":{"type":"string","description":"Document format (inferred from path if omitted)"},"filter":{"type":"string","description":"Edit script: dot-path ('.a.b = 1 | del(.c) | rename(.old; \"new\") | add(.arr[0]; 9)') OR sq update using 'input.' root ('set input.a = 1; insert k = true after input.a; drop input.b; move input.x before input.y; for r in input.items where ... { set r.v = 1 }'). Do not mix dot-path and sq verbs in one script."},"patch":{"description":"RFC 6902 JSON Patch array or JSON string"},"merge_patch":{"description":"RFC 7396 JSON Merge Patch object or JSON string"},"sheet":{"type":"string","description":"Target worksheet name or 0-based index for XLSX/ODS"},"create":{"type":"boolean","description":"Create missing intermediate keys when setting a path"},"verify":{"type":"boolean","description":"Verify post-edit parse/idempotence"},"edit_anchors":{"type":"boolean","description":"Allow unsharing YAML anchors/aliases (set true to edit through *alias without mutating the anchor)"},"in_place":{"type":"boolean","description":"Atomically write changes back to 'path'"},"dry_run":{"type":"boolean","description":"Preview unified diff without writing to disk"}}}},
{"name":"stury_patch","description":"Apply an RFC 6902 JSON Patch or RFC 7396 JSON Merge Patch losslessly to inline data or a workspace file.","inputSchema":{"type":"object","properties":{"data":{"description":"Inline source document text"},"path":{"type":"string","description":"Workspace-jailed file path to patch"},"format":{"type":"string","description":"Document format (inferred from path if omitted)"},"patch":{"description":"RFC 6902 JSON Patch array or JSON string"},"merge_patch":{"description":"RFC 7396 JSON Merge Patch object or JSON string"},"sheet":{"type":"string","description":"Target worksheet name or 0-based index for XLSX/ODS"},"verify":{"type":"boolean","description":"Verify post-patch parse/idempotence"},"edit_anchors":{"type":"boolean","description":"Allow unsharing YAML anchors/aliases during patching"},"in_place":{"type":"boolean","description":"Atomically write patched result back to 'path'"},"dry_run":{"type":"boolean","description":"Preview unified diff without writing to disk"}}}},
{"name":"stury_merge","description":"Perform lossless semantic 3-way CST merge across base, ours, and theirs documents or workspace paths.","inputSchema":{"type":"object","properties":{"base":{"description":"Base revision inline text"},"ours":{"description":"Ours revision inline text"},"theirs":{"description":"Theirs revision inline text"},"base_path":{"type":"string","description":"Workspace-jailed path to base file"},"ours_path":{"type":"string","description":"Workspace-jailed path to ours file"},"theirs_path":{"type":"string","description":"Workspace-jailed path to theirs file"},"format":{"type":"string","description":"Document format (inferred from paths if omitted)"},"strategy":{"type":"string","enum":["strict","ours","theirs","conflict-markers"],"description":"Conflict resolution strategy (default: strict)"},"diff3":{"type":"boolean","description":"Include base section in conflict markers"},"key":{"type":"string","description":"Primary-key field for keyed object array merging"},"in_place":{"type":"boolean","description":"Atomically write merged output back to 'ours_path'"},"dry_run":{"type":"boolean","description":"Preview unified diff without writing to disk"}}}},
{"name":"stury_inspect","description":"Inspect format, byte size, root structure, and keys/rows of an inline document or workspace file (including CSV and Parquet).","inputSchema":{"type":"object","properties":{"data":{"description":"Inline document text or JSON value"},"path":{"type":"string","description":"Workspace-jailed file path to inspect"},"format":{"type":"string","description":"Optional explicit format name"}}}},
{"name":"stury_schema_check","description":"Validate a document against a JSON Schema, SQL DDL, or XSD schema. Use schema_path for workspace schema files and schema for inline schema content.","inputSchema":{"type":"object","properties":{"schema":{"description":"Inline schema document content (JSON Schema object/text, DDL, or XSD) — NOT a file path"},"schema_path":{"type":"string","description":"Workspace-jailed path to schema file (e.g. 'schemas/app.schema.json')"},"data":{"description":"Inline instance document to validate"},"path":{"type":"string","description":"Workspace-jailed path to instance document"},"format":{"type":"string","description":"Instance format (default: json or inferred from path)"},"dialect":{"type":"string","enum":["json-schema","sql-ddl","xsd"],"description":"Schema dialect (default: json-schema)"}}}},
{"name":"stury_schema_infer","description":"Infer a JSON Schema or SQL DDL from sample structured data (inline or workspace path).","inputSchema":{"type":"object","properties":{"data":{"description":"Inline sample document or NDJSON stream"},"path":{"type":"string","description":"Workspace-jailed sample file path"},"format":{"type":"string","description":"Input format (default: json or inferred from path)"},"dialect":{"type":"string","enum":["json-schema","sql-ddl"],"description":"Output schema dialect (default: json-schema)"}}}},
{"name":"stury_schema_impact","description":"Check formal schema compatibility and synthesize verified breaking-change counterexample witnesses. Use old_path/new_path for workspace schema files.","inputSchema":{"type":"object","properties":{"old_schema":{"description":"Old schema inline content (JSON Schema, DDL, or XSD) — NOT a file path"},"new_schema":{"description":"New schema inline content (JSON Schema, DDL, or XSD) — NOT a file path"},"old_path":{"type":"string","description":"Workspace-jailed path to old schema file"},"new_path":{"type":"string","description":"Workspace-jailed path to new schema file"},"dialect":{"type":"string","enum":["json-schema","sql-ddl","xsd"],"description":"Schema dialect (default: json-schema)"},"mode":{"type":"string","enum":["backward","forward","full"],"description":"Compatibility direction (default: backward)"}}}}
]}"#;

fn handle_mcp_tool_call(srv: &mut ServerState, id: SV, params: &SV) -> String {
    let Some(name) = s_str(params, "name") else {
        return rpc_err(id, RPC_INVALID_PARAMS, "tools/call requires string 'name'");
    };
    let empty = s_obj(Vec::new());
    let args = match opt_obj(
        params,
        "arguments",
        &empty,
        &id,
        "tools/call 'arguments' must be an object",
    ) {
        Ok(a) => a,
        Err(e) => return e,
    };
    let op = match name {
        "stury_query" => "query",
        "stury_validate" => "validate",
        "stury_convert" => "convert",
        "stury_diff" => "diff",
        "stury_edit" => "edit",
        "stury_patch" => "patch",
        "stury_merge" => "merge",
        "stury_inspect" => "inspect",
        "stury_schema_check" => "schema.check",
        "stury_schema_infer" => "schema.infer",
        "stury_schema_impact" => "schema.impact",
        u => return rpc_err(id, RPC_INVALID_PARAMS, &format!("unknown tool '{u}'")),
    };
    match srv.dispatch(op, args, None) {
        Ok(res) => mcp_text(id, compact_json_scalar(&res), false),
        Err(e) if e.1 == RPC_INVALID_PARAMS && e.0 == "INVALID_REQUEST" => {
            rpc_err(id, RPC_INVALID_PARAMS, &e.2)
        }
        Err(e) => mcp_text(id, e.2, true),
    }
}

fn handle_mcp_message(srv: &mut ServerState, payload: &[u8]) -> Option<String> {
    let req = match parse_req_obj(&srv.opts, payload, true) {
        Ok(Some(r)) => r,
        Ok(None) => return None,
        Err(e) => return Some(e),
    };
    let empty = s_obj(Vec::new());
    let (id, method, params) = match parse_rpc_envelope(&req, &empty) {
        Ok(v) => v,
        Err(e) => return Some(e),
    };
    if method.starts_with("notifications/") || id.is_none() {
        return None;
    }
    let id = id.unwrap();
    Some(match method {
        "initialize" => {
            let rv = s_str(params, "protocolVersion").unwrap_or(DEFAULT_MCP_VERSION);
            let proto = SUPPORTED_MCP_VERSIONS
                .iter()
                .copied()
                .find(|&v| v == rv)
                .unwrap_or(DEFAULT_MCP_VERSION);
            let caps = obj([sf("tools", s_obj(Vec::new()))]);
            let info = obj([ss("name", "stury"), ss("version", VERSION)]);
            rpc_ok(
                id,
                obj([
                    ss("protocolVersion", proto),
                    sf("capabilities", caps),
                    sf("serverInfo", info),
                ]),
            )
        }
        "ping" => rpc_ok(id, s_obj(Vec::new())),
        "tools/list" => {
            let list = fjson::build(MCP_TOOLS_JSON.as_bytes()).map_or_else(
                |_| obj([sf("tools", SV::List(Vec::new()))]),
                |t| t.to_scalar(0),
            );
            rpc_ok(id, list)
        }
        "tools/call" => handle_mcp_tool_call(srv, id, params),
        other => rpc_err(
            id,
            RPC_METHOD_NOT_FOUND,
            &format!("Method not found: '{other}'"),
        ),
    })
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum McpFraming {
    Newline,
    ContentLength,
}
enum McpRead {
    Eof,
    Msg(Vec<u8>, McpFraming),
    Err(String, McpFraming),
}

fn parse_cl_header(line: &[u8]) -> Option<Result<usize, ()>> {
    let c = memchr::memchr(b':', line)?;
    line[..c].eq_ignore_ascii_case(b"content-length").then(|| {
        std::str::from_utf8(&line[c + 1..]).map_or(Err(()), |s| s.trim().parse().map_err(|_| ()))
    })
}

fn read_mcp_message<R: BufRead>(r: &mut R, max_bytes: usize) -> io::Result<McpRead> {
    let err = |m: String, fr| Ok(McpRead::Err(m, fr));
    let too_big = |fr| {
        err(
            format!("Request exceeds --max-request-bytes ({max_bytes})"),
            fr,
        )
    };
    let bad_hdr = || {
        err(
            "Invalid Content-Length header".into(),
            McpFraming::ContentLength,
        )
    };
    loop {
        let line = match read_bounded_line(r, max_bytes, true)? {
            ReadLineOutcome::Eof => return Ok(McpRead::Eof),
            ReadLineOutcome::TooLarge => return too_big(McpFraming::Newline),
            ReadLineOutcome::Line(l) => l,
        };
        let t = line.trim_ascii();
        if t.is_empty() {
            continue;
        }
        let is_hdr = memchr::memchr(b':', t).is_some_and(|c| {
            c > 0
                && t[..c]
                    .iter()
                    .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        });
        if !is_hdr {
            return Ok(McpRead::Msg(line, McpFraming::Newline));
        }
        let (mut cl, mut bad, mut hdrs) = (None, false, 1usize);
        let apply = |h: &[u8], cl: &mut Option<usize>, bad: &mut bool| {
            if let Some(res) = parse_cl_header(h) {
                match res {
                    Ok(n) if cl.is_none() || *cl == Some(n) => *cl = Some(n),
                    _ => *bad = true,
                }
            }
        };
        apply(t, &mut cl, &mut bad);
        loop {
            match read_bounded_line(r, 8192, true)? {
                ReadLineOutcome::Eof => return Ok(McpRead::Eof),
                ReadLineOutcome::TooLarge => bad = true,
                ReadLineOutcome::Line(h) if h.trim_ascii().is_empty() => break,
                ReadLineOutcome::Line(h) => {
                    hdrs += 1;
                    if hdrs > MAX_MCP_HEADERS {
                        return bad_hdr();
                    }
                    apply(h.trim_ascii(), &mut cl, &mut bad);
                }
            }
        }
        let Some(clen) = cl.filter(|_| !bad) else {
            return bad_hdr();
        };
        if clen > max_bytes {
            if io::copy(&mut r.take(clen as u64), &mut io::sink())? < clen as u64 {
                return Ok(McpRead::Eof);
            }
            return too_big(McpFraming::ContentLength);
        }
        let mut body = Vec::with_capacity(clen.min(4096));
        r.take(clen as u64).read_to_end(&mut body)?;
        return Ok(if body.len() < clen {
            McpRead::Eof
        } else {
            McpRead::Msg(body, McpFraming::ContentLength)
        });
    }
}

pub(crate) fn run_mcp(o: &CliOptions) -> Res {
    let mut srv = ServerState::new(o);
    let (stdin, stdout) = (io::stdin(), io::stdout());
    let (mut br, mut bw) = (BufReader::new(stdin.lock()), stdout.lock());
    while !cancel::is_cancelled() {
        let out = match read_mcp_message(&mut br, srv.max_request_bytes) {
            Ok(McpRead::Eof) => break,
            Ok(McpRead::Err(m, fr)) => Some((rpc_err(SV::Null, RPC_INVALID_REQUEST, &m), fr)),
            Ok(McpRead::Msg(body, fr)) => handle_mcp_message(&mut srv, &body).map(|r| (r, fr)),
            Err(e) => {
                if matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::UnexpectedEof
                ) {
                    break;
                }
                return Err(E::rt_at("mcp", e));
            }
        };
        if let Some((resp, fr)) = out {
            let wres = match fr {
                McpFraming::Newline => writeln!(bw, "{resp}"),
                McpFraming::ContentLength => {
                    write!(bw, "Content-Length: {}\r\n\r\n{resp}", resp.len())
                }
            }
            .and_then(|()| bw.flush());
            if let Err(e) = wres {
                return if e.kind() == io::ErrorKind::BrokenPipe {
                    Ok(RunExit::BrokenPipe)
                } else {
                    Err(E::rt_at("mcp", e))
                };
            }
        }
    }
    Ok(RunExit::Code(EXIT_OK))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn serve_limits_default_and_conn_limiter() {
        let def = ServeLimits::default();
        assert_eq!(def.conn_timeout, None);
        assert_eq!(def.idle_timeout, Some(DEFAULT_SOCKET_TIMEOUT));
        assert_eq!(def.request_timeout, None);
        assert_eq!(def.max_conns, DEFAULT_MAX_CONNS);

        let active = Arc::new(AtomicUsize::new(0));
        let g1 = try_acquire_conn(&active, 2).expect("slot 1");
        let g2 = try_acquire_conn(&active, 2).expect("slot 2");
        assert!(
            try_acquire_conn(&active, 2).is_none(),
            "slot 3 must be rejected"
        );
        drop(g1);
        let g3 = try_acquire_conn(&active, 2).expect("slot freed after drop");
        drop((g2, g3));
        assert_eq!(active.load(Ordering::Acquire), 0);

        let rpc = format_overload_reply(false);
        assert!(
            rpc.contains("-32000") && rpc.contains("overloaded"),
            "{rpc}"
        );
        let http = format_overload_reply(true);
        assert!(
            http.starts_with("HTTP/1.1 503 Service Unavailable"),
            "{http}"
        );
        assert!(http.contains("-32000"), "{http}");
    }

    #[test]
    fn serve_request_and_conn_timeout_enforcement() {
        let opts = CliOptions::default();
        let srv = Mutex::new(ServerState::new(&opts));

        let req =
            b"{\"id\":1,\"op\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n";
        let mut out = Vec::new();
        let limits = ServeLimits {
            request_timeout: Some(Duration::ZERO),
            ..Default::default()
        };
        serve_stream_loop(&srv, &req[..], &mut out, limits, |_| {}).unwrap();
        let s = String::from_utf8(out).unwrap();
        assert!(s.contains("REQUEST_TIMEOUT") && s.contains("-32001"), "{s}");

        let mut out2 = Vec::new();
        let conn_lim = ServeLimits {
            conn_timeout: Some(Duration::ZERO),
            ..Default::default()
        };
        serve_stream_loop(&srv, &req[..], &mut out2, conn_lim, |_| {}).unwrap();
        assert!(out2.is_empty());

        let soon = Instant::now() + Duration::from_millis(50);
        let eff = effective_io_timeout(Some(Duration::from_secs(30)), Some(soon)).unwrap();
        assert!(eff <= Duration::from_millis(60), "{eff:?}");
    }

    #[test]
    fn serve_db_stdio_roundtrip() {
        use stury::host::{OsStoreVfs, os_seed};
        use stury::model::columnar::LogicalType;
        use stury::ops::store::{ColumnSpec, DbOptions, IndexKind};

        let base = std::env::temp_dir().join(format!("stury-serve-db-{:016x}", os_seed()));
        std::fs::create_dir_all(&base).unwrap();
        {
            let vfs = Arc::new(OsStoreVfs::new(base.clone()));
            let db = DbEngine::open(vfs, DbOptions::read_write()).unwrap();
            let mut w = db.begin_write().unwrap();
            w.create_table(
                "docs",
                vec![
                    ColumnSpec {
                        name: "id".into(),
                        logical_type: LogicalType::Int64,
                        nullable: false,
                    },
                    ColumnSpec {
                        name: "title".into(),
                        logical_type: LogicalType::Utf8,
                        nullable: false,
                    },
                    ColumnSpec {
                        name: "body".into(),
                        logical_type: LogicalType::Utf8,
                        nullable: true,
                    },
                ],
                vec![0],
            )
            .unwrap();
            w.create_index("docs", "idx_docs_text", vec![1, 2], IndexKind::Search)
                .unwrap();
            w.commit().unwrap();
            db.close().unwrap();
        }

        let db_str = base.to_string_lossy().into_owned();
        let opts = CliOptions::default();
        let mut state = ServerState::new(&opts);
        state.open_warm_db(&db_str).unwrap();
        let srv = Mutex::new(state);

        let requests = concat!(
            r#"{"id":1,"op":"db_put","table":"docs","row":{"id":1,"title":"Rust guide","body":"zero unsafe storage engine"}}"#,
            "\n",
            r#"{"id":2,"op":"db_put","table":"docs","row":{"id":2,"title":"SQL manual","body":"vectorized query planner"}}"#,
            "\n",
            r#"{"id":3,"op":"db_get","table":"docs","pk":1}"#,
            "\n",
            r#"{"id":4,"op":"db_query","sql":"SELECT id, title FROM docs WHERE id = $target","params":{"target":2}}"#,
            "\n",
            r#"{"id":5,"op":"db_search","table":"docs","index":"idx_docs_text","query":"storage","limit":5}"#,
            "\n",
            r#"{"id":6,"op":"db_delete","table":"docs","pk":2}"#,
            "\n",
            r#"{"id":7,"op":"db_get","table":"docs","pk":2}"#,
            "\n",
            r#"{"id":8,"op":"db_compact"}"#,
            "\n",
            r#"{"id":9,"op":"db_status"}"#,
            "\n",
        );
        let mut out = Vec::new();
        serve_stream_loop(
            &srv,
            requests.as_bytes(),
            &mut out,
            ServeLimits::default(),
            |_| {},
        )
        .unwrap();
        drop(srv);

        let text = String::from_utf8(out).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 9, "got: {text}");
        for (i, line) in lines.iter().enumerate() {
            assert!(line.contains("\"ok\":true"), "line {i} failed: {line}");
        }
        assert!(
            lines[2].contains("\"found\":true") && lines[2].contains("Rust guide"),
            "{}",
            lines[2]
        );
        assert!(
            lines[3].contains("\"row_count\":1") && lines[3].contains("SQL manual"),
            "{}",
            lines[3]
        );
        assert!(
            lines[4].contains("\"count\":1") && lines[4].contains("Rust guide"),
            "{}",
            lines[4]
        );
        assert!(lines[6].contains("\"found\":false"), "{}", lines[6]);
        assert!(
            lines[8].contains("\"live_rows_estimate\":1") && lines[8].contains("\"docs\""),
            "{}",
            lines[8]
        );

        // Reopen cleanly to verify ServerState::drop called db.close() properly.
        let vfs = Arc::new(OsStoreVfs::new(base.clone()));
        let ro = DbEngine::open_read_only(vfs, DbOptions::read_only()).unwrap();
        assert_eq!(ro.verify().unwrap().live_tables, 1);
        ro.close().unwrap();

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn serve_db_flag_validation() {
        use crate::cli::args::{parse_args_from, validate_option_matrix};
        let parse = |args: &[&str]| {
            let mut o = parse_args_from(lexopt::Parser::from_iter(args.iter().copied()))?;
            validate_option_matrix(&mut o)?;
            Ok::<_, E>(o)
        };
        let ok = parse(&["stury", "serve", "--stdio", "--db", "/tmp/x.dbsty"]).unwrap();
        assert_eq!(ok.serve_db.as_deref(), Some("/tmp/x.dbsty"));
        assert!(parse(&["stury", "mcp", "--db", "/tmp/x.dbsty"]).is_err());
        assert!(parse(&["stury", "--db", "/tmp/x.dbsty", "."]).is_err());
    }

    #[test]
    fn serve_db_error_paths() {
        use stury::host::{OsStoreVfs, os_seed};
        use stury::model::columnar::LogicalType;
        use stury::ops::store::{ColumnSpec, DbOptions};

        // db_* without --db returns INVALID_REQUEST.
        let no_db_srv = Mutex::new(ServerState::new(&CliOptions::default()));
        let mut out0 = Vec::new();
        serve_stream_loop(
            &no_db_srv,
            br#"{"id":1,"op":"db_status"}"#.as_slice(),
            &mut out0,
            ServeLimits::default(),
            |_| {},
        )
        .unwrap();
        let s0 = String::from_utf8(out0).unwrap();
        assert!(
            s0.contains("\"ok\":false") && s0.contains("no database attached"),
            "{s0}"
        );

        let base = std::env::temp_dir().join(format!("stury-serve-err-{:016x}", os_seed()));
        std::fs::create_dir_all(&base).unwrap();
        {
            let vfs = Arc::new(OsStoreVfs::new(base.clone()));
            let db = DbEngine::open(vfs, DbOptions::read_write()).unwrap();
            let mut w = db.begin_write().unwrap();
            w.create_table(
                "pair",
                vec![
                    ColumnSpec {
                        name: "k1".into(),
                        logical_type: LogicalType::Int64,
                        nullable: false,
                    },
                    ColumnSpec {
                        name: "k2".into(),
                        logical_type: LogicalType::Int64,
                        nullable: false,
                    },
                    ColumnSpec {
                        name: "val".into(),
                        logical_type: LogicalType::Utf8,
                        nullable: false,
                    },
                ],
                vec![0, 1],
            )
            .unwrap();
            w.commit().unwrap();
            db.close().unwrap();
        }
        let opts = CliOptions {
            max_memory: Some(1024),
            ..Default::default()
        };
        let mut state = ServerState::new(&opts);
        state.open_warm_db(&base.to_string_lossy()).unwrap();
        let srv = Mutex::new(state);

        let big_val = "a".repeat(700);
        let reqs = format!(
            concat!(
                r#"{{"id":1,"op":"db_query","sql":"SELECT * FROM pair","params":[1,2]}}"#,
                "\n",
                r#"{{"id":2,"op":"db_get","table":"pair","pk":[1]}}"#,
                "\n",
                r#"{{"id":3,"op":"db_put","table":"pair","row":{{"k1":1,"k2":2}}}}"#,
                "\n",
                r#"{{"id":4,"op":"db_put","table":"pair","rows":"not_an_array"}}"#,
                "\n",
                r#"{{"id":5,"op":"db_put","table":"pair","row":{{"k1":1,"k2":2,"val":"x"}},"rows":[]}}"#,
                "\n",
                r#"{{"id":6,"op":"db_put","table":"pair","rows":[]}}"#,
                "\n",
                r#"{{"id":7,"op":"db_put","table":"pair","row":{{"k1":1,"k2":2,"val":"{}"}}}}"#,
                "\n",
                r#"{{"id":8,"op":"db_put","table":"pair","row":{{"k1":1,"k2":3,"val":"{}"}}}}"#,
                "\n",
                r#"{{"id":9,"op":"db_query","sql":"SELECT * FROM pair"}}"#,
                "\n",
            ),
            big_val, big_val
        );
        let mut out = Vec::new();
        serve_stream_loop(
            &srv,
            reqs.as_bytes(),
            &mut out,
            ServeLimits::default(),
            |_| {},
        )
        .unwrap();
        drop(srv);
        let text = String::from_utf8(out).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 9, "{text}");
        assert!(
            lines[0].contains("\"ok\":false") && lines[0].contains("params"),
            "{}",
            lines[0]
        );
        assert!(
            lines[1].contains("\"ok\":false") && lines[1].contains("primary key length"),
            "{}",
            lines[1]
        );
        assert!(
            lines[2].contains("\"ok\":false") && lines[2].contains("missing non-nullable"),
            "{}",
            lines[2]
        );
        assert!(
            lines[3].contains("\"ok\":false") && lines[3].contains("JSON array"),
            "{}",
            lines[3]
        );
        assert!(
            lines[4].contains("\"ok\":false") && lines[4].contains("not both"),
            "{}",
            lines[4]
        );
        assert!(
            lines[5].contains("\"ok\":true") && lines[5].contains("\"written\":0"),
            "{}",
            lines[5]
        );
        assert!(
            lines[6].contains("\"ok\":true") && lines[6].contains("\"written\":1"),
            "{}",
            lines[6]
        );
        assert!(
            lines[7].contains("\"ok\":true") && lines[7].contains("\"written\":1"),
            "{}",
            lines[7]
        );
        assert!(
            lines[8].contains("\"ok\":false") && lines[8].contains("exceeds max response size"),
            "{}",
            lines[8]
        );

        let _ = std::fs::remove_dir_all(&base);
    }
}
