//! Universal offline config Language Server Protocol (`stury lsp`) server across all
//! text/config/markup formats (JSON, JSONC, JSON5, YAML, TOML, HCL, INI, Dotenv, Properties,
//! Lua, XML, HTML, Textproto, Markdown).
//!
//! Zero async runtime, zero new dependencies, strict `Content-Length` framing via
//! [`crate::cli::jsonrpc`], jailed offline-only schema validation with cooperative [`CancelToken`],
//! schema-backed completions & hover, lossless `EditSession` code actions & formatting, and
//! CST-aware go-to-definition & rename.

#![forbid(unsafe_code)]

mod code_actions;
mod completion_hover;
mod nav_rename;
mod position;
mod schema_ctx;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, VecDeque};
use std::fs;
use std::io::{self, BufReader};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use stury::formats::dispatch::{ReadOptions, format_cst_bytes, validate_bytes, with_doc_tape};
use stury::formats::json as fjson;
use stury::host::InlineExecutor;
use stury::model::columnar::ScalarValue as SV;
use stury::model::cst::editor::TapeProvenance;
use stury::model::cst::tree::CstTree;
use stury::model::format::FormatId as F;
use stury::model::{NodeKind, SourceError, SourceErrorKind, TreeTape, node_flags};
use stury::ops::edit::EditSession;
use stury::ops::outline::{OutlineOptions, PathStyle, outline_tape};
use stury::ops::schema::{
    EmptyResolver, SchemaDoc, SchemaLoadOptions, ValidateOptions, ValidateScratch,
};

use self::position::prov_byte_span;
use self::schema_ctx::{
    LoadedSchema, extract_schema_ref_string, head_slice_4k, resolve_jailed_schema_path,
    uri_to_local_path,
};
use super::RunExit;
use super::args::CliOptions;
use super::config::{ProjectConfig, discover_and_load, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_OK};
use super::input::{Res, s_obj, sb, sf, ss};
use super::io::{detect_format_from_path, read_file_bounded, strip_win_verbatim_path};
use super::jail::{JailPolicy, JailedWorkspace};
use super::jsonrpc::{
    RPC_INVALID_PARAMS, RPC_INVALID_REQUEST, RPC_METHOD_NOT_FOUND, RPC_PARSE_ERROR,
    RPC_REQUEST_CANCELLED, RpcRead, read_rpc_message, rpc_err, rpc_notify, rpc_ok, s_bool, s_get,
    s_i64, s_str, s_usize, write_content_length,
};

const DEFAULT_MAX_DOC_BYTES: usize = 8 * 1024 * 1024;
const DEFAULT_MAX_TOTAL_BYTES: usize = 64 * 1024 * 1024;
const DEFAULT_MAX_DOCS: usize = 64;
const DEFAULT_MAX_REQUEST_BYTES: usize = 16 * 1024 * 1024;
const DEFAULT_MAX_SCHEMA_BYTES: u64 = 16 * 1024 * 1024;
const DEBOUNCE_THRESHOLD_BYTES: usize = 256 * 1024;
const DEBOUNCE_DELAY: Duration = Duration::from_millis(120);
const MAX_DIAGS: usize = 200;
const MAX_SYMBOLS: usize = 2_000;
const MAX_CANCELLED_IDS: usize = 1024;
const MAX_CACHED_SCHEMAS: usize = 32;
const MAX_PARSED_CACHE: usize = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub(super) enum PosEncoding {
    #[default]
    Utf16,
    Utf8,
}

impl PosEncoding {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Utf16 => "utf-16",
            Self::Utf8 => "utf-8",
        }
    }
}

/// Line index handling `\r\n` (single break), `\n`, and standalone `\r` (single break).
pub(super) struct LineIndex {
    line_starts: Vec<usize>,
}

impl LineIndex {
    pub(super) fn new(text: &str) -> Self {
        let bytes = text.as_bytes();
        let mut line_starts = vec![0usize];
        let mut i = 0;
        while i < bytes.len() {
            match bytes[i] {
                b'\r' => {
                    if bytes.get(i + 1) == Some(&b'\n') {
                        i += 2;
                    } else {
                        i += 1;
                    }
                    line_starts.push(i);
                }
                b'\n' => {
                    i += 1;
                    line_starts.push(i);
                }
                _ => i += 1,
            }
        }
        Self { line_starts }
    }

    /// Shifts line offsets after a single-line replacement `start..old_end` -> `new_len` bytes
    /// where neither the removed slice nor replacement touches `\r` / `\n`.
    fn apply_same_line_edit(&mut self, start: usize, old_end: usize, new_len: usize) {
        let old_len = old_end - start;
        if old_len == new_len {
            return;
        }
        let first = self.line_starts.partition_point(|&o| o <= start);
        if new_len > old_len {
            let delta = new_len - old_len;
            for o in &mut self.line_starts[first..] {
                *o += delta;
            }
        } else {
            let delta = old_len - new_len;
            for o in &mut self.line_starts[first..] {
                *o = o.saturating_sub(delta);
            }
        }
    }

    fn line_content_end(&self, text: &str, line: usize) -> Option<usize> {
        let start = *self.line_starts.get(line)?;
        let raw_end = self
            .line_starts
            .get(line + 1)
            .copied()
            .unwrap_or(text.len());
        let bytes = text.as_bytes();
        let mut end = raw_end;
        if end > start && bytes[end - 1] == b'\n' {
            end -= 1;
        }
        if end > start && bytes[end - 1] == b'\r' {
            end -= 1;
        }
        Some(end)
    }

    /// Converts `(line, character)` to a UTF-8 byte offset, rejecting out-of-bounds or mid-surrogate positions.
    pub(super) fn to_byte_offset(
        &self,
        text: &str,
        line: usize,
        character: usize,
        enc: PosEncoding,
    ) -> Result<usize, ()> {
        let start = *self.line_starts.get(line).ok_or(())?;
        let end = self.line_content_end(text, line).ok_or(())?;
        let slice = &text[start..end];
        match enc {
            PosEncoding::Utf8 => {
                if character > slice.len() || !slice.is_char_boundary(character) {
                    return Err(());
                }
                Ok(start + character)
            }
            PosEncoding::Utf16 => {
                if character == 0 {
                    return Ok(start);
                }
                let mut units = 0usize;
                for (bi, ch) in slice.char_indices() {
                    if units == character {
                        return Ok(start + bi);
                    }
                    let step = ch.len_utf16();
                    if units + step > character {
                        // Mid-surrogate offset is invalid.
                        return Err(());
                    }
                    units += step;
                }
                if units == character { Ok(end) } else { Err(()) }
            }
        }
    }

    pub(super) fn to_position(
        &self,
        text: &str,
        byte_offset: usize,
        enc: PosEncoding,
    ) -> (u32, u32) {
        let clamped = byte_offset.min(text.len());
        let line = match self.line_starts.binary_search(&clamped) {
            Ok(i) => i,
            Err(i) => i.saturating_sub(1),
        };
        let start = self.line_starts[line];
        let mut end = clamped.max(start);
        while end > start && !text.is_char_boundary(end) {
            end -= 1;
        }
        let col = match enc {
            PosEncoding::Utf8 => end - start,
            PosEncoding::Utf16 => text[start..end].encode_utf16().count(),
        };
        (
            u32::try_from(line).unwrap_or(u32::MAX),
            u32::try_from(col).unwrap_or(u32::MAX),
        )
    }
}

