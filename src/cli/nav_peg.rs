//! Navigation (`--jsonpath`, `--xpath`, `--css`) with multi-doc/NDJSON/RFC 7464 streaming &
//! XML default-namespace hints, plus PEG (`--peg`) with `-R` line-by-line streaming.

#![forbid(unsafe_code)]

use std::io::{self, Write};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use stury::engine::auto::{PegEngine, PegError, PegLimits, PegScratch};
use stury::engine::nav::{DEFAULT_MAX_NAV_STEPS, NavOptions, eval_plan};
use stury::formats::json as fjson;
use stury::host::{ByteRead, ByteWrite, Executor, IoError, MonotonicClock, ReadAt};
use stury::model::columnar::ScalarValue;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::model::write::WriteError;
use stury::model::{NodeKind, TreeTape};

use super::RunExit;
use super::args::{CliOptions, QueryLang};
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_OK};
use super::input::{
    OptExit, Res, check_tape_node_cap, emit_analyze, existing_file_filter_hint, finish_out,
    for_each_doc, for_each_rs_stream, input_files, into_br, jline_err, jopts, map_write_err,
    read_opts_from_cli, resolve_filter, with_tape,
};
use super::inspect::logical_type_str;
use super::io::{
    INLINE_THRESHOLD_BYTES, InputSource, LazyExecutor, map_stream_err, open_input_cli,
};
use super::out::{OutWriter, build_write_options, make_cli_tree_writer};
use super::render::{SqValueSink, write_nav_result};
use super::xinclude::maybe_expand_xinclude;

/// 64 KiB read chunk stays below glibc's 128 KiB `MMAP_THRESHOLD` (avoiding per-run
/// `mmap`/`munmap` minor page faults on Linux) and eliminates per-line `Vec<u8>` allocations.
const LINE_CHUNK_BYTES: usize = 64 * 1024;
const LINE_MAX_KEEP_CAP: usize = 256 * 1024;
const PEG_PAR_CHUNK_BYTES: u64 = 256 * 1024;

fn dispatch_line(
    ln: i64,
    raw: &[u8],
    blanks: bool,
    f: &mut impl FnMut(i64, &[u8]) -> OptExit,
) -> OptExit {
    let b = if blanks {
        let s = if ln == 1 {
            raw.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(raw)
        } else {
            raw
        };
        if s.iter().all(u8::is_ascii_whitespace) {
            return Ok(None);
        }
        s
    } else {
        raw
    };
    f(ln, b)
}

fn stream_lines_into_buf(
    nm: &str,
    init_cap: usize,
    cap: usize,
    blanks: bool,
    mut read_next: impl FnMut(&mut [u8]) -> Result<usize, IoError>,
    f: &mut impl FnMut(i64, &[u8]) -> OptExit,
) -> OptExit {
    let line_too_large = || E::rt_at(nm, format!("line exceeds --max-memory ({cap} bytes)"));
    let mut buf = vec![0u8; init_cap];
    let (mut filled, mut ln) = (0usize, 0i64);
    loop {
        cancel::check_cancelled()?;
        if filled == buf.len() {
            if filled > cap {
                return Err(line_too_large());
            }
            let max_buf = cap.saturating_add(1);
            let extra = buf.len().max(LINE_CHUNK_BYTES);
            let target = buf.len().saturating_add(extra).min(max_buf);
            if target <= buf.len() {
                return Err(line_too_large());
            }
            buf.try_reserve(target - buf.len())
                .map_err(|_| E::rt_at(nm, IoError::OutOfMemory))?;
            buf.resize(target, 0);
        }
        let n = read_next(&mut buf[filled..]).map_err(|e| map_stream_err(nm, e))?;
        if n == 0 {
            if filled > 0 {
                if filled > cap {
                    return Err(line_too_large());
                }
                ln += 1;
                if let Some(ex) = dispatch_line(ln, &buf[..filled], blanks, f)? {
                    return Ok(Some(ex));
                }
            }
            return Ok(None);
        }
        filled += n;
        let mut pos = 0usize;
        while let Some(rel) = memchr::memchr(b'\n', &buf[pos..filled]) {
            if rel > cap {
                return Err(line_too_large());
            }
            let end = if rel > 0 && buf[pos + rel - 1] == b'\r' {
                pos + rel - 1
            } else {
                pos + rel
            };
            ln += 1;
            if let Some(ex) = dispatch_line(ln, &buf[pos..end], blanks, f)? {
                return Ok(Some(ex));
            }
            pos += rel + 1;
        }
        let rem = filled - pos;
        if rem > cap {
            return Err(line_too_large());
        }
        if rem > 0 && pos > 0 {
            buf.copy_within(pos..filled, 0);
        }
        filled = rem;
        if buf.len() > LINE_MAX_KEEP_CAP && filled <= LINE_CHUNK_BYTES {
            buf.truncate(LINE_CHUNK_BYTES);
            buf.shrink_to_fit();
        }
    }
}

