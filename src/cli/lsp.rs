//! Lightweight synchronous stdio Language Server Protocol (`stury lsp`) server.
//!
//! Zero async runtime, zero new dependencies, strict `Content-Length` framing via
//! [`crate::cli::jsonrpc`], offline-only schema validation with cooperative [`CancelToken`],
//! and lossless Layer-5 formatting via `formats::dispatch::format_cst_bytes`.

#![forbid(unsafe_code)]

use std::cmp::Ordering;
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::fmt::Write as _;
use std::io::{self, BufReader};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use stury::formats::dispatch::{ReadOptions, format_cst_bytes, validate_bytes, with_doc_tape};
use stury::formats::json as fjson;
use stury::host::{CancelToken, InlineExecutor};
use stury::model::columnar::ScalarValue as SV;
use stury::model::diag::{SqCheckResult, SqFinding, SqLoc, SqSeverity};
use stury::model::format::FormatId as F;
use stury::model::write::write_json_escaped_str;
use stury::model::{NodeKind, SourceError, SourceErrorKind, TreeTape, node_flags};
use stury::ops::outline::{OutlineOptions, PathStyle, outline_tape};
use stury::ops::schema::{
    EmptyResolver, ExecTier, SchemaDoc, SchemaLoadOptions, ValidateOptions,
    ValidateScratch, ValidationDetail, ValidationReport, ValidationStats, load_dtd_schema,
    load_json_schema, load_xsd_schema, parse_ddl_schema_with_options,
    validate_json_bytes_with_cancel, validate_tape_with_cancel, validate_xml_bytes_with_cancel,
};

use super::RunExit;
use super::args::CliOptions;
use super::diag::{CliError as E, EXIT_OK};
use super::input::{Res, s_obj, sb, sf, ss};
use super::io::{detect_format_from_path, read_file_bounded};
use super::jsonrpc::{
    RPC_INVALID_PARAMS, RPC_INVALID_REQUEST, RPC_METHOD_NOT_FOUND, RPC_PARSE_ERROR,
    RPC_REQUEST_CANCELLED, RpcRead, read_rpc_message, rpc_err, rpc_notify, rpc_ok,
    write_content_length,
};

