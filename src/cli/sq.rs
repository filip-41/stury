//! Stury Query (`sq`) execution, declarative `check --sq`, and lossless CST `edit --sq`.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

use stury::engine::EngineError;
use stury::engine::vm::{JqSession, SqHostHook, ValueHandle, VmStore};
use stury::host::{IoError, MonotonicClock};
use stury::lang::sq::{CompiledSq, SqProgramMode, SqWrapMode};
use stury::model::TreeTape;
use stury::model::columnar::ScalarValue;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::ops::query::{QueryEngine, QueryError, QueryPlan, SqRunOptions, SqSeverity};

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{
    CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, format_snippet, should_color_stderr,
};
use super::edit::run_cst_edit_loop;
use super::input::{
    Item, OptExit, PrimaryTable, Res, attach_dbsty_files, attach_sqlite_tables, collect_inputs,
    drive_inputs, emit_analyze, emit_scalar_report, existing_file_filter_hint, finish_out,
    for_each_doc, for_each_json, for_each_line, for_each_rs_stream, input_files, into_br,
    map_write_err, prepare_engine, probe_primary, read_opts_from_cli, resolve_filter,
    scan_table_to_scalar_rows, ss, su,
};
use super::io::{
    FsModuleLoader as SqLoader, LazyExecutor, open_input_cli, read_text_file, resolve_library_paths,
};
use super::jq::{CliLazyInputStream, DEFAULT_CLI_VM_MAX_MEM_BYTES, ReusableVmStore};
use super::out::{OutWriter, compact_json_scalar};
use super::render::SqValueSink;
use super::report_ci::{CiFinding, CiLevel};
use super::sql::exec_plan;
use super::xinclude::maybe_expand_xinclude;

fn cross_dialect_hint(o: &CliOptions, src: &str) -> Option<String> {
    if let Some(h) = existing_file_filter_hint(o, src) {
        return Some(h);
    }
    if o.explicit_lang {
        return None;
    }
    let t = src.trim_start();
    let b1_alpha = t.as_bytes().get(1).is_some_and(u8::is_ascii_alphabetic);
    let up = t.to_ascii_uppercase();
    let msg = if up.starts_with("SELECT ") || up.starts_with("WITH ") {
        "query looks like SQL; pass --sql"
    } else if t.starts_with("$.") || t.starts_with("$[") {
        "query looks like JSONPath; pass --jsonpath"
    } else if t.starts_with("//") || (t.starts_with('/') && b1_alpha) {
        "query looks like XPath; pass --xpath"
    } else if t == "."
        || t.starts_with(".[]")
        || t.starts_with(".[")
        || (t.starts_with('.') && b1_alpha)
        || t.contains("| select(")
        || t.starts_with("map(")
    {
        "expression looks like jq; pass --jq"
    } else {
        return None;
    };
    Some(msg.to_owned())
}

fn map_sq_err(o: &CliOptions, err: QueryError, src: &str) -> Res {
    match err {
        QueryError::Sq(se) => {
            let off = se.offset;
            let mut cli_err = E::compile(format!("stury: sq error: {se}"), Some(src), Some(off));
            if let Some(h) = cross_dialect_hint(o, src) {
                cli_err = cli_err.with_hint(h);
            }
            Err(cli_err)
        }
        QueryError::MissingParam(name) => Err(E::runtime(format!(
            "stury: missing query parameter binding: '${name}'"
        ))
        .with_hint(format!(
            "bind '${name}' with --arg {name} VALUE or --argjson {name} JSON"
        ))),
        QueryError::Engine(EngineError::Io(IoError::BrokenPipe)) => Ok(RunExit::BrokenPipe),
        ref e if cancel::is_query_cancelled(e) => Err(cancel::cancelled_error()),
        other => {
            let mut cli_err = E::rt(other);
            if cli_err.message.contains("memory limit exceeded") {
                cli_err = cli_err.with_hint("pass --max-memory <bytes> to raise the VM memory cap");
            }
            Err(cli_err)
        }
    }
}

struct SqPrep {
    exec: LazyExecutor,
    eng: QueryEngine,
    pt: Option<PrimaryTable>,
    has_db_tables: bool,
    paths: Vec<String>,
    clock: MonotonicClock,
    c: CompiledSq,
}