fn for_each_line_reused(
    src: InputSource,
    blanks: bool,
    mem: Option<usize>,
    mut f: impl FnMut(i64, &[u8]) -> OptExit,
) -> OptExit {
    let cap = mem.unwrap_or(usize::MAX);
    match src {
        InputSource::Random {
            reader, len, name, ..
        } => {
            if len == 0 {
                return Ok(None);
            }
            if let Some(all) = reader.as_slice() {
                let (mut pos, mut ln) = (0usize, 0i64);
                while pos < all.len() {
                    if (ln & 1023) == 0 {
                        cancel::check_cancelled()?;
                    }
                    let nl = memchr::memchr(b'\n', &all[pos..]);
                    let raw_end = nl.map_or(all.len(), |r| pos + r);
                    if raw_end - pos > cap {
                        return Err(E::rt_at(
                            &name,
                            format!("line exceeds --max-memory ({cap} bytes)"),
                        ));
                    }
                    let end = if nl.is_some() && raw_end > pos && all[raw_end - 1] == b'\r' {
                        raw_end - 1
                    } else {
                        raw_end
                    };
                    ln += 1;
                    if let Some(ex) = dispatch_line(ln, &all[pos..end], blanks, &mut f)? {
                        return Ok(Some(ex));
                    }
                    pos = if nl.is_some() { raw_end + 1 } else { all.len() };
                }
                return Ok(None);
            }
            let init_cap = usize::try_from(len)
                .unwrap_or(LINE_CHUNK_BYTES)
                .min(cap.saturating_add(1))
                .clamp(1, LINE_CHUNK_BYTES);
            let mut off = 0u64;
            stream_lines_into_buf(
                &name,
                init_cap,
                cap,
                blanks,
                |dst| {
                    if off >= len {
                        return Ok(0);
                    }
                    let rem = usize::try_from(len - off).map_or(dst.len(), |r| dst.len().min(r));
                    let n = reader.read_at(off, &mut dst[..rem])?;
                    off += n as u64;
                    Ok(n)
                },
                &mut f,
            )
        }
        InputSource::Stream {
            mut reader, name, ..
        } => {
            let init_cap = LINE_CHUNK_BYTES.min(cap.saturating_add(1)).max(1);
            stream_lines_into_buf(&name, init_cap, cap, blanks, |dst| reader.read(dst), &mut f)
        }
    }
}

fn count_newlines_before(reader: &dyn ReadAt, end_off: u64) -> Result<usize, IoError> {
    let mut buf = [0u8; 64 * 1024];
    let (mut off, mut total) = (0u64, 0usize);
    while off < end_off {
        let take = usize::try_from(end_off - off).map_or(buf.len(), |r| buf.len().min(r));
        reader.read_exact_at(off, &mut buf[..take])?;
        total += memchr::memchr_iter(b'\n', &buf[..take]).count();
        off += take as u64;
    }
    Ok(total)
}