pub(super) struct DocEntry {
    pub(super) format: F,
    pub(super) version: i64,
    pub(super) text: String,
    pub(super) line_index: LineIndex,
    pub(super) too_large: bool,
    pub(super) schema_key: Option<PathBuf>,
    pub(super) last_schema_ref: Option<String>,
    pub(super) schema_ref_checked: bool,
}

impl DocEntry {
    pub(super) fn new(format: F, version: i64, text: String, too_large: bool) -> Self {
        let line_index = LineIndex::new(&text);
        Self {
            format,
            version,
            text,
            line_index,
            too_large,
            schema_key: None,
            last_schema_ref: None,
            schema_ref_checked: false,
        }
    }
}

struct ParsedCacheEntry {
    uri: String,
    version: i64,
    format: F,
    session: Option<EditSession>,
}

enum ReaderEvent {
    Msg(Vec<u8>),
    FramingErr(String),
    Eof,
    IoErr,
}

struct CachedSchema {
    loaded: LoadedSchema,
    stamp: Option<(SystemTime, u64)>,
}

fn schema_file_stamp(path: &Path) -> Option<(SystemTime, u64)> {
    let meta = fs::metadata(path).ok()?;
    Some((meta.modified().ok()?, meta.len()))
}

struct LspState {
    cli_opts: CliOptions,
    project_cfg: Option<ProjectConfig>,
    workspace_roots: Vec<PathBuf>,
    docs: HashMap<String, DocEntry>,
    parsed_cache: VecDeque<ParsedCacheEntry>,
    total_bytes: usize,
    max_doc_bytes: usize,
    max_total_bytes: usize,
    max_docs: usize,
    default_format: Option<F>,
    formatting_enabled: bool,
    pos_encoding: PosEncoding,
    schema: Option<LoadedSchema>,
    doc_schemas: HashMap<PathBuf, CachedSchema>,
    doc_schema_order: VecDeque<PathBuf>,
    schema_scratch: ValidateScratch,
    pending_diag: HashMap<String, (Instant, i64)>,
    cancelled_ids: VecDeque<String>,
    shutdown_received: bool,
    exit_code: Option<u8>,
}

impl LspState {
    fn new(o: &CliOptions, schema: Option<SchemaDoc>, project_cfg: Option<ProjectConfig>) -> Self {
        Self {
            cli_opts: o.clone(),
            project_cfg,
            workspace_roots: Vec::new(),
            docs: HashMap::new(),
            parsed_cache: VecDeque::with_capacity(MAX_PARSED_CACHE),
            total_bytes: 0,
            max_doc_bytes: o.lsp_max_doc_bytes.unwrap_or(DEFAULT_MAX_DOC_BYTES),
            max_total_bytes: DEFAULT_MAX_TOTAL_BYTES,
            max_docs: o.lsp_max_docs.unwrap_or(DEFAULT_MAX_DOCS),
            default_format: o.from,
            formatting_enabled: !o.lsp_no_formatting,
            pos_encoding: PosEncoding::Utf16,
            schema: schema.map(LoadedSchema::from_doc),
            doc_schemas: HashMap::new(),
            doc_schema_order: VecDeque::new(),
            schema_scratch: ValidateScratch::new(),
            pending_diag: HashMap::new(),
            cancelled_ids: VecDeque::new(),
            shutdown_received: false,
            exit_code: None,
        }
    }

    fn evict_parsed_cache(&mut self, uri: &str) {
        if let Some(pos) = self.parsed_cache.iter().position(|e| e.uri == uri) {
            self.parsed_cache.remove(pos);
        }
    }

    fn ensure_parsed_cache(&mut self, uri: &str) {
        let Some(doc) = self.docs.get(uri) else {
            return;
        };
        if doc.too_large {
            return;
        }
        if let Some(pos) = self
            .parsed_cache
            .iter()
            .position(|e| e.uri == uri && e.version == doc.version && e.format == doc.format)
        {
            if pos + 1 < self.parsed_cache.len()
                && let Some(entry) = self.parsed_cache.remove(pos)
            {
                self.parsed_cache.push_back(entry);
            }
            return;
        }
        if let Some(pos) = self.parsed_cache.iter().position(|e| e.uri == uri) {
            self.parsed_cache.remove(pos);
        }
        if self.parsed_cache.len() >= MAX_PARSED_CACHE {
            self.parsed_cache.pop_front();
        }
        let session = EditSession::parse(doc.text.as_bytes(), doc.format).ok();
        self.parsed_cache.push_back(ParsedCacheEntry {
            uri: uri.to_owned(),
            version: doc.version,
            format: doc.format,
            session,
        });
    }

    fn cached_session(&self, uri: &str, doc: &DocEntry) -> Option<&EditSession> {
        self.parsed_cache
            .iter()
            .rev()
            .find(|e| e.uri == uri && e.version == doc.version && e.format == doc.format)
            .and_then(|e| e.session.as_ref())
    }

    fn insert_cancelled_id(&mut self, id: String) {
        if self.cancelled_ids.iter().any(|existing| existing == &id) {
            return;
        }
        if self.cancelled_ids.len() >= MAX_CANCELLED_IDS {
            self.cancelled_ids.pop_front();
        }
        self.cancelled_ids.push_back(id);
    }

    fn remove_cancelled_id(&mut self, id: &str) -> bool {
        if let Some(pos) = self
            .cancelled_ids
            .iter()
            .position(|existing| existing == id)
        {
            self.cancelled_ids.remove(pos);
            true
        } else {
            false
        }
    }

    fn resolve_format(&self, uri: &str, language_id: Option<&str>) -> F {
        if let Some(f) = self.default_format {
            return f;
        }
        if let Some(lid) = language_id {
            match lid.to_ascii_lowercase().as_str() {
                "json" => return F::Json,
                "jsonc" => return F::Jsonc,
                "json5" => return F::Json5,
                "yaml" | "yml" => return F::Yaml,
                "toml" => return F::Toml,
                "xml" => return F::Xml,
                "html" => return F::Html,
                "markdown" | "md" => return F::Markdown,
                "hcl" | "terraform" | "tf" => return F::Hcl,
                "ini" => return F::Ini,
                "dotenv" => return F::Dotenv,
                "properties" => return F::Properties,
                "lua" => return F::Lua,
                "textproto" | "txtpb" | "pbtxt" => return F::Textproto,
                "csv" => return F::Csv,
                "tsv" => return F::Tsv,
                "ndjson" | "jsonl" => return F::Ndjson,
                _ => {}
            }
        }
        let path_part = uri.strip_prefix("file://").unwrap_or(uri);
        detect_format_from_path(Some(path_part)).unwrap_or(F::Json)
    }