fn sq_ro<'a>(
    o: &CliOptions,
    file: &'a str,
    refs: &'a [&'a str],
    ld: &'a SqLoader,
    ck: &'a MonotonicClock,
) -> SqRunOptions<'a> {
    let mut ro = SqRunOptions::default();
    ro.compile.file_name = file;
    ro.compile.search_paths = refs;
    ro.compile.loader = Some(ld);
    ro.compile.shadowing_policy = o.sq_shadowing;
    if let Some(d) = o.max_depth {
        ro.compile.max_depth = d;
    }
    if let Some(s) = o.max_steps {
        ro.max_steps = s;
    }
    ro.max_mem_bytes = o.max_memory.unwrap_or(DEFAULT_CLI_VM_MAX_MEM_BYTES);
    ro.clock = Some(ck);
    ro.cancel = Some(cancel::token());
    ro
}

impl SqPrep {
    fn compile(
        o: &CliOptions,
        cfg: Option<&ProjectConfig>,
        src: &str,
        lbl: &str,
        wrap: SqWrapMode,
        probe: bool,
    ) -> Result<Result<Self, RunExit>, E> {
        let (exec, eng0) = (LazyExecutor::new(o.threads), prepare_engine(o)?);
        let (mut eng, has_db_tables, pt) = if !probe {
            (eng0, false, None)
        } else {
            let db = attach_dbsty_files(o, eng0)?;
            let eng = attach_sqlite_tables(o, db.eng)?;
            let pt = match (db.attached_any, db.remaining_files.is_empty()) {
                (true, true) => db.single_primary.map(|table| PrimaryTable {
                    table,
                    len: None,
                    fmt: F::Sty,
                    from_stdin: false,
                }),
                (true, false) => {
                    let mut o_rem = o.clone();
                    o_rem.files = db.remaining_files;
                    probe_primary(&o_rem, true, cfg)?
                }
                (false, _) => probe_primary(o, true, cfg)?,
            };
            (eng, db.attached_any, pt)
        };
        if let Some(ref p) = pt {
            eng = eng.with_primary(Arc::clone(&p.table));
        }
        let mut paths: Vec<String> = o
            .filter_file
            .as_deref()
            .filter(|&f| f != "-")
            .and_then(|f| Path::new(f).parent())
            .filter(|p| !p.as_os_str().is_empty())
            .map(|p| p.to_string_lossy().into_owned())
            .into_iter()
            .chain(resolve_library_paths(&o.lib_paths))
            .collect();
        let (clock, ld) = (MonotonicClock::new(), SqLoader);
        let refs: Vec<&str> = paths.iter().map(String::as_str).collect();
        let mut ro = sq_ro(o, lbl, &refs, &ld, &clock);
        ro.compile.wrap_mode = wrap;
        let c = match eng.compile_sq_with_options(src, &ro.compile) {
            Ok(c) => c,
            Err(e) => return map_sq_err(o, e, src).map(Err),
        };
        if !c.warnings.is_empty() {
            let mut se = io::stderr().lock();
            for w in &c.warnings {
                let _ = writeln!(
                    se,
                    "stury: warning: {lbl}:{}:{}: {}",
                    w.line, w.col, w.message
                );
            }
        }
        paths.shrink_to_fit();
        Ok(Ok(Self {
            exec,
            eng,
            pt,
            has_db_tables,
            paths,
            clock,
            c,
        }))
    }
}

fn explain_sq(o: &CliOptions, lbl: &str, c: &CompiledSq, plan: Option<&QueryPlan>) -> bool {
    if !(o.explain || o.explain_analyze) {
        return false;
    }
    let mut se = io::stderr().lock();
    let (m, ex) = if plan.is_some() {
        ("relational-plan", String::new())
    } else {
        let (i, g) = c
            .bytecode
            .as_ref()
            .map_or((0, 0), |b| (b.code.len(), b.globals.len()));
        let why = c.plan.as_ref().map_or(
            c.plan_decline_reason.unwrap_or("non-columnar-op"),
            |_| "no-primary-table",
        );
        (
            "jq-vm",
            format!(" reason={why} instructions={i} globals={g}"),
        )
    };
    let _ = writeln!(
        se,
        "== sq Route ==\nmode={m}{ex} program_mode={lbl} uses_facts={} warnings={}",
        c.uses_facts,
        c.warnings.len()
    );
    if let Some(qp) = plan {
        if o.explain && !o.explain_analyze {
            let _ = writeln!(se, "{}", qp.format_explain());
            return true;
        }
        return false;
    }
    if !c.imports.is_empty() {
        let _ = writeln!(se, "imports=[{}]", c.imports.join(", "));
    }
    o.explain && !o.explain_analyze
}

struct SqSessionRunner {
    sess: JqSession<'static>,
    vm_store: ReusableVmStore,
    host: Box<dyn SqHostHook>,
}