const DEFAULT_MAX_DOC_BYTES: usize = 8 * 1024 * 1024;
const DEFAULT_MAX_TOTAL_BYTES: usize = 64 * 1024 * 1024;
const DEFAULT_MAX_DOCS: usize = 64;
const DEFAULT_MAX_REQUEST_BYTES: usize = 16 * 1024 * 1024;
const DEBOUNCE_THRESHOLD_BYTES: usize = 256 * 1024;
const DEBOUNCE_DELAY: Duration = Duration::from_millis(120);
const MAX_DIAGS: usize = 200;
const MAX_SYMBOLS: usize = 2_000;
const MAX_CANCELLED_IDS: usize = 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
enum PosEncoding {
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
struct LineIndex {
    line_starts: Vec<usize>,
}

impl LineIndex {
    fn new(text: &str) -> Self {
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
    fn to_byte_offset(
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

    fn to_position(&self, text: &str, byte_offset: usize, enc: PosEncoding) -> (u32, u32) {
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

struct DocEntry {
    format: F,
    version: i64,
    text: String,
    too_large: bool,
}

enum ReaderEvent {
    Msg(Vec<u8>),
    FramingErr(String),
    Eof,
    IoErr,
}

struct LspState {
    docs: HashMap<String, DocEntry>,
    total_bytes: usize,
    max_doc_bytes: usize,
    max_total_bytes: usize,
    max_docs: usize,
    default_format: Option<F>,
    formatting_enabled: bool,
    pos_encoding: PosEncoding,
    schema: Option<SchemaDoc>,
    schema_scratch: ValidateScratch,
    pending_diag: HashMap<String, (Instant, i64)>,
    cancelled_ids: VecDeque<String>,
    shutdown_received: bool,
    exit_code: Option<u8>,
}

impl LspState {
    fn new(o: &CliOptions, schema: Option<SchemaDoc>) -> Self {
        Self {
            docs: HashMap::new(),
            total_bytes: 0,
            max_doc_bytes: o.lsp_max_doc_bytes.unwrap_or(DEFAULT_MAX_DOC_BYTES),
            max_total_bytes: DEFAULT_MAX_TOTAL_BYTES,
            max_docs: o.lsp_max_docs.unwrap_or(DEFAULT_MAX_DOCS),
            default_format: o.from,
            formatting_enabled: !o.lsp_no_formatting,
            pos_encoding: PosEncoding::Utf16,
            schema,
            schema_scratch: ValidateScratch::new(),
            pending_diag: HashMap::new(),
            cancelled_ids: VecDeque::new(),
            shutdown_received: false,
            exit_code: None,
        }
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
        if let Some(pos) = self.cancelled_ids.iter().position(|existing| existing == id) {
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
                "hcl" | "terraform" => return F::Hcl,
                "ini" => return F::Ini,
                "dotenv" => return F::Dotenv,
                "properties" => return F::Properties,
                "lua" => return F::Lua,
                "csv" => return F::Csv,
                "tsv" => return F::Tsv,
                "ndjson" | "jsonl" => return F::Ndjson,
                _ => {}
            }
        }
        let path_part = uri.strip_prefix("file://").unwrap_or(uri);
        detect_format_from_path(Some(path_part)).unwrap_or(F::Json)
    }

    fn should_debounce(&self, doc: &DocEntry) -> bool {
        self.schema.is_some() || doc.text.len() > DEBOUNCE_THRESHOLD_BYTES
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
            let notif = self.build_diagnostics_notification(uri);
            if let Some(n) = notif {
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
        let text = doc.text.clone();
        let fmt = doc.format;
        let idx = LineIndex::new(&text);
        let mut diags = Vec::new();
        let ro = ReadOptions::default();

        // Syntax validation.
        let cancel_tok = super::cancel::token();
        if let Err(e) = validate_bytes(text.as_bytes(), fmt, &ro, &InlineExecutor, cancel_tok) {
            if e.kind == SourceErrorKind::Cancelled {
                return None;
            }
            let off = e.offset.and_then(|o| usize::try_from(o).ok()).unwrap_or(0);
            let (sl, sc) = idx.to_position(&text, off, enc);
            let (_, ec) = idx.to_position(&text, off.saturating_add(1).min(text.len()), enc);
            diags.push(lsp_diag(sl, sc, sl, ec.max(sc), 1, "stury", &e.message));
        } else if let Some(ref schema) = self.schema {
            let mut opts = ValidateOptions::default();
            opts.max_errors = MAX_DIAGS;
            let rep = run_schema_validation(
                schema,
                fmt,
                text.as_bytes(),
                &opts,
                &mut self.schema_scratch,
                Some(cancel_tok),
            );
            if rep.cancelled {
                return None;
            }
            for (f, detail) in rep.result.findings.iter().zip(&rep.details).take(MAX_DIAGS) {
                let off = f.loc.as_ref().map_or(0, |l| l.offset);
                let len = f.loc.as_ref().map_or(1, |l| l.length.max(1));
                let (sl, sc) = idx.to_position(&text, off, enc);
                let (el, ec) = idx.to_position(&text, off.saturating_add(len).min(text.len()), enc);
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
                    DocEntry {
                        format: fmt,
                        version,
                        text: stored,
                        too_large,
                    },
                );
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
                let enc = self.pos_encoding;
                let max_doc = self.max_doc_bytes;
                let max_tot = self.max_total_bytes;
                let Some(doc) = self.docs.get_mut(uri) else {
                    return;
                };
                doc.version = version;
                let mut total = self.total_bytes;
                for ch in changes {
                    let Some(new_text) = s_str(ch, "text") else {
                        continue;
                    };
                    if let Some(range) = s_get(ch, "range") {
                        if doc.too_large {
                            continue;
                        }
                        let idx = LineIndex::new(&doc.text);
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
                            idx.to_byte_offset(&doc.text, sl, sc, enc),
                            idx.to_byte_offset(&doc.text, el, ec, enc),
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
                                doc.text.replace_range(s_off..e_off, new_text);
                                total = nt;
                            }
                            _ => {
                                total = total.saturating_sub(cur_len);
                                doc.text.clear();
                                doc.text.shrink_to_fit();
                                doc.too_large = true;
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
                    }
                }
                self.total_bytes = total;
                self.schedule_diagnostics(uri, false, out);
            }
            "textDocument/didClose" => {
                if let Some(uri) = params
                    .and_then(|p| s_get(p, "textDocument"))
                    .and_then(|td| s_str(td, "uri"))
                {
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
                    self.schedule_diagnostics(uri, true, out);
                }
            }
            _ => {}
        }
    }

    fn handle_initialize(&mut self, id: SV, params: Option<&SV>) -> String {
        if let Some(SV::List(encs)) = params
            .and_then(|p| s_get(p, "capabilities"))
            .and_then(|c| s_get(c, "general"))
            .and_then(|g| s_get(g, "positionEncodings"))
            && encs
                .iter()
                .any(|v| matches!(v, SV::Utf8(s) if s == "utf-8"))
        {
            self.pos_encoding = PosEncoding::Utf8;
        }
        let sync = s_obj(vec![
            sb("openClose", true),
            sf("change", SV::Int64(2)),
            sf("save", s_obj(vec![sb("includeText", false)])),
        ]);
        let caps = s_obj(vec![
            ss("positionEncoding", self.pos_encoding.as_str()),
            sf("textDocumentSync", sync),
            sb("hoverProvider", true),
            sb("documentSymbolProvider", true),
            sb("documentFormattingProvider", self.formatting_enabled),
            sf(
                "completionProvider",
                s_obj(vec![sf(
                    "triggerCharacters",
                    SV::List(vec![SV::Utf8("\"".into()), SV::Utf8(":".into())]),
                )]),
            ),
            sb("codeActionProvider", true),
        ]);
        let info = s_obj(vec![ss("name", "stury"), ss("version", stury::VERSION)]);
        rpc_ok(
            id,
            s_obj(vec![sf("capabilities", caps), sf("serverInfo", info)]),
        )
    }

    fn handle_hover(&self, id: SV, params: Option<&SV>) -> String {
        let Some((doc, line, ch)) = self.doc_and_pos(params) else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Invalid hover params");
        };
        if doc.too_large {
            return rpc_ok(id, SV::Null);
        }
        let idx = LineIndex::new(&doc.text);
        let Ok(byte_off) = idx.to_byte_offset(&doc.text, line, ch, self.pos_encoding) else {
            return rpc_err(
                id,
                RPC_INVALID_PARAMS,
                "Position out of bounds or mid-surrogate",
            );
        };
        let ro = ReadOptions::default();
        let hover = with_doc_tape::<_, SourceError>(
            doc.text.as_bytes(),
            doc.format,
            &ro,
            |tape, _facts| {
                Ok(
                    find_node_at_offset(tape, byte_off).map(|(nid, path, kind, val_len)| {
                        let mut md = format!("**{kind}** at `{path}`");
                        if let Some(len) = val_len {
                            md.push_str(&format!(" ({len} bytes)"));
                        }
                        if let Some(clen) = tape.container_len(nid as u32) {
                            md.push_str(&format!(" — {clen} children"));
                        }
                        md
                    }),
                )
            },
        )
        .ok()
        .flatten();
        match hover {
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

    fn handle_document_symbol(&self, id: SV, params: Option<&SV>) -> String {
        let Some(uri) = params
            .and_then(|p| s_get(p, "textDocument"))
            .and_then(|td| s_str(td, "uri"))
        else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing textDocument.uri");
        };
        let Some(doc) = self.docs.get(uri) else {
            return rpc_ok(id, SV::List(Vec::new()));
        };
        if doc.too_large {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        let ro = ReadOptions::default();
        let opts = OutlineOptions {
            budget_bytes: 64 * 1024,
            max_depth: Some(12),
            path_style: PathStyle::Jq,
            ..OutlineOptions::default()
        };
        let syms =
            with_doc_tape::<_, SourceError>(doc.text.as_bytes(), doc.format, &ro, |tape, _| {
                let report = outline_tape(doc.format.name(), tape, &opts);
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
                        let name = if entry.path == "." {
                            "<root>".to_owned()
                        } else {
                            entry.path.clone()
                        };
                        let r = zero_range();
                        s_obj(vec![
                            ss("name", name),
                            sf("kind", SV::Int64(kind)),
                            sf("location", s_obj(vec![ss("uri", uri), sf("range", r)])),
                        ])
                    })
                    .collect();
                Ok(list)
            })
            .unwrap_or_default();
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
                    let idx = LineIndex::new(&doc.text);
                    let (el, ec) = idx.to_position(&doc.text, doc.text.len(), self.pos_encoding);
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

    fn handle_completion(&self, id: SV, params: Option<&SV>) -> String {
        let Some((doc, line, ch)) = self.doc_and_pos(params) else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Invalid completion params");
        };
        if doc.too_large {
            return rpc_ok(id, SV::List(Vec::new()));
        }
        let idx = LineIndex::new(&doc.text);
        let Ok(_byte_off) = idx.to_byte_offset(&doc.text, line, ch, self.pos_encoding) else {
            return rpc_err(
                id,
                RPC_INVALID_PARAMS,
                "Position out of bounds or mid-surrogate",
            );
        };
        let mut items = Vec::new();
        let mut seen = BTreeSet::new();
        // Sibling array-element keys from existing parsed document.
        let ro = ReadOptions::default();
        let _ = with_doc_tape::<_, SourceError>(doc.text.as_bytes(), doc.format, &ro, |tape, _| {
            collect_sibling_keys(tape, &mut seen);
            Ok(())
        });
        let is_json_dialect = matches!(doc.format, F::Json | F::Jsonc | F::Json5 | F::Ndjson | F::Rfc7464);
        for key in seen.into_iter().take(100) {
            let insert_text = if is_json_dialect {
                let mut escaped = Vec::with_capacity(key.len() + 2);
                write_json_escaped_str(key.as_bytes(), false, &mut escaped);
                String::from_utf8(escaped).unwrap_or_else(|_| format!("\"{key}\""))
            } else {
                key.clone()
            };
            items.push(s_obj(vec![
                ss("label", key),
                sf("kind", SV::Int64(10)), // Property
                ss("insertText", insert_text),
            ]));
        }
        rpc_ok(id, SV::List(items))
    }

    fn handle_code_action(&self, id: SV, params: Option<&SV>) -> String {
        let Some(p) = params else {
            return rpc_err(id, RPC_INVALID_PARAMS, "Missing codeAction params");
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
        let mut actions = Vec::new();
        let idx = LineIndex::new(&doc.text);
        let enc = self.pos_encoding;

        if doc.format == F::Json {
            // 1. Minimal single-span trailing comma removal (verified valid strict JSON).
            if let Some(comma_off) = find_trailing_comma(&doc.text) {
                let mut patched = doc.text.clone();
                patched.remove(comma_off);
                if fjson::build_with_options(patched.as_bytes(), fjson::ParseOptions::default())
                    .is_ok()
                {
                    let (sl, sc) = idx.to_position(&doc.text, comma_off, enc);
                    let (el, ec) = idx.to_position(&doc.text, comma_off + 1, enc);
                    let edit = s_obj(vec![
                        sf("range", lsp_range(sl, sc, el, ec)),
                        ss("newText", ""),
                    ]);
                    actions.push(code_action(
                        "Remove trailing comma",
                        "quickfix",
                        uri,
                        vec![edit],
                    ));
                }
            }
            // 2. Minimal single-span quote unquoted / single-quoted key (verified strict JSON).
            if let Some((start, end, replacement)) = find_unquoted_or_single_quoted_key(&doc.text) {
                let mut patched = doc.text.clone();
                patched.replace_range(start..end, &replacement);
                if fjson::build_with_options(patched.as_bytes(), fjson::ParseOptions::default())
                    .is_ok()
                {
                    let (sl, sc) = idx.to_position(&doc.text, start, enc);
                    let (el, ec) = idx.to_position(&doc.text, end, enc);
                    let edit = s_obj(vec![
                        sf("range", lsp_range(sl, sc, el, ec)),
                        ss("newText", replacement),
                    ]);
                    actions.push(code_action(
                        "Quote JSON object key",
                        "quickfix",
                        uri,
                        vec![edit],
                    ));
                }
            }
            // 3. source.sortKeys on valid strict JSON.
            if let Ok(tape) =
                fjson::build_with_options(doc.text.as_bytes(), fjson::ParseOptions::default())
                && let Some(new_text) = sort_json_tape_if_unsorted(&tape)
            {
                let (el, ec) = idx.to_position(&doc.text, doc.text.len(), enc);
                let edit = s_obj(vec![
                    sf("range", lsp_range(0, 0, el, ec)),
                    ss("newText", new_text),
                ]);
                actions.push(code_action(
                    "Sort object keys",
                    "source.sortKeys",
                    uri,
                    vec![edit],
                ));
            }
        }
        rpc_ok(id, SV::List(actions))
    }

    fn doc_and_pos<'a>(&'a self, params: Option<&SV>) -> Option<(&'a DocEntry, usize, usize)> {
        let p = params?;
        let uri = s_get(p, "textDocument").and_then(|td| s_str(td, "uri"))?;
        let pos = s_get(p, "position")?;
        let line = s_usize(pos, "line")?;
        let ch = s_usize(pos, "character")?;
        let doc = self.docs.get(uri)?;
        Some((doc, line, ch))
    }
}

fn run_schema_validation(
    schema: &SchemaDoc,
    fmt: F,
    bytes: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    match fmt {
        F::Json => validate_json_bytes_with_cancel(schema, bytes, opts, scratch, cancel),
        #[cfg(feature = "fmt-xml")]
        F::Xml => validate_xml_bytes_with_cancel(schema, bytes, opts, scratch, cancel),
        _ => {
            let cancelled_rep = || ValidationReport {
                valid: false,
                result: SqCheckResult::default(),
                details: Vec::new(),
                max_tier_used: ExecTier::Tier2TapeVec,
                truncated: true,
                cancelled: true,
                stats: ValidationStats::default(),
            };
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return cancelled_rep();
            }
            let ro = ReadOptions::default();
            match with_doc_tape::<_, SourceError>(bytes, fmt, &ro, |tape, _| {
                Ok(validate_tape_with_cancel(
                    schema, tape, opts, scratch, cancel,
                ))
            }) {
                Ok(rep) => rep,
                Err(e) => {
                    if cancel.is_some_and(CancelToken::is_cancelled) {
                        return cancelled_rep();
                    }
                    let mut result = SqCheckResult::default();
                    result.push(SqFinding {
                        severity: SqSeverity::Error,
                        message: format!("{} syntax error: {}", fmt.name(), e.message),
                        loc: e.offset.and_then(|o| usize::try_from(o).ok()).map(|offset| {
                            SqLoc {
                                offset,
                                length: 1,
                                line: None,
                                column: None,
                                format: Some(fmt.name().to_owned()),
                                file: None,
                            }
                        }),
                    });
                    ValidationReport {
                        valid: false,
                        result,
                        details: vec![ValidationDetail {
                            rule_id: "syntax",
                            instance_path: String::new(),
                            schema_path: "#".into(),
                        }],
                        max_tier_used: ExecTier::Tier2TapeVec,
                        truncated: false,
                        cancelled: false,
                        stats: ValidationStats::default(),
                    }
                }
            }
        }
    }
}

fn load_offline_schema(o: &CliOptions, path: &str) -> Result<SchemaDoc, E> {
    let raw = read_file_bounded(path, o.max_memory)?;
    let opts = SchemaLoadOptions {
        assert_format: o.schema_format_assert,
        ..SchemaLoadOptions::default()
    };
    let lower = path.to_ascii_lowercase();
    let me = |e: stury::ops::schema::SchemaError| E::usage(format!("stury: {path}: {e}"));
    if lower.ends_with(".dtd") {
        load_dtd_schema(&raw, &opts).map_err(me)
    } else if lower.ends_with(".xsd") {
        load_xsd_schema(&raw, &opts, &EmptyResolver).map_err(me)
    } else if lower.ends_with(".sql") || lower.ends_with(".ddl") {
        let s = core::str::from_utf8(&raw)
            .map_err(|_| E::usage(format!("stury: {path}: non-UTF-8 DDL")))?;
        parse_ddl_schema_with_options(s, &opts).map_err(me)
    } else {
        load_json_schema(&raw, &opts, &EmptyResolver).map_err(me)
    }
}

pub(crate) fn run_lsp(o: &CliOptions) -> Res {
    let schema = match o.schema_path {
        Some(ref p) => Some(load_offline_schema(o, p)?),
        None => None,
    };
    let mut state = LspState::new(o, schema);
    let max_req = o
        .serve_max_request_bytes
        .unwrap_or(DEFAULT_MAX_REQUEST_BYTES);
    let (tx, rx) = mpsc::channel::<ReaderEvent>();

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

fn s_get<'a>(v: &'a SV, key: &str) -> Option<&'a SV> {
    let SV::Struct(fs) = v else { return None };
    fs.iter()
        .rev()
        .find_map(|(k, val)| (k.as_ref() == key).then_some(val))
}

fn s_str<'a>(v: &'a SV, key: &str) -> Option<&'a str> {
    match s_get(v, key)? {
        SV::Utf8(s) => Some(s),
        _ => None,
    }
}