#[allow(clippy::too_many_arguments)]
fn run_peg_parallel_random(
    peg: &PegEngine,
    lim: &PegLimits,
    o: &CliOptions,
    reader: &dyn ReadAt,
    len: u64,
    nm: &str,
    out_f: F,
    wopts: &stury::model::write::WriteOptions,
    exec: &dyn Executor,
    out: &mut OutWriter,
    lines: &mut u64,
    em: &mut u64,
    tr: &mut Option<bool>,
) -> OptExit {
    use stury::engine::auto::CompiledRegex;

    const MAX_READ_BUF_CAP: usize = 1024 * 1024;
    let num_chunks = usize::try_from(len.div_ceil(PEG_PAR_CHUNK_BYTES))
        .map_err(|_| E::rt_at(nm, IoError::OutOfMemory))?;
    let workers = exec.parallelism().min(num_chunks.max(1));
    type PegWaveSlot = Result<(Vec<u8>, u64, u64), E>;
    let mut wave_slots: Vec<Mutex<PegWaveSlot>> = (0..workers)
        .map(|_| Mutex::new(Ok((Vec::new(), 0, 0))))
        .collect();
    let read_bufs: Vec<Mutex<Vec<u8>>> = (0..workers).map(|_| Mutex::new(Vec::new())).collect();
    let mut wave_base = 0usize;
    while wave_base < num_chunks {
        cancel::check_cancelled()?;
        let wave_len = (num_chunks - wave_base).min(workers);
        let stop = AtomicBool::new(false);
        exec.run_parallel(wave_len, &|wid, active| {
            let mut sc = PegScratch::new();
            let mut read_buf = read_bufs[wid].lock().unwrap();
            let mut writer = match make_cli_tree_writer(out_f, wopts.clone(), o) {
                Ok(w) => w,
                Err(e) => {
                    *wave_slots[wid].lock().unwrap() = Err(E::use_err(e));
                    stop.store(true, Ordering::Relaxed);
                    return;
                }
            };
            let mut k = wid;
            while k < wave_len && !stop.load(Ordering::Relaxed) {
                let idx = wave_base + k;
                let start = (idx as u64).saturating_mul(PEG_PAR_CHUNK_BYTES);
                let end = start.saturating_add(PEG_PAR_CHUNK_BYTES).min(len);
                let mut obuf = Vec::new();
                let (mut chunk_lines, mut chunk_em) = (0u64, 0u64);
                let res: Result<(), E> = (|| {
                    let Some(slice) =
                        CompiledRegex::read_at_line_chunk(reader, start, end, &mut read_buf)
                            .map_err(|e| E::rt_at(nm, e))?
                    else {
                        return Ok(());
                    };
                    let mut pos = 0usize;
                    while pos < slice.len() {
                        if cancel::is_cancelled() {
                            return Err(cancel::cancelled_error());
                        }
                        let nl = memchr::memchr(b'\n', &slice[pos..]);
                        let raw_end = nl.map_or(slice.len(), |r| pos + r);
                        let lend = if nl.is_some() && raw_end > pos && slice[raw_end - 1] == b'\r' {
                            raw_end - 1
                        } else {
                            raw_end
                        };
                        let raw = &slice[pos..lend];
                        chunk_lines += 1;
                        match peg.parse_to_tape(raw, true, lim, &mut sc) {
                            Ok(tr_out) if !tr_out.tape.nodes().is_empty() => {
                                check_tape_node_cap(nm, o.max_nodes, &tr_out.tape)?;
                                writer
                                    .write_tree(&tr_out.tape, None, &mut obuf)
                                    .map_err(E::rt)?;
                                chunk_em += 1;
                            }
                            Ok(_) => {
                                if let Ok(m) = peg.parse(raw, true, lim, &mut sc) {
                                    let s = ScalarValue::Utf8(
                                        String::from_utf8_lossy(&raw[..m.end_pos]).into_owned(),
                                    );
                                    writer.write_scalar(&s, &mut obuf).map_err(E::rt)?;
                                    chunk_em += 1;
                                }
                            }
                            Err(PegError::NoMatch(d)) => {
                                // Compute exact 1-based line number only on error path.
                                let prefix_lines = if start == 0 {
                                    0
                                } else {
                                    // `read_at_line_chunk` starts right after the first `\n` at/after `start - 1`.
                                    let mut snap = start - 1;
                                    let mut b1 = [0u8; 4096];
                                    loop {
                                        let take = usize::try_from(len - snap)
                                            .map_or(b1.len(), |r| b1.len().min(r));
                                        if take == 0 {
                                            break;
                                        }
                                        reader
                                            .read_exact_at(snap, &mut b1[..take])
                                            .map_err(|e| E::rt_at(nm, e))?;
                                        if let Some(nl_i) = memchr::memchr(b'\n', &b1[..take]) {
                                            snap += nl_i as u64 + 1;
                                            break;
                                        }
                                        snap += take as u64;
                                    }
                                    count_newlines_before(reader, snap)
                                        .map_err(|e| E::rt_at(nm, e))?
                                };
                                let base = prefix_lines.saturating_add(chunk_lines as usize).max(1);
                                return Err(E::parse_with_snippet_at_line(
                                    format!("stury: {nm}:{base}: peg parse error: {d}"),
                                    raw,
                                    d.offset,
                                    base,
                                ));
                            }
                            Err(e) => {
                                return Err(E::runtime(format!("stury: {nm}: peg error: {e}")));
                            }
                        }
                        pos = if nl.is_some() {
                            raw_end + 1
                        } else {
                            slice.len()
                        };
                    }
                    Ok(())
                })();
                let mut slot = wave_slots[k].lock().unwrap();
                match res {
                    Ok(()) => *slot = Ok((obuf, chunk_lines, chunk_em)),
                    Err(e) => {
                        *slot = Err(e);
                        stop.store(true, Ordering::Relaxed);
                    }
                }
                drop(slot);
                if read_buf.capacity() > MAX_READ_BUF_CAP {
                    *read_buf = Vec::new();
                }
                k += active;
            }
        });
        for slot in wave_slots.iter_mut().take(wave_len) {
            let slot_res = core::mem::replace(slot.get_mut().unwrap(), Ok((Vec::new(), 0, 0)));
            let (buf, cl, ce) = slot_res?;
            *lines += cl;
            if ce > 0 {
                *em += ce;
                *tr = Some(true);
            }
            if !buf.is_empty()
                && let Err(e) = out.write_all(&buf)
            {
                return map_write_err(WriteError::Io(e)).map(Some);
            }
        }
        wave_base += wave_len;
    }
    Ok(None)
}