    /// Refreshes per-document jailed offline schema association (`$schema` or `stury.toml`) when
    /// no explicit CLI `--schema` override is active.
    fn refresh_doc_schema(&mut self, uri: &str, force: bool) {
        if self.schema.is_some() {
            return;
        }
        let (raw_ref, unchanged) = match self.docs.get(uri) {
            Some(d) if !d.too_large => {
                let raw_ref = extract_schema_ref_string(head_slice_4k(&d.text), d.format);
                let unchanged = !force && d.schema_ref_checked && d.last_schema_ref == raw_ref;
                (raw_ref, unchanged)
            }
            _ => return,
        };
        if unchanged {
            return;
        }

        let fallback_root = self.project_cfg.as_ref().map(|c| c.root_dir.as_path());
        let mut jailed_target: Option<(JailedWorkspace, PathBuf)> = raw_ref
            .as_deref()
            .and_then(|r| resolve_jailed_schema_path(uri, r, &self.workspace_roots, fallback_root));

        if jailed_target.is_none()
            && let Some(ref cfg) = self.project_cfg
            && let Some(local_path) = uri_to_local_path(uri)
            && let Some(p_str) = local_path.to_str()
        {
            let eff = resolve_opt_for_file(&self.cli_opts, Some(cfg), Some(p_str));
            if let Some(sp) = eff.schema_path {
                let jail = JailedWorkspace::from_root(&cfg.root_dir);
                if let Ok(canon) = jail.resolve_existing(&sp, JailPolicy::STRICT)
                    && canon.is_file()
                {
                    jailed_target = Some((jail, canon));
                }
            }
        }

        let resolved_key = if let Some((jail, sp)) = jailed_target {
            let cur_stamp = schema_file_stamp(&sp);
            let needs_reload = match self.doc_schemas.get(&sp) {
                None => true,
                Some(entry) => force || entry.stamp != cur_stamp,
            };
            if needs_reload {
                if let Some(p_str) = sp.to_str()
                    && let Ok(doc) = load_offline_schema_jailed(&self.cli_opts, &jail, &sp, p_str)
                {
                    if !self.doc_schemas.contains_key(&sp) {
                        if self.doc_schemas.len() >= MAX_CACHED_SCHEMAS
                            && let Some(evict) = self.doc_schema_order.pop_front()
                        {
                            self.doc_schemas.remove(&evict);
                        }
                        self.doc_schema_order.push_back(sp.clone());
                    }
                    self.doc_schemas.insert(
                        sp.clone(),
                        CachedSchema {
                            loaded: LoadedSchema::from_doc(doc),
                            stamp: cur_stamp,
                        },
                    );
                } else {
                    self.doc_schemas.remove(&sp);
                    self.doc_schema_order.retain(|p| p != &sp);
                }
            }
            self.doc_schemas.contains_key(&sp).then_some(sp)
        } else {
            None
        };

        if let Some(doc) = self.docs.get_mut(uri) {
            doc.last_schema_ref = raw_ref;
            doc.schema_ref_checked = true;
            doc.schema_key = resolved_key;
        }
    }

    fn evict_saved_schema(&mut self, uri: &str, out: &mut impl io::Write) {
        let Some(local) = uri_to_local_path(uri) else {
            return;
        };
        let canon = fs::canonicalize(&local)
            .map(|p| strip_win_verbatim_path(&p))
            .unwrap_or(local);
        if self.doc_schemas.remove(&canon).is_none() {
            return;
        }
        self.doc_schema_order.retain(|p| p != &canon);
        let dependents: Vec<String> = self
            .docs
            .iter()
            .filter(|(u, d)| u.as_str() != uri && d.schema_key.as_ref() == Some(&canon))
            .map(|(u, _)| u.clone())
            .collect();
        for dep_uri in dependents {
            self.refresh_doc_schema(&dep_uri, true);
            self.schedule_diagnostics(&dep_uri, true, out);
        }
    }

    fn schema_for_doc(&self, doc: &DocEntry) -> Option<&LoadedSchema> {
        self.schema.as_ref().or_else(|| {
            doc.schema_key
                .as_ref()
                .and_then(|p| self.doc_schemas.get(p))
                .map(|c| &c.loaded)
        })
    }

    fn should_debounce(&self, doc: &DocEntry) -> bool {
        self.schema_for_doc(doc).is_some() || doc.text.len() > DEBOUNCE_THRESHOLD_BYTES
    }

    fn schedule_diagnostics(&mut self, uri: &str, immediate: bool, out: &mut impl io::Write) {
        let Some(doc) = self.docs.get(uri) else {
            return;
        };
        if !immediate && self.should_debounce(doc) {
            self.pending_diag.insert(
                uri.to_owned(),
                (Instant::now() + DEBOUNCE_DELAY, doc.version),
            );
        } else {
            self.pending_diag.remove(uri);
            if let Some(n) = self.build_diagnostics_notification(uri) {
                let _ = write_content_length(out, &n);
            }
        }
    }

    fn flush_due_diagnostics(&mut self, out: &mut impl io::Write) {
        if self.shutdown_received {
            self.pending_diag.clear();
            return;
        }
        let now = Instant::now();
        let due: Vec<(String, i64)> = self
            .pending_diag
            .iter()
            .filter(|&(_, &(deadline, _))| deadline <= now)
            .map(|(uri, &(_, ver))| (uri.clone(), ver))
            .collect();
        for (uri, ver) in due {
            self.pending_diag.remove(&uri);
            if self.docs.get(&uri).is_some_and(|d| d.version == ver)
                && let Some(notif) = self.build_diagnostics_notification(&uri)
            {
                let _ = write_content_length(out, &notif);
            }
        }
    }

    fn next_timeout(&self) -> Duration {
        let now = Instant::now();
        self.pending_diag
            .values()
            .map(|&(d, _)| d.saturating_duration_since(now))
            .min()
            .unwrap_or(Duration::from_secs(60))
    }

    fn build_diagnostics_notification(&mut self, uri: &str) -> Option<String> {
        let doc = self.docs.get(uri)?;
        let version = doc.version;
        let enc = self.pos_encoding;
        if doc.too_large {
            let d = lsp_diag(
                0,
                0,
                0,
                0,
                2,
                "stury",
                &format!(
                    "document exceeds max size limit ({} bytes); validation disabled",
                    self.max_doc_bytes
                ),
            );
            return Some(publish_diags(uri, version, vec![d]));
        }
        let text = doc.text.as_str();
        let fmt = doc.format;
        let idx = &doc.line_index;
        let mut diags = Vec::new();
        let ro = ReadOptions::default();

        // Syntax validation.
        let cancel_tok = super::cancel::token();
        if let Err(e) = validate_bytes(text.as_bytes(), fmt, &ro, &InlineExecutor, cancel_tok) {
            if e.kind == SourceErrorKind::Cancelled {
                return None;
            }
            let mut off = e
                .offset
                .and_then(|o| usize::try_from(o).ok())
                .unwrap_or(0)
                .min(text.len());
            while off > 0 && !text.is_char_boundary(off) {
                off -= 1;
            }
            let end_off = text[off..]
                .chars()
                .next()
                .filter(|&c| c != '\r' && c != '\n')
                .map_or(off, |c| off + c.len_utf8());
            let (sl, sc) = idx.to_position(text, off, enc);
            let (el, ec) = idx.to_position(text, end_off, enc);
            diags.push(lsp_diag(sl, sc, el, ec.max(sc), 1, "stury", &e.message));
        } else {
            let active_schema = self.schema.as_ref().or_else(|| {
                doc.schema_key
                    .as_ref()
                    .and_then(|p| self.doc_schemas.get(p))
                    .map(|c| &c.loaded)
            });
            if let Some(loaded) = active_schema {
                let mut opts = ValidateOptions::default();
                opts.max_errors = MAX_DIAGS;
                let rep = super::schema::validate_doc_bytes(
                    &loaded.doc,
                    fmt,
                    text.as_bytes(),
                    &opts,
                    &ReadOptions::default(),
                    &mut self.schema_scratch,
                    Some(cancel_tok),
                );
                if rep.cancelled {
                    return None;
                }
                for (f, detail) in rep.result.findings.iter().zip(&rep.details).take(MAX_DIAGS) {
                    let off = f.loc.as_ref().map_or(0, |l| l.offset);
                    let len = f.loc.as_ref().map_or(1, |l| l.length.max(1));
                    let (sl, sc) = idx.to_position(text, off, enc);
                    let (el, ec) =
                        idx.to_position(text, off.saturating_add(len).min(text.len()), enc);
                    let msg = if detail.instance_path.is_empty() {
                        format!("[{}] {}", detail.rule_id, f.message)
                    } else {
                        format!(
                            "[{}] {} ({})",
                            detail.rule_id, f.message, detail.instance_path
                        )
                    };
                    diags.push(lsp_diag(sl, sc, el, ec, 1, "stury-schema", &msg));
                }
            }
        }
        Some(publish_diags(uri, version, diags))
    }