fn eval_buffered_sq_inputs(
    eng: &QueryEngine,
    compiled: &CompiledSq,
    runner: &mut Option<SqSessionRunner>,
    all: Vec<ScalarValue>,
    uses_load_input: bool,
    ro: &SqRunOptions<'_>,
) -> Result<Vec<ScalarValue>, QueryError> {
    if let Some(rn) = runner.as_mut() {
        return rn.eval_owned(
            eng,
            |st| {
                let ex: Vec<ValueHandle> = all.iter().map(|sv| st.from_scalar(sv)).collect();
                let h = if uses_load_input {
                    st.alloc_array(ex.clone())
                } else {
                    ValueHandle::NULL
                };
                (h, ex)
            },
            ro,
        );
    }
    let mut r2 = ro.clone();
    let root = if uses_load_input {
        r2.extra_inputs = all.clone();
        ScalarValue::List(all)
    } else {
        r2.extra_inputs = all;
        ScalarValue::Null
    };
    eng.eval_compiled_sq_value(compiled, root, &r2)
        .map(|x| x.values)
}

impl SqSessionRunner {
    fn try_new(c: &CompiledSq, ro: &SqRunOptions<'_>) -> Option<Self> {
        QueryEngine::can_use_fast_sq_session(c).then(|| Self {
            sess: JqSession::from_owned(Arc::new(c.bytecode.as_ref().unwrap().clone())),
            vm_store: ReusableVmStore::new(),
            host: QueryEngine::new_sq_eval_host(ro.max_steps),
        })
    }

