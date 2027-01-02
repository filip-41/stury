//! jq 1.8.2 execution, zero-DOM JSON `--stream` / `--stream-errors`, and hybrid columnar prefix routing.

#![forbid(unsafe_code)]

use std::collections::{BTreeMap, VecDeque};
use std::env;
use std::io::{self, BufReader, Write};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use stury::engine::EngineError;
use stury::engine::auto::{CompiledRegex, RegexOptions, RegexScratch};
use stury::engine::vm::{
    JqEvalErrorKind, JqInputSource, JqRunConfig, JqRuntimeHooks, JqSession, ValueHandle,
    VmConstWatermark, VmStore,
};
use stury::formats::json as fjson;
use stury::host::{ByteRead, ByteWrite, InlineExecutor, IoError, SystemClock, os_seed};
use stury::ir::{BinaryOp, Op};
use stury::lang::jq::{CompiledJq, DEFAULT_MAX_JQ_DEPTH, JqCompileOptions};
use stury::model::columnar::{BATCH_SIZE, DynMorselCursor, OwnedBatch, ScalarValue};
use stury::model::facts::TreeFacts;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::model::write::WriteError;
use stury::model::{NodeKind, ParseErrorKind, TreeTape};
use stury::ops::edit::EditSession;
use stury::ops::query::{NdjsonTableSource, QueryEngine, QueryError, TableSource};

use super::RunExit;
use super::args::{CliDupsPolicy, CliOptions};
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_OK, EXIT_RUNTIME, auto_detect_hint, line_col};
use super::input::{
    DocCtx, Item, OptExit, ReadLineOutcome, Res, batch_row_struct, check_tape_node_cap,
    cross_dialect_hint, drive_inputs, emit_analyze, finish_out, for_each_doc, for_each_rs_stream,
    input_files, into_br, is_table_for, jline_err, jopts, load_table, make_engine, map_source_err,
    map_write_err, read_bounded_line, read_opts_from_cli, resolve_bindings, resolve_filter,
    scan_table_to_scalar_rows, table_source_from_input,
};
use super::io::{
    ByteReadToStd, FsModuleLoader, InputSource, LazyExecutor, detect_format_from_path,
    map_stream_err, open_input_cli, resolve_library_paths,
};
use super::out::{OutWriter, build_write_options, is_table_output, make_cli_tree_writer};
use super::quarantine::{QuarantineGuard, screen_ndjson_line};
use super::render::HandleFormatter;
use super::transform::{
    apply_dups_to_scalar, check_tape_dups, parse_docs_with_dups, to_yaml_dup_policy,
};
use super::xinclude::maybe_expand_xinclude;

// ============================================================================
// Zero-DOM JSON `--stream` / `--stream-errors`
// ============================================================================

fn strip_call<'a>(s: &'a str, name: &str) -> Option<&'a str> {
    Some(
        s.trim()
            .strip_prefix(name)?
            .trim_start()
            .strip_prefix('(')?
            .strip_suffix(')')?
            .trim(),
    )
}

fn fused_fromstream_depth(flt: &str) -> Option<usize> {
    let inn = strip_call(flt, "fromstream")?;
    if inn == "inputs" {
        return Some(0);
    }
    let (l, r) = inn.split_once('|')?;
    let d = l.trim().parse::<usize>().ok().filter(|&d| d > 0)?;
    (strip_call(r, "truncate_stream")? == "inputs").then_some(d)
}

enum StreamSink {
    Raw(
        Box<dyn stury::model::write::FormatWriter>,
        u64,
        Option<bool>,
    ),
    Jq(Box<JqRunner>),
}

impl StreamSink {
    fn emit(&mut self, sc: &ScalarValue, out: &mut OutWriter) -> OptExit {
        match self {
            Self::Raw(w, em, tr) => match w.write_scalar(sc, out) {
                Ok(_) => {
                    let _ = out.maybe_flush();
                    *em += 1;
                    *tr = Some(!matches!(sc, ScalarValue::Null | ScalarValue::Bool(false)));
                    Ok(None)
                }
                Err(e) => map_write_err(e).map(Some),
            },
            Self::Jq(r) => r.run_one_scalar(sc, None, out),
        }
    }

    fn emit_cb(&mut self, sc: &ScalarValue, out: &mut OutWriter, stop: &mut Option<Res>) -> bool {
        match self.emit(sc, out) {
            Ok(None) => true,
            Ok(Some(e)) => {
                *stop = Some(Ok(e));
                false
            }
            Err(e) => {
                *stop = Some(Err(e));
                false
            }
        }
    }

    fn finish(self, out: &mut OutWriter) -> Result<(u64, Option<bool>), WriteError> {
        match self {
            Self::Raw(mut w, em, tr) => w.finish(out).map(|_| (em, tr)),
            Self::Jq(mut r) => r.fmt.finish(out).map(|()| (r.emitted, r.last_truthy)),
        }
    }
}

fn stream_event_to_scalar(
    ev: stury::ops::query::StreamEvent,
    ok_ev: &mut u64,
    err_ev: &mut u64,
) -> ScalarValue {
    use stury::ops::query::StreamEvent;
    let path_sc = |path: &[stury::ops::query::StreamPathStep]| {
        ScalarValue::List(path.iter().map(|s| s.to_scalar()).collect())
    };
    ScalarValue::List(match ev {
        StreamEvent::Leaf { path, value } => {
            *ok_ev += 1;
            vec![path_sc(&path), value]
        }
        StreamEvent::Close { path } => {
            *ok_ev += 1;
            vec![path_sc(&path)]
        }
        StreamEvent::Error { path, message } => {
            *err_ev += 1;
            vec![ScalarValue::Utf8(message), path_sc(&path)]
        }
    })
}

struct ActiveJsonStream {
    reader: fjson::stream::JsonStreamPull<Box<dyn ByteRead>>,
    name: String,
    fidx: i64,
}

/// Pull-based [`JqInputSource`] yielding zero-DOM JSON `--stream` events across input files
/// without buffering the entire event stream in memory.
struct JsonEventInputStream<'a> {
    o: &'a CliOptions,
    files: Vec<Option<String>>,
    next_file: usize,
    cfg: stury::ops::query::JsonStreamConfig,
    active: Option<ActiveJsonStream>,
    cur_name: String,
    cur_fidx: i64,
    cur_ln: i64,
    ok_ev: u64,
    err_ev: u64,
    fatal_err: Option<(E, String)>,
}

impl<'a> JsonEventInputStream<'a> {
    fn new(
        o: &'a CliOptions,
        files: Vec<Option<String>>,
        cfg: stury::ops::query::JsonStreamConfig,
    ) -> Self {
        let cur_name = files
            .first()
            .and_then(|f| f.as_deref())
            .unwrap_or("<stdin>")
            .to_owned();
        Self {
            o,
            files,
            next_file: 0,
            cfg,
            active: None,
            cur_name,
            cur_fidx: 0,
            cur_ln: 1,
            ok_ev: 0,
            err_ev: 0,
            fatal_err: None,
        }
    }

    fn current_doc_ctx_owned(&self) -> (String, i64, i64) {
        (self.cur_name.clone(), self.cur_fidx, self.cur_ln)
    }

    fn take_fatal_err_for(&mut self, err: &E) -> Option<E> {
        let matched = self
            .fatal_err
            .as_ref()
            .is_some_and(|(_, msg)| err.message.contains(msg.as_str()));
        if matched {
            self.fatal_err.take().map(|(e, _)| e)
        } else {
            self.fatal_err = None;
            None
        }
    }

    fn take_fatal_err(&mut self) -> Option<E> {
        self.fatal_err.take().map(|(e, _)| e)
    }
}

impl JqInputSource for JsonEventInputStream<'_> {
    fn current_location(&self) -> Option<(&str, i64)> {
        Some((self.cur_name.as_str(), self.cur_ln))
    }

    fn next_input(&mut self, store: &mut VmStore<'_>) -> Result<Option<ValueHandle>, String> {
        loop {
            if self.active.is_none() {
                if self.next_file >= self.files.len() {
                    return Ok(None);
                }
                let fidx = self.next_file as i64;
                let fp = self.files[self.next_file].as_deref();
                self.next_file += 1;
                let src = match open_input_cli(fp, self.o) {
                    Ok(s) => s,
                    Err(e) => {
                        let msg = e.message.clone();
                        self.fatal_err = Some((e, msg.clone()));
                        return Err(msg);
                    }
                };
                let name = src.name().to_owned();
                let reader = fjson::stream::JsonStreamPull::new(into_br(src), self.cfg);
                self.active = Some(ActiveJsonStream { reader, name, fidx });
            }
            let ActiveJsonStream { reader, name, fidx } =
                self.active.as_mut().expect("active stream");
            match reader.next_event() {
                Ok(Some(ev)) => {
                    self.fatal_err = None;
                    self.cur_name.clone_from(name);
                    self.cur_fidx = *fidx;
                    self.cur_ln = reader.line_number();
                    let sc = stream_event_to_scalar(ev, &mut self.ok_ev, &mut self.err_ev);
                    return Ok(Some(store.from_scalar(&sc)));
                }
                Ok(None) => self.active = None,
                Err(msg) => {
                    self.fatal_err = Some((
                        E::runtime(format!("stury: parse error: {msg}")),
                        msg.clone(),
                    ));
                    return Err(msg);
                }
            }
        }
    }
}

pub(crate) fn run_json_stream(o: &CliOptions) -> Res {
    use stury::ops::query::{JsonStreamConfig, stream_json_zero_dom};
    let (out_f, wopts) = build_write_options(o);
    let mut out = OutWriter::for_options(o)?;
    let cfg = JsonStreamConfig {
        stream_errors: o.stream_errors,
        max_depth: o.max_depth.unwrap_or(512),
        max_nodes: o.max_nodes.unwrap_or(0),
    };
    let (flt, lbl) = if o.filter.is_some() || o.filter_file.is_some() {
        resolve_filter(o)?
    } else {
        (".".into(), "<default>".into())
    };
    let mut stop: Option<Res> = None;
    let raw_sink = |out_f, wopts, o| -> Result<StreamSink, E> {
        Ok(StreamSink::Raw(
            make_cli_tree_writer(out_f, wopts, o).map_err(E::use_err)?,
            0,
            None,
        ))
    };
    let parse_err = |m| E::runtime(format!("stury: parse error: {m}"));
    if o.null_input
        && !o.slurp
        && !o.stream_errors
        && !is_table_output(o)
        && o.redact.is_empty()
        && let Some(d) = fused_fromstream_depth(&flt)
    {
        let mut raw = raw_sink(out_f, wopts, o)?;
        for fp in input_files(o) {
            let b = open_input_cli(fp, o)?.read_all_bounded(o.max_memory)?;
            let r = fjson::stream::stream_json_fused_truncated(&b, d, cfg, |v| {
                raw.emit_cb(&v, &mut out, &mut stop)
            });
            if let Some(s) = stop {
                return s;
            }
            r.map_err(parse_err)?;
        }
        let (em, tr) = match raw.finish(&mut out) {
            Ok(x) => x,
            Err(e) => return map_write_err(e),
        };
        return finish_out(&mut out, o.exit_status, em, tr);
    }
    let mut sink = if flt != "." || is_table_output(o) || !o.redact.is_empty() {
        let (vars, names) = build_jq_bindings(o)?;
        let sp = resolve_library_paths(&o.lib_paths);
        let c = compile_jq_cli(o, &flt, &lbl, &names, &sp, o.explain || o.explain_analyze)?;
        if explain_jq(o, &c, jq_hybrid_eligibility(o, &c, &vars, out_f, &wopts)) {
            return Ok(RunExit::Code(EXIT_OK));
        }
        StreamSink::Jq(Box::new(JqRunner::new(
            o,
            make_engine(o),
            c,
            vars,
            sp,
            out_f,
            wopts,
        )?))
    } else {
        if o.explain && !o.explain_analyze {
            let _ = writeln!(
                io::stderr().lock(),
                "== jq Route ==\nmode=jq-vm hybrid_skipped=stream instructions=0 globals=0"
            );
            return Ok(RunExit::Code(EXIT_OK));
        }
        raw_sink(out_f, wopts, o)?
    };
    let uses_in = matches!(&sink, StreamSink::Jq(r) if jq_uses_inputs(&r.c.program));
    let (mut ok_ev, mut err_ev) = (0u64, 0u64);
    if o.null_input && !uses_in {
        if let Some(ex) = sink.emit(&ScalarValue::Null, &mut out)? {
            return Ok(ex);
        }
    } else if uses_in && !o.slurp {
        let StreamSink::Jq(r) = &mut sink else {
            unreachable!()
        };
        let files: Vec<Option<String>> = input_files(o)
            .into_iter()
            .map(|p| p.map(str::to_owned))
            .collect();
        let mut stream = JsonEventInputStream::new(o, files, cfg);
        let stop_exit = r.run_lazy_stream(
            o,
            &mut stream,
            &mut out,
            JsonEventInputStream::current_doc_ctx_owned,
            |_| {},
            |s, e| s.take_fatal_err_for(&e).unwrap_or(e),
            |s, msg| s.take_fatal_err().unwrap_or_else(|| parse_err(msg)),
        )?;
        ok_ev = stream.ok_ev;
        err_ev = stream.err_ev;
        if let Some(ex) = stop_exit {
            return Ok(ex);
        }
    } else {
        let (collect, mut acc) = (uses_in || o.slurp, Vec::new());
        for fp in input_files(o) {
            let b = open_input_cli(fp, o)?.read_all_bounded(o.max_memory)?;
            let r = stream_json_zero_dom(&b, cfg, |ev| {
                let sc = stream_event_to_scalar(ev, &mut ok_ev, &mut err_ev);
                if collect {
                    acc.push(sc);
                    true
                } else {
                    sink.emit_cb(&sc, &mut out, &mut stop)
                }
            });
            if let Some(s) = stop {
                return s;
            }
            r.map_err(parse_err)?;
        }
        if let (true, StreamSink::Jq(r)) = (uses_in, &mut sink) {
            let slurped = ScalarValue::List(acc);
            let first = o.files.first().map_or("<stdin>", String::as_str);
            let (ex, _) = r.run_one_owned(
                |st| {
                    let sh = st.from_scalar(&slurped);
                    if o.null_input {
                        (ValueHandle::NULL, vec![sh])
                    } else {
                        (sh, Vec::new())
                    }
                },
                Some(DocCtx(first, 0, 1)),
                &mut out,
            )?;
            if let Some(ex) = ex {
                return Ok(ex);
            }
        } else if o.slurp
            && let Some(ex) = sink.emit(&ScalarValue::List(acc), &mut out)?
        {
            return Ok(ex);
        }
    }
    let (em, tr) = match sink.finish(&mut out) {
        Ok(x) => x,
        Err(e) => return map_write_err(e),
    };
    if o.stream_errors && err_ev > 0 && ok_ev == 0 {
        return out
            .flush_final()
            .map(|()| RunExit::Code(EXIT_RUNTIME))
            .or_else(|e| map_write_err(WriteError::Io(e)));
    }
    finish_out(&mut out, o.exit_status, em, tr)
}