    fn handle_message(&mut self, body: &[u8], out: &mut impl io::Write) {
        let tape = match fjson::build_with_options(body, fjson::ParseOptions::default()) {
            Ok(t) => t,
            Err(e) => {
                let _ = write_content_length(
                    out,
                    &rpc_err(SV::Null, RPC_PARSE_ERROR, &format!("Parse error: {e}")),
                );
                return;
            }
        };
        let msg = tape.to_scalar(0);
        let id = s_get(&msg, "id").cloned();
        let Some(method) = s_str(&msg, "method") else {
            if let Some(req_id) = id {
                let _ = write_content_length(
                    out,
                    &rpc_err(req_id, RPC_INVALID_REQUEST, "Missing method"),
                );
            }
            return;
        };
        let params = s_get(&msg, "params");

        // Handle notifications (no id).
        let Some(req_id) = id else {
            self.handle_notification(method, params, out);
            return;
        };

        let id_key = id_to_key(&req_id);
        if method == "exit" {
            self.exit_code = Some(if self.shutdown_received { EXIT_OK } else { 1 });
            return;
        }
        if self.shutdown_received {
            let _ = write_content_length(
                out,
                &rpc_err(req_id, RPC_INVALID_REQUEST, "Server is shutting down"),
            );
            return;
        }
        if self.remove_cancelled_id(&id_key) {
            let _ = write_content_length(
                out,
                &rpc_err(req_id, RPC_REQUEST_CANCELLED, "Request cancelled"),
            );
            return;
        }

        let resp = match method {
            "initialize" => self.handle_initialize(req_id, params),
            "shutdown" => {
                self.shutdown_received = true;
                self.pending_diag.clear();
                rpc_ok(req_id, SV::Null)
            }
            "textDocument/hover" => self.handle_hover(req_id, params),
            "textDocument/documentSymbol" => self.handle_document_symbol(req_id, params),
            "textDocument/formatting" => self.handle_formatting(req_id, params),
            "textDocument/completion" => self.handle_completion(req_id, params),
            "textDocument/codeAction" => self.handle_code_action(req_id, params),
            "textDocument/definition" => self.handle_definition(req_id, params),
            "textDocument/prepareRename" => self.handle_prepare_rename(req_id, params),
            "textDocument/rename" => self.handle_rename(req_id, params),
            other => rpc_err(
                req_id,
                RPC_METHOD_NOT_FOUND,
                &format!("Method not found: {other}"),
            ),
        };
        let _ = write_content_length(out, &resp);
    }

    fn handle_notification(&mut self, method: &str, params: Option<&SV>, out: &mut impl io::Write) {
        if self.shutdown_received && method != "exit" {
            return;
        }
        match method {
            "initialized" => {}
            "exit" => {
                self.exit_code = Some(if self.shutdown_received { EXIT_OK } else { 1 });
            }
            "$/cancelRequest" => {
                if let Some(id_val) = params.and_then(|p| s_get(p, "id")) {
                    self.insert_cancelled_id(id_to_key(id_val));
                }
            }
            "textDocument/didOpen" => {
                let Some(td) = params.and_then(|p| s_get(p, "textDocument")) else {
                    return;
                };
                let (Some(uri), Some(text)) = (s_str(td, "uri"), s_str(td, "text")) else {
                    return;
                };
                let version = s_i64(td, "version").unwrap_or(0);
                let lang = s_str(td, "languageId");
                let fmt = self.resolve_format(uri, lang);
                if self.docs.len() >= self.max_docs && !self.docs.contains_key(uri) {
                    return;
                }
                self.evict_parsed_cache(uri);
                if let Some(old) = self.docs.remove(uri) {
                    self.total_bytes = self.total_bytes.saturating_sub(old.text.len());
                }
                let too_large = text.len() > self.max_doc_bytes
                    || self.total_bytes.saturating_add(text.len()) > self.max_total_bytes;
                let stored = if too_large {
                    String::new()
                } else {
                    self.total_bytes += text.len();
                    text.to_owned()
                };
                self.docs.insert(
                    uri.to_owned(),
                    DocEntry::new(fmt, version, stored, too_large),
                );
                self.refresh_doc_schema(uri, true);
                self.schedule_diagnostics(uri, true, out);
            }
            "textDocument/didChange" => {
                let Some(p) = params else { return };
                let Some(td) = s_get(p, "textDocument") else {
                    return;
                };
                let Some(uri) = s_str(td, "uri") else { return };
                let version = s_i64(td, "version").unwrap_or(0);
                let Some(SV::List(changes)) = s_get(p, "contentChanges") else {
                    return;
                };
                self.evict_parsed_cache(uri);
                let enc = self.pos_encoding;
                let max_doc = self.max_doc_bytes;
                let max_tot = self.max_total_bytes;
                let Some(doc) = self.docs.get_mut(uri) else {
                    return;
                };
                doc.version = version;
                let mut total = self.total_bytes;
                let mut line_index_dirty = false;
                for ch in changes {
                    let Some(new_text) = s_str(ch, "text") else {
                        continue;
                    };
                    if let Some(range) = s_get(ch, "range") {
                        if doc.too_large {
                            continue;
                        }
                        if line_index_dirty {
                            doc.line_index = LineIndex::new(&doc.text);
                            line_index_dirty = false;
                        }
                        let (Some(start_pos), Some(end_pos)) =
                            (s_get(range, "start"), s_get(range, "end"))
                        else {
                            continue;
                        };
                        let (Some(sl), Some(sc), Some(el), Some(ec)) = (
                            s_usize(start_pos, "line"),
                            s_usize(start_pos, "character"),
                            s_usize(end_pos, "line"),
                            s_usize(end_pos, "character"),
                        ) else {
                            continue;
                        };
                        let (Ok(s_off), Ok(e_off)) = (
                            doc.line_index.to_byte_offset(&doc.text, sl, sc, enc),
                            doc.line_index.to_byte_offset(&doc.text, el, ec, enc),
                        ) else {
                            continue;
                        };
                        if s_off > e_off {
                            continue;
                        }
                        let cur_len = doc.text.len();
                        let range_len = e_off - s_off;
                        let new_len = cur_len
                            .checked_sub(range_len)
                            .and_then(|n| n.checked_add(new_text.len()));
                        let new_total = new_len.and_then(|nl| {
                            total.checked_sub(cur_len).and_then(|b| b.checked_add(nl))
                        });
                        match (new_len, new_total) {
                            (Some(nl), Some(nt)) if nl <= max_doc && nt <= max_tot => {
                                let has_nl =
                                    |bytes: &[u8]| bytes.iter().any(|&b| b == b'\n' || b == b'\r');
                                let old_bytes = doc.text.as_bytes();
                                let touches_nl = has_nl(&old_bytes[s_off..e_off])
                                    || has_nl(new_text.as_bytes())
                                    || (s_off > 0
                                        && old_bytes[s_off - 1] == b'\r'
                                        && new_text.starts_with('\n'))
                                    || (e_off < old_bytes.len()
                                        && new_text.ends_with('\r')
                                        && old_bytes[e_off] == b'\n');
                                doc.text.replace_range(s_off..e_off, new_text);
                                if touches_nl {
                                    line_index_dirty = true;
                                } else {
                                    doc.line_index.apply_same_line_edit(
                                        s_off,
                                        e_off,
                                        new_text.len(),
                                    );
                                }
                                total = nt;
                            }
                            _ => {
                                total = total.saturating_sub(cur_len);
                                doc.text.clear();
                                doc.text.shrink_to_fit();
                                doc.too_large = true;
                                line_index_dirty = true;
                            }
                        }
                    } else {
                        // Full-document replacement.
                        let cur_len = doc.text.len();
                        let new_total = total
                            .checked_sub(cur_len)
                            .and_then(|b| b.checked_add(new_text.len()));
                        match new_total {
                            Some(nt) if new_text.len() <= max_doc && nt <= max_tot => {
                                doc.text.clear();
                                doc.text.push_str(new_text);
                                doc.too_large = false;
                                total = nt;
                            }
                            _ => {
                                total = total.saturating_sub(cur_len);
                                doc.text.clear();
                                doc.text.shrink_to_fit();
                                doc.too_large = true;
                            }
                        }
                        line_index_dirty = true;
                    }
                }
                if line_index_dirty {
                    doc.line_index = LineIndex::new(&doc.text);
                }
                self.total_bytes = total;
                self.refresh_doc_schema(uri, false);
                self.schedule_diagnostics(uri, false, out);
            }
            "textDocument/didClose" => {
                if let Some(uri) = params
                    .and_then(|p| s_get(p, "textDocument"))
                    .and_then(|td| s_str(td, "uri"))
                {
                    self.evict_parsed_cache(uri);
                    if let Some(old) = self.docs.remove(uri) {
                        self.total_bytes = self.total_bytes.saturating_sub(old.text.len());
                    }
                    self.pending_diag.remove(uri);
                    let _ = write_content_length(out, &publish_diags(uri, 0, Vec::new()));
                }
            }
            "textDocument/didSave" => {
                if let Some(uri) = params
                    .and_then(|p| s_get(p, "textDocument"))
                    .and_then(|td| s_str(td, "uri"))
                {
                    self.evict_saved_schema(uri, out);
                    self.refresh_doc_schema(uri, true);
                    self.schedule_diagnostics(uri, true, out);
                }
            }
            _ => {}
        }
    }