    fn eval_owned(
        &mut self,
        eng: &QueryEngine,
        build: impl FnOnce(&mut VmStore<'static>) -> (ValueHandle, Vec<ValueHandle>),
        ro: &SqRunOptions<'_>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        let mut st = self.vm_store.take_prepared(&mut self.sess);
        let (h, extra) = build(&mut st);
        let res = eng.eval_sq_in_session(&mut self.sess, h, extra, &mut st, &mut *self.host, ro);
        self.vm_store.put(st);
        res
    }

    fn eval_stream_inputs(
        &mut self,
        eng: &QueryEngine,
        stream: &mut CliLazyInputStream<'_>,
        ro: &SqRunOptions<'_>,
        on_val: impl FnMut(ScalarValue) -> Result<(), QueryError>,
    ) -> Result<u64, QueryError> {
        let mut st = self.vm_store.take_prepared(&mut self.sess);
        let res = eng.eval_sq_stream_with_inputs(
            &mut self.sess,
            ValueHandle::NULL,
            stream,
            &mut st,
            &mut *self.host,
            ro,
            on_val,
        );
        let consumed = self.sess.inputs_consumed() as u64;
        self.vm_store.put(st);
        res.map(|()| consumed)
    }

    fn eval_tape(
        &mut self,
        eng: &QueryEngine,
        src: &[u8],
        tape: &TreeTape<'_>,
        ro: &SqRunOptions<'_>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        let (mut st, h) = self.vm_store.bind_tape(&mut self.sess, src, tape);
        let res =
            eng.eval_sq_in_session(&mut self.sess, h, Vec::new(), &mut st, &mut *self.host, ro);
        self.vm_store.unbind_tape(&mut self.sess, st, src.len());
        res
    }
}

pub(crate) fn run_sq(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let (flt, lbl) = resolve_filter(o)?;
    let prep = match SqPrep::compile(o, cfg, &flt, &lbl, SqWrapMode::Query, true)? {
        Ok(p) => p,
        Err(ex) => return Ok(ex),
    };
    match prep.c.mode {
        SqProgramMode::Check => return run_sq_check_body(o, cfg, &flt, &prep),
        SqProgramMode::Update => return run_sq_edit_body(o, cfg, &flt, &prep),
        SqProgramMode::Query => {}
    }
    let t0 = Instant::now();
    if let Some(plan) = prep.c.plan.clone()
        && (prep.pt.is_some() || prep.has_db_tables)
    {
        let plen = prep.pt.as_ref().and_then(|pt| pt.len);
        let qp = prep.eng.build_sq_query_plan(plan).map_err(E::rt)?;
        if explain_sq(o, "Query", &prep.c, Some(&qp)) {
            return Ok(RunExit::Code(EXIT_OK));
        }
        return exec_plan(
            o,
            &prep.eng,
            &qp,
            prep.exec.select(plen),
            &prep.clock,
            prep.c.is_scalar_yield(),
            Some(t0),
        );
    }
    if explain_sq(o, "Query", &prep.c, None) {
        return Ok(RunExit::Code(EXIT_OK));
    }
    if prep.has_db_tables && (o.raw_input || prep.pt.is_none() || o.files.len() > 1) {
        let why = prep
            .c
            .plan_decline_reason
            .unwrap_or("query requires document VM execution");
        return Err(E::usage(format!(
            "stury: sq query against .dbsty/ database could not use relational planning ({why})"
        ))
        .with_hint(
            "use --sql 'SELECT ... FROM <table>' to query tables in a .dbsty/ directory, or 'stury db export <DB_DIR> <TABLE>' to export a table",
        ));
    }

    let mut out = OutWriter::for_options(o)?;
    let mut sink = SqValueSink::for_cli(o).map_err(E::use_err)?;
    let (mut docs, mut em, mut tr) = (0u64, 0u64, None);
    let sr: Vec<&str> = prep.paths.iter().map(String::as_str).collect();
    let ro = sq_ro(o, &lbl, &sr, &SqLoader, &prep.clock);
    let mut sq_runner = SqSessionRunner::try_new(&prep.c, &ro);
    let mut emit_v = |res: Result<Vec<ScalarValue>, QueryError>| -> OptExit {
        let vs = match res {
            Ok(v) => v,
            Err(e) => return map_sq_err(o, e, &flt).map(Some),
        };
        sink.emit_values(&vs, &mut out, &mut em, &mut tr)
            .map(|()| None)
            .or_else(|e| map_write_err(e).map(Some))
    };
    let eval_sc = |runner: &mut Option<SqSessionRunner>,
                   v: ScalarValue,
                   extra: &[ScalarValue],
                   r: &SqRunOptions<'_>| {
        if let Some(runner) = runner.as_mut() {
            return runner.eval_owned(
                &prep.eng,
                |st| {
                    let h = st.from_scalar(&v);
                    let ex = extra.iter().map(|sv| st.from_scalar(sv)).collect();
                    (h, ex)
                },
                r,
            );
        }
        let mut r2 = r.clone();
        if !extra.is_empty() {
            r2.extra_inputs = extra.to_vec();
        }
        prep.eng
            .eval_compiled_sq_value(&prep.c, v, &r2)
            .map(|x| x.values)
    };
    let bc = prep.c.bytecode.as_ref();
    let inputs_uses = bc.map_or(0usize, |p| {
        p.code
            .iter()
            .filter(|i| p.builtin_name(**i) == Some("__sq_inputs"))
            .count()
    });
    let uses_in = inputs_uses > 0;
    let uses_load_input =
        bc.is_some_and(|p| p.code.iter().any(|i| i.op == stury::ir::Op::LoadInput));
    let iters = bc.is_some_and(|p| {
        p.code.windows(2).any(|w| {
            w[0].op == stury::ir::Op::LoadInput && p.builtin_name(w[1]) == Some("__sq_iter_arr")
        })
    });
    if o.null_input && !uses_in {
        docs = 1;
        if let Some(ex) = emit_v(eval_sc(&mut sq_runner, ScalarValue::Null, &[], &ro))? {
            return Ok(ex);
        }
    } else if uses_in && !(o.raw_input && o.slurp) {
        let mut fallback_nested = true;
        if !uses_load_input {
            let mut stream = CliLazyInputStream::new(o, &prep.exec, cfg)?;
            let can_rewind = stream.enable_rewind();
            if inputs_uses == 1 || (can_rewind && sq_runner.is_some()) {
                fallback_nested = false;
                let mut stream_ro = ro.clone();
                if o.max_steps.is_none() {
                    stream_ro.max_steps = stream_ro.max_steps.max(1_000_000_000);
                }
                let mut stop_exit: Option<RunExit> = None;
                let mut io_err: Option<E> = None;
                let mut emit_stream =
                    |sv: ScalarValue| match sink.emit_values(&[sv], &mut out, &mut em, &mut tr) {
                        Ok(()) => Ok(()),
                        Err(we) => {
                            match map_write_err(we) {
                                Ok(ex) => stop_exit = Some(ex),
                                Err(ce) => io_err = Some(ce),
                            }
                            Err(QueryError::SqRuntime(String::from("sq output stop")))
                        }
                    };
                let res = if let Some(rn) = sq_runner.as_mut() {
                    rn.eval_stream_inputs(&prep.eng, &mut stream, &stream_ro, &mut emit_stream)
                } else {
                    prep.eng.eval_compiled_sq_stream_with_inputs(
                        &prep.c,
                        &mut stream,
                        &stream_ro,
                        &mut emit_stream,
                    )
                };
                stream.finish_quarantine()?;
                if let Some(ex) = stop_exit {
                    return Ok(ex);
                }
                if let Some(ce) = io_err {
                    return Err(ce);
                }
                match res {
                    Ok(n) => docs = n,
                    Err(QueryError::NestedSqInputs) if em == 0 => {
                        fallback_nested = true;
                    }
                    Err(e) => {
                        if let Some(fe) = stream.take_fatal_err() {
                            return Err(fe);
                        }
                        return map_sq_err(o, e, &flt);
                    }
                }
            }
        }
        if fallback_nested {
            let all = collect_inputs(o, &prep.exec, prep.pt.as_ref(), cfg)?;
            docs = all.len() as u64;
            let res = eval_buffered_sq_inputs(
                &prep.eng,
                &prep.c,
                &mut sq_runner,
                all,
                uses_load_input,
                &ro,
            );
            if let Some(ex) = match res {
                Ok(vs) => sink
                    .emit_values(&vs, &mut out, &mut em, &mut tr)
                    .map(|()| None)
                    .or_else(|we| map_write_err(we).map(Some))?,
                Err(e) => return map_sq_err(o, e, &flt),
            } {
                return Ok(ex);
            }
        }
    } else if let Some(ex) =
        drive_inputs(o, &prep.exec, prep.pt.as_ref(), iters, cfg, |it, ctx| {
            let mut dr = ro.clone();
            dr.compile.file_name = ctx.0;
            docs += 1;
            let res = match it {
                Item::Raw(s) => match sq_runner.as_mut() {
                    Some(rn) => rn.eval_owned(
                        &prep.eng,
                        |st| (st.alloc_owned_str(s.as_bytes()), Vec::new()),
                        &dr,
                    ),
                    None => eval_sc(&mut sq_runner, ScalarValue::Utf8(s.into()), &[], &dr),
                },
                Item::Json(s, t) => {
                    let sl = &s[..(t.root_close() as usize).max(1).min(s.len())];
                    match sq_runner.as_mut() {
                        Some(rn) => rn.eval_tape(&prep.eng, sl, t, &dr),
                        None => prep
                            .eng
                            .eval_compiled_sq_tape(&prep.c, sl, t, F::Json, &dr)
                            .map(|x| x.values),
                    }
                }
                Item::Scalar(sc) => {
                    let ex = match &sc {
                        ScalarValue::List(v) if o.slurp => v.as_slice(),
                        _ => &[],
                    };
                    eval_sc(&mut sq_runner, sc.clone(), ex, &dr)
                }
                Item::Table(t) => {
                    let mut rows = Vec::new();
                    scan_table_to_scalar_rows(
                        t.as_ref(),
                        prep.exec.select(None),
                        ctx.0,
                        &mut rows,
                    )?;
                    eval_sc(&mut sq_runner, ScalarValue::List(rows), &[], &dr)
                }
                Item::Doc(raw, f) => {
                    let eff = resolve_opt_for_file(o, cfg, (ctx.0 != "<stdin>").then_some(ctx.0));
                    let ro = read_opts_from_cli(&eff)?;
                    let bypass_cst = (f == F::Dotenv && eff.expand_env)
                        || (f == F::Toml && eff.toml_spec == Some(0))
                        || (f == F::Yaml && eff.yaml_schema.is_some());
                    if !bypass_cst && f.caps().flags.contains(C::HAS_CST) {
                        if eff.max_depth.is_some() || eff.max_nodes.is_some() {
                            for_each_doc(raw, f, ctx.0, &ro, |_| Ok(None))?;
                        }
                        return emit_v(
                            prep.eng
                                .eval_compiled_sq_doc(&prep.c, raw, f, &dr)
                                .map(|x| x.values),
                        );
                    }
                    return for_each_doc(raw, f, ctx.0, &ro, |t| {
                        emit_v(eval_sc(&mut sq_runner, t.to_scalar(0), &[], &dr))
                    });
                }
            };
            emit_v(res)
        })?
    {
        return Ok(ex);
    }
    if let Err(e) = sink.finish(&mut out) {
        return map_write_err(e);
    }
    emit_analyze(
        o,
        "sq",
        &format!("route=jq-vm inputs={docs} outputs={em}"),
        t0,
    );
    finish_out(&mut out, o.exit_status, em, tr)
}