// ============================================================================
// jq 1.8.2 Execution
// ============================================================================

fn jq_uses_inputs(p: &stury::ir::JqProgram) -> bool {
    p.code
        .iter()
        .any(|i| i.reg_a == 0 && matches!(p.builtin_name(*i), Some("input" | "inputs")))
}

fn jq_uses_hooks(p: &stury::ir::JqProgram, vars: &BTreeMap<String, ScalarValue>) -> bool {
    p.code.iter().any(|i| match i.op {
        stury::ir::Op::LoadGlobal => p.globals.get(i.imm32 as usize).is_some_and(|g| {
            matches!(
                g.as_str(),
                "ENV" | "DOCINDEX" | "FILEINDEX" | "FILENAME" | "ARGS"
            ) || vars.contains_key(g)
        }),
        stury::ir::Op::CallBuiltin => matches!(
            p.builtin_name(*i),
            Some("input_filename" | "input_line_number" | "debug" | "stderr" | "modulemeta")
        ),
        _ => false,
    })
}

/// Default CLI VM heap memory cap (512 MiB) when `--max-memory` is not passed explicitly.
/// Library `Default` stays at 64 MiB for tighter embedded anti-DoS defaults.
pub(super) const DEFAULT_CLI_VM_MAX_MEM_BYTES: usize = 512 * 1024 * 1024;

fn jq_cfg(o: &CliOptions) -> JqRunConfig {
    let mut c = JqRunConfig {
        exit_status: o.exit_status,
        max_mem_bytes: o.max_memory.unwrap_or(DEFAULT_CLI_VM_MAX_MEM_BYTES),
        ..Default::default()
    };
    if let Some(s) = o.max_steps {
        c.max_steps = s;
    }
    c
}

fn compile_jq_cli(
    o: &CliOptions,
    flt: &str,
    lbl: &str,
    vars: &[String],
    paths: &[String],
    hybrid: bool,
) -> Result<CompiledJq, E> {
    let sr: Vec<&str> = paths.iter().map(String::as_str).collect();
    let vr: Vec<&str> = vars.iter().map(String::as_str).collect();
    let loader = FsModuleLoader;
    let copts = JqCompileOptions {
        file_name: lbl,
        max_depth: o.max_depth.unwrap_or(DEFAULT_MAX_JQ_DEPTH),
        variables: &vr,
        search_paths: &sr,
        loader: (!(sr.is_empty() && o.filter_file.is_none())).then_some(&loader),
        enable_hybrid_split: hybrid,
    };
    stury::lang::jq::compile_jq(flt, &copts).map_err(|e| {
        let mut err = E::compile(format!("{e}"), Some(flt), Some(e.offset));
        if let Some(h) = cross_dialect_hint(o, flt, super::args::QueryLang::Jq) {
            err = err.with_hint(h);
        }
        err
    })
}

enum JqStop {
    BrokenPipe,
    Halt {
        code: u8,
        stderr_msg: Option<String>,
    },
    Err(E),
}

fn classify_jq_outcome(o: &stury::ops::query::JqStreamOutcome) -> Option<JqStop> {
    if o.broken_pipe {
        return Some(JqStop::BrokenPipe);
    }
    if o.halted {
        let stderr_msg = o
            .error
            .as_ref()
            .filter(|e| !e.message.is_empty())
            .map(|e| e.message.clone());
        return Some(JqStop::Halt {
            code: o.exit_code.max(0) as u8,
            stderr_msg,
        });
    }
    if let Some(ref e) = o.error {
        if cancel::is_cancelled() {
            return Some(JqStop::Err(cancel::cancelled_error()));
        }
        let mut cli_err = E::with_code(e.exit_code.max(0) as u8, format!("{e}"));
        if e.kind == JqEvalErrorKind::Memory || e.message.contains("memory limit exceeded") {
            cli_err = cli_err.with_hint("pass --max-memory <bytes> to raise the VM memory cap");
        }
        return Some(JqStop::Err(cli_err));
    }
    None
}

fn finish_jq_stop(stop: JqStop, out: &mut OutWriter) -> OptExit {
    match stop {
        JqStop::BrokenPipe => Ok(Some(RunExit::BrokenPipe)),
        JqStop::Halt { code, stderr_msg } => {
            if let Some(msg) = stderr_msg {
                let _ = io::stderr().lock().write_all(msg.as_bytes());
            }
            if let Err(e) = out.flush_final() {
                return map_write_err(WriteError::Io(e)).map(Some);
            }
            Ok(Some(RunExit::Code(code)))
        }
        JqStop::Err(cli_err) => {
            let _ = out.flush_final();
            Err(cli_err)
        }
    }
}

fn map_jq_out(o: &stury::ops::query::JqStreamOutcome, out: &mut OutWriter) -> OptExit {
    match classify_jq_outcome(o) {
        Some(stop) => finish_jq_stop(stop, out),
        None => Ok(None),
    }
}

const MAX_VM_CHUNK_BYTES: usize = 1 << 30;

/// Shared reusable `VmStore` + constant-watermark helper across `jq` and `sq` sessions.
/// Invalidates the store whenever a bound document spans > 1 chunk (`> 1 GiB`) so
/// `active_scratch_id` never desynchronizes from `chunk_buf_count` on subsequent rows.
pub(super) struct ReusableVmStore {
    store: Option<VmStore<'static>>,
    wm: Option<VmConstWatermark>,
}

impl ReusableVmStore {
    pub(super) fn new() -> Self {
        Self {
            store: Some(VmStore::with_seed(b"", os_seed())),
            wm: None,
        }
    }

    pub(super) fn take_prepared(&mut self, sess: &mut JqSession<'static>) -> VmStore<'static> {
        let mut st = self.store.take().expect("ReusableVmStore store missing");
        let wm = match self.wm {
            Some(wm) if st.reset_row_keeping_consts(wm) => wm,
            _ => sess.prepare(&mut st),
        };
        self.wm = Some(wm);
        st
    }

    pub(super) fn put(&mut self, st: VmStore<'static>) {
        self.store = Some(st);
    }

    pub(super) fn bind_tape<'a>(
        &mut self,
        sess: &mut JqSession<'static>,
        src: &'a [u8],
        tape: &'a TreeTape<'a>,
    ) -> (VmStore<'a>, ValueHandle) {
        self.bind_tape_with_facts(sess, src, tape, None)
    }

    pub(super) fn bind_tape_with_facts<'a>(
        &mut self,
        sess: &mut JqSession<'static>,
        src: &'a [u8],
        tape: &'a TreeTape<'a>,
        facts: Option<&'a TreeFacts>,
    ) -> (VmStore<'a>, ValueHandle) {
        let mut st = self
            .take_prepared(sess)
            .detach_and_rebind_with_visitor(src, |v| sess.visit_cached_roots(v));
        let h = ValueHandle::from_tree_node(st.attach_tape(tape, facts), 0);
        (st, h)
    }

    pub(super) fn unbind_tape(
        &mut self,
        sess: &mut JqSession<'static>,
        mut st: VmStore<'_>,
        src_len: usize,
    ) {
        if src_len <= MAX_VM_CHUNK_BYTES
            && self.wm.is_some_and(|wm| st.reset_row_keeping_consts(wm))
        {
            self.store =
                Some(st.detach_and_rebind_with_visitor(b"", |v| sess.visit_cached_roots(v)));
        } else {
            self.wm = None;
            self.store = Some(VmStore::new(b""));
        }
    }
}

const LAZY_JSON_CHUNK_BYTES: usize = 64 * 1024;
const LAZY_JSON_COMPACT_POS: usize = 32 * 1024;
const LAZY_JSON_MAX_KEEP_CAP: usize = 256 * 1024;

type LazyStep = Result<Option<(ValueHandle, String, i64, i64)>, (E, bool)>;

fn tape_to_handle(
    t: &TreeTape<'_>,
    eff: &CliOptions,
    name: &str,
    store: &mut VmStore<'_>,
) -> Result<ValueHandle, E> {
    check_tape_node_cap(name, eff.max_nodes, t)?;
    let sc = if eff.dups != CliDupsPolicy::Default {
        apply_dups_to_scalar(t.to_scalar(0), eff.dups, name)?
    } else {
        t.to_scalar(0)
    };
    Ok(store.from_scalar(&sc))
}

struct LazyJsonState {
    reader: Box<dyn ByteRead>,
    name: String,
    fidx: i64,
    eff: Box<CliOptions>,
    po: fjson::ParseOptions,
    buf: Vec<u8>,
    pos: usize,
    eof: bool,
    started: bool,
    ln: i64,
    sniff: Option<stury::formats::detect::SniffResult>,
}

impl LazyJsonState {
    fn refill(&mut self) -> Result<bool, (E, bool)> {
        let is_mem = self.eff.max_memory.is_some();
        if self.pos > 0 {
            let rem = self.buf.len() - self.pos;
            self.buf.copy_within(self.pos.., 0);
            self.buf.truncate(rem);
            self.pos = 0;
        }
        let cap = self.eff.max_memory.unwrap_or(usize::MAX);
        if self.buf.len() >= cap {
            return Err((
                E::rt_at(
                    &self.name,
                    format!("JSON document exceeds --max-memory ({cap} bytes)"),
                ),
                is_mem,
            ));
        }
        let want = LAZY_JSON_CHUNK_BYTES
            .min((cap - self.buf.len()).saturating_add(1))
            .max(1);
        let old = self.buf.len();
        self.buf.resize(old + want, 0);
        match self.reader.read(&mut self.buf[old..]) {
            Ok(0) => {
                self.buf.truncate(old);
                self.eof = true;
                Ok(false)
            }
            Ok(n) => {
                self.buf.truncate(old + n);
                if self.buf.len() > cap {
                    return Err((
                        E::rt_at(
                            &self.name,
                            format!("JSON document exceeds --max-memory ({cap} bytes)"),
                        ),
                        is_mem,
                    ));
                }
                Ok(true)
            }
            Err(e) => {
                self.buf.truncate(old);
                Err((map_stream_err(&self.name, e), is_mem))
            }
        }
    }

    fn next_value(&mut self, store: &mut VmStore<'_>) -> LazyStep {
        if !self.started {
            self.started = true;
            while self.buf.len() < 3 && !self.eof {
                self.refill()?;
            }
            if self.buf.starts_with(b"\xEF\xBB\xBF") {
                self.pos = 3;
            }
        }
        loop {
            cancel::check_cancelled().map_err(|e| (e, false))?;
            while self.pos < self.buf.len() && self.buf[self.pos].is_ascii_whitespace() {
                if self.buf[self.pos] == b'\n' {
                    self.ln += 1;
                }
                self.pos += 1;
            }
            if self.pos >= self.buf.len() {
                if self.eof {
                    return Ok(None);
                }
                self.buf.clear();
                self.pos = 0;
                if !self.refill()? {
                    return Ok(None);
                }
                continue;
            }
            let sl = &self.buf[self.pos..];
            match fjson::build(sl, self.po) {
                Ok(t) => {
                    let consumed = (t.root_close() as usize).max(1);
                    let self_delim = matches!(
                        t.nodes().first().and_then(|n| n.kind()),
                        Some(NodeKind::Object | NodeKind::Array | NodeKind::String)
                    );
                    if !self.eof && consumed >= sl.len() && !self_delim {
                        self.refill()?;
                        continue;
                    }
                    let h = if self.eff.dups == CliDupsPolicy::Default
                        && self.eff.max_depth.is_none()
                    {
                        check_tape_node_cap(&self.name, self.eff.max_nodes, &t)
                            .map_err(|e| (e, false))?;
                        QueryEngine::json_parse_hook()
                            .parse_json(&sl[..consumed], store)
                            .unwrap_or_else(|_| store.from_scalar(&t.to_scalar(0)))
                    } else {
                        tape_to_handle(&t, &self.eff, &self.name, store).map_err(|e| (e, false))?
                    };
                    let val_ln = self.ln;
                    self.ln += memchr::memchr_iter(b'\n', &sl[..consumed]).count() as i64;
                    self.pos += consumed;
                    if self.pos >= LAZY_JSON_COMPACT_POS || self.pos >= self.buf.len() {
                        let rem = self.buf.len() - self.pos;
                        self.buf.copy_within(self.pos.., 0);
                        self.buf.truncate(rem);
                        self.pos = 0;
                        if self.buf.capacity() > LAZY_JSON_MAX_KEEP_CAP
                            && self.buf.len() <= LAZY_JSON_CHUNK_BYTES
                        {
                            self.buf.shrink_to(LAZY_JSON_CHUNK_BYTES);
                        }
                    }
                    return Ok(Some((h, self.name.clone(), self.fidx, val_ln)));
                }
                Err(e) => {
                    let maybe_trunc = !self.eof
                        && (e.kind == ParseErrorKind::UnexpectedEof
                            || (matches!(
                                e.kind,
                                ParseErrorKind::InvalidLiteral
                                    | ParseErrorKind::InvalidNumber
                                    | ParseErrorKind::InvalidEscape
                                    | ParseErrorKind::InvalidUnicodeEscape
                                    | ParseErrorKind::InvalidUtf8
                            ) && (e.offset as usize).saturating_add(16) >= sl.len()));
                    if maybe_trunc {
                        self.refill()?;
                        continue;
                    }
                    let (dl, col) = line_col(sl, e.offset as usize);
                    let err_line = self.ln + (dl as i64) - 1;
                    let mut err = E::parse_with_snippet(
                        format!(
                            "stury: {}:{err_line}:{col}: parse error: {}",
                            self.name, e.kind
                        ),
                        sl,
                        e.offset as usize,
                    );
                    if let Some(h) =
                        auto_detect_hint(self.sniff.as_ref(), self.eff.from, sl, F::Json)
                    {
                        err = err.with_hint(h);
                    }
                    return Err((err, false));
                }
            }
        }
    }
}