    fn handle_initialize(&mut self, id: SV, params: Option<&SV>) -> String {
        if let Some(p) = params {
            if let Some(SV::List(encs)) = s_get(p, "capabilities")
                .and_then(|c| s_get(c, "general"))
                .and_then(|g| s_get(g, "positionEncodings"))
                && encs
                    .iter()
                    .any(|v| matches!(v, SV::Utf8(s) if s == "utf-8"))
            {
                self.pos_encoding = PosEncoding::Utf8;
            }
            // Record workspace root(s) for jailed `$schema` resolution.
            let mut push_root = |path: PathBuf| {
                if !path.as_os_str().is_empty() && !self.workspace_roots.contains(&path) {
                    self.workspace_roots.push(path);
                }
            };
            if let Some(SV::List(folders)) = s_get(p, "workspaceFolders") {
                for f in folders {
                    if let Some(uri) = s_str(f, "uri")
                        && let Some(path) = uri_to_local_path(uri)
                    {
                        push_root(path);
                    }
                }
            }
            if let Some(root_uri) = s_str(p, "rootUri")
                && let Some(path) = uri_to_local_path(root_uri)
            {
                push_root(path);
            } else if let Some(root_path) = s_str(p, "rootPath")
                && !root_path.is_empty()
            {
                push_root(PathBuf::from(root_path));
            }
        }
        let sync = s_obj(vec![
            sb("openClose", true),
            sf("change", SV::Int64(2)),
            sf("save", s_obj(vec![sb("includeText", false)])),
        ]);
        let triggers = vec![
            SV::Utf8("\"".into()),
            SV::Utf8(":".into()),
            SV::Utf8(".".into()),
            SV::Utf8("=".into()),
            SV::Utf8(" ".into()),
            SV::Utf8("<".into()),
            SV::Utf8("#".into()),
            SV::Utf8("*".into()),
        ];
        let caps = s_obj(vec![
            ss("positionEncoding", self.pos_encoding.as_str()),
            sf("textDocumentSync", sync),
            sb("hoverProvider", true),
            sb("documentSymbolProvider", true),
            sb("documentFormattingProvider", self.formatting_enabled),
            sf(
                "completionProvider",
                s_obj(vec![sf("triggerCharacters", SV::List(triggers))]),
            ),
            sb("codeActionProvider", true),
            sb("definitionProvider", true),
            sf("renameProvider", s_obj(vec![sb("prepareProvider", true)])),
        ]);
        let info = s_obj(vec![ss("name", "stury"), ss("version", stury::VERSION)]);
        rpc_ok(
            id,
            s_obj(vec![sf("capabilities", caps), sf("serverInfo", info)]),
        )
    }

    /// Shared preamble for position-based requests (`hover`, `completion`, `definition`,
    /// `prepareRename`, `rename`): validates URI/position, converts to byte offset via cached
    /// `LineIndex`, and warms the bounded `EditSession` cache.
    fn resolve_doc_pos(
        &mut self,
        id: &SV,
        params: Option<&SV>,
        invalid_msg: &str,
    ) -> Result<Option<(String, usize)>, String> {
        let Some((uri, line, ch)) = params.and_then(|p| {
            let uri = s_get(p, "textDocument").and_then(|td| s_str(td, "uri"))?;
            let pos = s_get(p, "position")?;
            let line = s_usize(pos, "line")?;
            let ch = s_usize(pos, "character")?;
            Some((uri.to_owned(), line, ch))
        }) else {
            return Err(rpc_err(id.clone(), RPC_INVALID_PARAMS, invalid_msg));
        };
        let Some(doc) = self.docs.get(&uri) else {
            return Err(rpc_err(id.clone(), RPC_INVALID_PARAMS, invalid_msg));
        };
        if doc.too_large {
            return Ok(None);
        }
        let Ok(byte_off) = doc
            .line_index
            .to_byte_offset(&doc.text, line, ch, self.pos_encoding)
        else {
            return Err(rpc_err(
                id.clone(),
                RPC_INVALID_PARAMS,
                "Position out of bounds or mid-surrogate",
            ));
        };
        self.ensure_parsed_cache(&uri);
        Ok(Some((uri, byte_off)))
    }

    fn handle_hover(&mut self, id: SV, params: Option<&SV>) -> String {
        let (uri, byte_off) = match self.resolve_doc_pos(&id, params, "Invalid hover params") {
            Ok(Some(v)) => v,
            Ok(None) => return rpc_ok(id, SV::Null),
            Err(e) => return e,
        };
        let doc = &self.docs[&uri];
        let session = self.cached_session(&uri, doc);
        let schema = self.schema_for_doc(doc);
        match completion_hover::build_hover(doc, byte_off, schema, session) {
            Some(md) => rpc_ok(
                id,
                s_obj(vec![sf(
                    "contents",
                    s_obj(vec![ss("kind", "markdown"), ss("value", md)]),
                )]),
            ),
            None => rpc_ok(id, SV::Null),
        }
    }