fn tape_default_xml_ns(tape: &TreeTape<'_>) -> Option<String> {
    let ns = tape.ns_scopes()?;
    if ns.is_empty() {
        return None;
    }
    for (idx, n) in tape.nodes().iter().enumerate() {
        if n.kind() == Some(NodeKind::Element)
            && let Some(ns_id) = ns.resolve_in_scope(idx as u32, b"")
            && let Some(uri) = ns.uri_bytes(ns_id)
            && !uri.is_empty()
        {
            return Some(String::from_utf8_lossy(uri).into_owned());
        }
    }
    None
}

fn map_embed_err(e: stury::ops::query::QueryError, ctx: impl std::fmt::Display) -> E {
    if cancel::is_query_cancelled(&e) || cancel::is_cancelled() {
        cancel::cancelled_error()
    } else {
        E::runtime(format!("stury: {ctx}: {e}"))
    }
}

fn format_peg_no_match(nm: &str, raw: &[u8], line_no: Option<i64>, err: PegError) -> E {
    match err {
        PegError::NoMatch(d) => {
            if let Some(ln) = line_no {
                let base = usize::try_from(ln).unwrap_or(1).max(1);
                E::parse_with_snippet_at_line(
                    format!("stury: {nm}:{base}: peg parse error: {d}"),
                    raw,
                    d.offset,
                    base,
                )
            } else {
                E::parse_with_snippet(format!("stury: {nm}: peg parse error: {d}"), raw, d.offset)
            }
        }
        other => E::runtime(format!("stury: {nm}: peg error: {other}")),
    }
}

pub(super) fn cli_embed_cfg(o: &CliOptions) -> stury::engine::vm::JqRunConfig {
    let mut cfg = stury::engine::vm::JqRunConfig::default();
    if let Some(s) = o.max_steps {
        cfg.max_steps = s;
    }
    if let Some(m) = o.max_memory {
        cfg.max_mem_bytes = m;
    }
    cfg
}