struct LazyTableState {
    cursor: Box<dyn DynMorselCursor<'static>>,
    col_names: Vec<String>,
    batch: OwnedBatch,
    row_idx: usize,
    name: String,
    fidx: i64,
    next_ln: i64,
}

impl LazyTableState {
    fn next_row(&mut self, store: &mut VmStore<'_>) -> LazyStep {
        while self.row_idx >= self.batch.len() {
            match self.cursor.next_batch(&mut self.batch, cancel::token()) {
                Ok(true) => self.row_idx = 0,
                Ok(false) => return Ok(None),
                Err(e) => return Err((map_source_err(&self.name, e), false)),
            }
        }
        let sc = batch_row_struct(&self.batch, self.row_idx, &self.col_names);
        self.row_idx += 1;
        let ln = self.next_ln;
        self.next_ln += 1;
        Ok(Some((
            store.from_scalar(&sc),
            self.name.clone(),
            self.fidx,
            ln,
        )))
    }
}

enum LazyFileState {
    RawLines {
        reader: BufReader<ByteReadToStd<Box<dyn ByteRead>>>,
        name: String,
        fidx: i64,
        ln: i64,
        cap: usize,
    },
    Ndjson {
        reader: BufReader<ByteReadToStd<Box<dyn ByteRead>>>,
        name: String,
        fidx: i64,
        ln: i64,
        eff: Box<CliOptions>,
        po: fjson::ParseOptions,
    },
    Json(Box<LazyJsonState>),
    Table(Box<LazyTableState>),
    Buffered {
        items: VecDeque<ScalarValue>,
        name: String,
        fidx: i64,
        next_ln: i64,
    },
}

impl LazyFileState {
    const fn buffered(items: VecDeque<ScalarValue>, name: String, fidx: i64) -> Self {
        Self::Buffered {
            items,
            name,
            fidx,
            next_ln: 1,
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn step_lazy_ndjson(
    reader: &mut BufReader<ByteReadToStd<Box<dyn ByteRead>>>,
    name: &str,
    fidx: i64,
    ln: &mut i64,
    eff: &CliOptions,
    po: fjson::ParseOptions,
    qg: &mut Option<QuarantineGuard>,
    store: &mut VmStore<'_>,
) -> LazyStep {
    let cap = eff.max_memory.unwrap_or(usize::MAX);
    loop {
        cancel::check_cancelled().map_err(|e| (e, false))?;
        let buf = match read_bounded_line(reader, cap, false) {
            Ok(ReadLineOutcome::Eof) => return Ok(None),
            Ok(ReadLineOutcome::TooLarge) => {
                return Err((
                    E::rt_at(name, format!("line exceeds --max-memory ({cap} bytes)")),
                    true,
                ));
            }
            Ok(ReadLineOutcome::Line(b)) => b,
            Err(e) => return Err((map_stream_err(name, IoError::from(e)), false)),
        };
        *ln += 1;
        let b = if *ln == 1 {
            buf.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(&buf)
        } else {
            &buf
        };
        if b.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        if let Some(g) = qg {
            match screen_ndjson_line(b, *ln, name, po, eff.max_nodes, true, g, |_, tape| {
                Ok(store.from_scalar(&tape.expect("build_tape=true").to_scalar(0)))
            }) {
                Ok(Some(h)) => return Ok(Some((h, name.to_owned(), fidx, *ln))),
                Ok(None) => continue,
                Err(e) => return Err((e, false)),
            }
        }
        if eff.dups == CliDupsPolicy::Default && eff.max_depth.is_none() && eff.max_nodes.is_none()
        {
            match QueryEngine::json_parse_hook().parse_json(b, store) {
                Ok(h) => return Ok(Some((h, name.to_owned(), fidx, *ln))),
                Err(_) if cancel::is_cancelled() => return Err((cancel::cancelled_error(), false)),
                Err(_) => {}
            }
        }
        let t = fjson::build(b, po).map_err(|e| {
            let err = if cancel::is_cancelled() {
                cancel::cancelled_error()
            } else {
                jline_err(name, *ln, b, e.offset, e.kind)
            };
            (err, false)
        })?;
        let h = tape_to_handle(&t, eff, name, store).map_err(|e| (e, false))?;
        return Ok(Some((h, name.to_owned(), fidx, *ln)));
    }
}

/// Pull-based CLI input stream backing jq & sq `input` / `inputs` in O(1) memory for NDJSON,
/// JSON, raw-line, and tabular (CSV/TSV/Parquet/Arrow/STY/XLSX/ODS) streams.
pub(super) struct CliLazyInputStream<'a> {
    o: &'a CliOptions,
    ex: &'a LazyExecutor,
    project_cfg: Option<&'a ProjectConfig>,
    files: Vec<Option<String>>,
    next_file: usize,
    qg: Option<QuarantineGuard>,
    active: Option<LazyFileState>,
    raw_slurp_done: bool,
    cur_name: String,
    cur_fidx: i64,
    cur_ln: i64,
    rewindable: bool,
    fatal_err: Option<E>,
}

impl<'a> CliLazyInputStream<'a> {
    pub(super) fn new(
        o: &'a CliOptions,
        ex: &'a LazyExecutor,
        project_cfg: Option<&'a ProjectConfig>,
    ) -> Result<Self, E> {
        let files: Vec<Option<String>> = input_files(o)
            .into_iter()
            .map(|p| p.map(str::to_owned))
            .collect();
        let cur_name = files
            .first()
            .and_then(|f| f.as_deref())
            .unwrap_or("<stdin>")
            .to_owned();
        let qg = if !o.raw_input {
            QuarantineGuard::open_if_enabled(o)?
        } else {
            None
        };
        Ok(Self {
            o,
            ex,
            project_cfg,
            files,
            next_file: 0,
            qg,
            active: None,
            raw_slurp_done: false,
            cur_name,
            cur_fidx: 0,
            cur_ln: 1,
            rewindable: false,
            fatal_err: None,
        })
    }

    pub(super) fn enable_rewind(&mut self) -> bool {
        self.rewindable = self.qg.is_none()
            && !self.files.is_empty()
            && self.files.iter().all(|f| {
                f.as_deref()
                    .is_some_and(|p| p != "-" && std::fs::metadata(p).is_ok_and(|m| m.is_file()))
            });
        self.rewindable
    }

    fn current_doc_ctx_owned(&self) -> (String, i64, i64) {
        (self.cur_name.clone(), self.cur_fidx, self.cur_ln)
    }

    pub(super) fn take_fatal_err(&mut self) -> Option<E> {
        self.fatal_err.take()
    }

    pub(super) fn finish_quarantine(&mut self) -> Result<(), E> {
        if let Some(mut g) = self.qg.take() {
            g.finish()?;
        }
        Ok(())
    }

    fn set_loc(&mut self, name: &str, fidx: i64, ln: i64) {
        if self.cur_name != name {
            self.cur_name.clear();
            self.cur_name.push_str(name);
        }
        self.cur_fidx = fidx;
        self.cur_ln = ln;
    }

    fn fail(&mut self, err: E, is_mem: bool) -> String {
        let msg = if is_mem {
            String::from("memory limit exceeded")
        } else if cancel::is_cancelled() {
            String::from("cancelled")
        } else {
            err.message.clone()
        };
        self.fatal_err = Some(err);
        msg
    }

    fn open_next_file(&mut self) -> Result<bool, E> {
        if self.o.raw_input && self.o.slurp {
            if self.raw_slurp_done {
                return Ok(false);
            }
            self.raw_slurp_done = true;
            let mut all = String::new();
            for f in &self.files {
                let raw =
                    open_input_cli(f.as_deref(), self.o)?.read_all_bounded(self.o.max_memory)?;
                all.push_str(&String::from_utf8_lossy(&raw));
            }
            let name = self
                .files
                .first()
                .and_then(|f| f.as_deref())
                .unwrap_or("<stdin>")
                .to_owned();
            self.active = Some(LazyFileState::buffered(
                VecDeque::from([ScalarValue::Utf8(all)]),
                name,
                0,
            ));
            return Ok(true);
        }
        if self.next_file >= self.files.len() {
            return Ok(false);
        }
        let fi = self.next_file;
        self.next_file += 1;
        let fp = self.files[fi].as_deref();
        if self.o.raw_input {
            let src = open_input_cli(fp, self.o)?;
            let name = src.name().to_owned();
            self.active = Some(LazyFileState::RawLines {
                reader: BufReader::new(ByteReadToStd(into_br(src))),
                name,
                fidx: fi as i64,
                ln: 0,
                cap: self.o.max_memory.unwrap_or(usize::MAX),
            });
            return Ok(true);
        }
        let eff = resolve_opt_for_file(self.o, self.project_cfg, fp);
        let mut src = open_input_cli(fp, &eff)?;
        let (name, fmt, sniff, fidx) = (
            src.name().to_owned(),
            src.detect_format(eff.from, fp),
            src.sniff_info().cloned(),
            fi as i64,
        );
        self.active = Some(match fmt {
            F::Ndjson => LazyFileState::Ndjson {
                reader: BufReader::new(ByteReadToStd(into_br(src))),
                name,
                fidx,
                ln: 0,
                po: jopts(eff.max_depth, false),
                eff: Box::new(eff),
            },
            F::Json => LazyFileState::Json(Box::new(LazyJsonState {
                reader: into_br(src),
                name,
                fidx,
                po: jopts(eff.max_depth, true),
                eff: Box::new(eff),
                buf: Vec::with_capacity(LAZY_JSON_CHUNK_BYTES),
                pos: 0,
                eof: false,
                started: false,
                ln: 1,
                sniff,
            })),
            F::Rfc7464 => {
                let po = jopts(eff.max_depth, false);
                let mut r = into_br(src);
                let mut items = VecDeque::new();
                for_each_rs_stream(&mut *r, &name, eff.max_memory, true, |_, _, seg| {
                    match fjson::build(seg, po) {
                        Ok(t) => {
                            check_tape_node_cap(&name, eff.max_nodes, &t)?;
                            items.push_back(if eff.dups != CliDupsPolicy::Default {
                                apply_dups_to_scalar(t.to_scalar(0), eff.dups, &name)?
                            } else {
                                t.to_scalar(0)
                            });
                        }
                        Err(e) => {
                            let _ = writeln!(
                                io::stderr().lock(),
                                "stury: {name}: skipping corrupt RFC 7464 record: {}",
                                e.kind
                            );
                        }
                    }
                    Ok(None)
                })?;
                LazyFileState::buffered(items, name, fidx)
            }
            f if is_table_for(f, &eff) => {
                let tbl = table_source_from_input(src, f, &eff, self.qg.as_mut())?;
                let col_names: Vec<String> = tbl
                    .table_schema()
                    .columns
                    .iter()
                    .map(|c| c.name.clone())
                    .collect();
                let ms = tbl
                    .open_source(None, &[], None, None, &InlineExecutor, cancel::token())
                    .map_err(|e| E::rt_at(&name, e))?;
                let schema = ms.schema().to_vec();
                if let Some(cursor) = ms.into_cursor() {
                    LazyFileState::Table(Box::new(LazyTableState {
                        cursor,
                        col_names,
                        batch: OwnedBatch::new_with_schema(&schema, BATCH_SIZE),
                        row_idx: 0,
                        name,
                        fidx,
                        next_ln: 1,
                    }))
                } else {
                    let mut rows = Vec::new();
                    scan_table_to_scalar_rows(
                        tbl.as_ref(),
                        self.ex.select(None),
                        &name,
                        &mut rows,
                    )?;
                    LazyFileState::buffered(VecDeque::from(rows), name, fidx)
                }
            }
            f => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, f, &eff)?;
                let ro = read_opts_from_cli(&eff)?;
                let items = if eff.dups != CliDupsPolicy::Default {
                    VecDeque::from(parse_docs_with_dups(&raw, f, &name, &ro, eff.dups)?)
                } else {
                    let mut items = VecDeque::new();
                    for_each_doc(&raw, f, &name, &ro, |t| {
                        items.push_back(t.to_scalar(0));
                        Ok(None)
                    })?;
                    items
                };
                LazyFileState::buffered(items, name, fidx)
            }
        });
        Ok(true)
    }
}