    fn handle_document_symbol(&mut self, id: SV, params: Option<&SV>) -> String {
        let Some(uri) = params
            .and_then(|p| s_get(p, "textDocument"))
            .and_then(|td| s_str(td, "uri"))
        else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing textDocument.uri");
        };
        let uri_owned = uri.to_owned();
        if !self.docs.contains_key(&uri_owned) {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        if self.docs[&uri_owned].too_large {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        self.ensure_parsed_cache(&uri_owned);
        let doc = &self.docs[&uri_owned];
        let enc = self.pos_encoding;
        let opts = OutlineOptions {
            budget_bytes: 64 * 1024,
            max_depth: Some(12),
            path_style: PathStyle::Jq,
            ..OutlineOptions::default()
        };
        let build_syms = |tape: &TreeTape<'_>, prov_ctx: Option<(&CstTree, &[TapeProvenance])>| {
            let report = outline_tape(doc.format.name(), tape, &opts);
            let mut spans = HashMap::new();
            collect_symbol_spans(tape, prov_ctx, &mut spans);
            let list: Vec<SV> = report
                .entries
                .into_iter()
                .take(MAX_SYMBOLS)
                .map(|entry| {
                    let kind = match entry.value_type.as_str() {
                        "object" | "element" | "document" => 19, // Object
                        "array" => 18,                           // Array
                        "string" => 15,                          // String
                        "int" | "uint" | "float" | "number" | "decimal" => 16, // Number
                        "bool" => 17,                            // Boolean
                        _ => 21,                                 // Null
                    };
                    let r = match spans.get(&entry.path) {
                        Some(&(s, e)) => {
                            let (sl, sc) = doc.line_index.to_position(&doc.text, s, enc);
                            let (el, ec) = doc.line_index.to_position(&doc.text, e, enc);
                            lsp_range(sl, sc, el, ec)
                        }
                        None => zero_range(),
                    };
                    let name = if entry.path == "." {
                        "<root>".to_owned()
                    } else {
                        entry.path
                    };
                    s_obj(vec![
                        ss("name", name),
                        sf("kind", SV::Int64(kind)),
                        sf(
                            "location",
                            s_obj(vec![ss("uri", &uri_owned), sf("range", r)]),
                        ),
                    ])
                })
                .collect();
            list
        };
        let syms = if let Some(session) = self.cached_session(&uri_owned, doc)
            && let Ok((tape, _facts, prov)) = session.project_tape()
        {
            build_syms(&tape, Some((session.tree(), &prov)))
        } else {
            let ro = ReadOptions::default();
            with_doc_tape::<_, SourceError>(doc.text.as_bytes(), doc.format, &ro, |tape, _| {
                Ok(build_syms(tape, None))
            })
            .unwrap_or_default()
        };
        rpc_ok(id, SV::List(syms))
    }

    fn handle_formatting(&self, id: SV, params: Option<&SV>) -> String {
        if !self.formatting_enabled {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        let Some(p) = params else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing formatting params");
        };
        let Some(uri) = s_get(p, "textDocument").and_then(|td| s_str(td, "uri")) else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing textDocument.uri");
        };
        let Some(doc) = self.docs.get(uri) else {
            return rpc_ok(id, SV::List(Vec::new()));
        };
        if doc.too_large {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        let opts = s_get(p, "options");
        let tab_size = opts
            .and_then(|o| s_i64(o, "tabSize"))
            .unwrap_or(2)
            .clamp(1, 16) as u8;
        let insert_spaces = opts.and_then(|o| s_bool(o, "insertSpaces")).unwrap_or(true);
        match format_cst_bytes(doc.text.as_bytes(), doc.format, tab_size, !insert_spaces) {
            Ok(Some(formatted)) if formatted != doc.text.as_bytes() => {
                if let Ok(new_text) = String::from_utf8(formatted) {
                    let (el, ec) =
                        doc.line_index
                            .to_position(&doc.text, doc.text.len(), self.pos_encoding);
                    let edit = s_obj(vec![
                        sf("range", lsp_range(0, 0, el, ec)),
                        ss("newText", new_text),
                    ]);
                    rpc_ok(id, SV::List(vec![edit]))
                } else {
                    rpc_ok(id, SV::List(Vec::new()))
                }
            }
            _ => rpc_ok(id, SV::List(Vec::new())),
        }
    }

    fn handle_completion(&mut self, id: SV, params: Option<&SV>) -> String {
        let (uri, byte_off) = match self.resolve_doc_pos(&id, params, "Invalid completion params") {
            Ok(Some(v)) => v,
            Ok(None) => return rpc_ok(id, SV::List(Vec::new())),
            Err(e) => return e,
        };
        let doc = &self.docs[&uri];
        let session = self.cached_session(&uri, doc);
        let schema = self.schema_for_doc(doc);
        let items = completion_hover::build_completions(doc, byte_off, schema, session);
        rpc_ok(id, SV::List(items))
    }

    fn handle_code_action(&mut self, id: SV, params: Option<&SV>) -> String {
        let Some(p) = params else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing codeAction params");
        };
        let Some(uri) = s_get(p, "textDocument").and_then(|td| s_str(td, "uri")) else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing textDocument.uri");
        };
        let uri_owned = uri.to_owned();
        if self.docs.get(&uri_owned).is_none_or(|d| d.too_large) {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        self.ensure_parsed_cache(&uri_owned);
        let doc = &self.docs[&uri_owned];
        let enc = self.pos_encoding;
        let req_range = s_get(p, "range").and_then(|r| {
            let sp = s_get(r, "start")?;
            let ep = s_get(r, "end")?;
            let sl = s_usize(sp, "line")?;
            let sc = s_usize(sp, "character")?;
            let el = s_usize(ep, "line")?;
            let ec = s_usize(ep, "character")?;
            let s_off = doc.line_index.to_byte_offset(&doc.text, sl, sc, enc).ok()?;
            let e_off = doc.line_index.to_byte_offset(&doc.text, el, ec, enc).ok()?;
            Some((s_off.min(e_off), s_off.max(e_off)))
        });
        let only_kinds: Option<Vec<String>> = s_get(p, "context")
            .and_then(|c| s_get(c, "only"))
            .and_then(|o| match o {
                SV::List(xs) => Some(
                    xs.iter()
                        .filter_map(|v| match v {
                            SV::Utf8(s) => Some(s.clone()),
                            _ => None,
                        })
                        .collect(),
                ),
                _ => None,
            });
        let schema = self.schema.as_ref().or_else(|| {
            doc.schema_key
                .as_ref()
                .and_then(|k| self.doc_schemas.get(k))
                .map(|c| &c.loaded)
        });
        let session = self
            .parsed_cache
            .iter()
            .rev()
            .find(|e| e.uri == uri_owned && e.version == doc.version && e.format == doc.format)
            .and_then(|e| e.session.as_ref());
        let actions = code_actions::build_code_actions(
            &uri_owned,
            doc,
            req_range,
            only_kinds.as_deref(),
            enc,
            schema,
            session,
            &mut self.schema_scratch,
        );
        rpc_ok(id, SV::List(actions))
    }

    fn handle_definition(&mut self, id: SV, params: Option<&SV>) -> String {
        let (uri, byte_off) = match self.resolve_doc_pos(&id, params, "Invalid definition params") {
            Ok(Some(v)) => v,
            Ok(None) => return rpc_ok(id, SV::Null),
            Err(e) => return e,
        };
        let doc = &self.docs[&uri];
        let session = self.cached_session(&uri, doc);
        match nav_rename::find_definition(&uri, doc, byte_off, self.pos_encoding, session) {
            Some(loc) => rpc_ok(id, loc),
            None => rpc_ok(id, SV::Null),
        }
    }

    fn handle_prepare_rename(&mut self, id: SV, params: Option<&SV>) -> String {
        let (uri, byte_off) =
            match self.resolve_doc_pos(&id, params, "Invalid prepareRename params") {
                Ok(Some(v)) => v,
                Ok(None) => return rpc_ok(id, SV::Null),
                Err(e) => return e,
            };
        let doc = &self.docs[&uri];
        let session = self.cached_session(&uri, doc);
        match nav_rename::prepare_rename(doc, byte_off, self.pos_encoding, session) {
            Some(res) => rpc_ok(id, res),
            None => rpc_ok(id, SV::Null),
        }
    }

    fn handle_rename(&mut self, id: SV, params: Option<&SV>) -> String {
        let (uri, byte_off) = match self.resolve_doc_pos(&id, params, "Invalid rename params") {
            Ok(Some(v)) => v,
            Ok(None) => return rpc_ok(id, SV::Null),
            Err(e) => return e,
        };
        let Some(new_name) = params.and_then(|p| s_str(p, "newName")) else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing rename newName");
        };
        let doc = &self.docs[&uri];
        let session = self.cached_session(&uri, doc);
        match nav_rename::compute_rename(&uri, doc, byte_off, new_name, self.pos_encoding, session)
        {
            Ok(Some(edit)) => rpc_ok(id, edit),
            Ok(None) => rpc_ok(id, SV::Null),
            Err(msg) => rpc_err(id, RPC_INVALID_PARAMS, msg),
        }
    }
}