pub(crate) fn run_check_sq(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.walked && o.files.is_empty() {
        if let Some(ci) = CiSession::start_if(CiSession::is_requested(o), o, cfg)? {
            return ci.finish(o);
        }
        return Ok(RunExit::Code(EXIT_OK));
    }
    let (s, lbl) = if let Some(ref fp) = o.filter_file {
        (read_text_file(fp, o.max_memory)?, fp.clone())
    } else if let Some(ref f) = o.filter {
        (f.clone(), "<check>".into())
    } else {
        return Err(E::usage(
            "stury: check --sq requires a check expression or -f FILE",
        ));
    };
    match SqPrep::compile(o, cfg, &s, &lbl, SqWrapMode::Check, false)? {
        Ok(p) => run_sq_check_body(o, cfg, &s, &p),
        Err(e) => Ok(e),
    }
}

pub(crate) fn run_edit_sq(
    o: &CliOptions,
    script: &str,
    lbl: &str,
    cfg: Option<&ProjectConfig>,
) -> Res {
    let eff = script
        .trim_start()
        .strip_prefix("input")
        .filter(|a| a.starts_with(char::is_whitespace))
        .map(str::trim_start)
        .filter(|r| {
            r.strip_prefix("update")
                .is_some_and(|u| u.trim_start().starts_with('{'))
        })
        .unwrap_or(script);
    match SqPrep::compile(o, cfg, eff, lbl, SqWrapMode::Edit, false)? {
        Ok(p) => run_sq_edit_body(o, cfg, eff, &p),
        Err(e) => Ok(e),
    }
}