impl JqInputSource for CliLazyInputStream<'_> {
    fn current_location(&self) -> Option<(&str, i64)> {
        Some((self.cur_name.as_str(), self.cur_ln))
    }

    fn supports_rewind(&self) -> bool {
        self.rewindable
    }

    fn rewind(&mut self) -> Result<bool, String> {
        if !self.rewindable {
            return Ok(false);
        }
        self.active = None;
        self.next_file = 0;
        self.raw_slurp_done = false;
        self.cur_fidx = 0;
        self.cur_ln = 1;
        if let Some(first) = self.files.first().and_then(|f| f.as_deref()) {
            self.cur_name.clear();
            self.cur_name.push_str(first);
        }
        Ok(true)
    }

    fn next_input(&mut self, store: &mut VmStore<'_>) -> Result<Option<ValueHandle>, String> {
        loop {
            if self.active.is_none() {
                match self.open_next_file() {
                    Ok(true) => {}
                    Ok(false) => return Ok(None),
                    Err(e) => return Err(self.fail(e, false)),
                }
            }
            let step: LazyStep = match self.active.as_mut().expect("active file state") {
                LazyFileState::RawLines {
                    reader,
                    name,
                    fidx,
                    ln,
                    cap,
                } => match read_bounded_line(reader, *cap, false) {
                    Ok(ReadLineOutcome::Eof) => Ok(None),
                    Ok(ReadLineOutcome::TooLarge) => Err((
                        E::rt_at(name, format!("line exceeds --max-memory ({cap} bytes)")),
                        true,
                    )),
                    Ok(ReadLineOutcome::Line(buf)) => {
                        *ln += 1;
                        let s = String::from_utf8_lossy(&buf);
                        Ok(Some((
                            store.alloc_owned_str(s.as_bytes()),
                            name.clone(),
                            *fidx,
                            *ln,
                        )))
                    }
                    Err(e) => Err((map_stream_err(name, IoError::from(e)), false)),
                },
                LazyFileState::Ndjson {
                    reader,
                    name,
                    fidx,
                    ln,
                    eff,
                    po,
                } => step_lazy_ndjson(reader, name, *fidx, ln, eff, *po, &mut self.qg, store),
                LazyFileState::Json(st) => st.next_value(store),
                LazyFileState::Table(st) => st.next_row(store),
                LazyFileState::Buffered {
                    items,
                    name,
                    fidx,
                    next_ln,
                } => Ok(items.pop_front().map(|sc| {
                    let ln = *next_ln;
                    *next_ln += 1;
                    (store.from_scalar(&sc), name.clone(), *fidx, ln)
                })),
            };
            match step {
                Ok(Some((h, name, fidx, ln))) => {
                    self.set_loc(&name, fidx, ln);
                    return Ok(Some(h));
                }
                Ok(None) => self.active = None,
                Err((err, is_mem)) => return Err(self.fail(err, is_mem)),
            }
        }
    }
}

fn program_uses_global(p: &stury::ir::JqProgram, name: &str) -> bool {
    let Some(gid) = p.globals.iter().position(|g| g == name) else {
        return false;
    };
    p.code
        .iter()
        .any(|ins| ins.op == Op::LoadGlobal && ins.imm32 as usize == gid)
}

fn program_uses_filename(p: &stury::ir::JqProgram) -> bool {
    program_uses_global(p, "FILENAME")
        || p.code
            .iter()
            .any(|ins| ins.op == Op::Embed || p.builtin_name(*ins) == Some("input_filename"))
}

fn program_has_order_sensitive_builtin(p: &stury::ir::JqProgram) -> bool {
    p.code.iter().any(|ins| {
        ins.op == Op::Embed
            || matches!(
                p.builtin_name(*ins),
                Some("input_line_number" | "uuid_v4" | "uuid_v7" | "now")
            )
    })
}

fn count_newlines_up_to(reader: &dyn stury::host::ReadAt, abs_off: u64) -> i64 {
    if let Some(slice) = reader.as_slice() {
        let end = (abs_off as usize).min(slice.len());
        return memchr::memchr_iter(b'\n', &slice[..end]).count() as i64;
    }
    let mut buf = [0u8; 64 * 1024];
    let (mut off, mut count) = (0u64, 0i64);
    while off < abs_off {
        let want = ((abs_off - off) as usize).min(buf.len());
        if reader.read_exact_at(off, &mut buf[..want]).is_err() {
            break;
        }
        count += memchr::memchr_iter(b'\n', &buf[..want]).count() as i64;
        off += want as u64;
    }
    count
}

#[allow(clippy::too_many_arguments)]
fn eval_jq_row_into(
    eng: &QueryEngine,
    sess: &mut JqSession<'static>,
    h: ValueHandle,
    st: &mut VmStore<'_>,
    cfg: JqRunConfig,
    chunk: usize,
    clock: &SystemClock,
    uuid_seed: u64,
    paths: &[String],
    vars: &BTreeMap<String, ScalarValue>,
    env_map: &BTreeMap<String, String>,
    fname: Option<String>,
    fidx: i64,
    ln: i64,
    doc_idx: i64,
    extra: Vec<ValueHandle>,
    next_input: Option<&mut dyn JqInputSource>,
    fmt: &mut HandleFormatter,
    out: &mut OutWriter,
    debug_out: Option<&mut Vec<String>>,
) -> stury::ops::query::JqStreamOutcome {
    let mut ni_wrap = next_input;
    let loader = FsModuleLoader;
    let meta = |n: &str| {
        let r: Vec<&str> = paths.iter().map(String::as_str).collect();
        let opts = JqCompileOptions {
            search_paths: &r,
            loader: Some(&loader),
            ..Default::default()
        };
        stury::lang::jq::inspect_module_meta(n, &opts).map_err(|e| format!("{e}"))
    };
    let row_vars = if vars.is_empty() {
        BTreeMap::new()
    } else {
        vars.iter()
            .map(|(k, v)| (k.clone(), st.from_scalar(v)))
            .collect()
    };
    let mut hooks = JqRuntimeHooks {
        clock: Some(clock),
        uuid_seed,
        cancel: Some(cancel::token()),
        env: if env_map.is_empty() {
            BTreeMap::new()
        } else {
            env_map.clone()
        },
        vars: row_vars,
        extra_inputs: extra,
        next_input: ni_wrap.as_mut().map(|s| s as &mut dyn JqInputSource),
        input_filename: fname,
        input_line_number: ln,
        doc_index: doc_idx,
        file_index: fidx,
        modulemeta_hook: Some(&meta),
        ..Default::default()
    };
    let outcome = eng.eval_jq_stream(sess, h, st, cfg, &mut hooks, chunk, |vh, s| {
        fmt.emit(vh, s, out)
    });
    if !hooks.debug_out.is_empty() {
        if let Some(dst) = debug_out {
            dst.extend(hooks.debug_out);
        } else {
            let mut se = io::stderr().lock();
            for l in &hooks.debug_out {
                let _ = writeln!(se, "{l}");
            }
        }
    }
    outcome
}

struct JqRunner {
    eng: QueryEngine,
    c: CompiledJq,
    sess: JqSession<'static>,
    vm_store: ReusableVmStore,
    vars: BTreeMap<String, ScalarValue>,
    paths: Vec<String>,
    env_map: BTreeMap<String, String>,
    uses_filename: bool,
    cfg: JqRunConfig,
    clock: SystemClock,
    uuid_seed: u64,
    fmt: HandleFormatter,
    chunk: usize,
    emitted: u64,
    last_truthy: Option<bool>,
    doc_idx: i64,
}

impl JqRunner {
    fn new(
        o: &CliOptions,
        eng: QueryEngine,
        c: CompiledJq,
        mut vars: BTreeMap<String, ScalarValue>,
        paths: Vec<String>,
        out_f: F,
        wopts: stury::model::write::WriteOptions,
    ) -> Result<Self, E> {
        vars.retain(|k, _| program_uses_global(&c.program, k));
        let env_map = if program_uses_global(&c.program, "ENV") {
            env::vars().collect()
        } else {
            BTreeMap::new()
        };
        let uses_filename = program_uses_filename(&c.program);
        let fmt = HandleFormatter::for_cli(o, out_f, wopts).map_err(E::use_err)?;
        let chunk = if o.unbuffered { 1 } else { 64 };
        let sess = JqSession::from_owned(Arc::new(c.program.clone()));
        Ok(Self {
            eng,
            c,
            sess,
            vm_store: ReusableVmStore::new(),
            vars,
            paths,
            env_map,
            uses_filename,
            cfg: jq_cfg(o),
            clock: SystemClock::new(),
            uuid_seed: os_seed(),
            fmt,
            chunk,
            emitted: 0,
            last_truthy: None,
            doc_idx: 0,
        })
    }

    fn eval_in_store(
        &mut self,
        h: ValueHandle,
        st: &mut VmStore<'_>,
        ctx: Option<DocCtx<'_>>,
        extra: Vec<ValueHandle>,
        next_input: Option<&mut dyn JqInputSource>,
        out: &mut OutWriter,
    ) -> Result<(Option<RunExit>, usize), E> {
        let (fname, fidx, ln) = ctx.map_or((None, 0, 1), |c| {
            (self.uses_filename.then(|| c.0.into()), c.1, c.2)
        });
        let o = eval_jq_row_into(
            &self.eng,
            &mut self.sess,
            h,
            st,
            self.cfg,
            self.chunk,
            &self.clock,
            self.uuid_seed,
            &self.paths,
            &self.vars,
            &self.env_map,
            fname,
            fidx,
            ln,
            self.doc_idx,
            extra,
            next_input,
            &mut self.fmt,
            out,
            None,
        );
        self.doc_idx += 1;
        self.emitted += o.emitted;
        if o.last_truthy.is_some() {
            self.last_truthy = o.last_truthy;
        }
        Ok((map_jq_out(&o, out)?, self.sess.inputs_consumed()))
    }