fn s_i64(v: &SV, key: &str) -> Option<i64> {
    match s_get(v, key)? {
        SV::Int64(n) => Some(*n),
        SV::UInt64(n) => i64::try_from(*n).ok(),
        _ => None,
    }
}

fn s_usize(v: &SV, key: &str) -> Option<usize> {
    s_i64(v, key).and_then(|n| usize::try_from(n).ok())
}

fn s_bool(v: &SV, key: &str) -> Option<bool> {
    match s_get(v, key)? {
        SV::Bool(b) => Some(*b),
        _ => None,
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

fn lsp_range(sl: u32, sc: u32, el: u32, ec: u32) -> SV {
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

fn code_action(title: &str, kind: &str, uri: &str, edits: Vec<SV>) -> SV {
    let changes = s_obj(vec![sf(uri, SV::List(edits))]);
    s_obj(vec![
        ss("title", title),
        ss("kind", kind),
        sf("edit", s_obj(vec![sf("changes", changes)])),
    ])
}

fn find_node_at_offset(
    tape: &TreeTape<'_>,
    byte_off: usize,
) -> Option<(usize, String, &'static str, Option<usize>)> {
    let nodes = tape.nodes();
    if nodes.is_empty() {
        return None;
    }
    let mut best: Option<(usize, &'static str, Option<usize>)> = None;
    for (idx, n) in nodes.iter().enumerate() {
        let kind_enum = n.kind();
        let kind = match kind_enum {
            Some(NodeKind::Object) => "object",
            Some(NodeKind::Array) => "array",
            Some(NodeKind::String) => "string",
            Some(NodeKind::Number | NodeKind::Int | NodeKind::Uint | NodeKind::Float) => "number",
            Some(NodeKind::True | NodeKind::False) => "boolean",
            Some(NodeKind::Null) => "null",
            Some(NodeKind::Element) => "element",
            Some(NodeKind::Document) => "document",
            _ => "value",
        };
        let is_inline_typed = kind_enum.is_some_and(NodeKind::is_inline_typed);
        if !n.is_container() && (n.flags() & node_flags::IN_ARENA) == 0 && !is_inline_typed {
            let start = (n.lo() & ((1u64 << 40) - 1)) as usize;
            let len = n.n() as usize;
            let skip_zero_len = len == 0
                && matches!(
                    kind_enum,
                    Some(NodeKind::True | NodeKind::False | NodeKind::Null | NodeKind::Number)
                );
            if !skip_zero_len && byte_off >= start && byte_off <= start.saturating_add(len) {
                best = Some((idx, kind, Some(len)));
            }
        }
        if best.is_none() && idx == 0 {
            best = Some((idx, kind, None));
        }
    }
    let (idx, kind, len) = best?;
    let path = if idx == 0 {
        ".".into()
    } else {
        format!("node#{idx}")
    };
    Some((idx, path, kind, len))
}

fn collect_sibling_keys(tape: &TreeTape<'_>, out: &mut BTreeSet<String>) {
    let nodes = tape.nodes();
    let mut buf = Vec::new();
    for (idx, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Object) {
            let mut cur = idx + 1;
            let end = tape.next_sibling(idx).min(nodes.len());
            while cur < end {
                let kn = nodes[cur];
                if !kn.is_container() {
                    let key_bytes = tape.decode_key_bytes(kn, &mut buf);
                    if let Ok(ks) = core::str::from_utf8(key_bytes) {
                        out.insert(ks.to_owned());
                    }
                }
                let val_idx = tape.next_sibling(cur);
                if val_idx >= end {
                    break;
                }
                cur = tape.next_sibling(val_idx);
            }
        }
    }
}

fn find_trailing_comma(text: &str) -> Option<usize> {
    let b = text.as_bytes();
    let mut i = 0;
    let mut in_str = false;
    let mut esc = false;
    while i < b.len() {
        let c = b[i];
        if in_str {
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if c == b'"' {
            in_str = true;
            i += 1;
            continue;
        }
        if c == b',' {
            let mut j = i + 1;
            while j < b.len() && matches!(b[j], b' ' | b'\t' | b'\r' | b'\n') {
                j += 1;
            }
            if j < b.len() && matches!(b[j], b'}' | b']') {
                return Some(i);
            }
        }
        i += 1;
    }
    None
}

fn rewrite_single_quoted_key(inner: &str) -> String {
    let mut out = String::with_capacity(inner.len() + 2);
    out.push('"');
    let mut chars = inner.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '\\' => match chars.next() {
                Some('\'') => out.push('\''),
                Some('"') => out.push_str("\\\""),
                Some('\\') => out.push_str("\\\\"),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            },
            '"' => out.push_str("\\\""),
            other => out.push(other),
        }
    }
    out.push('"');
    out
}

fn find_unquoted_or_single_quoted_key(text: &str) -> Option<(usize, usize, String)> {
    let b = text.as_bytes();
    let mut i = 0;
    let mut in_str = false;
    let mut esc = false;
    while i < b.len() {
        let c = b[i];
        if in_str {
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if c == b'"' {
            in_str = true;
            i += 1;
            continue;
        }
        if matches!(c, b'{' | b',') {
            let mut j = i + 1;
            while j < b.len() && matches!(b[j], b' ' | b'\t' | b'\r' | b'\n') {
                j += 1;
            }
            if j >= b.len() {
                break;
            }
            if b[j] == b'\'' {
                let mut k = j + 1;
                while k < b.len() && b[k] != b'\'' && b[k] != b'\n' && b[k] != b'\r' {
                    if b[k] == b'\\' {
                        k += 1;
                        if k >= b.len() {
                            break;
                        }
                    }
                    k += 1;
                }
                if k < b.len() && b[k] == b'\'' {
                    let mut m = k + 1;
                    while m < b.len() && matches!(b[m], b' ' | b'\t' | b'\r' | b'\n') {
                        m += 1;
                    }
                    if m < b.len() && b[m] == b':' {
                        let inner = &text[j + 1..k];
                        return Some((j, k + 1, rewrite_single_quoted_key(inner)));
                    }
                }
            } else if b[j].is_ascii_alphabetic() || b[j] == b'_' {
                let mut k = j + 1;
                while k < b.len() && (b[k].is_ascii_alphanumeric() || matches!(b[k], b'_' | b'-')) {
                    k += 1;
                }
                let mut m = k;
                while m < b.len() && matches!(b[m], b' ' | b'\t' | b'\r' | b'\n') {
                    m += 1;
                }
                if m < b.len() && b[m] == b':' {
                    let key = &text[j..k];
                    return Some((j, k, format!("\"{key}\"")));
                }
            }
        }
        i += 1;
    }
    None
}

fn inspect_tape_for_sort(tape: &TreeTape<'_>) -> Option<bool> {
    let nodes = tape.nodes();
    let mut any_unsorted = false;
    let mut key_buf = Vec::new();
    let mut arena = Vec::new();
    let mut ranges: Vec<(usize, usize)> = Vec::new();

    for (idx, n) in nodes.iter().enumerate() {
        if n.kind() != Some(NodeKind::Object) {
            continue;
        }
        arena.clear();
        ranges.clear();
        let mut obj_unsorted = false;
        let mut cur = idx + 1;
        let end = tape.next_sibling(idx).min(nodes.len());
        while cur < end {
            let kb = tape.decode_key_bytes(nodes[cur], &mut key_buf);
            let start = arena.len();
            arena.extend_from_slice(kb);
            let finish = arena.len();
            if let Some(&(ps, pe)) = ranges.last() {
                match arena[ps..pe].cmp(&arena[start..finish]) {
                    Ordering::Greater => obj_unsorted = true,
                    Ordering::Equal => return None,
                    Ordering::Less => {}
                }
            }
            ranges.push((start, finish));
            let val_idx = tape.next_sibling(cur);
            if val_idx >= end {
                break;
            }
            cur = tape.next_sibling(val_idx);
        }
        if obj_unsorted {
            any_unsorted = true;
            ranges.sort_by(|&(as_, ae), &(bs, be)| arena[as_..ae].cmp(&arena[bs..be]));
            if ranges
                .windows(2)
                .any(|w| arena[w[0].0..w[0].1] == arena[w[1].0..w[1].1])
            {
                return None;
            }
        }
    }
    Some(any_unsorted)
}

fn write_tape_string_node(tape: &TreeTape<'_>, idx: usize, out: &mut Vec<u8>) {
    let n = tape.nodes()[idx];
    let raw = tape.raw_bytes(n).unwrap_or(&[]);
    if (n.flags() & node_flags::NEEDS_DECODE) != 0 && (n.flags() & node_flags::IN_ARENA) == 0 {
        out.push(b'"');
        out.extend_from_slice(raw);
        out.push(b'"');
    } else {
        write_json_escaped_str(raw, false, out);
    }
}

/// Checks duplicate keys and sortedness directly on `tape`, returning compact sorted JSON only
/// if no object has duplicate keys and at least one object is unsorted.
///
/// Preserves exact raw RFC 8259 number and string text without depth truncation.
fn sort_json_tape_if_unsorted(tape: &TreeTape<'_>) -> Option<String> {
    if !inspect_tape_for_sort(tape)? {
        return None;
    }
    let nodes = tape.nodes();
    if nodes.is_empty() {
        return None;
    }

    enum EmitTask {
        Node(usize),
        Key(usize),
        Bytes(&'static [u8]),
    }

    let mut out = Vec::new();
    let mut stack = vec![EmitTask::Node(0)];
    let mut key_buf = Vec::new();
    let mut arena = Vec::new();
    let mut members: Vec<(usize, usize, usize, usize)> = Vec::new();

    while let Some(task) = stack.pop() {
        match task {
            EmitTask::Bytes(bs) => out.extend_from_slice(bs),
            EmitTask::Key(ki) => {
                let kn = nodes[ki];
                if kn.kind() == Some(NodeKind::String) {
                    write_tape_string_node(tape, ki, &mut out);
                } else {
                    let kb = tape.decode_key_bytes(kn, &mut key_buf);
                    write_json_escaped_str(kb, false, &mut out);
                }
            }
            EmitTask::Node(idx) => {
                let n = nodes[idx];
                match n.kind() {
                    Some(NodeKind::Null) => out.extend_from_slice(b"null"),
                    Some(NodeKind::True) => out.extend_from_slice(b"true"),
                    Some(NodeKind::False) => out.extend_from_slice(b"false"),
                    Some(NodeKind::Number) => {
                        out.extend_from_slice(tape.raw_bytes(n).unwrap_or(b"0"));
                    }
                    Some(NodeKind::String) => write_tape_string_node(tape, idx, &mut out),
                    Some(NodeKind::Int) => {
                        let mut s = String::new();
                        let _ = write!(&mut s, "{}", n.lo() as i64);
                        out.extend_from_slice(s.as_bytes());
                    }
                    Some(NodeKind::Uint) => {
                        let mut s = String::new();
                        let _ = write!(&mut s, "{}", n.lo());
                        out.extend_from_slice(s.as_bytes());
                    }
                    Some(NodeKind::Float) => {
                        let f = f64::from_bits(n.lo());
                        if f.is_finite() {
                            let mut s = String::new();
                            let _ = write!(&mut s, "{f}");
                            out.extend_from_slice(s.as_bytes());
                        } else {
                            out.extend_from_slice(b"null");
                        }
                    }
                    Some(NodeKind::Array) => {
                        out.push(b'[');
                        let mut cur = idx + 1;
                        let end = tape.next_sibling(idx).min(nodes.len());
                        let mut elems = Vec::new();
                        while cur < end {
                            elems.push(cur);
                            cur = tape.next_sibling(cur);
                        }
                        stack.push(EmitTask::Bytes(b"]"));
                        for (pos, ei) in elems.into_iter().enumerate().rev() {
                            stack.push(EmitTask::Node(ei));
                            if pos > 0 {
                                stack.push(EmitTask::Bytes(b","));
                            }
                        }
                    }
                    Some(NodeKind::Object) => {
                        out.push(b'{');
                        arena.clear();
                        members.clear();
                        let mut cur = idx + 1;
                        let end = tape.next_sibling(idx).min(nodes.len());
                        while cur < end {
                            let val_idx = tape.next_sibling(cur);
                            if val_idx >= end {
                                break;
                            }
                            let kb = tape.decode_key_bytes(nodes[cur], &mut key_buf);
                            let start = arena.len();
                            arena.extend_from_slice(kb);
                            let finish = arena.len();
                            members.push((cur, val_idx, start, finish));
                            cur = tape.next_sibling(val_idx);
                        }
                        members.sort_by(|a, b| arena[a.2..a.3].cmp(&arena[b.2..b.3]));
                        stack.push(EmitTask::Bytes(b"}"));
                        for (pos, &(ki, vi, _, _)) in members.iter().enumerate().rev() {
                            stack.push(EmitTask::Node(vi));
                            stack.push(EmitTask::Bytes(b":"));
                            stack.push(EmitTask::Key(ki));
                            if pos > 0 {
                                stack.push(EmitTask::Bytes(b","));
                            }
                        }
                    }
                    _ => out.extend_from_slice(b"null"),
                }
            }
        }
    }
    String::from_utf8(out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_index_handles_crlf_lf_standalone_cr_and_surrogates() {
        let text = "a😀b\rc\r\nd\n";
        let idx = LineIndex::new(text);
        // Line 0: "a😀b" (UTF-16: a=0, 😀=1..3, b=3, end=4)
        assert_eq!(idx.to_byte_offset(text, 0, 0, PosEncoding::Utf16), Ok(0));
        assert_eq!(idx.to_byte_offset(text, 0, 1, PosEncoding::Utf16), Ok(1));
        assert_eq!(idx.to_byte_offset(text, 0, 2, PosEncoding::Utf16), Err(())); // mid-surrogate
        assert_eq!(idx.to_byte_offset(text, 0, 3, PosEncoding::Utf16), Ok(5));
        assert_eq!(idx.to_byte_offset(text, 0, 4, PosEncoding::Utf16), Ok(6));
        // Standalone \r moves to line 1 ("c").
        assert_eq!(idx.to_byte_offset(text, 1, 0, PosEncoding::Utf16), Ok(7));
        // \r\n moves to line 2 ("d").
        assert_eq!(idx.to_byte_offset(text, 2, 0, PosEncoding::Utf16), Ok(10));
        // \n moves to line 3 ("").
        assert_eq!(idx.to_byte_offset(text, 3, 0, PosEncoding::Utf16), Ok(12));
        // Reverse mapping.
        assert_eq!(idx.to_position(text, 5, PosEncoding::Utf16), (0, 3));
        assert_eq!(idx.to_position(text, 10, PosEncoding::Utf16), (2, 0));
    }

    #[test]
    fn strict_json_single_span_fixes() {
        let trailing = "{\"a\": 1,}";
        assert_eq!(find_trailing_comma(trailing), Some(7));

        let unq = "{foo: 1}";
        assert_eq!(
            find_unquoted_or_single_quoted_key(unq),
            Some((1, 4, "\"foo\"".into()))
        );

        let sq = "{'bar': 2}";
        assert_eq!(
            find_unquoted_or_single_quoted_key(sq),
            Some((1, 6, "\"bar\"".into()))
        );

        // Text inside double-quoted strings must never be treated as a key.
        let in_str = r#"{"msg": "{foo: 1}, 'bar': 2, \"baz\": 3"}"#;
        assert_eq!(find_unquoted_or_single_quoted_key(in_str), None);

        // Single-quoted array element must not be treated as an object key.
        assert_eq!(find_unquoted_or_single_quoted_key("[1, 'foo']"), None);
        assert_eq!(
            find_unquoted_or_single_quoted_key("{\"a\": [1, 'foo'], 'b': 2}"),
            Some((18, 21, "\"b\"".into()))
        );

        // Single-quoted escape rewriting and multiline colon spacing.
        assert_eq!(
            find_unquoted_or_single_quoted_key("{'a\\'b': 1}"),
            Some((1, 7, "\"a'b\"".into()))
        );
        assert_eq!(
            find_unquoted_or_single_quoted_key("{'a\"b': 1}"),
            Some((1, 6, "\"a\\\"b\"".into()))
        );
        assert_eq!(
            find_unquoted_or_single_quoted_key(r#"{'a\"b': 1}"#),
            Some((1, 7, r#""a\"b""#.into()))
        );
        assert_eq!(
            find_unquoted_or_single_quoted_key(r#"{'a\\b': 1}"#),
            Some((1, 7, r#""a\\b""#.into()))
        );
        assert_eq!(
            find_unquoted_or_single_quoted_key("{'foo'\n  : 1}"),
            Some((1, 6, "\"foo\"".into()))
        );
        assert_eq!(
            find_unquoted_or_single_quoted_key("{foo\r\n: 1}"),
            Some((1, 4, "\"foo\"".into()))
        );
    }

    #[test]
    fn cancelled_ids_fifo_capped_and_sort_keys_skips_duplicates() {
        let mut o = CliOptions::default();
        o.lsp_no_formatting = true;
        let mut st = LspState::new(&o, None);
        for i in 0..(MAX_CANCELLED_IDS + 5) {
            st.insert_cancelled_id(format!("i:{i}"));
        }
        assert_eq!(st.cancelled_ids.len(), MAX_CANCELLED_IDS);
        assert!(!st.remove_cancelled_id("i:0"));
        assert!(!st.remove_cancelled_id("i:4"));
        assert!(st.remove_cancelled_id("i:5"));
        assert!(st.remove_cancelled_id(&format!("i:{}", MAX_CANCELLED_IDS + 4)));

        // Duplicate keys (including escaped equivalents) disable sortKeys rather than dropping entries.
        let dup = fjson::build_with_options(br#"{"b":1,"a":2,"b":3}"#, fjson::ParseOptions::default()).unwrap();
        assert_eq!(sort_json_tape_if_unsorted(&dup), None);
        let esc_dup = fjson::build_with_options(br#"{"\u0061":1,"a":2}"#, fjson::ParseOptions::default()).unwrap();
        assert_eq!(sort_json_tape_if_unsorted(&esc_dup), None);

        // Preserves exact raw number text (e.g. 1e400 and > u64::MAX).
        let big = fjson::build_with_options(
            br#"{"z":1e400,"a":999999999999999999999999999999,"m":1.00}"#,
            fjson::ParseOptions::default(),
        )
        .unwrap();
        assert_eq!(
            sort_json_tape_if_unsorted(&big),
            Some(r#"{"a":999999999999999999999999999999,"m":1.00,"z":1e400}"#.into())
        );

        // Already-sorted pretty-printed JSON and arrays without objects do NOT trigger sortKeys.
        let pretty_sorted = fjson::build_with_options(b"{\n  \"a\": 1,\n  \"b\": 2\n}", fjson::ParseOptions::default()).unwrap();
        assert_eq!(sort_json_tape_if_unsorted(&pretty_sorted), None);
        let plain_arr = fjson::build_with_options(b"[3, 1, 2]", fjson::ParseOptions::default()).unwrap();
        assert_eq!(sort_json_tape_if_unsorted(&plain_arr), None);

        // Post-shutdown notifications (other than exit) are ignored.
        st.shutdown_received = true;
        let mut sink = Vec::new();
        st.handle_notification("$/cancelRequest", Some(&s_obj(vec![sf("id", SV::Int64(99999))])), &mut sink);
        assert!(!st.remove_cancelled_id("i:99999"));
        st.handle_notification("exit", None, &mut sink);
        assert_eq!(st.exit_code, Some(EXIT_OK));
    }

    #[test]
    fn find_node_at_offset_skips_inline_typed_arena_and_zero_len_nodes() {
        let tape = fjson::build_with_options(br#"{"a":123,"b":"hi"}"#, fjson::ParseOptions::default()).unwrap();
        let res = find_node_at_offset(&tape, 6);
        assert!(res.is_some());
        // A YAML tape with arena-decoded strings must not misread arena offsets as source offsets.
        let src = b"k: 'hello\\nworld'\n";
        if let Ok(yt) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
            src,
            F::Yaml,
            &ReadOptions::default(),
            |t, _| Ok(find_node_at_offset(t, 0).map(|(_, _, k, _)| k)),
        ) {
            assert!(yt.is_some());
        }
        // A zero-length literal/number node at offset 0 (e.g. CBOR `{"a": null}`) must not hijack hover at offset 0.
        if let Ok(cbor_hit) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
            b"\xa1\x61a\xf6",
            F::Cbor,
            &ReadOptions::default(),
            |t, _| Ok(find_node_at_offset(t, 0)),
        ) {
            assert_eq!(cbor_hit, Some((0, ".".into(), "object", None)));
        }
        // Root JSON string opening quote (offset 0) and root CBOR null fall back to root node.
        let root_str = fjson::build_with_options(br#""hi""#, fjson::ParseOptions::default()).unwrap();
        assert_eq!(
            find_node_at_offset(&root_str, 0),
            Some((0, ".".into(), "string", None))
        );
        if let Ok(cbor_null) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
            b"\xf6",
            F::Cbor,
            &ReadOptions::default(),
            |t, _| Ok(find_node_at_offset(t, 0)),
        ) {
            assert_eq!(cbor_null, Some((0, ".".into(), "null", None)));
        }
    }

    #[test]
    fn missing_method_with_id_returns_invalid_request() {
        let mut o = CliOptions::default();
        o.lsp_no_formatting = true;
        let mut st = LspState::new(&o, None);
        let mut out = Vec::new();
        st.handle_message(br#"{"jsonrpc":"2.0","id":7}"#, &mut out);
        let s = String::from_utf8(out).unwrap();
        assert!(s.contains("-32600"), "{s}");
        assert!(s.contains("Missing method"), "{s}");
    }

    #[test]
    fn completion_escapes_json_keys_and_leaves_yaml_raw() {
        let mut o = CliOptions::default();
        o.lsp_no_formatting = true;
        let mut st = LspState::new(&o, None);
        st.docs.insert(
            "file:///a.json".into(),
            DocEntry {
                format: F::Json,
                version: 1,
                text: r#"{"a\"b": 1}"#.into(),
                too_large: false,
            },
        );
        st.docs.insert(
            "file:///a.yaml".into(),
            DocEntry {
                format: F::Yaml,
                version: 1,
                text: "foo: 1\n".into(),
                too_large: false,
            },
        );
        let params_for = |uri: &str| {
            s_obj(vec![
                sf("textDocument", s_obj(vec![ss("uri", uri)])),
                sf(
                    "position",
                    s_obj(vec![sf("line", SV::Int64(0)), sf("character", SV::Int64(0))]),
                ),
            ])
        };
        let j_resp = st.handle_completion(SV::Int64(1), Some(&params_for("file:///a.json")));
        assert!(j_resp.contains(r#""insertText":"\"a\\\"b\"""#), "{j_resp}");
        let y_resp = st.handle_completion(SV::Int64(2), Some(&params_for("file:///a.yaml")));
        assert!(y_resp.contains(r#""insertText":"foo""#), "{y_resp}");
    }

    #[test]
    fn non_json_schema_validation_does_not_fallback_to_json() {
        let doc = load_json_schema(
            br#"{"type":"object"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let opts = ValidateOptions::default();
        let mut sc = ValidateScratch::new();
        let rep = run_schema_validation(&doc, F::Toml, br#"not = valid = toml"#, &opts, &mut sc, None);
        assert!(!rep.valid);
        assert_eq!(rep.details.first().map(|d| d.rule_id), Some("syntax"));
        assert!(rep.result.findings[0].message.contains("toml"));
    }
}