fn run_sq_check_body(
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
    script: &str,
    prep: &SqPrep,
) -> Res {
    if explain_sq(o, "Check", &prep.c, None) {
        return Ok(RunExit::Code(EXIT_OK));
    }
    if !o.null_input && o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: check --sq requires input file(s) or piped stdin",
        ));
    }
    let mut ci = CiSession::start_if(CiSession::is_requested(o), o, cfg)?;
    let ci_mode = ci.is_some();
    let files = input_files(o);
    if let Some(ref mut sess) = ci {
        for fp in &files {
            sess.report.add_target(fp.unwrap_or("<stdin>"));
        }
    }

    let (t0, ld, refs) = (
        Instant::now(),
        SqLoader,
        prep.paths.iter().map(String::as_str).collect::<Vec<_>>(),
    );
    let json_out = !ci_mode
        && matches!(
            o.to,
            Some(
                OutputFormat::Format(F::Json | F::Ndjson)
                    | OutputFormat::Table
                    | OutputFormat::Markdown
            )
        );
    let color_err = should_color_stderr(o.color);
    let (mut errs, mut warns, mut docs) = (0usize, 0usize, 0u64);
    let mut json_findings: Vec<ScalarValue> = Vec::new();
    let mut se = io::BufWriter::with_capacity(64 * 1024, io::stderr());
    let mut chk = |b: &[u8],
                   f: F,
                   nm: &str,
                   loff: usize,
                   retry: bool|
     -> Result<Result<Option<RunExit>, ()>, E> {
        cancel::check_cancelled()?;
        let c = match prep.eng.check_compiled_sq_doc(
            &prep.c,
            b,
            f,
            &sq_ro(o, nm, &refs, &ld, &prep.clock),
        ) {
            Ok(c) => c,
            Err(QueryError::SqRuntime(ref m))
                if retry && m.starts_with("document parse error:") =>
            {
                return Ok(Err(()));
            }
            Err(e) => return map_sq_err(o, e, script).map(|x| Ok(Some(x))),
        };
        docs += 1;
        for fnd in &c.findings {
            let is_err = fnd.severity == SqSeverity::Error;
            let sv = if is_err { "error" } else { "warning" };
            let fl = fnd
                .loc
                .as_ref()
                .and_then(|l| l.file.as_deref())
                .unwrap_or(nm);
            if let Some(sess) = ci.as_mut() {
                let mut cf = CiFinding::error(
                    if is_err { "sq.check" } else { "sq.warning" },
                    fl.to_owned(),
                    fnd.message.clone(),
                );
                cf.level = if is_err {
                    CiLevel::Error
                } else {
                    CiLevel::Warning
                };
                if let Some(ref loc) = fnd.loc {
                    cf.line = loc.line.map_or(0, |l| l.saturating_add(loff));
                    cf.col = loc.column.unwrap_or(0);
                    cf.offset = Some(loc.offset);
                }
                sess.report.push(cf);
            } else if json_out {
                let mut row = vec![
                    ss("file", fl),
                    ss("severity", sv),
                    ss("message", fnd.message.clone()),
                ];
                if let Some(ref loc) = fnd.loc {
                    if let Some(l) = loc.line {
                        row.push(su("line", l.saturating_add(loff) as u64));
                    }
                    if let Some(col) = loc.column {
                        row.push(su("column", col as u64));
                    }
                    row.push(su("offset", loc.offset as u64));
                }
                json_findings.push(ScalarValue::Struct(row));
            } else {
                let sty = match (color_err, is_err) {
                    (true, true) => "\x1b[1;31merror\x1b[0m",
                    (true, false) => "\x1b[1;33mwarning\x1b[0m",
                    _ => sv,
                };
                let _ = match &fnd.loc {
                    Some(loc) => match (loc.line, loc.column) {
                        (Some(l), Some(col)) => writeln!(
                            se,
                            "{fl}:{}:{col}: {sty}: {}",
                            l.saturating_add(loff),
                            fnd.message
                        ),
                        _ => writeln!(se, "{fl}:offset {}: {sty}: {}", loc.offset, fnd.message),
                    },
                    None => writeln!(se, "{nm}: {sty}: {}", fnd.message),
                };
                if color_err
                    && let Some(ref loc) = fnd.loc
                    && let Some(snip) = format_snippet(b, loc.offset, 120)
                {
                    let _ = match snip.split_once('\n') {
                        Some((l1, l2)) => {
                            writeln!(se, "{l1}\n\x1b[1;31m{}\x1b[0m", l2.trim_end_matches('\n'))
                        }
                        None => write!(se, "{snip}"),
                    };
                }
            }
        }
        errs += c.error_count;
        warns += c.warning_count;
        Ok(Ok(None))
    };

    for fp in files {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let mut src = open_input_cli(fp, &eff)?;
        let (nm, fmt) = (src.name().to_owned(), src.detect_format(eff.from, fp));
        let ex = match fmt {
            F::Ndjson => for_each_line(&mut *into_br(src), &nm, true, eff.max_memory, |ln, b| {
                Ok(chk(b, F::Json, &nm, (ln as usize).saturating_sub(1), false)?.unwrap_or(None))
            })?,
            F::Rfc7464 => for_each_rs_stream(
                &mut *into_br(src),
                &nm,
                eff.max_memory,
                false,
                |_, start_ln, seg| {
                    Ok(chk(seg, F::Json, &nm, start_ln.saturating_sub(1), false)?.unwrap_or(None))
                },
            )?,
            f if f == F::Json || f.caps().flags.contains(C::HAS_CST) => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, f, &eff)?;
                if raw.iter().all(u8::is_ascii_whitespace) {
                    let _ = se.flush();
                    return Err(E::rt_at(&nm, "empty input"));
                }
                if f == F::Json
                    && eff.max_depth.is_none()
                    && eff.max_nodes.is_none()
                    && let Ok(ex) = chk(&raw, F::Json, &nm, 0, true)?
                {
                    ex
                } else if f == F::Json {
                    for_each_json(
                        &raw,
                        &nm,
                        eff.max_depth,
                        eff.max_nodes,
                        false,
                        |s, t, ln| {
                            let n = (t.root_close() as usize).max(1).min(s.len());
                            Ok(chk(
                                &s[..n],
                                F::Json,
                                &nm,
                                (ln as usize).saturating_sub(1),
                                false,
                            )?
                            .unwrap_or(None))
                        },
                    )?
                } else if (f == F::Dotenv && eff.expand_env)
                    || (f == F::Yaml && eff.yaml_schema.is_some())
                {
                    for_each_doc(&raw, f, &nm, &read_opts_from_cli(&eff)?, |t| {
                        Ok(chk(
                            compact_json_scalar(&t.to_scalar(0)).as_bytes(),
                            F::Json,
                            &nm,
                            0,
                            false,
                        )?
                        .unwrap_or(None))
                    })?
                } else {
                    if eff.max_depth.is_some()
                        || eff.max_nodes.is_some()
                        || (f == F::Toml && eff.toml_spec == Some(0))
                    {
                        for_each_doc(&raw, f, &nm, &read_opts_from_cli(&eff)?, |_| Ok(None))?;
                    }
                    chk(&raw, f, &nm, 0, false)?.unwrap_or(None)
                }
            }
            f => {
                let _ = se.flush();
                return Err(E::usage(format!(
                    "stury: check --sq does not support format '{}'",
                    f.name()
                )));
            }
        };
        if let Some(ex) = ex {
            let _ = se.flush();
            return Ok(ex);
        }
    }
    let _ = se.flush();
    drop(se);
    if let Some(sess) = ci {
        return sess.finish(o);
    }
    if json_out {
        let single;
        let vals = if matches!(o.to, Some(OutputFormat::Format(F::Json))) {
            single = [ScalarValue::List(json_findings)];
            &single[..]
        } else {
            &json_findings
        };
        if let RunExit::BrokenPipe = emit_scalar_report(o, vals)? {
            return Ok(RunExit::BrokenPipe);
        }
    }
    emit_analyze(
        o,
        "sq",
        &format!("route=jq-vm program_mode=Check inputs={docs} errors={errs} warnings={warns}"),
        t0,
    );
    Ok(RunExit::Code(if errs > 0 {
        EXIT_FALSE_OR_DIRTY
    } else {
        EXIT_OK
    }))
}