    fn run_one_owned(
        &mut self,
        build: impl FnOnce(&mut VmStore<'static>) -> (ValueHandle, Vec<ValueHandle>),
        ctx: Option<DocCtx<'_>>,
        out: &mut OutWriter,
    ) -> Result<(Option<RunExit>, usize), E> {
        let mut st = self.vm_store.take_prepared(&mut self.sess);
        let (h, extra) = build(&mut st);
        let res = self.eval_in_store(h, &mut st, ctx, extra, None, out);
        self.vm_store.put(st);
        res
    }

    fn run_one_markup_tape(
        &mut self,
        tape: &TreeTape<'_>,
        ctx: Option<DocCtx<'_>>,
        out: &mut OutWriter,
    ) -> OptExit {
        self.run_one_owned(|st| (st.from_markup_tape(tape, 0), Vec::new()), ctx, out)
            .map(|(e, _)| e)
    }

    fn run_one_scalar(
        &mut self,
        sc: &ScalarValue,
        ctx: Option<DocCtx<'_>>,
        out: &mut OutWriter,
    ) -> OptExit {
        self.run_one_owned(|st| (st.from_scalar(sc), Vec::new()), ctx, out)
            .map(|(e, _)| e)
    }

    fn run_one_tape(
        &mut self,
        src: &[u8],
        tape: &TreeTape<'_>,
        ctx: Option<DocCtx<'_>>,
        out: &mut OutWriter,
    ) -> OptExit {
        self.run_one_tape_with_facts(src, tape, None, ctx, out)
    }

    fn run_one_tape_with_facts(
        &mut self,
        src: &[u8],
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        ctx: Option<DocCtx<'_>>,
        out: &mut OutWriter,
    ) -> OptExit {
        let (mut st, h) = self
            .vm_store
            .bind_tape_with_facts(&mut self.sess, src, tape, facts);
        let res = self.eval_in_store(h, &mut st, ctx, Vec::new(), None, out);
        self.vm_store.unbind_tape(&mut self.sess, st, src.len());
        res.map(|(e, _)| e)
    }

    fn eval_lazy_one<S: JqInputSource>(
        &mut self,
        first: ValueHandle,
        mut st: VmStore<'static>,
        stream: &mut S,
        ctx: (String, i64, i64),
        out: &mut OutWriter,
    ) -> OptExit {
        let eval_res = self.eval_in_store(
            first,
            &mut st,
            Some(DocCtx(&ctx.0, ctx.1, ctx.2)),
            Vec::new(),
            Some(stream as &mut dyn JqInputSource),
            out,
        );
        self.vm_store.put(st);
        eval_res.map(|(ex, _)| ex)
    }

    #[allow(clippy::too_many_arguments)]
    fn run_lazy_stream<S: JqInputSource>(
        &mut self,
        o: &CliOptions,
        stream: &mut S,
        out: &mut OutWriter,
        mut doc_ctx: impl FnMut(&S) -> (String, i64, i64),
        mut on_ok: impl FnMut(&mut S),
        mut on_eval_err: impl FnMut(&mut S, E) -> E,
        mut on_next_err: impl FnMut(&mut S, String) -> E,
    ) -> OptExit {
        if o.max_steps.is_none() {
            self.cfg.max_steps = self.cfg.max_steps.max(1_000_000_000);
        }
        if o.null_input {
            let st = self.vm_store.take_prepared(&mut self.sess);
            let ctx = doc_ctx(stream);
            return match self.eval_lazy_one(ValueHandle::NULL, st, stream, ctx, out) {
                Ok(ex) => {
                    on_ok(stream);
                    Ok(ex)
                }
                Err(e) => {
                    let _ = out.flush_final();
                    Err(on_eval_err(stream, e))
                }
            };
        }
        loop {
            let mut st = self.vm_store.take_prepared(&mut self.sess);
            let first = match stream.next_input(&mut st) {
                Ok(Some(h)) => h,
                Ok(None) => {
                    self.vm_store.put(st);
                    return Ok(None);
                }
                Err(msg) => {
                    self.vm_store.put(st);
                    let _ = out.flush_final();
                    return Err(on_next_err(stream, msg));
                }
            };
            let ctx = doc_ctx(stream);
            match self.eval_lazy_one(first, st, stream, ctx, out) {
                Ok(Some(ex)) => {
                    on_ok(stream);
                    return Ok(Some(ex));
                }
                Ok(None) => on_ok(stream),
                Err(e) => {
                    let _ = out.flush_final();
                    return Err(on_eval_err(stream, e));
                }
            }
        }
    }

    fn run_with_lazy_inputs(
        &mut self,
        o: &CliOptions,
        ex: &LazyExecutor,
        project_cfg: Option<&ProjectConfig>,
        out: &mut OutWriter,
    ) -> OptExit {
        let mut stream = CliLazyInputStream::new(o, ex, project_cfg)?;
        let exit = self.run_lazy_stream(
            o,
            &mut stream,
            out,
            CliLazyInputStream::current_doc_ctx_owned,
            |s| {
                let _ = s.take_fatal_err();
            },
            |s, e| s.take_fatal_err().unwrap_or(e),
            |s, msg| s.take_fatal_err().unwrap_or_else(|| E::runtime(msg)),
        )?;
        stream.finish_quarantine()?;
        Ok(exit)
    }
}

fn parse_json_str_prefix(s: &str) -> Option<(String, &str)> {
    let b = s.as_bytes();
    if b.first() != Some(&b'"') {
        return None;
    }
    let (mut i, mut esc) = (1usize, false);
    while i < b.len() {
        if esc {
            esc = false;
        } else if b[i] == b'\\' {
            esc = true;
        } else if b[i] == b'"' {
            let ScalarValue::Utf8(val) = fjson::build(&b[..=i], fjson::ParseOptions::default())
                .ok()?
                .to_scalar(0)
            else {
                return None;
            };
            return Some((val, s[i + 1..].trim_start()));
        }
        i += 1;
    }
    None
}

fn parse_raw_select_test(flt: &str) -> Option<(String, String)> {
    let mut s = flt.trim();
    if let Some(after) = s
        .strip_prefix('.')
        .and_then(|r| r.trim_start().strip_prefix('|'))
    {
        s = after.trim_start();
    }
    let args = strip_call(strip_call(s, "select")?, "test")?;
    let (pat, rest) = parse_json_str_prefix(args)?;
    let flags = if rest.is_empty() {
        String::new()
    } else {
        let fr = rest.strip_prefix(';')?.trim();
        if fr == "null" {
            String::new()
        } else {
            let (f, tail) = parse_json_str_prefix(fr)?;
            tail.is_empty().then_some(f)?
        }
    };
    Some((pat, flags))
}

fn try_compile_raw_select_test(flt: &str) -> Option<Arc<CompiledRegex>> {
    let (pat, flags) = parse_raw_select_test(flt)?;
    let (_, ignore_empty, ci, dot_all, extended) = BinaryOp::parse_jq_regex_flags(&flags)?;
    if ignore_empty {
        return None;
    }
    let translated = BinaryOp::translate_onig_pattern(&pat, extended);
    let opts = RegexOptions {
        unicode: true,
        case_insensitive: ci,
        multi_line: false,
        dot_matches_new_line: dot_all,
        ..RegexOptions::default()
    };
    CompiledRegex::compile_match_only(translated.as_ref(), &opts)
        .ok()
        .map(Arc::new)
}

fn scan_raw_chunk_lines<E2>(
    re: &CompiledRegex,
    slice: &[u8],
    sc: &mut RegexScratch,
    emit: impl FnMut(&[u8]) -> Result<(), E2>,
) -> Result<(), E2> {
    re.for_each_matching_line_raw(slice, sc, emit)
}

fn raw_regex_fast_candidate(
    o: &CliOptions,
    flt: &str,
    out_f: F,
    wopts: &stury::model::write::WriteOptions,
) -> Option<Arc<CompiledRegex>> {
    let ok = o.raw_input
        && !(o.slurp || o.null_input || o.stream || o.stream_errors || is_table_output(o))
        && o.with_tables.is_empty()
        && o.bindings.is_empty()
        && o.positional_jsonargs.is_empty()
        && o.lib_paths.is_empty()
        && o.max_steps.is_none()
        && o.max_memory.is_none()
        && matches!(out_f, F::Json | F::Ndjson)
        && wopts.raw_output
        && !(wopts.nul_terminated || wopts.color || wopts.ascii);
    ok.then(|| try_compile_raw_select_test(flt)).flatten()
}

fn emit_raw_regex_slice(
    re: &CompiledRegex,
    slice: &[u8],
    term: &[u8],
    sc: &mut RegexScratch,
    out: &mut OutWriter,
    emitted: &mut u64,
) -> OptExit {
    scan_raw_chunk_lines(re, slice, sc, |line| {
        out.write_all(line)?;
        out.write_all(term)?;
        out.maybe_flush()?;
        *emitted += 1;
        Ok(())
    })
    .map(|()| None)
    .or_else(|e| map_write_err(WriteError::Io(e)).map(Some))
}

const RAW_REGEX_SEQ_BUF_BYTES: usize = 64 * 1024;
const RAW_REGEX_SEQ_MAX_KEEP_CAP: usize = RAW_REGEX_SEQ_BUF_BYTES * 4;

fn stream_raw_regex_seq(
    re: &CompiledRegex,
    name: &str,
    term: &[u8],
    init_buf: usize,
    out: &mut OutWriter,
    emitted: &mut u64,
    mut read_next: impl FnMut(&mut [u8]) -> Result<usize, IoError>,
) -> OptExit {
    let mut sc = re.new_scratch();
    let mut buf = vec![0u8; init_buf];
    let mut filled = 0usize;
    loop {
        if filled == buf.len() {
            let extra = buf.len().max(CompiledRegex::READ_AT_OVERLAP_BYTES);
            let new_len = buf
                .len()
                .checked_add(extra)
                .ok_or_else(|| E::rt_at(name, IoError::OutOfMemory))?;
            buf.try_reserve(extra)
                .map_err(|_| E::rt_at(name, IoError::OutOfMemory))?;
            buf.resize(new_len, 0);
        }
        let n = read_next(&mut buf[filled..]).map_err(|e| E::rt_at(name, e))?;
        if n == 0 {
            if filled > 0
                && let Some(ex) =
                    emit_raw_regex_slice(re, &buf[..filled], term, &mut sc, out, emitted)?
            {
                return Ok(Some(ex));
            }
            return Ok(None);
        }
        filled += n;
        if let Some(last_nl) = memchr::memrchr(b'\n', &buf[..filled]) {
            let cut = last_nl + 1;
            if let Some(ex) = emit_raw_regex_slice(re, &buf[..cut], term, &mut sc, out, emitted)? {
                return Ok(Some(ex));
            }
            buf.copy_within(cut..filled, 0);
            filled -= cut;
            if buf.len() > RAW_REGEX_SEQ_MAX_KEEP_CAP && filled <= RAW_REGEX_SEQ_BUF_BYTES {
                buf.truncate(RAW_REGEX_SEQ_BUF_BYTES);
                buf.shrink_to_fit();
            }
        }
    }
}

fn run_jq_raw_regex_fast(
    o: &CliOptions,
    re: &Arc<CompiledRegex>,
    wopts: &stury::model::write::WriteOptions,
    out: &mut OutWriter,
    t0: Instant,
) -> Res {
    const PARALLEL_THRESHOLD_BYTES: u64 = 8 * 1024 * 1024;
    let term: &[u8] = if wopts.join_output { b"" } else { b"\n" };
    let mut emitted = 0u64;
    let chunk_bytes = CompiledRegex::READ_AT_CHUNK_BYTES as u64;
    let max_keep_cap =
        (CompiledRegex::READ_AT_CHUNK_BYTES + CompiledRegex::READ_AT_OVERLAP_BYTES + 1) * 4;
    let mut lazy_ex: Option<LazyExecutor> = None;

    for fp in input_files(o) {
        let src = open_input_cli(fp, o)?;
        if let InputSource::Random {
            ref reader,
            ref name,
            len,
            ..
        } = src
        {
            if len == 0 {
                continue;
            }
            if len > PARALLEL_THRESHOLD_BYTES && !o.unbuffered {
                let exec = lazy_ex
                    .get_or_insert_with(|| LazyExecutor::new(o.threads))
                    .select(Some(len));
                if exec.parallelism() > 1 {
                    let num_chunks = usize::try_from(len.div_ceil(chunk_bytes))
                        .map_err(|_| E::rt_at(name, IoError::OutOfMemory))?;
                    let workers = exec.parallelism().min(num_chunks.max(1));
                    let mut wave_slots: Vec<Mutex<(Vec<u8>, u64)>> =
                        (0..workers).map(|_| Mutex::new((Vec::new(), 0))).collect();
                    let read_bufs: Vec<Mutex<Vec<u8>>> =
                        (0..workers).map(|_| Mutex::new(Vec::new())).collect();
                    let mut wave_base = 0usize;
                    while wave_base < num_chunks {
                        let wave_len = (num_chunks - wave_base).min(workers);
                        let first_err: Mutex<Option<IoError>> = Mutex::new(None);
                        let stop = AtomicBool::new(false);
                        exec.run_parallel(wave_len, &|wid, active| {
                            let mut sc = re.new_scratch();
                            let mut read_buf = read_bufs[wid].lock().unwrap();
                            let mut k = wid;
                            while k < wave_len && !stop.load(Ordering::Relaxed) {
                                let idx = wave_base + k;
                                let start = (idx as u64).saturating_mul(chunk_bytes);
                                let end = start.saturating_add(chunk_bytes).min(len);
                                let mut slot = wave_slots[k].lock().unwrap();
                                slot.0.clear();
                                slot.1 = 0;
                                match CompiledRegex::read_at_line_chunk(
                                    reader.as_ref(),
                                    start,
                                    end,
                                    &mut read_buf,
                                ) {
                                    Ok(Some(slice)) => {
                                        let (ref mut obuf, ref mut cnt) = *slot;
                                        let _ = scan_raw_chunk_lines::<core::convert::Infallible>(
                                            re,
                                            slice,
                                            &mut sc,
                                            |line| {
                                                obuf.extend_from_slice(line);
                                                obuf.extend_from_slice(term);
                                                *cnt += 1;
                                                Ok(())
                                            },
                                        );
                                    }
                                    Ok(None) => {}
                                    Err(e) => {
                                        let _ = first_err.lock().unwrap().get_or_insert(e);
                                        stop.store(true, Ordering::Relaxed);
                                    }
                                }
                                drop(slot);
                                if read_buf.capacity() > max_keep_cap {
                                    *read_buf = Vec::new();
                                }
                                k += active;
                            }
                        });
                        if let Some(err) = first_err.into_inner().unwrap() {
                            return Err(E::rt_at(name, err));
                        }
                        for slot in wave_slots.iter_mut().take(wave_len) {
                            let (buf, cnt) = slot.get_mut().unwrap();
                            emitted += *cnt;
                            *cnt = 0;
                            if !buf.is_empty() {
                                if let Err(e) = out.write_all(buf) {
                                    return map_write_err(WriteError::Io(e));
                                }
                                if buf.capacity() > max_keep_cap {
                                    *buf = Vec::new();
                                } else {
                                    buf.clear();
                                }
                            }
                        }
                        wave_base += wave_len;
                    }
                    continue;
                }
            }
            if let Some(slice) = reader.as_slice() {
                let mut sc = re.new_scratch();
                if let Some(ex) = emit_raw_regex_slice(re, slice, term, &mut sc, out, &mut emitted)?
                {
                    return Ok(ex);
                }
                continue;
            }
            let init_buf = usize::try_from(len)
                .unwrap_or(RAW_REGEX_SEQ_BUF_BYTES)
                .clamp(1, RAW_REGEX_SEQ_BUF_BYTES);
            let mut off = 0u64;
            if let Some(ex) =
                stream_raw_regex_seq(re, name, term, init_buf, out, &mut emitted, |dst| {
                    if off >= len {
                        return Ok(0);
                    }
                    let cap = usize::try_from(len - off).map_or(dst.len(), |r| dst.len().min(r));
                    let n = reader.read_at(off, &mut dst[..cap])?;
                    off += n as u64;
                    Ok(n)
                })?
            {
                return Ok(ex);
            }
            continue;
        }
        let name = src.name().to_owned();
        let mut reader = into_br(src);
        if let Some(ex) = stream_raw_regex_seq(
            re,
            &name,
            term,
            RAW_REGEX_SEQ_BUF_BYTES,
            out,
            &mut emitted,
            |dst| reader.read(dst),
        )? {
            return Ok(ex);
        }
    }
    let last_truthy = (emitted > 0).then_some(true);
    emit_analyze(
        o,
        "jq",
        &format!("route=regex-raw-stream outputs={emitted}"),
        t0,
    );
    finish_out(out, o.exit_status, emitted, last_truthy)
}

fn build_jq_bindings(o: &CliOptions) -> Result<(BTreeMap<String, ScalarValue>, Vec<String>), E> {
    let (named, pos) = resolve_bindings(o)?;
    let (mut vars, mut nf) = (BTreeMap::new(), Vec::with_capacity(named.len()));
    for (n, v) in named {
        nf.push((n.clone().into_boxed_str(), v.clone()));
        vars.insert(n, v);
    }
    vars.insert(
        "ARGS".into(),
        ScalarValue::Struct(vec![
            ("positional".into(), ScalarValue::List(pos)),
            ("named".into(), ScalarValue::Struct(nf)),
        ]),
    );
    let names = vars.keys().cloned().collect();
    Ok((vars, names))
}

fn fast_json_skip_reason(
    f: F,
    w: &stury::model::write::WriteOptions,
    o: &CliOptions,
) -> Option<&'static str> {
    let fr = matches!(
        w.framing,
        None | Some(stury::model::format::RecordFraming::Newline)
    );
    match () {
        _ if is_table_output(o) => Some("output-format"),
        _ if !matches!(f, F::Json | F::Ndjson) => Some("output-format"),
        _ if !w.compact => Some("pretty-output"),
        _ if w.color => Some("color-output"),
        _ if w.raw_output || w.join_output || w.nul_terminated => Some("raw-output"),
        _ if w.sort_keys
            || w.ascii
            || o.unbuffered
            || !fr
            || o.dups != CliDupsPolicy::Default
            || !o.redact.is_empty()
            || o.xml_root.is_some()
            || o.crlf =>
        {
            Some("output-options")
        }
        _ => None,
    }
}