fn load_schema_from_raw(o: &CliOptions, path: &str, raw: &[u8]) -> Result<SchemaDoc, E> {
    #[allow(clippy::field_reassign_with_default)]
    let mut opts = {
        let mut opts = SchemaLoadOptions::default();
        opts.assert_format = o.schema_format_assert;
        opts
    };
    if let Some(d) = o.max_depth {
        opts.max_depth = d;
    }
    if let Some(n) = o.max_nodes {
        opts.max_nodes = n;
    }
    let dialect = super::schema::detect_schema_dialect(path, raw, o.schema_draft, o.schema_dtd);
    super::schema::load_schema_bytes(raw, dialect, &opts, &EmptyResolver)
        .map_err(|e| E::usage(format!("stury: {path}: {e}")))
}

fn load_offline_schema(o: &CliOptions, path: &str) -> Result<SchemaDoc, E> {
    let raw = read_file_bounded(path, o.max_memory)?;
    load_schema_from_raw(o, path, &raw)
}

fn load_offline_schema_jailed(
    o: &CliOptions,
    jail: &JailedWorkspace,
    canon: &std::path::Path,
    label: &str,
) -> Result<SchemaDoc, E> {
    let cap = o.max_memory.map_or(DEFAULT_MAX_SCHEMA_BYTES, |m| {
        (m as u64).min(DEFAULT_MAX_SCHEMA_BYTES)
    });
    let raw = jail
        .read_resolved_capped(canon, label, cap)
        .map_err(|e| E::usage(format!("stury: {label}: {e}")))?;
    load_schema_from_raw(o, label, &raw)
}

pub(crate) fn run_lsp(o: &CliOptions) -> Res {
    let schema = match o.schema_path {
        Some(ref p) => Some(load_offline_schema(o, p)?),
        None => None,
    };
    let project_cfg = discover_and_load(o).ok().flatten();
    let mut state = LspState::new(o, schema, project_cfg);
    let max_req = o
        .serve_max_request_bytes
        .unwrap_or(DEFAULT_MAX_REQUEST_BYTES);
    let (tx, rx) = mpsc::sync_channel::<ReaderEvent>(16);

    // Spawn stdin reader thread. NEVER call `.join()` on exit so blocked stdin reads cannot hang shutdown.
    let _reader = thread::spawn(move || {
        let stdin = io::stdin();
        let mut br = BufReader::new(stdin.lock());
        loop {
            match read_rpc_message(&mut br, max_req, false) {
                Ok(RpcRead::Eof) => {
                    let _ = tx.send(ReaderEvent::Eof);
                    break;
                }
                Ok(RpcRead::Err(m, _)) => {
                    let _ = tx.send(ReaderEvent::FramingErr(m));
                    break;
                }
                Ok(RpcRead::Msg(body, _)) => {
                    if tx.send(ReaderEvent::Msg(body)).is_err() {
                        break;
                    }
                }
                Err(_) => {
                    let _ = tx.send(ReaderEvent::IoErr);
                    break;
                }
            }
        }
    });

    let stdout = io::stdout();
    let mut out = stdout.lock();
    loop {
        if let Some(code) = state.exit_code {
            return Ok(RunExit::Code(code));
        }
        let timeout = state.next_timeout();
        match rx.recv_timeout(timeout) {
            Ok(ReaderEvent::Msg(body)) => {
                state.handle_message(&body, &mut out);
                if state.exit_code.is_none() && !state.pending_diag.is_empty() {
                    state.flush_due_diagnostics(&mut out);
                }
            }
            Ok(ReaderEvent::FramingErr(msg)) => {
                let _ =
                    write_content_length(&mut out, &rpc_err(SV::Null, RPC_INVALID_REQUEST, &msg));
                return Ok(RunExit::Code(1));
            }
            Ok(ReaderEvent::Eof) | Ok(ReaderEvent::IoErr) | Err(RecvTimeoutError::Disconnected) => {
                return Ok(RunExit::Code(if state.shutdown_received {
                    EXIT_OK
                } else {
                    1
                }));
            }
            Err(RecvTimeoutError::Timeout) => state.flush_due_diagnostics(&mut out),
        }
    }
}

fn id_to_key(v: &SV) -> String {
    match v {
        SV::Int64(n) => format!("i:{n}"),
        SV::UInt64(n) => format!("u:{n}"),
        SV::Utf8(s) => format!("s:{s}"),
        _ => "null".into(),
    }
}

pub(super) fn lsp_range(sl: u32, sc: u32, el: u32, ec: u32) -> SV {
    s_obj(vec![
        sf(
            "start",
            s_obj(vec![
                sf("line", SV::Int64(sl.into())),
                sf("character", SV::Int64(sc.into())),
            ]),
        ),
        sf(
            "end",
            s_obj(vec![
                sf("line", SV::Int64(el.into())),
                sf("character", SV::Int64(ec.into())),
            ]),
        ),
    ])
}

fn zero_range() -> SV {
    lsp_range(0, 0, 0, 0)
}

fn is_jq_ident(s: &str) -> bool {
    let mut bs = s.bytes();
    let Some(first) = bs.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == b'_')
        && bs.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn join_jq_key(parent: &str, key: &str) -> String {
    let mut out = String::with_capacity(parent.len() + key.len() + 4);
    if parent == "." {
        out.push('.');
    } else {
        out.push_str(parent);
        out.push('.');
    }
    if is_jq_ident(key) {
        out.push_str(key);
    } else {
        out.push('"');
        for ch in key.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => {
                    let _ =
                        std::fmt::Write::write_fmt(&mut out, format_args!("\\u{:04x}", c as u32));
                }
                c => out.push(c),
            }
        }
        out.push('"');
    }
    out
}

fn merge_spans(a: Option<(usize, usize)>, b: Option<(usize, usize)>) -> Option<(usize, usize)> {
    match (a, b) {
        (Some((as_, ae)), Some((bs, be))) => Some((as_.min(bs), ae.max(be))),
        (a, None) => a,
        (None, b) => b,
    }
}