fn run_sq_edit_body(
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
    script: &str,
    prep: &SqPrep,
) -> Res {
    if explain_sq(o, "Update", &prep.c, None) {
        return Ok(RunExit::Code(EXIT_OK));
    }
    let (t0, ld, refs) = (
        Instant::now(),
        SqLoader,
        prep.paths.iter().map(String::as_str).collect::<Vec<_>>(),
    );
    let (ex, docs, dirty) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        if matches!(fmt, F::Xlsx | F::Ods) {
            return Err(E::usage(format!(
                "stury: edit --sq is not supported on {} spreadsheets; use dot-path edits (e.g. stury edit '.A1 = \"x\"' {nm})",
                fmt.name()
            )));
        }
        match prep.eng.update_compiled_doc_sq(
            &prep.c,
            raw,
            fmt,
            eo,
            &sq_ro(o, nm, &refs, &ld, &prep.clock),
        ) {
            Ok(c) => Ok(Ok(c)),
            Err(e) => map_sq_err(o, e, script).map(Err),
        }
    })?;
    emit_analyze(
        o,
        "sq",
        &format!("route=jq-vm program_mode=Update inputs={docs} dirty={dirty}"),
        t0,
    );
    Ok(ex)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sq_session_runner_rejects_dag_bomb_under_max_memory() {
        let eng = QueryEngine::new();
        let ro = SqRunOptions {
            max_mem_bytes: 256 * 1024,
            ..Default::default()
        };
        // Build a DAG-amplified array: 2^20 = 1,048,576 elements in 20 arena slots.
        let mut src = String::from("let a = [1, 2];");
        for _ in 0..20 {
            src.push_str(" let a = [a, a];");
        }
        src.push_str(" a");
        let c = eng.compile_sq_with_options(&src, &ro.compile).unwrap();
        let mut runner = SqSessionRunner::try_new(&c, &ro).unwrap();
        let err = runner
            .eval_owned(&eng, |_| (ValueHandle::NULL, Vec::new()), &ro)
            .unwrap_err();
        let msg = format!("{err}");
        assert!(
            msg.contains("memory limit") || msg.contains("work budget"),
            "expected materialization limit error, got: {msg}"
        );
    }

    #[test]
    fn sq_session_runner_declines_finding_builtins() {
        let eng = QueryEngine::new();
        let mut ro = SqRunOptions::default();
        ro.compile.wrap_mode = SqWrapMode::Check;
        let c = eng
            .compile_sq_with_options("shape Ev { d: int } input: Ev; check {}", &ro.compile)
            .unwrap();
        assert!(
            SqSessionRunner::try_new(&c, &ro).is_none(),
            "__sq_finding queries must decline SqSessionRunner so loc.format/loc.file are preserved"
        );
    }

    #[test]
    fn sq_for_in_inputs_streams_lazily_via_cli() {
        let dir = std::env::temp_dir().join(format!("stury_sq_lazy_inputs_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let nd_path = dir.join("items.ndjson");
        let rows = if cfg!(miri) { 20usize } else { 2_000usize };
        let mut ndjson = String::new();
        let pad = "p".repeat(512);
        let mut expected_sum = 0i64;
        for i in 0..rows {
            use std::fmt::Write as _;
            let _ = writeln!(ndjson, "{{\"n\":{i},\"pad\":\"{pad}\"}}");
            expected_sum += i as i64;
        }
        std::fs::write(&nd_path, &ndjson).unwrap();

        // 1. Fast session streaming path (`for x in inputs { ... }`).
        let out_for = dir.join("for.out");
        let o_for = CliOptions {
            compact: true,
            max_memory: Some(512 * 1024),
            filter: Some("sum(for x in inputs { yield x.n })".into()),
            files: vec![nd_path.to_string_lossy().into_owned()],
            output_file: Some(out_for.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_sq(&o_for, None).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(
            std::fs::read_to_string(&out_for).unwrap(),
            format!("{expected_sum}\n")
        );

        // 2. Full host streaming path (`can_use_fast_sq_session == false` due to `source_format`).
        let out_full = dir.join("full.out");
        let o_full = CliOptions {
            compact: true,
            max_memory: Some(512 * 1024),
            filter: Some("for x in inputs { yield {n: x.n, f: source_format()} }".into()),
            files: vec![nd_path.to_string_lossy().into_owned()],
            output_file: Some(out_full.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(run_sq(&o_full, None).unwrap(), RunExit::Code(EXIT_OK));
        let full_text = std::fs::read_to_string(&out_full).unwrap();
        let full_lines: Vec<&str> = full_text.lines().collect();
        assert_eq!(full_lines.len(), rows);
        assert!(
            full_lines[0].contains("\"f\":\"unknown\""),
            "expected source_format() output, got: {}",
            full_lines[0]
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