/// Returns `Ok(true)` for tabular hybrid, `Ok(false)` for single-file NDJSON hybrid, or `Err(why)`.
fn jq_hybrid_eligibility(
    o: &CliOptions,
    c: &CompiledJq,
    vars: &BTreeMap<String, ScalarValue>,
    out_f: F,
    wopts: &stury::model::write::WriteOptions,
) -> Result<bool, &'static str> {
    let Some(ref h) = c.hybrid else {
        return Err(c.hybrid_decline_reason.unwrap_or("non-columnar-op"));
    };
    let fp = o.files.first().map(String::as_str);
    let fmt = o.from.or_else(|| detect_format_from_path(fp));
    let out_skip = fast_json_skip_reason(out_f, wopts, o);
    match () {
        _ if o.stream => Err("stream"),
        _ if o.null_input => Err("null-input"),
        _ if o.raw_input => Err("raw-input"),
        _ if o.slurp => Err("slurp"),
        _ if !o.with_tables.is_empty() => Err("with-tables"),
        _ if jq_uses_hooks(&c.program, vars) => Err("runtime-hooks"),
        _ if jq_uses_inputs(&c.program) => Err("uses-inputs"),
        _ if h.prefix.iterates_root => Err("iterates-root"),
        _ if o.files.len() > 1 => Err("multi-file"),
        _ if out_skip.is_some() => Err(out_skip.unwrap()),
        _ if fmt.is_some_and(|f| is_table_for(f, o)) => Ok(true),
        _ if o.files.is_empty() => Err("stdin-input"),
        _ if fmt.is_some_and(|f| f != F::Ndjson) => Err("non-tabular-format"),
        _ if o.max_depth.is_some() || o.max_nodes.is_some() => Err("parse-limits"),
        _ if h.residual_tail.is_some() => Err("residual-tail"),
        _ => Ok(false),
    }
}

fn explain_jq(o: &CliOptions, c: &CompiledJq, hybrid_elig: Result<bool, &'static str>) -> bool {
    if !(o.explain || o.explain_analyze) {
        return false;
    }
    let mut se = io::stderr().lock();
    let (m, k, w) = match (c.hybrid.is_some(), hybrid_elig) {
        (true, Ok(_)) => ("hybrid-columnar-prefix", "", ""),
        (true, Err(w)) => ("jq-vm", " hybrid_skipped=", w),
        (false, Err(w)) => ("jq-vm", " reason=", w),
        _ => unreachable!(),
    };
    let _ = writeln!(
        se,
        "== jq Route ==\nmode={m}{k}{w} instructions={} globals={}",
        c.program.code.len(),
        c.program.globals.len()
    );
    if hybrid_elig.is_ok()
        && let Some(ref h) = c.hybrid
    {
        let cols: Option<Vec<_>> = (o.files.len() == 1)
            .then(|| load_table(&o.files[0], o.from, o).ok())
            .flatten()
            .map(|t| {
                t.table_schema()
                    .columns
                    .into_iter()
                    .map(|c| (c.name, c.logical_type))
                    .collect()
            });
        let prev: Vec<_> = h
            .prefix
            .referenced_cols
            .iter()
            .map(|n| (n.clone(), stury::model::columnar::LogicalType::Int64))
            .collect();
        if let Some((p, _, _, _)) = cols
            .as_deref()
            .and_then(|cs| h.prefix.build_plan_arena(cs))
            .or_else(|| h.prefix.build_plan_arena(&prev))
        {
            let _ = writeln!(
                se,
                "== jq Columnar Prefix ==\n{}",
                stury::engine::opt::format_plan_tree(&p)
            );
        }
        if let Some(t) = &h.residual_tail {
            let (i, g) = (t.code.len(), t.globals.len());
            let _ = writeln!(se, "residual_tail=jq-vm instructions={i} globals={g}");
        } else {
            let _ = writeln!(se, "residual_tail=none");
        }
    }
    o.explain && !o.explain_analyze
}

fn map_jq_query_err(ctx: &str, e: QueryError) -> E {
    if cancel::is_query_cancelled(&e) {
        cancel::cancelled_error()
    } else {
        E::rt_at(ctx, e)
    }
}