pub(crate) fn run_nav(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let (q, _) = resolve_filter(o)?;
    let md = o.max_depth.unwrap_or(stury::lang::DEFAULT_MAX_QUERY_DEPTH);
    let plan = match o.lang {
        QueryLang::JsonPath => stury::lang::jsonpath::compile_with_depth(&q, md),
        QueryLang::XPath => stury::lang::xpath::compile_with_options(
            &q,
            &stury::lang::xpath::XPathOptions {
                namespaces: o.xpath_ns.clone(),
                max_depth: md,
            },
        ),
        QueryLang::Css => stury::lang::css::compile_with_options(
            &q,
            &stury::lang::css::CssOptions {
                namespaces: o.xpath_ns.clone(),
                max_depth: md,
                ..Default::default()
            },
        ),
        _ => unreachable!(),
    }
    .map_err(|e| {
        let mut err = E::compile(
            format!("stury: {} error: {e}", o.lang.name()),
            Some(&q),
            Some(e.offset),
        );
        if let Some(h) = existing_file_filter_hint(o, &q) {
            err = err.with_hint(h);
        }
        err
    })?;
    if o.explain || o.explain_analyze {
        let _ = write!(
            io::stderr().lock(),
            "== {} NavPlan ==\n{}",
            o.lang.name(),
            stury::engine::nav::format_nav_plan(&plan)
        );
        if o.explain && !o.explain_analyze {
            return Ok(RunExit::Code(EXIT_OK));
        }
    }
    let ((out_f, wopts), mut out, t0) = (
        build_write_options(o),
        OutWriter::for_options(o)?,
        Instant::now(),
    );
    let mut nav_sink = SqValueSink::for_cli(o).map_err(E::use_err)?;
    let nopts = NavOptions {
        max_steps: o
            .max_steps
            .and_then(|s| usize::try_from(s).ok())
            .unwrap_or(DEFAULT_MAX_NAV_STEPS),
        ..Default::default()
    };
    let (mut docs, mut total, mut tr) = (0u64, 0u64, None);
    let mut seen_default_xmlns: Option<String> = None;
    let has_embeds = stury::engine::nav::plan_has_embeds(&plan);
    let embed_eng = has_embeds.then(|| super::input::make_engine(o));
    let embed_clock = has_embeds.then(MonotonicClock::new);
    let embed_cfg = cli_embed_cfg(o);
    let mut embed_hook = embed_eng
        .as_ref()
        .zip(embed_clock.as_ref())
        .map(|(e, clk)| e.embed_hook(embed_cfg, Some(clk), Some(cancel::token())));

    let mut run_on_tape = |t: &TreeTape<'_>, fmt: F| -> Result<Option<RunExit>, E> {
        docs += 1;
        if o.lang == QueryLang::XPath
            && fmt == F::Xml
            && o.xpath_ns.is_empty()
            && seen_default_xmlns.is_none()
        {
            seen_default_xmlns = tape_default_xml_ns(t);
        }
        if let (Some(eng), Some(hook)) = (&embed_eng, embed_hook.as_mut()) {
            let vals = eng
                .eval_nav_on_tape_with_hook(t, &plan, &nopts, hook)
                .map_err(|e| map_embed_err(e, format_args!("{} error", o.lang.name())))?;
            return match nav_sink.emit_values(&vals, &mut out, &mut total, &mut tr) {
                Ok(()) => Ok(None),
                Err(e) => map_write_err(e).map(Some),
            };
        }
        let nr = eval_plan(t, &plan, &nopts).map_err(E::rt)?;
        match write_nav_result(&nr, t, out_f, &wopts, &mut nav_sink, &mut out) {
            Ok((em, lt)) => {
                total += em;
                if lt.is_some() {
                    tr = lt;
                }
                Ok(None)
            }
            Err(e) => map_write_err(e).map(Some),
        }
    };

    for fp in input_files(o) {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let ro = read_opts_from_cli(&eff)?;
        let mut src = open_input_cli(fp, &eff)?;
        let (nm, fmt) = (src.name().to_owned(), src.detect_format(eff.from, fp));
        if !fmt.caps().flags.contains(C::READ_TREE) {
            return Err(E::usage(format!(
                "stury: --{} does not support input format '{}'",
                o.lang.name(),
                fmt.name()
            )));
        }
        let exit = match fmt {
            F::Ndjson => {
                let po = jopts(eff.max_depth, false);
                for_each_line_reused(src, true, eff.max_memory, |ln, b| {
                    let t = fjson::build_with_options(b, po)
                        .map_err(|e| jline_err(&nm, ln, b, e.offset, e.kind))?;
                    check_tape_node_cap(&nm, eff.max_nodes, &t)?;
                    run_on_tape(&t, fmt)
                })?
            }
            F::Rfc7464 => {
                let po = jopts(eff.max_depth, false);
                let mut r = into_br(src);
                for_each_rs_stream(&mut *r, &nm, eff.max_memory, true, |_, _, seg| {
                    match fjson::build_with_options(seg, po) {
                        Ok(t) => {
                            check_tape_node_cap(&nm, eff.max_nodes, &t)?;
                            run_on_tape(&t, fmt)
                        }
                        Err(e) => {
                            let _ = writeln!(
                                io::stderr().lock(),
                                "stury: {nm}: skipping corrupt RFC 7464 record: {}",
                                e.kind
                            );
                            Ok(None)
                        }
                    }
                })?
            }
            f if f.caps().flags.contains(C::MULTI_DOC) => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, fmt, &eff)?;
                for_each_doc(&raw, fmt, &nm, &ro, |t| run_on_tape(t, fmt))?
            }
            _ => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, fmt, &eff)?;
                with_tape(&raw, fmt, &nm, Some(o.lang.name()), &ro, |t| {
                    run_on_tape(t, fmt)
                })?
            }
        };
        if let Some(ex) = exit {
            return Ok(ex);
        }
    }
    if let Err(e) = nav_sink.finish(&mut out) {
        return map_write_err(e);
    }
    if total == 0
        && let Some(uri) = seen_default_xmlns
    {
        let _ = writeln!(
            io::stderr().lock(),
            "hint: document declares a default XML namespace (xmlns=\"{uri}\"); unprefixed XPath names only match nodes in no namespace. Try --xpath-ns ns=\"{uri}\" and prefix elements with ns:"
        );
    }
    emit_analyze(
        o,
        o.lang.name(),
        &format!("docs={docs} matched={total}"),
        t0,
    );
    finish_out(&mut out, o.exit_status, total, tr)
}