fn tape_leaf_span(node: stury::model::Node) -> Option<(usize, usize)> {
    let kind = node.kind();
    if node.is_container()
        || (node.flags() & node_flags::IN_ARENA) != 0
        || kind.is_some_and(NodeKind::is_inline_typed)
    {
        return None;
    }
    let start = (node.lo() & ((1u64 << 40) - 1)) as usize;
    let len = node.n() as usize;
    if len == 0
        && matches!(
            kind,
            Some(NodeKind::True | NodeKind::False | NodeKind::Null | NodeKind::Number)
        )
    {
        return None;
    }
    Some((start, start.saturating_add(len)))
}

fn tape_node_byte_span(
    tape: &TreeTape<'_>,
    idx: usize,
    prov_ctx: Option<(&CstTree, &[TapeProvenance])>,
) -> Option<(usize, usize)> {
    if let Some((tree, prov)) = prov_ctx
        && let Some(&p) = prov.get(idx)
        && let Some(sp) = prov_byte_span(tree, p)
    {
        return Some(sp);
    }
    let nodes = tape.nodes();
    let node = *nodes.get(idx)?;
    if !node.is_container() {
        return tape_leaf_span(node);
    }
    let end = tape.next_sibling(idx).min(nodes.len());
    let mut span = None;
    for &n in &nodes[idx + 1..end] {
        span = merge_spans(span, tape_leaf_span(n));
    }
    span
}

fn collect_symbol_spans(
    tape: &TreeTape<'_>,
    prov_ctx: Option<(&CstTree, &[TapeProvenance])>,
    out: &mut HashMap<String, (usize, usize)>,
) {
    let nodes = tape.nodes();
    if nodes.is_empty() {
        return;
    }
    let root_idx = if nodes[0].kind() == Some(NodeKind::Document) {
        let end = tape.next_sibling(0).min(nodes.len());
        let mut cur = 1usize;
        let mut elem_count = 0usize;
        let mut single_elem = None;
        let mut other = false;
        while cur < end {
            let cn = nodes[cur];
            match cn.kind() {
                Some(NodeKind::Element) => {
                    elem_count += 1;
                    single_elem = Some(cur);
                }
                Some(NodeKind::Text) if cn.is_ws_only() => {}
                Some(NodeKind::Comment | NodeKind::Doctype) => {}
                _ => other = true,
            }
            cur = tape.next_sibling(cur);
        }
        if elem_count == 1 && !other {
            single_elem.unwrap_or(0)
        } else {
            0
        }
    } else {
        0
    };

    let mut stack: Vec<(usize, String, usize)> = vec![(root_idx, ".".into(), 0)];
    let mut key_buf = Vec::new();
    while let Some((idx, path, depth)) = stack.pop() {
        if out.len() >= MAX_SYMBOLS * 2 {
            break;
        }
        if let Some(sp) = tape_node_byte_span(tape, idx, prov_ctx) {
            out.entry(path.clone()).or_insert(sp);
        }
        if depth >= 12 {
            continue;
        }
        let end = tape.next_sibling(idx).min(nodes.len());
        match nodes[idx].kind() {
            Some(NodeKind::Object) => {
                let mut cur = idx + 1;
                let mut children = Vec::new();
                while cur < end {
                    let kn = nodes[cur];
                    let val_idx = tape.next_sibling(cur);
                    if val_idx >= end {
                        break;
                    }
                    if !kn.is_container()
                        && let Ok(ks) =
                            core::str::from_utf8(tape.decode_key_bytes(kn, &mut key_buf))
                    {
                        let child_path = join_jq_key(&path, ks);
                        let member_span = merge_spans(
                            tape_node_byte_span(tape, cur, prov_ctx),
                            tape_node_byte_span(tape, val_idx, prov_ctx),
                        );
                        if let Some(sp) = member_span {
                            out.entry(child_path.clone()).or_insert(sp);
                        }
                        children.push((val_idx, child_path, depth + 1));
                    }
                    cur = tape.next_sibling(val_idx);
                }
                for c in children.into_iter().rev() {
                    stack.push(c);
                }
            }
            Some(NodeKind::Array) => {
                let mut cur = idx + 1;
                let mut i = 0usize;
                let mut children = Vec::new();
                while cur < end {
                    let child_path = format!("{path}[{i}]");
                    children.push((cur, child_path, depth + 1));
                    cur = tape.next_sibling(cur);
                    i += 1;
                }
                for c in children.into_iter().rev() {
                    stack.push(c);
                }
            }
            Some(NodeKind::Element) => {
                let mut cur = idx + 1;
                // Skip tag name node if present.
                if cur < end && nodes[cur].kind() == Some(NodeKind::String) {
                    cur = tape.next_sibling(cur);
                }
                let mut children = Vec::new();
                let mut tag_counts: HashMap<String, usize> = HashMap::new();
                let mut scan = cur;
                while scan < end {
                    if nodes[scan].kind() == Some(NodeKind::Element)
                        && scan + 1 < end
                        && let Ok(tn) = core::str::from_utf8(
                            tape.decode_key_bytes(nodes[scan + 1], &mut key_buf),
                        )
                    {
                        *tag_counts.entry(tn.to_owned()).or_insert(0) += 1;
                    }
                    scan = tape.next_sibling(scan);
                }
                let mut tag_seen: HashMap<String, usize> = HashMap::new();
                while cur < end {
                    match nodes[cur].kind() {
                        Some(NodeKind::Attr) => {
                            let attr_end = tape.next_sibling(cur).min(end);
                            if cur + 1 < attr_end
                                && let Ok(an) = core::str::from_utf8(
                                    tape.decode_key_bytes(nodes[cur + 1], &mut key_buf),
                                )
                            {
                                let key = format!("@{an}");
                                let child_path = join_jq_key(&path, &key);
                                if let Some(sp) = tape_node_byte_span(tape, cur, prov_ctx) {
                                    out.entry(child_path).or_insert(sp);
                                }
                            }
                        }
                        Some(NodeKind::Element) => {
                            if cur + 1 < end
                                && let Ok(tn) = core::str::from_utf8(
                                    tape.decode_key_bytes(nodes[cur + 1], &mut key_buf),
                                )
                            {
                                let base = join_jq_key(&path, tn);
                                let total = tag_counts.get(tn).copied().unwrap_or(1);
                                let child_path = if total > 1 {
                                    let entry = tag_seen.entry(tn.to_owned()).or_insert(0);
                                    let idx_n = *entry;
                                    *entry += 1;
                                    format!("{base}[{idx_n}]")
                                } else {
                                    base
                                };
                                children.push((cur, child_path, depth + 1));
                            }
                        }
                        _ => {}
                    }
                    cur = tape.next_sibling(cur);
                }
                for c in children.into_iter().rev() {
                    stack.push(c);
                }
            }
            _ => {}
        }
    }
}

fn lsp_diag(sl: u32, sc: u32, el: u32, ec: u32, severity: i64, source: &str, msg: &str) -> SV {
    s_obj(vec![
        sf("range", lsp_range(sl, sc, el, ec)),
        sf("severity", SV::Int64(severity)),
        ss("source", source),
        ss("message", msg),
    ])
}

fn publish_diags(uri: &str, version: i64, diags: Vec<SV>) -> String {
    rpc_notify(
        "textDocument/publishDiagnostics",
        s_obj(vec![
            ss("uri", uri),
            sf("version", SV::Int64(version)),
            sf("diagnostics", SV::List(diags)),
        ]),
    )
}

pub(super) fn code_action(title: &str, kind: &str, uri: &str, edits: Vec<SV>) -> SV {
    let changes = s_obj(vec![sf(uri, SV::List(edits))]);
    s_obj(vec![
        ss("title", title),
        ss("kind", kind),
        sf("edit", s_obj(vec![sf("changes", changes)])),
    ])
}