/// Wave-parallel chunked `jq-vm` execution for single-file seekable NDJSON inputs when
/// `hybrid-columnar-prefix` does not apply. Preserves exact document order and error semantics.
#[allow(clippy::too_many_arguments)]
fn try_run_ndjson_jq_parallel(
    o: &CliOptions,
    project_cfg: Option<&ProjectConfig>,
    eng: &QueryEngine,
    clock: &SystemClock,
    c: &CompiledJq,
    vars: &BTreeMap<String, ScalarValue>,
    paths: &[String],
    out_f: F,
    wopts: &stury::model::write::WriteOptions,
    ex: &LazyExecutor,
    out: &mut OutWriter,
    t0: Instant,
) -> Result<Option<RunExit>, E> {
    if o.files.len() != 1
        || o.files[0] == "-"
        || o.threads == Some(1)
        || o.explain_config
        || o.slurp
        || o.null_input
        || o.raw_input
        || o.unbuffered
        || o.dups != CliDupsPolicy::Default
        || o.max_memory.is_some()
        || o.max_nodes.is_some()
        || is_table_output(o)
        || !o.with_tables.is_empty()
        || !matches!(out_f, F::Json | F::Ndjson | F::Rfc7464)
        || QuarantineGuard::is_enabled(o)
        || program_uses_global(&c.program, "DOCINDEX")
        || program_has_order_sensitive_builtin(&c.program)
    {
        return Ok(None);
    }
    let fp = Some(o.files[0].as_str());
    let eff = resolve_opt_for_file(o, project_cfg, fp);
    if eff
        .from
        .or_else(|| detect_format_from_path(fp))
        .is_none_or(|f| f == F::Ndjson)
        && eff.max_memory.is_none()
        && eff.max_nodes.is_none()
        && eff.dups == CliDupsPolicy::Default
        && let Ok(mut src) = open_input_cli(fp, &eff)
        && let InputSource::Random {
            ref reader,
            ref name,
            len,
            ..
        } = src
        && len >= 256 * 1024
    {
        let (reader, name) = (Arc::clone(reader), name.clone());
        if src.detect_format(eff.from, fp) != F::Ndjson {
            return Ok(None);
        }
        let executor = ex.select(Some(len));
        let max_w = executor.parallelism();
        if max_w <= 1 {
            return Ok(None);
        }
        let chunk_bytes = (len / 128).clamp(128 * 1024, 512 * 1024);
        let num_chunks = usize::try_from(len.div_ceil(chunk_bytes)).unwrap_or(usize::MAX);
        let workers = max_w.min(num_chunks).max(1);
        let wave_cap = (workers * 4).min(num_chunks);
        let po = jopts(eff.max_depth, false);
        let so = fjson::StreamOptions {
            parse: fjson::ParseOptions {
                allow_bom: true,
                ..po
            },
            ..Default::default()
        };
        let env_map: BTreeMap<String, String> = if program_uses_global(&c.program, "ENV") {
            env::vars().collect()
        } else {
            BTreeMap::new()
        };
        let uses_filename = program_uses_filename(&c.program);
        let prog = Arc::new(c.program.clone());
        let cfg = jq_cfg(o);
        let mut live_vars = vars.clone();
        live_vars.retain(|k, _| program_uses_global(&c.program, k));

        struct ParseFail {
            abs_line_start: u64,
            line: Vec<u8>,
            offset: u64,
            kind: ParseErrorKind,
        }
        enum ChunkFail {
            Parse(ParseFail),
            Stop(JqStop),
        }
        struct ChunkSlot {
            ready: bool,
            bytes: Vec<u8>,
            debug: Vec<String>,
            inputs: u64,
            emitted: u64,
            last_truthy: Option<bool>,
            fail: Option<ChunkFail>,
        }
        struct WorkerState {
            sess: JqSession<'static>,
            vm_store: ReusableVmStore,
            fmt: HandleFormatter,
            local_out: OutWriter,
            read_buf: Vec<u8>,
        }

        const MAX_KEEP_BUF: usize = 2 * 1024 * 1024;
        let mut worker_states = Vec::with_capacity(workers);
        for _ in 0..workers {
            let fmt = HandleFormatter::for_cli(o, out_f, wopts.clone()).map_err(E::use_err)?;
            worker_states.push(Mutex::new(WorkerState {
                sess: JqSession::from_owned(Arc::clone(&prog)),
                vm_store: ReusableVmStore::new(),
                fmt,
                local_out: OutWriter::to_vec(64 * 1024),
                read_buf: Vec::with_capacity((chunk_bytes as usize) + 4096),
            }));
        }
        let slots: Vec<Mutex<ChunkSlot>> = (0..wave_cap)
            .map(|_| {
                Mutex::new(ChunkSlot {
                    ready: false,
                    bytes: Vec::with_capacity(64 * 1024),
                    debug: Vec::new(),
                    inputs: 0,
                    emitted: 0,
                    last_truthy: None,
                    fail: None,
                })
            })
            .collect();

        let base_uuid_seed = os_seed();
        let (mut total_in, mut total_em, mut last_truthy) = (0u64, 0u64, None::<bool>);
        let mut wave_start = 0usize;
        while wave_start < num_chunks {
            let wave_len = (num_chunks - wave_start).min(wave_cap);
            let next_rel = AtomicUsize::new(0);
            let stop_rel = AtomicUsize::new(wave_len);

            executor.run_parallel(workers, &|wid, _| {
                let worker_seed = base_uuid_seed ^ (wid as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
                let mut ws = worker_states[wid].lock().unwrap();
                loop {
                    let rel = next_rel.fetch_add(1, Ordering::Relaxed);
                    if rel >= wave_len || rel >= stop_rel.load(Ordering::Relaxed) {
                        break;
                    }
                    let idx = wave_start + rel;
                    let raw_start = (idx as u64).saturating_mul(chunk_bytes);
                    let raw_end = raw_start.saturating_add(chunk_bytes).min(len);
                    let (mut inputs, mut emitted, mut l_truthy, mut fail) =
                        (0u64, 0u64, None, None);
                    let mut debug = Vec::new();

                    match fjson::read_at_delimited_chunk(
                        reader.as_ref(),
                        raw_start,
                        raw_end,
                        len,
                        fjson::Framing::Ndjson,
                        so,
                        cancel::token(),
                        &mut ws.read_buf,
                    ) {
                        Ok(Some((read_base, start_in, end_in))) => {
                            let WorkerState {
                                sess,
                                vm_store,
                                fmt,
                                local_out,
                                read_buf,
                            } = &mut *ws;
                            let slice = &read_buf[start_in..end_in];
                            let mut pos = 0usize;
                            while pos < slice.len() {
                                if rel >= stop_rel.load(Ordering::Relaxed) {
                                    break;
                                }
                                if cancel::is_cancelled() {
                                    stop_rel.fetch_min(rel, Ordering::Relaxed);
                                    fail = Some(ChunkFail::Stop(JqStop::Err(
                                        cancel::cancelled_error(),
                                    )));
                                    break;
                                }
                                let line_rel = pos;
                                let end = memchr::memchr(b'\n', &slice[pos..])
                                    .map_or(slice.len(), |i| pos + i);
                                let raw_line = &slice[pos..end];
                                pos = (end + 1).min(slice.len());
                                let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
                                if line.iter().all(u8::is_ascii_whitespace) {
                                    continue;
                                }
                                inputs += 1;
                                let tape = match fjson::build(line, po) {
                                    Ok(t) => t,
                                    Err(e) => {
                                        stop_rel.fetch_min(rel, Ordering::Relaxed);
                                        fail = Some(ChunkFail::Parse(ParseFail {
                                            abs_line_start: read_base
                                                .saturating_add((start_in + line_rel) as u64),
                                            line: line.to_vec(),
                                            offset: e.offset,
                                            kind: e.kind,
                                        }));
                                        break;
                                    }
                                };
                                let (mut st, h) =
                                    vm_store.bind_tape_with_facts(sess, line, &tape, None);
                                let o_ev = eval_jq_row_into(
                                    eng,
                                    sess,
                                    h,
                                    &mut st,
                                    cfg,
                                    64,
                                    clock,
                                    worker_seed,
                                    paths,
                                    &live_vars,
                                    &env_map,
                                    uses_filename.then(|| name.clone()),
                                    0,
                                    1,
                                    0,
                                    Vec::new(),
                                    None,
                                    fmt,
                                    local_out,
                                    Some(&mut debug),
                                );
                                vm_store.unbind_tape(sess, st, line.len());
                                emitted += o_ev.emitted;
                                if o_ev.last_truthy.is_some() {
                                    l_truthy = o_ev.last_truthy;
                                }
                                if let Some(stop) = classify_jq_outcome(&o_ev) {
                                    stop_rel.fetch_min(rel, Ordering::Relaxed);
                                    fail = Some(ChunkFail::Stop(stop));
                                    break;
                                }
                            }
                        }
                        Ok(None) => {}
                        Err(e) => {
                            stop_rel.fetch_min(rel, Ordering::Relaxed);
                            fail = Some(ChunkFail::Stop(JqStop::Err(map_source_err(&name, e))));
                        }
                    }

                    {
                        let mut slot = slots[rel].lock().unwrap();
                        slot.bytes.clear();
                        ws.local_out.swap_vec(&mut slot.bytes);
                        slot.debug = debug;
                        slot.inputs = inputs;
                        slot.emitted = emitted;
                        slot.last_truthy = l_truthy;
                        slot.fail = fail;
                        slot.ready = true;
                    }
                    if ws.read_buf.capacity() > MAX_KEEP_BUF {
                        ws.read_buf = Vec::with_capacity((chunk_bytes as usize) + 4096);
                    }
                }
            });

            for slot_mx in slots.iter().take(wave_len) {
                let mut ch = slot_mx.lock().unwrap();
                if !ch.ready {
                    break;
                }
                ch.ready = false;
                if !ch.debug.is_empty() {
                    let mut se = io::stderr().lock();
                    for l in ch.debug.drain(..) {
                        let _ = writeln!(se, "{l}");
                    }
                }
                if !ch.bytes.is_empty() {
                    if let Err(e) = out.write_all(&ch.bytes) {
                        return map_write_err(WriteError::Io(e)).map(Some);
                    }
                    ch.bytes.clear();
                    if ch.bytes.capacity() > MAX_KEEP_BUF {
                        ch.bytes = Vec::with_capacity(64 * 1024);
                    }
                }
                total_in += ch.inputs;
                total_em += ch.emitted;
                if ch.last_truthy.is_some() {
                    last_truthy = ch.last_truthy;
                }
                if let Some(fail) = ch.fail.take() {
                    match fail {
                        ChunkFail::Parse(pf) => {
                            let _ = out.flush_final();
                            let ln = 1 + count_newlines_up_to(reader.as_ref(), pf.abs_line_start);
                            return Err(jline_err(&name, ln, &pf.line, pf.offset, pf.kind));
                        }
                        ChunkFail::Stop(stop) => {
                            let ex_code =
                                finish_jq_stop(stop, out)?.unwrap_or(RunExit::Code(EXIT_OK));
                            emit_analyze(
                                o,
                                "jq",
                                &format!(
                                    "route=jq-vm-parallel inputs={total_in} outputs={total_em}"
                                ),
                                t0,
                            );
                            return Ok(Some(ex_code));
                        }
                    }
                }
            }
            wave_start += wave_len;
        }
        emit_analyze(
            o,
            "jq",
            &format!("route=jq-vm-parallel inputs={total_in} outputs={total_em}"),
            t0,
        );
        return Ok(Some(finish_out(out, o.exit_status, total_em, last_truthy)?));
    }
    Ok(None)
}

pub(crate) fn run_jq(o: &CliOptions, project_cfg: Option<&ProjectConfig>) -> Res {
    let (flt, lbl) = resolve_filter(o)?;
    let (out_f, wopts) = build_write_options(o);
    if let Some(re) = raw_regex_fast_candidate(o, &flt, out_f, &wopts) {
        if o.explain || o.explain_analyze {
            let _ = writeln!(io::stderr().lock(), "== jq Route ==\nmode=regex-raw-stream");
            if o.explain && !o.explain_analyze {
                return Ok(RunExit::Code(EXIT_OK));
            }
        }
        let mut out = OutWriter::for_options(o)?;
        return run_jq_raw_regex_fast(o, &re, &wopts, &mut out, Instant::now());
    }
    let ex = LazyExecutor::new(o.threads);
    let (mut vars, mut names) = build_jq_bindings(o)?;
    let mut eng = make_engine(o);
    for w in &o.with_tables {
        let tbl = load_table(&w.path, w.format, o)?;
        eng = eng.with_table(&w.name, Arc::clone(&tbl));
        let mut rows = Vec::new();
        scan_table_to_scalar_rows(
            tbl.as_ref(),
            &InlineExecutor,
            &format!("--with {}", w.name),
            &mut rows,
        )?;
        vars.insert(w.name.clone(), ScalarValue::List(rows));
        if !names.iter().any(|n| n == &w.name) {
            names.push(w.name.clone());
        }
    }
    let sp = resolve_library_paths(&o.lib_paths);
    let c = compile_jq_cli(o, &flt, &lbl, &names, &sp, true)?;
    let hybrid_elig = jq_hybrid_eligibility(o, &c, &vars, out_f, &wopts);
    if explain_jq(o, &c, hybrid_elig) {
        return Ok(RunExit::Code(EXIT_OK));
    }

    let (mut out, cfg, clock, t0) = (
        OutWriter::for_options(o)?,
        jq_cfg(o),
        SystemClock::new(),
        Instant::now(),
    );
    let mut route = "jq-vm";
    let fast_json = fast_json_skip_reason(out_f, &wopts, o).is_none();
    if hybrid_elig == Ok(false) && !QuarantineGuard::is_enabled(o) {
        let fp = Some(o.files[0].as_str());
        let eff = resolve_opt_for_file(o, project_cfg, fp);
        if eff
            .from
            .or_else(|| detect_format_from_path(fp))
            .is_none_or(|f| f == F::Ndjson)
            && let Ok(mut src) = open_input_cli(fp, &eff)
            && let InputSource::Random {
                ref reader,
                ref name,
                len,
                ..
            } = src
            && eff.max_memory.is_none_or(|m| len < (m as u64) / 2)
        {
            let (reader, name) = (Arc::clone(reader), name.clone());
            if src.detect_format(eff.from, fp) == F::Ndjson
                && let Ok(tbl) = NdjsonTableSource::from_read_at(reader)
            {
                let est = tbl.row_count_hint().unwrap_or(0) as u64;
                let he = make_engine(o).with_primary(Arc::new(tbl));
                match he.try_query_jq_table_hybrid_into_json(
                    &c,
                    cfg,
                    ex.select(Some(len)),
                    cancel::token(),
                    &clock,
                    &mut out,
                ) {
                    Ok(Some(oc)) => {
                        if !oc.broken_pipe {
                            let d = format!(
                                "route=hybrid-columnar-prefix inputs={} outputs={}",
                                est.max(oc.emitted),
                                oc.emitted
                            );
                            emit_analyze(o, "jq", &d, t0);
                        }
                        if let Some(ex) = map_jq_out(&oc, &mut out)? {
                            return Ok(ex);
                        }
                        return out
                            .flush_final()
                            .map(|()| RunExit::Code(oc.exit_code as u8))
                            .or_else(|e| map_write_err(WriteError::Io(e)));
                    }
                    Ok(None)
                    | Err(QueryError::Engine(EngineError::Source(_) | EngineError::OutOfMemory)) => {
                        route = "jq-vm-fallback"
                    }
                    Err(e) => {
                        let _ = out.flush_final();
                        return Err(map_jq_query_err(&name, e));
                    }
                }
            }
        }
    }

    let uses_in = jq_uses_inputs(&c.program);
    let uses_facts = c
        .program
        .code
        .iter()
        .any(|ins| matches!(ins.op, Op::FactStep | Op::WithFacts));
    if !uses_in
        && !uses_facts
        && let Some(ex_res) = try_run_ndjson_jq_parallel(
            o,
            project_cfg,
            &eng,
            &clock,
            &c,
            &vars,
            &sp,
            out_f,
            &wopts,
            &ex,
            &mut out,
            t0,
        )?
    {
        return Ok(ex_res);
    }
    let mut r = JqRunner::new(o, eng, c, vars, sp, out_f, wopts)?;
    if o.null_input && !uses_in {
        if let (Some(ex), _) =
            r.run_one_owned(|_| (ValueHandle::NULL, Vec::new()), None, &mut out)?
        {
            return Ok(ex);
        }
    } else if uses_in {
        if let Some(ex) = r.run_with_lazy_inputs(o, &ex, project_cfg, &mut out)? {
            return Ok(ex);
        }
    } else if let Some(ex) = drive_inputs(o, &ex, None, false, project_cfg, |it, ctx| match it {
        Item::Json(s, t) => r.run_one_tape(s, t, Some(ctx), &mut out),
        Item::Table(tbl) => {
            if hybrid_elig == Ok(true)
                || (r.c.hybrid.is_none()
                    && fast_json
                    && o.with_tables.is_empty()
                    && !jq_uses_hooks(&r.c.program, &r.vars))
            {
                let est = tbl.row_count_hint().unwrap_or(0) as u64;
                let te = make_engine(o).with_primary(Arc::clone(&tbl));
                let oc = te
                    .query_jq_table_into_json(
                        &r.c,
                        r.cfg,
                        ex.select(None),
                        cancel::token(),
                        &r.clock,
                        &mut out,
                    )
                    .map_err(|e| map_jq_query_err(ctx.0, e))?;
                if oc.used_hybrid_prefix {
                    route = "hybrid-columnar-prefix";
                }
                r.doc_idx += est.max(oc.emitted) as i64;
                r.emitted += oc.emitted;
                if oc.last_truthy.is_some() {
                    r.last_truthy = oc.last_truthy;
                }
                return map_jq_out(&oc, &mut out);
            }
            let mut rows = Vec::new();
            scan_table_to_scalar_rows(tbl.as_ref(), ex.select(None), ctx.0, &mut rows)?;
            for (ri, row) in rows.iter().enumerate() {
                if let Some(ex) =
                    r.run_one_scalar(row, Some(DocCtx(ctx.0, ctx.1, ri as i64 + 1)), &mut out)?
                {
                    return Ok(Some(ex));
                }
            }
            Ok(None)
        }
        Item::Doc(raw, f) => {
            let mut idx = 0i64;
            let eff = resolve_opt_for_file(o, project_cfg, (ctx.0 != "<stdin>").then_some(ctx.0));
            let ro = read_opts_from_cli(&eff)?;
            let bypass_cst = f == F::Dotenv && eff.expand_env;
            let enforce_facts = matches!(
                eff.facts_policy,
                super::args::CliFactsPolicy::Strict | super::args::CliFactsPolicy::Warn
            ) && !f.caps().native_facts.is_empty();
            let check_query_facts = |tape: &stury::model::TreeTape<'_>,
                                     facts: Option<&stury::model::facts::TreeFacts>|
             -> Result<(), E> {
                if uses_facts || !enforce_facts {
                    return Ok(());
                }
                let dropped = stury::model::write::present_facts(tape, facts);
                if dropped.is_empty() {
                    return Ok(());
                }
                if eff.facts_policy == super::args::CliFactsPolicy::Strict {
                    return Err(E::rt_at(
                        ctx.0,
                        format!("--facts-policy strict: query dropped semantic facts: {dropped}"),
                    )
                    .with_hint("pass --facts-policy drop to allow dropping unsupported facts"));
                }
                let _ = writeln!(
                    io::stderr().lock(),
                    "stury: warning: {}: query dropped semantic facts: {dropped}",
                    ctx.0
                );
                Ok(())
            };
            if (uses_facts || enforce_facts) && !bypass_cst && f.caps().flags.contains(C::HAS_CST) {
                if eff.max_depth.is_some() || eff.max_nodes.is_some() {
                    for_each_doc(raw, f, ctx.0, &ro, |_| Ok(None))?;
                }
                let session =
                    EditSession::parse_encoded(raw, None, f).map_err(|e| E::rt_at(ctx.0, e))?;
                let src = session.tree().source().as_bytes();
                if f == F::Yaml {
                    let tree = session.tree();
                    let docs = stury::formats::yaml::cst::document_nodes(tree);
                    let mut limits = stury::formats::yaml::cst::YamlProjectionLimits::default();
                    if let Some(md) = eff.max_depth {
                        limits.max_depth = md;
                    }
                    let schema = eff
                        .yaml_schema
                        .unwrap_or(stury::formats::yaml::YamlSchema::Core);
                    let dup_policy = to_yaml_dup_policy(eff.dups);
                    for doc_idx in 0..docs.len() {
                        idx += 1;
                        let mut yopts = stury::formats::yaml::YamlReadOptions::for_source_len(
                            tree.source().len(),
                        );
                        (yopts.dup_policy, yopts.limits, yopts.schema) =
                            (dup_policy, limits, schema);
                        let (tape, facts, _) =
                            stury::formats::yaml::cst::project_yaml_document_tape(
                                tree, doc_idx, yopts,
                            )
                            .map_err(|e| E::rt_at(ctx.0, e))?;
                        check_tape_node_cap(ctx.0, eff.max_nodes, &tape)?;
                        check_query_facts(&tape, facts.as_ref())?;
                        if let Some(ex) = r.run_one_tape_with_facts(
                            src,
                            &tape,
                            facts.as_ref(),
                            Some(DocCtx(ctx.0, ctx.1, idx)),
                            &mut out,
                        )? {
                            return Ok(Some(ex));
                        }
                    }
                    return Ok(None);
                }
                let (tape, facts, _) = session.project_tape().map_err(|e| E::rt_at(ctx.0, e))?;
                check_tape_node_cap(ctx.0, eff.max_nodes, &tape)?;
                check_tape_dups(&tape, eff.dups, ctx.0)?;
                check_query_facts(&tape, facts.as_ref())?;
                if !uses_facts
                    && matches!(
                        tape.nodes().first().and_then(|n| n.kind()),
                        Some(stury::model::NodeKind::Document | stury::model::NodeKind::Element)
                    )
                {
                    return r.run_one_markup_tape(&tape, Some(DocCtx(ctx.0, ctx.1, 1)), &mut out);
                }
                return r.run_one_tape_with_facts(
                    src,
                    &tape,
                    facts.as_ref(),
                    Some(DocCtx(ctx.0, ctx.1, 1)),
                    &mut out,
                );
            }
            for_each_doc(raw, f, ctx.0, &ro, |t| {
                idx += 1;
                check_query_facts(t, None)?;
                if !uses_facts
                    && matches!(
                        t.nodes().first().and_then(|n| n.kind()),
                        Some(stury::model::NodeKind::Document | stury::model::NodeKind::Element)
                    )
                {
                    return r.run_one_markup_tape(t, Some(DocCtx(ctx.0, ctx.1, idx)), &mut out);
                }
                r.run_one_tape(t.src(), t, Some(DocCtx(ctx.0, ctx.1, idx)), &mut out)
            })
        }
        Item::Scalar(sc) => r.run_one_scalar(&sc, Some(ctx), &mut out),
        Item::Raw(s) => r
            .run_one_owned(
                |st| (st.alloc_owned_str(s.as_bytes()), Vec::new()),
                Some(ctx),
                &mut out,
            )
            .map(|(e, _)| e),
    })? {
        return Ok(ex);
    }
    if let Err(e) = r.fmt.finish(&mut out) {
        return map_write_err(e);
    }
    emit_analyze(
        o,
        "jq",
        &format!("route={route} inputs={} outputs={}", r.doc_idx, r.emitted),
        t0,
    );
    finish_out(&mut out, o.exit_status, r.emitted, r.last_truthy)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_select_test_parser_and_flags() {
        assert_eq!(
            parse_raw_select_test(r#"select(test("foo"))"#),
            Some(("foo".into(), String::new()))
        );
        assert_eq!(
            parse_raw_select_test(r#". | select(test("foo"; "i"))"#),
            Some(("foo".into(), "i".into()))
        );
        assert_eq!(
            parse_raw_select_test(r#"select(test("a;b"; null))"#),
            Some(("a;b".into(), String::new()))
        );
        // Must decline unsupported flags, invalid regex, interpolation, and non-matching filters.
        assert!(try_compile_raw_select_test(r#"select(test("foo"; "n"))"#).is_none());
        assert!(try_compile_raw_select_test(r#"select(test("foo"; "z"))"#).is_none());
        assert!(try_compile_raw_select_test(r#"select(test("[unclosed"))"#).is_none());
        assert!(try_compile_raw_select_test(r#"select(test("\(.x)"))"#).is_none());
        assert!(try_compile_raw_select_test(r#"select(test("foo")) | length"#).is_none());
    }

    #[test]
    fn scan_raw_chunk_lines_crlf_empty_and_utf8_parity() {
        let re_end = try_compile_raw_select_test(r#"select(test("foo$"))"#).unwrap();
        let mut sc = re_end.new_scratch();
        let mut out = Vec::new();
        scan_raw_chunk_lines::<core::convert::Infallible>(
            &re_end,
            b"foo\r\nbar\r\nfoo\n",
            &mut sc,
            |l| {
                out.push(l.to_vec());
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(out, vec![b"foo".to_vec(), b"foo".to_vec()]);

        let re_empty = try_compile_raw_select_test(r#"select(test("^$"))"#).unwrap();
        out.clear();
        scan_raw_chunk_lines::<core::convert::Infallible>(&re_empty, b"\n\r\na\n", &mut sc, |l| {
            out.push(l.to_vec());
            Ok(())
        })
        .unwrap();
        assert_eq!(out, vec![b"".to_vec(), b"".to_vec()]);

        let re_rep = try_compile_raw_select_test(r#"select(test("\uFFFD"))"#).unwrap();
        out.clear();
        scan_raw_chunk_lines::<core::convert::Infallible>(
            &re_rep,
            b"ok\nbad\xFFline\n",
            &mut sc,
            |l| {
                out.push(l.to_vec());
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(out, vec!["bad\u{FFFD}line".as_bytes().to_vec()]);
    }

    #[test]
    fn raw_regex_fast_declines_raw_output0() {
        let o = CliOptions {
            raw_input: true,
            raw_output: true,
            raw_output0: true,
            ..Default::default()
        };
        let (out_f, wopts) = build_write_options(&o);
        assert!(wopts.nul_terminated);
        assert!(
            raw_regex_fast_candidate(&o, r#"select(test("foo"))"#, out_f, &wopts).is_none(),
            "--raw-output0 must decline regex fast path so NUL bytes are rejected with exit 5"
        );
    }

    #[test]
    fn parallel_raw_regex_join_output_counts_empty_matches_for_exit_status() {
        let dir = crate::cli::test_util::TempDir::new("jq_regex");
        let path = dir.join("empty_lines.txt");
        let mut data = Vec::with_capacity(CompiledRegex::READ_AT_CHUNK_BYTES * 3);
        while data.len() < CompiledRegex::READ_AT_CHUNK_BYTES * 3 {
            data.extend_from_slice(b"nonempty\n\n");
        }
        std::fs::write(&path, &data).unwrap();

        let o = CliOptions {
            raw_input: true,
            raw_output: true,
            join_output: true,
            exit_status: true,
            threads: Some(4),
            files: vec![path.to_string_lossy().into_owned()],
            ..Default::default()
        };
        let (out_f, wopts) = build_write_options(&o);
        let re = raw_regex_fast_candidate(&o, r#"select(test("^$"))"#, out_f, &wopts).unwrap();
        let mut out = OutWriter::for_options(&o).unwrap();
        let res = run_jq_raw_regex_fast(&o, &re, &wopts, &mut out, Instant::now()).unwrap();
        assert_eq!(
            res,
            RunExit::Code(EXIT_OK),
            "-Rj -e select(test(\"^$\")) must count empty-line matches and exit 0"
        );
    }

    #[test]
    fn reusable_vm_store_invalidates_after_oversized_chunk_and_reuses_normal() {
        let c = stury::lang::jq::compile_jq(".a + \"_suffix\"", &Default::default()).unwrap();
        let mut sess = JqSession::from_owned(Arc::new(c.program));
        let mut rstore = ReusableVmStore::new();
        let src = br#"{"a":"hello_world_long_string"}"#;
        let tape = fjson::build(src, stury::formats::json::ParseOptions::default()).unwrap();
        // Normal doc reuses watermark across rows.
        let (mut st, h) = rstore.bind_tape(&mut sess, src, &tape);
        let _ = st.alloc_owned_str(b"row_scratch_payload_1234567890");
        assert!(h.as_tree_node().is_some());
        rstore.unbind_tape(&mut sess, st, src.len());
        assert!(rstore.wm.is_some());

        // Oversized (> 1 GiB) chunk invalidates watermark and installs fresh store so
        // active_scratch_id can never go OOB on the next row.
        let (mut st2, _) = rstore.bind_tape(&mut sess, src, &tape);
        let _ = st2.alloc_owned_str(b"row_scratch_payload_1234567890");
        rstore.unbind_tape(&mut sess, st2, MAX_VM_CHUNK_BYTES + 1);
        assert!(rstore.wm.is_none());

        // Next row prepares cleanly and allocates/flushes scratch without panicking.
        let mut st3 = rstore.take_prepared(&mut sess);
        let s = st3.alloc_owned_str(b"next_row_after_oversized_doc");
        st3.flush_active_scratch(None).unwrap();
        assert_eq!(st3.str_bytes(&s), b"next_row_after_oversized_doc");
        rstore.put(st3);
    }

    #[test]
    fn lazy_reduce_and_foreach_inputs_stream_bounded_memory_parity() {
        let dir = crate::cli::test_util::TempDir::new("jq_lazy_inputs");

        let pad = "p".repeat(256);
        let rows: usize = 16_000; // ~4.5 MiB NDJSON, 8x larger than the 512 KiB --max-memory cap
        let mut expected_sum = 0i64;
        let mut ndjson = String::with_capacity(rows * 290);
        for i in 0..rows {
            let n = (i % 97) as i64;
            expected_sum += n;
            use std::fmt::Write as _;
            let _ = writeln!(ndjson, "{{\"id\":{i},\"n\":{n},\"pad\":\"{pad}\"}}");
        }
        assert!(ndjson.len() > 4 * 1024 * 1024);
        let nd_path = dir.join("stream.ndjson");
        std::fs::write(&nd_path, &ndjson).unwrap();

        // 1. `stury -n --jq 'reduce inputs as $x (0; . + $x.n)'` on 4.5 MiB NDJSON with 512 KiB cap.
        let out_reduce = dir.join("reduce.out");
        let o_reduce = CliOptions {
            null_input: true,
            compact: true,
            max_memory: Some(512 * 1024),
            filter: Some("reduce inputs as $x (0; . + $x.n)".into()),
            files: vec![nd_path.to_string_lossy().into_owned()],
            output_file: Some(out_reduce.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(
            run_jq(&o_reduce, None).unwrap(),
            RunExit::Code(EXIT_OK),
            "lazy reduce inputs must succeed under 512 KiB --max-memory on 4.5 MiB NDJSON"
        );
        assert_eq!(
            std::fs::read_to_string(&out_reduce).unwrap(),
            format!("{expected_sum}\n")
        );

        // 2. `stury -n --jq 'foreach inputs as $x (0; . + $x.n; .)'` on the same 4.5 MiB NDJSON.
        let out_foreach = dir.join("foreach.out");
        let o_foreach = CliOptions {
            null_input: true,
            compact: true,
            max_memory: Some(512 * 1024),
            filter: Some("foreach inputs as $x (0; . + $x.n; .)".into()),
            files: vec![nd_path.to_string_lossy().into_owned()],
            output_file: Some(out_foreach.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(
            run_jq(&o_foreach, None).unwrap(),
            RunExit::Code(EXIT_OK),
            "lazy foreach inputs must succeed under 512 KiB --max-memory on 4.5 MiB NDJSON"
        );
        let fe_text = std::fs::read_to_string(&out_foreach).unwrap();
        let fe_lines: Vec<&str> = fe_text.lines().collect();
        assert_eq!(fe_lines.len(), rows);
        assert_eq!(
            fe_lines.last().copied(),
            Some(expected_sum.to_string().as_str())
        );

        // 3. Multi-document `.json` stream (including primitives & chunk-boundary crossings) under
        //    512 KiB --max-memory cap.
        let json_path = dir.join("stream.json");
        std::fs::write(&json_path, &ndjson).unwrap();
        let out_json = dir.join("reduce_json.out");
        let o_json = CliOptions {
            null_input: true,
            compact: true,
            max_memory: Some(512 * 1024),
            filter: Some("reduce inputs as $x (0; . + $x.n)".into()),
            files: vec![json_path.to_string_lossy().into_owned()],
            output_file: Some(out_json.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(
            run_jq(&o_json, None).unwrap(),
            RunExit::Code(EXIT_OK),
            "lazy reduce inputs must succeed under 512 KiB --max-memory on 4.5 MiB multi-doc JSON"
        );
        assert_eq!(
            std::fs::read_to_string(&out_json).unwrap(),
            format!("{expected_sum}\n")
        );

        // 4. Chunk-boundary primitive numbers (`F::Json` > 64 KiB of bare integers).
        let mut num_stream = String::with_capacity(140_000);
        let mut num_sum = 0i64;
        for i in 1..=20_000i64 {
            use std::fmt::Write as _;
            let _ = writeln!(num_stream, "{i}");
            num_sum += i;
        }
        let num_path = dir.join("nums.json");
        std::fs::write(&num_path, &num_stream).unwrap();
        let out_nums = dir.join("nums.out");
        let o_nums = CliOptions {
            null_input: true,
            compact: true,
            max_memory: Some(128 * 1024),
            filter: Some("reduce inputs as $x (0; . + $x)".into()),
            files: vec![num_path.to_string_lossy().into_owned()],
            output_file: Some(out_nums.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_jq(&o_nums, None).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(
            std::fs::read_to_string(&out_nums).unwrap(),
            format!("{num_sum}\n")
        );
    }

    #[test]
    fn json_stream_fromstream_inputs_streams_and_preserves_error_exit_code() {
        let dir = crate::cli::test_util::TempDir::new("jq_stream_inputs");

        let multi = dir.join("multi.json");
        std::fs::write(&multi, "{\"a\":1,\"b\":[2,3]}\n{\"c\":\"hi\"}\n").unwrap();

        // Non-fused `fromstream(inputs) | select(...)` streams via `JsonEventInputStream`.
        let out_ok = dir.join("ok.out");
        let o_ok = CliOptions {
            stream: true,
            null_input: true,
            compact: true,
            filter: Some("fromstream(inputs) | select(. != null)".into()),
            files: vec![multi.to_string_lossy().into_owned()],
            output_file: Some(out_ok.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_json_stream(&o_ok).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(
            std::fs::read_to_string(&out_ok).unwrap(),
            "{\"a\":1,\"b\":[2,3]}\n{\"c\":\"hi\"}\n"
        );

        // `--stream-errors` on malformed-only input emits error event and exits 5.
        let bad = dir.join("bad.json");
        std::fs::write(&bad, "[bad]").unwrap();
        let out_bad = dir.join("bad.out");
        let o_bad = CliOptions {
            stream: true,
            stream_errors: true,
            null_input: true,
            compact: true,
            filter: Some("inputs".into()),
            files: vec![bad.to_string_lossy().into_owned()],
            output_file: Some(out_bad.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(
            run_json_stream(&o_bad).unwrap(),
            RunExit::Code(EXIT_RUNTIME)
        );
        let bad_txt = std::fs::read_to_string(&out_bad).unwrap();
        assert!(
            bad_txt.contains("[0]"),
            "expected error path [0], got {bad_txt:?}"
        );

        // Multi-file stream: empty file before non-empty files + `input_filename`/`input_line_number`
        // transitions + early termination via `limit(2; inputs)`.
        let empty = dir.join("empty.json");
        let f1 = dir.join("f1.json");
        let f2 = dir.join("f2.json");
        std::fs::write(&empty, "   \n").unwrap();
        std::fs::write(&f1, "{\"k\":1}\n").unwrap();
        std::fs::write(&f2, "\n{\"k\":2}\n").unwrap();
        let out_loc = dir.join("loc.out");
        let o_loc = CliOptions {
            stream: true,
            null_input: true,
            compact: true,
            filter: Some("[inputs | [input_filename, input_line_number, .]]".into()),
            files: vec![
                empty.to_string_lossy().into_owned(),
                f1.to_string_lossy().into_owned(),
                f2.to_string_lossy().into_owned(),
            ],
            output_file: Some(out_loc.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_json_stream(&o_loc).unwrap(), RunExit::Code(EXIT_OK));
        let loc_txt = std::fs::read_to_string(&out_loc).unwrap();
        assert!(loc_txt.contains("f1.json"), "missing f1.json in {loc_txt}");
        assert!(loc_txt.contains("f2.json"), "missing f2.json in {loc_txt}");
        assert!(
            !loc_txt.contains("empty.json"),
            "unexpected empty.json in {loc_txt}"
        );

        let out_lim = dir.join("lim.out");
        let o_lim = CliOptions {
            stream: true,
            null_input: true,
            compact: true,
            filter: Some("limit(2; inputs)".into()),
            files: vec![multi.to_string_lossy().into_owned()],
            output_file: Some(out_lim.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_json_stream(&o_lim).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(
            std::fs::read_to_string(&out_lim).unwrap().lines().count(),
            2
        );

        // `try inputs catch ...` followed by a different runtime error must not report stale fatal_err.
        let out_catch = dir.join("catch.out");
        let o_catch = CliOptions {
            stream: true,
            null_input: true,
            compact: true,
            filter: Some("(try inputs catch empty), error(\"distinct\")".into()),
            files: vec![bad.to_string_lossy().into_owned()],
            output_file: Some(out_catch.to_string_lossy().into_owned()),
            ..Default::default()
        };
        let catch_err = run_json_stream(&o_catch).unwrap_err();
        assert!(
            catch_err.message.contains("distinct"),
            "stale stream fatal_err overwrote distinct error: {:?}",
            catch_err.message
        );
    }
}