pub(crate) fn run_peg(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let (g, _) = resolve_filter(o)?;
    let prog = stury::lang::peg::compile(&g).map_err(|e| {
        let mut err = E::compile(
            format!("stury: peg compile error: {e}"),
            Some(&g),
            Some(e.offset),
        );
        if let Some(h) = existing_file_filter_hint(o, &g) {
            err = err.with_hint(h);
        }
        err
    })?;
    if o.explain || o.explain_analyze {
        let en = prog
            .rules
            .get(prog.entry_rule as usize)
            .map_or("<none>", |r| r.name.as_str());
        let rs: Vec<&str> = prog.rules.iter().map(|r| r.name.as_str()).collect();
        let cs: Vec<String> = prog
            .fields
            .iter()
            .map(|f| format!("{}:{}", f.name, logical_type_str(&f.ty)))
            .collect();
        let _ = writeln!(
            io::stderr().lock(),
            "== peg Program ==\nentry={en} rules={} insts={} auto_cuts={} memo_slots={}\nrule_list=[{}]\ncaptures=[{}]",
            prog.rules.len(),
            prog.insts.len(),
            prog.auto_cuts,
            prog.memo_count,
            rs.join(", "),
            cs.join(", ")
        );
        if o.explain && !o.explain_analyze {
            return Ok(RunExit::Code(EXIT_OK));
        }
    }
    let peg = PegEngine::new(prog)
        .map_err(|e| E::compile(format!("stury: peg error: {e}"), Some(&g), None))?;
    let mut lim = PegLimits::default();
    if let Some(s) = o.max_steps {
        lim.max_steps = s;
    }
    if let Some(d) = o.max_depth {
        lim.max_depth = d;
    }
    let (mut out, mut sc, t0) = (
        OutWriter::for_options(o)?,
        PegScratch::new(),
        Instant::now(),
    );
    let (out_f, wopts) = build_write_options(o);
    let mut peg_sink = SqValueSink::for_cli(o).map_err(E::use_err)?;
    let has_embeds = peg.program().has_embeds();
    let sql_post_idx = peg
        .program()
        .post_embeds
        .iter()
        .position(|&i| peg.program().embeds[i as usize].lang == "sql");
    let total_post = peg.program().post_embeds.len();
    let embed_eng = has_embeds.then(|| super::input::make_engine(o));
    let embed_clock = has_embeds.then(MonotonicClock::new);
    let embed_cfg = cli_embed_cfg(o);
    let mut embed_hook = embed_eng
        .as_ref()
        .zip(embed_clock.as_ref())
        .map(|(e, clk)| e.embed_hook(embed_cfg, Some(clk), Some(cancel::token())));
    let mut sql_acc: Vec<ScalarValue> = Vec::new();
    let mut saw_raw_sql = false;
    let (mut lines, mut em, mut tr) = (0u64, 0u64, None);
    let can_parallel_json = !has_embeds
        && !o.unbuffered
        && o.threads != Some(1)
        && matches!(out_f, F::Json | F::Ndjson)
        && matches!(
            &peg_sink,
            SqValueSink::Tree { redact_ptrs, .. } if redact_ptrs.is_empty()
        );
    let mut lazy_ex: Option<LazyExecutor> = None;

    for fp in input_files(o) {
        let eff = resolve_opt_for_file(o, cfg, fp);
        let src = open_input_cli(fp, &eff)?;
        let nm = src.name().to_owned();
        if eff.raw_input {
            if can_parallel_json
                && eff.max_memory.is_none()
                && let InputSource::Random {
                    ref reader, len, ..
                } = src
                && len >= INLINE_THRESHOLD_BYTES
            {
                let ex_ref = lazy_ex.get_or_insert_with(|| LazyExecutor::new(o.threads));
                let exec = ex_ref.select(Some(len));
                if exec.parallelism() > 1 {
                    if let Some(ex) = run_peg_parallel_random(
                        &peg,
                        &lim,
                        o,
                        reader.as_ref(),
                        len,
                        &nm,
                        out_f,
                        &wopts,
                        exec,
                        &mut out,
                        &mut lines,
                        &mut em,
                        &mut tr,
                    )? {
                        return Ok(ex);
                    }
                    continue;
                }
            }
            if let Some(ex) = for_each_line_reused(src, false, eff.max_memory, |ln, line| {
                lines += 1;
                if let (Some(eng), Some(hook)) = (&embed_eng, embed_hook.as_mut()) {
                    let range = 0..sql_post_idx.unwrap_or(total_post);
                    let res = eng
                        .eval_peg_bytes_diag_with_hook(&peg, line, &lim, &mut sc, range, true, hook)
                        .map_err(|e| map_embed_err(e, format_args!("{nm}:{ln}: peg error")))?;
                    return match res {
                        Ok(vals) if sql_post_idx.is_some() => {
                            saw_raw_sql = true;
                            sql_acc.extend(vals);
                            Ok(None)
                        }
                        Ok(vals) => peg_sink
                            .emit_values(&vals, &mut out, &mut em, &mut tr)
                            .map(|()| None)
                            .or_else(|e| map_write_err(e).map(Some)),
                        Err(pe) => Err(format_peg_no_match(&nm, line, Some(ln), pe)),
                    };
                }
                peg_parse_and_emit(
                    &peg,
                    &lim,
                    o,
                    line,
                    &nm,
                    Some(ln),
                    &mut sc,
                    &mut peg_sink,
                    &mut out,
                    &mut em,
                    &mut tr,
                )
            })? {
                return Ok(ex);
            }
        } else {
            let raw = src.read_all_bounded(eff.max_memory)?;
            lines += raw.iter().filter(|&&b| b == b'\n').count() as u64
                + u64::from(!raw.is_empty() && !raw.ends_with(b"\n"));
            if let (Some(eng), Some(hook)) = (&embed_eng, embed_hook.as_mut()) {
                let res = eng
                    .eval_peg_bytes_diag_with_hook(
                        &peg,
                        &raw,
                        &lim,
                        &mut sc,
                        0..total_post,
                        true,
                        hook,
                    )
                    .map_err(|e| map_embed_err(e, format_args!("{nm}: peg error")))?;
                match res {
                    Ok(vals) => {
                        if let Err(e) = peg_sink.emit_values(&vals, &mut out, &mut em, &mut tr) {
                            return map_write_err(e);
                        }
                        continue;
                    }
                    Err(pe) => return Err(format_peg_no_match(&nm, &raw, None, pe)),
                }
            }
            if let Some(ex) = peg_parse_and_emit(
                &peg,
                &lim,
                o,
                &raw,
                &nm,
                None,
                &mut sc,
                &mut peg_sink,
                &mut out,
                &mut em,
                &mut tr,
            )? {
                return Ok(ex);
            }
        }
    }
    if saw_raw_sql
        && let (Some(start), Some(eng), Some(hook)) =
            (sql_post_idx, &embed_eng, embed_hook.as_mut())
    {
        let vals = eng
            .eval_peg_post_embeds_with_hook(&peg, start, sql_acc, hook)
            .map_err(|e| map_embed_err(e, "peg error"))?;
        if let Err(e) = peg_sink.emit_values(&vals, &mut out, &mut em, &mut tr) {
            return map_write_err(e);
        }
    }
    if let Err(e) = peg_sink.finish(&mut out) {
        return map_write_err(e);
    }
    emit_analyze(o, "peg", &format!("lines={lines} matches={em}"), t0);
    finish_out(&mut out, o.exit_status, em, tr)
}

#[allow(clippy::too_many_arguments)]
fn peg_parse_and_emit(
    peg: &PegEngine,
    lim: &PegLimits,
    o: &CliOptions,
    raw: &[u8],
    nm: &str,
    line_no: Option<i64>,
    sc: &mut PegScratch,
    peg_sink: &mut SqValueSink,
    out: &mut OutWriter,
    em: &mut u64,
    tr: &mut Option<bool>,
) -> OptExit {
    match peg.parse_to_tape(raw, true, lim, sc) {
        Ok(tr_out) if !tr_out.tape.nodes().is_empty() => {
            check_tape_node_cap(nm, o.max_nodes, &tr_out.tape)?;
            match peg_sink {
                SqValueSink::Tree {
                    writer,
                    redact_ptrs,
                } if redact_ptrs.is_empty() => {
                    if let Err(e) = writer.write_tree(&tr_out.tape, None, out) {
                        return map_write_err(e).map(Some);
                    }
                    if let Err(e) = out.maybe_flush() {
                        return map_write_err(WriteError::Io(e)).map(Some);
                    }
                    *em += 1;
                    *tr = Some(true);
                }
                SqValueSink::Tree { .. }
                | SqValueSink::Tabular { .. }
                | SqValueSink::DisplayTable { .. } => {
                    let val = tr_out.tape.to_scalar(0);
                    if let Err(e) = peg_sink.emit_values(&[val], out, em, tr) {
                        return map_write_err(e).map(Some);
                    }
                }
            }
            Ok(None)
        }
        Ok(_) => {
            if let Ok(m) = peg.parse(raw, true, lim, sc) {
                let s = ScalarValue::Utf8(String::from_utf8_lossy(&raw[..m.end_pos]).into_owned());
                if let Err(e) = peg_sink.emit_values(&[s], out, em, tr) {
                    return map_write_err(e).map(Some);
                }
            }
            Ok(None)
        }
        Err(e) => Err(format_peg_no_match(nm, raw, line_no, e)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use stury::formats::detect::CompressionKind;
    use stury::host::OwnedReadAt;

    fn collect_lines(
        data: &[u8],
        blanks: bool,
        mem: Option<usize>,
    ) -> Result<Vec<(i64, Vec<u8>)>, E> {
        // Test both zero-copy slice path (OwnedReadAt) and chunked stream path.
        let mut from_slice = Vec::new();
        let src_rand = InputSource::Random {
            reader: Arc::new(OwnedReadAt::from_vec(data.to_vec())),
            name: "test".into(),
            len: data.len() as u64,
            compression: CompressionKind::None,
            sniff: None,
        };
        for_each_line_reused(src_rand, blanks, mem, |ln, b| {
            from_slice.push((ln, b.to_vec()));
            Ok(None)
        })?;

        let mut from_stream = Vec::new();
        let src_stream = InputSource::Stream {
            reader: crate::cli::io::PeekByteRead::new(std::io::Cursor::new(data.to_vec())),
            name: "test".into(),
            compression: CompressionKind::None,
            sniff: None,
        };
        for_each_line_reused(src_stream, blanks, mem, |ln, b| {
            from_stream.push((ln, b.to_vec()));
            Ok(None)
        })?;

        assert_eq!(from_slice, from_stream);
        Ok(from_slice)
    }

    #[test]
    fn reused_line_reader_handles_crlf_bom_blanks_and_limits() {
        assert_eq!(
            collect_lines(b"a\r\nb\nc", false, None).unwrap(),
            vec![(1, b"a".to_vec()), (2, b"b".to_vec()), (3, b"c".to_vec())]
        );
        assert_eq!(
            collect_lines(b"\xEF\xBB\xBF{\"a\":1}\r\n   \n{\"a\":2}\n", true, None).unwrap(),
            vec![(1, b"{\"a\":1}".to_vec()), (3, b"{\"a\":2}".to_vec())]
        );
        assert_eq!(collect_lines(b"", false, None).unwrap(), vec![]);
        assert_eq!(
            collect_lines(b"12345\n12345", false, Some(5)).unwrap(),
            vec![(1, b"12345".to_vec()), (2, b"12345".to_vec())]
        );
        let err = collect_lines(b"123456\n", false, Some(5)).unwrap_err();
        assert!(err.message.contains("line exceeds --max-memory (5 bytes)"));
    }

    #[test]
    fn parallel_peg_matches_sequential_and_reports_exact_error_line() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir =
            std::env::temp_dir().join(format!("stury_peg_par_{}_{}", std::process::id(), nanos));
        std::fs::create_dir_all(&dir).unwrap();
        let inp = dir.join("access.log");
        let out_seq = dir.join("seq.ndjson");
        let out_par = dir.join("par.ndjson");

        // Build > 300 KiB log file so parallel path (> 256 KiB) activates.
        let mut data = Vec::with_capacity(350 * 1024);
        let mut total_lines = 0usize;
        while data.len() < 320 * 1024 {
            let status = if total_lines.is_multiple_of(7) {
                503
            } else {
                200
            };
            let line = format!("2026-01-01T00:00:00Z status={status} lat={total_lines}\n");
            data.extend_from_slice(line.as_bytes());
            total_lines += 1;
        }
        std::fs::write(&inp, &data).unwrap();

        let grammar =
            "line <- { [0-9T:\\-Z]+ ' status=' status: num ' lat=' lat: num }; num := [0-9]+ :int";
        let o_seq = CliOptions {
            lang: QueryLang::Peg,
            explicit_lang: true,
            raw_input: true,
            compact: true,
            threads: Some(1),
            filter: Some(grammar.into()),
            output_file: Some(out_seq.to_string_lossy().into_owned()),
            files: vec![inp.to_string_lossy().into_owned()],
            ..Default::default()
        };
        let o_par = CliOptions {
            threads: Some(4),
            output_file: Some(out_par.to_string_lossy().into_owned()),
            ..o_seq.clone()
        };
        assert_eq!(run_peg(&o_seq, None).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(run_peg(&o_par, None).unwrap(), RunExit::Code(EXIT_OK));
        assert_eq!(
            std::fs::read(&out_seq).unwrap(),
            std::fs::read(&out_par).unwrap(),
            "parallel PEG output must match sequential byte-for-byte"
        );

        // Append a malformed line past the 256 KiB boundary and verify exact 1-based line number.
        data.extend_from_slice(b"BAD LINE\n");
        std::fs::write(&inp, &data).unwrap();
        let err = run_peg(&o_par, None).unwrap_err();
        let expected_ln = total_lines + 1;
        assert!(
            err.message
                .contains(&format!(":{expected_ln}: peg parse error:")),
            "expected line {expected_ln} in error, got: {}",
            err.message
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
