//! Shared CLI input streaming, table/engine probing, RFC 7464 streaming, bindings,
//! and multi-file `validate` implementation (acyclic base shared by all language runners).

#![forbid(unsafe_code)]

use std::fmt::Display;
use std::io::{self, BufRead, BufReader, IsTerminal, Read, Write};
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

use stury::engine::{EngineConfig, EngineError};
use stury::formats::dispatch::{ReadOptions, for_each_doc_tape, validate_bytes, with_doc_tape};
use stury::formats::json as fjson;
use stury::formats::sheet::{SheetLimits, SheetReadOptions, SheetReader, SheetSelector};
use stury::formats::xml::{XmlReadOptions, parse_xml_tape};
use stury::host::{
    ByteRead, ByteWrite, CancelToken, Executor, IoError, OwnedReadAt, ReadAt, ReadAtByteRead,
};
use stury::model::columnar::{OwnedBatch, ScalarValue};
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::model::write::WriteError;
use stury::model::{SourceError, TreeTape};
use stury::ops::query::table_func::ReadMode;
use stury::ops::query::{
    BatchTableSource, CsvTableSource, DocTableSource, FileMetaMode, FileMetaTableSource,
    QueryEngine, QueryOptions, TableSource, UnionTableSource, table_source_from_read_at,
};

use super::RunExit;
use super::args::{ArgBinding, CliDupsPolicy, CliOptions, QueryLang, Subcommand};
use super::baseline::CiSession;
use super::cancel::{self, check_cancel_tok};
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{
    CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_NO_OUTPUT, EXIT_OK, EXIT_RUNTIME, EXIT_USAGE,
    auto_detect_hint, format_parse_error, line_col, print_error,
};
use super::io::{
    ByteReadToStd, InputSource, LazyExecutor, map_stream_err, open_input_cli, peek_read_at,
    read_retry, read_text_file, write_in_place_atomic,
};
use super::jail::JailedWorkspace;
use super::out::OutWriter;
use super::quarantine::{
    DsvScreenOpts, QuarantineGuard, is_circuit_breaker_error, screen_dsv_bytes,
    screen_ndjson_bytes, screen_ndjson_line,
};
use super::report_ci::CiFinding;
use super::transform::{
    apply_dups_to_scalar, check_dsv_duplicate_headers, check_tape_dups, parse_docs_with_dups,
    validate_dups_bytes,
};
use super::xinclude::maybe_expand_xinclude;

pub(crate) type Res = Result<RunExit, E>;
pub(crate) type OptExit = Result<Option<RunExit>, E>;

pub(crate) fn map_write_err(err: WriteError) -> Res {
    if matches!(err, WriteError::Io(IoError::BrokenPipe)) {
        Ok(RunExit::BrokenPipe)
    } else {
        Err(E::rt(err))
    }
}

pub(crate) fn map_engine_err(lbl: &str, e: EngineError) -> E {
    if cancel::is_engine_cancelled(&e) {
        cancel::cancelled_error()
    } else {
        E::rt_at(lbl, e)
    }
}

pub(crate) fn map_source_err(lbl: &str, e: SourceError) -> E {
    if cancel::is_source_cancelled(&e) {
        cancel::cancelled_error()
    } else {
        E::rt_at(lbl, e)
    }
}

pub(crate) fn finish_qg(qg: &mut Option<QuarantineGuard>) -> Result<(), E> {
    if let Some(g) = qg.as_mut() {
        g.finish()?;
    }
    Ok(())
}

pub(crate) fn is_fatal_batch_err(e: &E) -> bool {
    matches!(
        e.exit_code,
        super::diag::EXIT_SIGINT | super::diag::EXIT_SIGTERM
    ) || is_circuit_breaker_error(e)
}

pub(crate) fn handle_empty_walk(o: &CliOptions, cfg: Option<&ProjectConfig>) -> OptExit {
    if !(o.walked && o.files.is_empty()) {
        return Ok(None);
    }
    match CiSession::start_if(CiSession::is_requested(o), o, cfg)? {
        Some(ci) => ci.finish(o).map(Some),
        None => Ok(Some(RunExit::Code(EXIT_OK))),
    }
}

#[inline]
pub(crate) fn batch_phys(b: &OwnedBatch, r: usize) -> usize {
    b.sel.as_ref().map_or(r, |s| s[r] as usize)
}

pub(crate) fn batch_row_struct(batch: &OwnedBatch, r: usize, names: &[String]) -> ScalarValue {
    let p = batch_phys(batch, r);
    ScalarValue::Struct(
        batch
            .columns
            .iter()
            .enumerate()
            .map(|(ci, c)| {
                let n = names
                    .get(ci)
                    .cloned()
                    .unwrap_or_else(|| format!("col_{ci}"));
                (n.into_boxed_str(), c.slice_row_typed_scalar(p))
            })
            .collect(),
    )
}

pub(crate) fn source_err_with_snippet(
    f: &str,
    raw: &[u8],
    e: SourceError,
    hint: Option<String>,
) -> E {
    if let Some(off) = e.offset {
        return format_parse_error(
            f,
            raw,
            usize::try_from(off).unwrap_or(raw.len()),
            &e.message,
            hint,
        );
    }
    let err = E::rt_at(f, e);
    match hint {
        Some(h) => err.with_hint(h),
        None => err,
    }
}

pub(crate) fn input_files(o: &CliOptions) -> Vec<Option<&str>> {
    if o.files.is_empty() {
        if o.walked { Vec::new() } else { vec![None] }
    } else {
        o.files.iter().map(|s| Some(s.as_str())).collect()
    }
}

pub(crate) fn emit_bytes(
    o: &CliOptions,
    p: Option<&str>,
    b: &[u8],
    out: &mut OutWriter,
) -> OptExit {
    if o.in_place {
        let path = p.ok_or_else(|| E::usage("stury: --in-place requires a file path"))?;
        write_in_place_atomic(path, b)?;
        return Ok(None);
    }
    match out.write_all(b).and_then(|()| out.maybe_flush()) {
        Ok(()) => Ok(None),
        Err(e) => map_write_err(WriteError::Io(e)).map(Some),
    }
}

pub(crate) fn exit_status(es: bool, em: u64, tr: Option<bool>) -> u8 {
    if !es {
        return EXIT_OK;
    }
    match tr {
        None if em == 0 => EXIT_NO_OUTPUT,
        Some(false) => EXIT_FALSE_OR_DIRTY,
        _ => EXIT_OK,
    }
}

pub(crate) fn finish_out(out: &mut OutWriter, es: bool, em: u64, tr: Option<bool>) -> Res {
    if let Err(e) = out.flush_final() {
        return map_write_err(WriteError::Io(e));
    }
    Ok(RunExit::Code(exit_status(es, em, tr)))
}

#[inline]
pub(crate) fn sf(k: &str, v: ScalarValue) -> (Box<str>, ScalarValue) {
    (Box::from(k), v)
}
#[inline]
pub(crate) fn ss(k: &str, v: impl Into<String>) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::Utf8(v.into()))
}
#[inline]
pub(crate) fn su(k: &str, v: u64) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::UInt64(v))
}
#[inline]
pub(crate) fn sb(k: &str, v: bool) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::Bool(v))
}
#[inline]
pub(crate) fn s_obj(fields: Vec<(Box<str>, ScalarValue)>) -> ScalarValue {
    ScalarValue::Struct(fields)
}

/// Fluent builder for `ScalarValue::Struct` JSON/CLI report objects.
#[derive(Default)]
pub(crate) struct Obj(Vec<(Box<str>, ScalarValue)>);
impl Obj {
    pub(crate) fn new() -> Self {
        Self(Vec::new())
    }
    pub(crate) fn s(mut self, k: &str, v: impl Into<String>) -> Self {
        self.0.push(ss(k, v));
        self
    }
    pub(crate) fn u(mut self, k: &str, v: u64) -> Self {
        self.0.push(su(k, v));
        self
    }
    pub(crate) fn b(mut self, k: &str, v: bool) -> Self {
        self.0.push(sb(k, v));
        self
    }
    pub(crate) fn f(mut self, k: &str, v: ScalarValue) -> Self {
        self.0.push(sf(k, v));
        self
    }
    pub(crate) fn list(self, k: &str, xs: Vec<ScalarValue>) -> Self {
        self.f(k, ScalarValue::List(xs))
    }
    pub(crate) fn strs(self, k: &str, xs: impl IntoIterator<Item = impl Into<String>>) -> Self {
        self.list(
            k,
            xs.into_iter()
                .map(|s| ScalarValue::Utf8(s.into()))
                .collect(),
        )
    }
    pub(crate) fn opt_s(self, k: &str, v: &str) -> Self {
        if v.is_empty() { self } else { self.s(k, v) }
    }
    pub(crate) fn opt_u(self, k: &str, v: Option<u64>) -> Self {
        match v {
            Some(n) => self.u(k, n),
            None => self,
        }
    }
    pub(crate) fn when(self, cond: bool, f: impl FnOnce(Self) -> Self) -> Self {
        if cond { f(self) } else { self }
    }
    pub(crate) fn build(self) -> ScalarValue {
        ScalarValue::Struct(self.0)
    }
}

pub(crate) struct StrErr(pub(crate) String);
impl From<SourceError> for StrErr {
    fn from(e: SourceError) -> Self {
        Self(e.to_string())
    }
}

pub(crate) enum ReadLineOutcome {
    Eof,
    Line(Vec<u8>),
    TooLarge,
}

enum ReadLineInto {
    Eof,
    Line,
    TooLarge,
}

fn read_bounded_line_into<R: BufRead>(
    r: &mut R,
    out: &mut Vec<u8>,
    max_bytes: usize,
    drain_on_overflow: bool,
) -> io::Result<ReadLineInto> {
    out.clear();
    let (mut too_large, mut pending_cr) = (false, false);
    let done = |tl| {
        if tl {
            ReadLineInto::TooLarge
        } else {
            ReadLineInto::Line
        }
    };
    loop {
        let avail = match r.fill_buf() {
            Ok([]) => {
                if pending_cr {
                    out.clear();
                    return Ok(ReadLineInto::TooLarge);
                }
                return Ok(if out.is_empty() && !too_large {
                    ReadLineInto::Eof
                } else {
                    done(too_large)
                });
            }
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::Interrupted && !cancel::is_cancelled() => continue,
            Err(e) => return Err(e),
        };
        let nl = memchr::memchr(b'\n', avail);
        let plen = nl.unwrap_or(avail.len());
        if !too_large {
            if pending_cr {
                if nl == Some(0) {
                    r.consume(1);
                    return Ok(ReadLineInto::Line);
                }
                if !drain_on_overflow {
                    out.clear();
                    return Ok(ReadLineInto::TooLarge);
                }
                pending_cr = false;
                too_large = true;
                out.clear();
            } else {
                let slice = &avail[..plen];
                let slice = if nl.is_some() {
                    slice.strip_suffix(b"\r").unwrap_or(slice)
                } else {
                    slice
                };
                if out.len().saturating_add(slice.len()) > max_bytes {
                    if nl.is_none()
                        && slice.last() == Some(&b'\r')
                        && out.len().saturating_add(slice.len() - 1) == max_bytes
                    {
                        out.extend_from_slice(&slice[..slice.len() - 1]);
                        pending_cr = true;
                    } else if !drain_on_overflow {
                        return Ok(ReadLineInto::TooLarge);
                    } else {
                        too_large = true;
                        out.clear();
                    }
                } else {
                    out.extend_from_slice(slice);
                }
            }
        }
        let len = avail.len();
        r.consume(nl.map_or(len, |i| i + 1));
        if nl.is_some() {
            if !too_large && plen == 0 && out.last() == Some(&b'\r') {
                out.pop();
            }
            return Ok(done(too_large));
        }
    }
}

/// Reads one `\n`-terminated line (stripping optional trailing `\r`), enforcing `max_bytes`
/// BEFORE buffering and returning `io::ErrorKind::Interrupted` immediately when cancelled.
pub(crate) fn read_bounded_line<R: BufRead>(
    r: &mut R,
    max_bytes: usize,
    drain_on_overflow: bool,
) -> io::Result<ReadLineOutcome> {
    let mut out = Vec::new();
    Ok(
        match read_bounded_line_into(r, &mut out, max_bytes, drain_on_overflow)? {
            ReadLineInto::Eof => ReadLineOutcome::Eof,
            ReadLineInto::TooLarge => ReadLineOutcome::TooLarge,
            ReadLineInto::Line => ReadLineOutcome::Line(out),
        },
    )
}

pub(crate) fn emit_scalar_report(o: &CliOptions, vals: &[ScalarValue]) -> Res {
    if let Some(super::args::OutputFormat::Format(out_f)) = o.to {
        super::out::check_binary_stdout_tty(o, out_f)?;
    }
    let mut out = OutWriter::for_options(o)?;
    let mut sink = super::render::SqValueSink::for_cli(o).map_err(E::use_err)?;
    let (mut em, mut tr) = (0u64, None);
    if let Err(e) = sink.emit_values(vals, &mut out, &mut em, &mut tr) {
        return map_write_err(e);
    }
    if let Err(e) = sink.finish(&mut out) {
        return map_write_err(e);
    }
    finish_out(&mut out, o.exit_status, em, tr)
}

pub(crate) fn into_ra(src: InputSource, mem: Option<usize>) -> Result<Arc<dyn ReadAt>, E> {
    into_ra_with_cancel(src, mem, cancel::token())
}

fn into_ra_with_cancel(
    src: InputSource,
    mem: Option<usize>,
    cancel_tok: &dyn CancelToken,
) -> Result<Arc<dyn ReadAt>, E> {
    match src {
        InputSource::Random { reader, .. } => {
            check_cancel_tok(cancel_tok)?;
            Ok(reader)
        }
        InputSource::Stream { .. } => Ok(Arc::new(OwnedReadAt::from_vec(
            src.read_all_bounded_with_cancel(mem, cancel_tok)?,
        ))),
    }
}

pub(crate) fn into_br(src: InputSource) -> Box<dyn ByteRead> {
    match src {
        InputSource::Random { reader, .. } => Box::new(ReadAtByteRead::new(reader)),
        InputSource::Stream { reader, .. } => Box::new(reader),
    }
}

fn normalize_line(raw: &[u8], ln: i64, blanks: bool) -> Option<&[u8]> {
    if !blanks {
        return Some(raw);
    }
    let s = if ln == 1 {
        raw.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(raw)
    } else {
        raw
    };
    (!s.iter().all(u8::is_ascii_whitespace)).then_some(s)
}

pub(crate) fn for_each_line(
    r: &mut dyn ByteRead,
    nm: &str,
    blanks: bool,
    mem: Option<usize>,
    mut f: impl FnMut(i64, &[u8]) -> OptExit,
) -> OptExit {
    let cap = mem.unwrap_or(usize::MAX);
    let buf_cap = cap.saturating_add(2).clamp(1, 64 * 1024);
    let mut br = BufReader::with_capacity(buf_cap, ByteReadToStd(r));
    let mut scratch = Vec::new();
    let mut ln = 0i64;
    let too_large = || E::rt_at(nm, format!("line exceeds --max-memory ({cap} bytes)"));
    loop {
        let fast_nl = loop {
            match br.fill_buf() {
                Ok([]) => return Ok(None),
                Ok(avail) => break memchr::memchr(b'\n', avail),
                Err(e) if e.kind() == io::ErrorKind::Interrupted && !cancel::is_cancelled() => {
                    continue;
                }
                Err(e) => return Err(map_stream_err(nm, IoError::from(e))),
            }
        };
        if let Some(nl) = fast_nl {
            if nl > cap {
                return Err(too_large());
            }
            ln += 1;
            let avail = br.buffer();
            let raw = avail[..nl].strip_suffix(b"\r").unwrap_or(&avail[..nl]);
            let Some(b) = normalize_line(raw, ln, blanks) else {
                br.consume(nl + 1);
                if (ln & 1023) == 0 {
                    cancel::check_cancelled()?;
                }
                continue;
            };
            let res = f(ln, b)?;
            br.consume(nl + 1);
            if let Some(ex) = res {
                return Ok(Some(ex));
            }
            continue;
        }
        match read_bounded_line_into(&mut br, &mut scratch, cap, false)
            .map_err(|e| map_stream_err(nm, IoError::from(e)))?
        {
            ReadLineInto::Eof => return Ok(None),
            ReadLineInto::TooLarge => return Err(too_large()),
            ReadLineInto::Line => {}
        }
        ln += 1;
        let Some(b) = normalize_line(&scratch, ln, blanks) else {
            continue;
        };
        if let Some(ex) = f(ln, b)? {
            return Ok(Some(ex));
        }
    }
}

pub(crate) fn jerr(f: &str, buf: &[u8], off: usize, k: impl Display, u: bool) -> E {
    let (l, c) = line_col(buf, off);
    let m = format!("stury: {f}:{l}:{c}: parse error: {k}");
    if u {
        E::usage(m)
    } else {
        E::parse_with_snippet(m, buf, off)
    }
}

pub(crate) fn jline_err(f: &str, ln: i64, b: &[u8], off: u64, k: impl Display) -> E {
    let (_, col) = line_col(b, off as usize);
    E::parse_with_snippet(
        format!("stury: {f}:{ln}:{col}: parse error: {k}"),
        b,
        off as usize,
    )
}

pub(crate) fn jopts(md: Option<usize>, tr: bool) -> fjson::ParseOptions {
    fjson::ParseOptions {
        max_depth: md.unwrap_or(10_000),
        allow_bom: false,
        allow_trailing: tr,
        ..Default::default()
    }
}

pub(crate) fn check_tape_node_cap(
    nm: &str,
    max_nodes: Option<usize>,
    tape: &TreeTape<'_>,
) -> Result<(), E> {
    if let Some(cap) = max_nodes
        && tape.nodes().len() > cap
    {
        return Err(E::rt_at(
            nm,
            format!(
                "node count ({}) exceeds --max-nodes ({cap})",
                tape.nodes().len()
            ),
        ));
    }
    Ok(())
}

pub(crate) fn for_each_json(
    raw: &[u8],
    f: &str,
    md: Option<usize>,
    mn: Option<usize>,
    u: bool,
    mut cb: impl FnMut(&[u8], &TreeTape<'_>, i64) -> OptExit,
) -> OptExit {
    let (body, po) = (
        raw.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(raw),
        jopts(md, true),
    );
    let (mut pos, mut sc, mut ln) = (0usize, 0usize, 1i64);
    while pos < body.len() {
        while pos < body.len() && body[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if pos >= body.len() {
            break;
        }
        let sl = &body[pos..];
        let t =
            fjson::build(sl, po).map_err(|e| jerr(f, body, pos + e.offset as usize, e.kind, u))?;
        check_tape_node_cap(f, mn, &t)?;
        ln += memchr::memchr_iter(b'\n', &body[sc..pos]).count() as i64;
        sc = pos;
        if let Some(ex) = cb(sl, &t, ln)? {
            return Ok(Some(ex));
        }
        pos = pos.saturating_add((t.root_close() as usize).max(1));
    }
    Ok(None)
}

/// Streaming RFC 7464 (`0x1E` record-separator) reader operating in O(record) memory.
pub(crate) fn for_each_rs_stream(
    r: &mut dyn ByteRead,
    nm: &str,
    mem: Option<usize>,
    skip_corrupt: bool,
    mut cb: impl FnMut(usize, usize, &[u8]) -> OptExit,
) -> OptExit {
    for_each_rs_stream_dyn(r, nm, mem, skip_corrupt, &mut cb)
}

#[inline(never)]
fn for_each_rs_stream_dyn(
    r: &mut dyn ByteRead,
    nm: &str,
    mem: Option<usize>,
    skip_corrupt: bool,
    cb: &mut dyn FnMut(usize, usize, &[u8]) -> OptExit,
) -> OptExit {
    let cap = mem.unwrap_or(usize::MAX);
    let (mut std_r, mut bom, mut bom_len) = (ByteReadToStd(r), [0u8; 3], 0usize);
    while bom_len < 3 {
        match read_retry(&mut std_r, &mut bom[bom_len..])
            .map_err(|e| map_stream_err(nm, IoError::from(e)))?
        {
            0 => break,
            n => bom_len += n,
        }
    }
    let skip = usize::from(bom_len == 3 && &bom == b"\xEF\xBB\xBF") * 3;
    let mut br = BufReader::new(io::Cursor::new(bom[skip..bom_len].to_vec()).chain(std_r));
    let (mut rec, mut started, mut rec_idx, mut cur_line, mut rec_start_line) =
        (Vec::new(), false, 0, 1, 1);
    let mut flush_rec = |rec: &mut Vec<u8>, start_line: usize| -> OptExit {
        if let Some(fi) = stury::formats::dispatch::is_truncated_rs_number(rec) {
            if skip_corrupt {
                let _ = writeln!(
                    io::stderr().lock(),
                    "stury: {nm}: skipping corrupt RFC 7464 record: truncated number without trailing whitespace"
                );
                rec.clear();
                return Ok(None);
            }
            let (dl, c) = line_col(rec, fi);
            return Err(E::parse_with_snippet(
                format!(
                    "stury: {nm}:{}:{c}: parse error: RFC 7464 truncated number without trailing whitespace",
                    start_line + dl - 1
                ),
                rec,
                fi,
            ));
        }
        let res = if !rec.iter().all(u8::is_ascii_whitespace) {
            rec_idx += 1;
            cb(rec_idx, start_line, rec)?
        } else {
            None
        };
        rec.clear();
        Ok(res)
    };
    loop {
        let slice = br
            .fill_buf()
            .map_err(|e| map_stream_err(nm, IoError::from(e)))?;
        if slice.is_empty() {
            break;
        }
        let rs_pos = memchr::memchr(0x1E, slice);
        let (chunk, consume) = (
            rs_pos.map_or(slice, |p| &slice[..p]),
            rs_pos.map_or(slice.len(), |p| p + 1),
        );
        if !started {
            if let Some(bad) = chunk
                .iter()
                .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
            {
                let (l, c) = line_col(chunk, bad);
                return Err(E::parse_with_snippet(
                    format!(
                        "stury: {nm}:{}:{c}: parse error: RFC 7464 must start with 0x1E",
                        cur_line + l - 1
                    ),
                    chunk,
                    bad,
                ));
            }
            cur_line += memchr::memchr_iter(b'\n', chunk).count();
            if rs_pos.is_some() {
                (started, rec_start_line) = (true, cur_line);
            }
            br.consume(consume);
            continue;
        }
        if rec.len().saturating_add(chunk.len()) > cap {
            return Err(E::rt_at(
                nm,
                format!("RFC 7464 record exceeds --max-memory ({cap} bytes)"),
            ));
        }
        rec.extend_from_slice(chunk);
        cur_line += memchr::memchr_iter(b'\n', chunk).count();
        br.consume(consume);
        if rs_pos.is_some() {
            if let Some(ex) = flush_rec(&mut rec, rec_start_line)? {
                return Ok(Some(ex));
            }
            rec_start_line = cur_line;
        }
    }
    if started && !rec.is_empty() {
        flush_rec(&mut rec, rec_start_line)
    } else {
        Ok(None)
    }
}

pub(crate) fn is_table(f: F) -> bool {
    f.caps().flags.contains(C::READ_TABLE)
        && !matches!(f, F::Ndjson | F::Rfc7464 | F::Logfmt | F::Markdown)
}

pub(crate) fn is_table_for(f: F, o: &CliOptions) -> bool {
    is_table(f) || (f == F::Markdown && o.md_view.is_some())
}

fn dsv_delim(o: &CliOptions, fmt: F) -> u8 {
    o.delimiter
        .unwrap_or(if fmt == F::Tsv { b'\t' } else { b',' })
}

fn dsv_screen_opts(o: &CliOptions, fmt: F, count_good: bool) -> DsvScreenOpts {
    DsvScreenOpts {
        delim: dsv_delim(o, fmt),
        quote: o.quote.unwrap_or(b'"'),
        comment: o.comment,
        has_header: o.header.unwrap_or(true),
        ragged: o.ragged,
        count_good,
    }
}

enum DocW {
    Src(SourceError),
    Cli(E),
    Stop(RunExit),
}
impl From<SourceError> for DocW {
    fn from(e: SourceError) -> Self {
        Self::Src(e)
    }
}

pub(crate) fn has_xml_opts(o: &CliOptions) -> bool {
    !o.xml_arrays.is_empty() || o.xml_mixed.is_some() || o.xml_with_attrs
}

fn xml_read_opts(o: &CliOptions) -> XmlReadOptions {
    let mut xo = XmlReadOptions {
        arrays: o.xml_arrays.clone(),
        mixed_mode: o.xml_mixed.unwrap_or_default(),
        with_attrs: o.xml_with_attrs || !o.xml_arrays.is_empty(),
        ..Default::default()
    };
    if let Some(d) = o.max_depth {
        xo.max_depth = d;
    }
    xo
}

pub(crate) fn has_sheet_read_opts(o: &CliOptions) -> bool {
    o.all_sheets
        || o.header_row.is_some()
        || o.values_only
        || o.fill_merged
        || o.skip_hidden_sheets
        || o.skip_hidden_rows
        || o.skip_hidden_cols
}

fn sheet_limits_from_cli(o: &CliOptions) -> SheetLimits {
    let mut limits = SheetLimits::default();
    if let Some(cap) = o.max_memory {
        limits.max_uncompressed_bytes = limits.max_uncompressed_bytes.min(cap);
        limits.max_dense_cells = limits.max_dense_cells.min((cap / 8).max(64));
        limits.max_repeat_cells = limits.max_repeat_cells.min(limits.max_dense_cells);
    }
    limits
}

pub(crate) fn sheet_read_opts(
    o: &CliOptions,
    reader: Option<&SheetReader<'_>>,
) -> SheetReadOptions {
    let sheet = if o.all_sheets {
        SheetSelector::All
    } else if let Some(r) = reader {
        r.select_sheet(o.sheet.as_deref())
    } else {
        o.sheet.as_deref().map_or(SheetSelector::First, |s| {
            s.parse::<usize>()
                .map_or_else(|_| SheetSelector::Name(s.to_owned()), SheetSelector::Index)
        })
    };
    let limits = sheet_limits_from_cli(o);
    SheetReadOptions {
        sheet,
        has_header: o.header.unwrap_or(!o.no_header()),
        header_row: o.header_row,
        evaluate_formulas: o.eval_formulas,
        values_only: o.values_only,
        fill_merged: o.fill_merged,
        skip_hidden_sheets: o.skip_hidden_sheets,
        skip_hidden_rows: o.skip_hidden_rows,
        skip_hidden_cols: o.skip_hidden_cols,
        limits,
        ..Default::default()
    }
}

pub(crate) fn parse_custom_doc_scalar(
    raw: &[u8],
    fmt: F,
    nm: &str,
    o: &CliOptions,
) -> Result<Option<ScalarValue>, E> {
    if fmt == F::Xml && has_xml_opts(o) {
        let (tape, _) = parse_xml_tape(raw, &xml_read_opts(o)).map_err(|e| E::rt_at(nm, e))?;
        return Ok(Some(apply_dups_to_scalar(tape.to_scalar(0), o.dups, nm)?));
    }
    if matches!(fmt, F::Xlsx | F::Ods)
        && (o.no_header() || o.sheet.is_some() || o.eval_formulas || has_sheet_read_opts(o))
    {
        let limits = sheet_limits_from_cli(o);
        let r = SheetReader::open_with_limits(raw, limits).map_err(|e| E::rt_at(nm, e))?;
        let tape = r
            .to_tree_tape(&sheet_read_opts(o, Some(&r)))
            .map_err(|e| E::rt_at(nm, e))?;
        return Ok(Some(tape.to_scalar(0)));
    }
    Ok(None)
}

fn load_proto_bundle(
    proto_file: &str,
    max_memory: Option<usize>,
    ws_jail: Option<&JailedWorkspace>,
    cancel_tok: &dyn CancelToken,
) -> Result<(String, Vec<(String, String)>), E> {
    cancel::check_cancel_tok(cancel_tok)?;
    use super::io::{canonicalize_no_verbatim, has_uri_scheme};
    use super::jail::{JailError, JailPolicy};
    use std::collections::BTreeSet;
    use std::path::{Component, Path};

    const MAX_PROTO_IMPORTS: usize = 64;
    const MAX_PROTO_QUEUE: usize = 256;
    const MAX_PROTO_TOTAL_BYTES: usize = 16 * 1024 * 1024;

    let cap = max_memory
        .unwrap_or(MAX_PROTO_TOTAL_BYTES)
        .min(MAX_PROTO_TOTAL_BYTES);
    let import_policy = JailPolicy {
        allow_intra_symlinks: false,
        block_sensitive: ws_jail.is_some(),
        require_relative: true,
    };

    let sanitize_jailed =
        |msg: String| -> String { ws_jail.map_or(msg.clone(), |ws| ws.sanitize_msg(msg)) };

    let (root_canon, base_canon, display_label, base_jail) = if let Some(ws) = ws_jail {
        let map_ws_err = |e: JailError| match e {
            JailError::TooLarge(m) => E::runtime(format!("stury: --proto: {}", sanitize_jailed(m))),
            other => E::usage(format!(
                "stury: --proto: {}",
                sanitize_jailed(other.to_string())
            )),
        };
        let root_canon = ws
            .resolve_existing(proto_file, JailPolicy::STRICT)
            .map_err(map_ws_err)?;
        let display_label = root_canon
            .strip_prefix(ws.canon_root())
            .ok()
            .map(|r| r.to_string_lossy().replace('\\', "/"))
            .unwrap_or_else(|| String::from("<proto>"));
        let base_canon = root_canon
            .parent()
            .unwrap_or_else(|| ws.canon_root())
            .to_path_buf();
        let base_jail = JailedWorkspace::from_canon_and_raw(base_canon.clone(), None);
        (root_canon, base_canon, display_label, base_jail)
    } else {
        let root_path = Path::new(proto_file);
        let root_name = root_path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| {
                E::usage(format!(
                    "stury: --proto '{}': not a regular file",
                    root_path.display()
                ))
            })?;
        let base_dir = root_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let base_canon = canonicalize_no_verbatim(base_dir).map_err(|err| {
            E::usage(format!(
                "stury: --proto '{}': failed to canonicalize base directory '{}': {err}",
                root_path.display(),
                base_dir.display()
            ))
        })?;
        let base_jail = JailedWorkspace::from_canon_and_raw(base_canon.clone(), None);
        let root_canon = base_jail
            .resolve_existing(root_name, import_policy)
            .map_err(|e| match e {
                JailError::TooLarge(m) => {
                    E::runtime(format!("stury: --proto '{}': {m}", root_path.display()))
                }
                other => E::usage(format!("stury: --proto '{}': {other}", root_path.display())),
            })?;
        (
            root_canon,
            base_canon,
            root_path.display().to_string(),
            base_jail,
        )
    };

    let map_jerr = |e: JailError| match e {
        JailError::TooLarge(m) => E::runtime(format!(
            "stury: --proto '{display_label}': {}",
            sanitize_jailed(m)
        )),
        other => E::usage(format!(
            "stury: --proto '{display_label}': {}",
            sanitize_jailed(other.to_string())
        )),
    };
    let read_utf8 = |canon: &Path, label: &str, limit: usize| -> Result<String, E> {
        let reader_jail = ws_jail.unwrap_or(&base_jail);
        let read_policy = if ws_jail.is_some() {
            JailPolicy::STRICT
        } else {
            import_policy
        };
        let bytes = reader_jail
            .read_resolved_capped_with_policy(canon, label, limit as u64, read_policy)
            .map_err(map_jerr)?;
        String::from_utf8(bytes)
            .map_err(|_| E::usage(format!("stury: --proto '{label}': invalid UTF-8")))
    };

    let root_src = read_utf8(&root_canon, &display_label, cap)?;

    let mut total = root_src.len();
    let mut visited_canon = BTreeSet::from([root_canon]);
    let mut seen_raw = BTreeSet::new();
    let mut imports = Vec::new();
    let mut queue = Vec::new();
    extract_proto_imports(&root_src, &mut queue, MAX_PROTO_QUEUE)?;

    while let Some(imp) = queue.pop() {
        check_cancel_tok(cancel_tok)?;
        if !seen_raw.insert(imp.clone()) {
            continue;
        }
        if has_uri_scheme(&imp) {
            return Err(E::usage(format!(
                "stury: --proto '{display_label}': disallowed import path '{imp}'"
            )));
        }
        let canon = base_jail
            .resolve_existing(&imp, import_policy)
            .map_err(map_jerr)?;
        if let Some(ws) = ws_jail {
            ws.check_sensitive_rel(&canon, &imp).map_err(map_jerr)?;
        }
        if !visited_canon.insert(canon.clone()) {
            continue;
        }
        if imports.len() >= MAX_PROTO_IMPORTS {
            return Err(E::runtime("stury: --proto: too many imported files"));
        }
        let src = read_utf8(&canon, &imp, cap.saturating_sub(total))?;
        total = total.saturating_add(src.len());
        extract_proto_imports(&src, &mut queue, MAX_PROTO_QUEUE)?;
        let norm_key = canon
            .strip_prefix(&base_canon)
            .ok()
            .and_then(|rel| {
                rel.components()
                    .filter_map(|c| match c {
                        Component::Normal(seg) => Some(seg.to_str()),
                        _ => None,
                    })
                    .collect::<Option<Vec<_>>>()
                    .map(|parts| parts.join("/"))
            })
            .unwrap_or(imp);
        imports.push((norm_key, src));
    }

    Ok((root_src, imports))
}

fn extract_proto_imports(src: &str, out: &mut Vec<String>, max_queue: usize) -> Result<(), E> {
    let found =
        stury::formats::protobuf::extract_proto_imports(src, max_queue.saturating_sub(out.len()))
            .map_err(|err| E::runtime(format!("stury: --proto: {err}")))?;
    out.extend(found);
    Ok(())
}

pub(crate) fn load_proto_read_options(
    proto_file: &str,
    proto_message: Option<String>,
    max_memory: Option<usize>,
    ws_jail: Option<&JailedWorkspace>,
    cancel_tok: &dyn CancelToken,
) -> Result<(stury::ProtoReadOptions, usize), E> {
    let (schema, imports) = load_proto_bundle(proto_file, max_memory, ws_jail, cancel_tok)?;
    let total_bytes = imports
        .iter()
        .fold(schema.len(), |acc, (_, s)| acc.saturating_add(s.len()));
    let mut resolver = stury::formats::protobuf::MapProtoResolver::new();
    for (k, v) in &imports {
        resolver.insert(k.clone(), v.clone());
    }
    let root_key = std::path::Path::new(proto_file)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(proto_file);
    let mut po = stury::ProtoReadOptions::default();
    po.message = proto_message;
    if let Ok(parsed) =
        stury::formats::protobuf::parse_proto(&schema, Some((root_key, &mut resolver)))
    {
        po = po.with_parsed_schema(Arc::new(parsed));
    } else {
        po.schema = schema;
        po.imports = imports;
    }
    Ok((po, total_bytes))
}

pub(crate) fn read_opts_from_cli(o: &CliOptions) -> Result<ReadOptions, E> {
    read_opts_from_cli_with_proto(o, None, None, cancel::token())
}

fn read_opts_from_cli_with_proto(
    o: &CliOptions,
    jail: Option<&JailedWorkspace>,
    preloaded_proto: Option<&stury::ProtoReadOptions>,
    cancel_tok: &dyn CancelToken,
) -> Result<ReadOptions, E> {
    let proto = if let Some(po) = preloaded_proto {
        Some(Box::new(po.clone()))
    } else if let Some(path) = o.proto_file.as_deref() {
        let (po, _) = load_proto_read_options(
            path,
            o.proto_message.clone(),
            o.max_memory,
            jail,
            cancel_tok,
        )?;
        Some(Box::new(po))
    } else {
        None
    };
    let mut ro = ReadOptions::default();
    ro.delimiter = o.delimiter;
    ro.max_depth = o.max_depth;
    ro.max_nodes = o.max_nodes;
    ro.sheet = o.sheet.clone();
    ro.eval_formulas = o.eval_formulas;
    ro.dotenv_expand = o.expand_env;
    ro.csv_header = o.header;
    ro.csv_quote = o.quote;
    ro.csv_all_strings = o.all_strings;
    ro.csv_comment = o.comment;
    ro.yaml_schema = o.yaml_schema.map(stury::formats::yaml::YamlSchema::to_u8);
    ro.duplicates = Some(super::transform::yaml_dup_u8(o.dups));
    ro.logfmt_mode = o.logfmt_mode;
    ro.md_view = o.md_view.map(stury::formats::markdown::MarkdownView::as_u8);
    ro.proto = proto;
    Ok(ro)
}

pub(crate) fn with_tape<R>(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ctx: Option<&str>,
    ro: &ReadOptions,
    f: impl FnOnce(&TreeTape<'_>) -> Result<R, E>,
) -> Result<R, E> {
    if !fmt.caps().flags.contains(C::READ_TREE) {
        let m = match ctx {
            Some(l) => format!(
                "stury: --{l} does not support input format '{}'",
                fmt.name()
            ),
            None => format!("stury: unsupported input format '{}'", fmt.name()),
        };
        return Err(E::usage(m));
    }
    with_doc_tape::<R, DocW>(raw, fmt, ro, |t, _| f(t).map_err(DocW::Cli)).map_err(|e| match e {
        DocW::Src(s) => source_err_with_snippet(nm, raw, s, None),
        DocW::Cli(c) => c,
        DocW::Stop(_) => unreachable!(),
    })
}

pub(crate) fn for_each_doc(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ro: &ReadOptions,
    mut f: impl FnMut(&TreeTape<'_>) -> OptExit,
) -> OptExit {
    match for_each_doc_tape::<DocW>(raw, fmt, ro, |t, _| {
        f(t).map_err(DocW::Cli)?
            .map_or(Ok(()), |ex| Err(DocW::Stop(ex)))
    }) {
        Ok(()) => Ok(None),
        Err(DocW::Stop(e)) => Ok(Some(e)),
        Err(DocW::Src(s)) => Err(source_err_with_snippet(nm, raw, s, None)),
        Err(DocW::Cli(c)) => Err(c),
    }
}

#[derive(Clone, Copy)]
pub(crate) struct DocCtx<'a>(pub(crate) &'a str, pub(crate) i64, pub(crate) i64);

pub(crate) enum Item<'a> {
    Raw(&'a str),
    Json(&'a [u8], &'a TreeTape<'a>),
    Scalar(ScalarValue),
    Table(Arc<dyn TableSource>),
    Doc(&'a [u8], F),
}

fn mem_limit_err(used: usize, limit: usize) -> E {
    E::runtime(format!(
        "stury: memory limit exceeded while buffering inputs ({used} > {limit} bytes)"
    ))
    .with_hint("pass --max-memory <bytes> to raise the cap")
}

fn push_bounded_scalar(
    out: &mut Vec<ScalarValue>,
    used: &mut usize,
    cap: Option<usize>,
    sv: ScalarValue,
) -> Result<(), E> {
    if let Some(limit) = cap {
        *used = used.saturating_add(sv.heap_size());
        if *used > limit {
            return Err(mem_limit_err(*used, limit));
        }
    }
    out.push(sv);
    Ok(())
}

fn check_pushed_range(rows: &[ScalarValue], used: &mut usize, cap: Option<usize>) -> Result<(), E> {
    let Some(limit) = cap else { return Ok(()) };
    let mut scratch = Vec::new();
    for sv in rows {
        *used = used.saturating_add(sv.heap_size_and_nodes_with_scratch(&mut scratch).0);
        if *used > limit {
            return Err(mem_limit_err(*used, limit));
        }
    }
    Ok(())
}

pub(crate) fn scan_table_bounded(
    tbl: &dyn TableSource,
    ex: &dyn Executor,
    lbl: &str,
    out: &mut Vec<ScalarValue>,
    used: &mut usize,
    cap: Option<usize>,
) -> Result<(), E> {
    let schema_cols = tbl.table_schema().columns;
    let has_hidden = schema_cols.iter().any(|c| c.hidden);
    let (proj_opt, names): (Option<Vec<usize>>, Vec<String>) = if has_hidden {
        let mut idx = Vec::with_capacity(schema_cols.len());
        let mut nms = Vec::with_capacity(schema_cols.len());
        for (i, c) in schema_cols.into_iter().enumerate() {
            if !c.hidden {
                idx.push(i);
                nms.push(c.name);
            }
        }
        (Some(idx), nms)
    } else {
        (None, schema_cols.into_iter().map(|c| c.name).collect())
    };
    let ms = tbl
        .open_source(proj_opt.as_deref(), &[], None, None, ex, cancel::token())
        .map_err(|e| map_engine_err(lbl, e))?;
    let schema = ms.schema().to_vec();
    if let Some(mut cursor) = ms.into_cursor() {
        let mut batch = OwnedBatch::new_with_schema(&schema, stury::model::columnar::BATCH_SIZE);
        while cursor
            .next_batch(&mut batch, cancel::token())
            .map_err(|e| map_engine_err(lbl, EngineError::Source(e)))?
        {
            let start = out.len();
            for r in 0..batch.len() {
                out.push(batch_row_struct(&batch, r, &names));
            }
            check_pushed_range(&out[start..], used, cap)?;
        }
        return Ok(());
    }
    let bs = tbl
        .scan(proj_opt.as_deref(), &[], ex, cancel::token())
        .map_err(|e| map_engine_err(lbl, e))?;
    for b in &bs {
        let start = out.len();
        for r in 0..b.len() {
            out.push(batch_row_struct(b, r, &names));
        }
        check_pushed_range(&out[start..], used, cap)?;
    }
    Ok(())
}

pub(crate) fn collect_inputs(
    o: &CliOptions,
    ex: &LazyExecutor,
    pt: Option<&PrimaryTable>,
    cfg: Option<&ProjectConfig>,
) -> Result<Vec<ScalarValue>, E> {
    let (mut out, mut u) = (Vec::new(), o.clone());
    let (mut used, cap) = (0usize, o.max_memory);
    u.slurp = false;
    let _ = drive_inputs(&u, ex, pt, false, cfg, |it, ctx| {
        match it {
            Item::Raw(s) => {
                push_bounded_scalar(&mut out, &mut used, cap, ScalarValue::Utf8(s.to_owned()))?
            }
            Item::Json(_, t) => push_bounded_scalar(&mut out, &mut used, cap, t.to_scalar(0))?,
            Item::Scalar(s) => push_bounded_scalar(&mut out, &mut used, cap, s)?,
            Item::Table(t) => {
                scan_table_bounded(t.as_ref(), ex.select(None), ctx.0, &mut out, &mut used, cap)?
            }
            Item::Doc(raw, f) => {
                let eff = resolve_opt_for_file(o, cfg, (ctx.0 != "<stdin>").then_some(ctx.0));
                if let Some(sc) = parse_custom_doc_scalar(raw, f, ctx.0, &eff)? {
                    push_bounded_scalar(&mut out, &mut used, cap, sc)?;
                } else {
                    for_each_doc(raw, f, ctx.0, &read_opts_from_cli(&eff)?, |t| {
                        push_bounded_scalar(&mut out, &mut used, cap, t.to_scalar(0))?;
                        Ok(None)
                    })?;
                }
            }
        }
        Ok(None)
    })?;
    Ok(out)
}

fn emit_json_item(
    dups: CliDupsPolicy,
    nm: &str,
    fidx: i64,
    ln: i64,
    raw: &[u8],
    t: &TreeTape<'_>,
    visit: &mut dyn FnMut(Item<'_>, DocCtx<'_>) -> OptExit,
) -> OptExit {
    if dups != CliDupsPolicy::Default {
        visit(
            Item::Scalar(apply_dups_to_scalar(t.to_scalar(0), dups, nm)?),
            DocCtx(nm, fidx, ln),
        )
    } else {
        visit(Item::Json(raw, t), DocCtx(nm, fidx, ln))
    }
}

pub(crate) fn drive_inputs(
    o: &CliOptions,
    ex: &LazyExecutor,
    pt: Option<&PrimaryTable>,
    ndjson_tbl: bool,
    cfg: Option<&ProjectConfig>,
    mut visit: impl FnMut(Item<'_>, DocCtx<'_>) -> OptExit,
) -> OptExit {
    drive_inputs_dyn(o, ex, pt, ndjson_tbl, cfg, &mut visit)
}

#[inline(never)]
fn drive_inputs_dyn(
    o: &CliOptions,
    ex: &LazyExecutor,
    pt: Option<&PrimaryTable>,
    ndjson_tbl: bool,
    cfg: Option<&ProjectConfig>,
    visit: &mut dyn FnMut(Item<'_>, DocCtx<'_>) -> OptExit,
) -> OptExit {
    let files = input_files(o);
    let first = files.first().copied().flatten().unwrap_or("<stdin>");
    if o.raw_input {
        if o.slurp {
            let mut all = String::new();
            for f in &files {
                let raw = open_input_cli(*f, o)?.read_all_bounded(o.max_memory)?;
                all.push_str(&String::from_utf8_lossy(&raw));
            }
            return visit(Item::Raw(&all), DocCtx(first, 0, 1));
        }
        for (fi, f) in files.iter().enumerate() {
            let src = open_input_cli(*f, o)?;
            let nm = src.name().to_owned();
            if let Some(e) =
                for_each_line(&mut *into_br(src), &nm, false, o.max_memory, |ln, b| {
                    visit(
                        Item::Raw(&String::from_utf8_lossy(b)),
                        DocCtx(&nm, fi as i64, ln),
                    )
                })?
            {
                return Ok(Some(e));
            }
        }
        return Ok(None);
    }
    if o.slurp {
        return visit(
            Item::Scalar(ScalarValue::List(collect_inputs(o, ex, pt, cfg)?)),
            DocCtx(first, 0, 1),
        );
    }
    if let Some(p) = pt
        && p.from_stdin
        && is_table_for(p.fmt, o)
    {
        return visit(Item::Table(Arc::clone(&p.table)), DocCtx("<stdin>", 0, 1));
    }
    let mut qg = QuarantineGuard::open_if_enabled(o)?;
    for (fi, fp) in files.iter().enumerate() {
        let fidx = fi as i64;
        if fi == 0
            && let Some(p) = pt
            && !p.from_stdin
            && (is_table_for(p.fmt, o) || (ndjson_tbl && p.fmt == F::Ndjson))
        {
            if let Some(e) = visit(
                Item::Table(Arc::clone(&p.table)),
                DocCtx(fp.unwrap_or("<stdin>"), 0, 1),
            )? {
                return Ok(Some(e));
            }
            continue;
        }
        let eff = resolve_opt_for_file(o, cfg, *fp);
        let mut src = open_input_cli(*fp, &eff)?;
        let (nm, fmt, sniff) = (
            src.name().to_owned(),
            src.detect_format(eff.from, *fp),
            src.sniff_info().cloned(),
        );
        let exit = match fmt {
            F::Ndjson => {
                let (po, mut rows, mut dec) = (
                    jopts(eff.max_depth, false),
                    None::<Vec<ScalarValue>>,
                    !ndjson_tbl,
                );
                #[allow(clippy::too_many_arguments)]
                fn dispatch_ndjson(
                    rows: &mut Option<Vec<ScalarValue>>,
                    dec: &mut bool,
                    nm: &str,
                    fidx: i64,
                    ln: i64,
                    line: &[u8],
                    t: &TreeTape<'_>,
                    dups: CliDupsPolicy,
                    visit: &mut dyn FnMut(Item<'_>, DocCtx<'_>) -> OptExit,
                ) -> OptExit {
                    if !*dec {
                        *dec = true;
                        if line.iter().find(|c| !c.is_ascii_whitespace()) == Some(&b'{') {
                            *rows = Some(Vec::new());
                        }
                    }
                    if let Some(a) = rows.as_mut() {
                        let sc = t.to_scalar(0);
                        a.push(if dups != CliDupsPolicy::Default {
                            apply_dups_to_scalar(sc, dups, nm)?
                        } else {
                            sc
                        });
                        Ok(None)
                    } else {
                        emit_json_item(dups, nm, fidx, ln, line, t, visit)
                    }
                }
                let res = for_each_line(&mut *into_br(src), &nm, true, eff.max_memory, |ln, b| {
                    cancel::check_cancelled()?;
                    if let Some(ref mut g) = qg {
                        return Ok(screen_ndjson_line(
                            b,
                            ln,
                            &nm,
                            po,
                            eff.max_nodes,
                            true,
                            g,
                            |ok_b, tape| {
                                dispatch_ndjson(
                                    &mut rows,
                                    &mut dec,
                                    &nm,
                                    fidx,
                                    ln,
                                    ok_b,
                                    tape.expect("build_tape=true"),
                                    eff.dups,
                                    visit,
                                )
                            },
                        )?
                        .flatten());
                    }
                    let t = fjson::build(b, po).map_err(|e| {
                        if cancel::is_cancelled() {
                            cancel::cancelled_error()
                        } else {
                            jline_err(&nm, ln, b, e.offset, e.kind)
                        }
                    })?;
                    check_tape_node_cap(&nm, eff.max_nodes, &t)?;
                    dispatch_ndjson(&mut rows, &mut dec, &nm, fidx, ln, b, &t, eff.dups, visit)
                })?;
                match (res, rows) {
                    (Some(e), _) => Some(e),
                    (None, Some(a)) => {
                        visit(Item::Scalar(ScalarValue::List(a)), DocCtx(&nm, fidx, 1))?
                    }
                    (None, None) => None,
                }
            }
            F::Rfc7464 => {
                let po = jopts(eff.max_depth, false);
                for_each_rs_stream(
                    &mut *into_br(src),
                    &nm,
                    eff.max_memory,
                    true,
                    |ri, _, seg| match fjson::build(seg, po) {
                        Ok(t) => {
                            check_tape_node_cap(&nm, eff.max_nodes, &t)?;
                            emit_json_item(eff.dups, &nm, fidx, ri as i64, seg, &t, visit)
                        }
                        Err(e) => {
                            let _ = writeln!(
                                io::stderr().lock(),
                                "stury: {nm}: skipping corrupt RFC 7464 record: {}",
                                e.kind
                            );
                            Ok(None)
                        }
                    },
                )?
            }
            f if is_table_for(f, &eff) && !(matches!(f, F::Xlsx | F::Ods) && eff.all_sheets) => {
                visit(
                    Item::Table(table_source_from_input(src, f, &eff, qg.as_mut())?),
                    DocCtx(&nm, fidx, 1),
                )?
            }
            F::Json => {
                let raw = src.read_all_bounded(eff.max_memory)?;
                for_each_json(
                    &raw,
                    &nm,
                    eff.max_depth,
                    eff.max_nodes,
                    false,
                    |s, t, ln| emit_json_item(eff.dups, &nm, fidx, ln, s, t, visit),
                )
                .map_err(|err| {
                    match auto_detect_hint(sniff.as_ref(), eff.from, &raw, fmt) {
                        Some(h) => err.with_hint(h),
                        None => err,
                    }
                })?
            }
            f => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, *fp, f, &eff)?;
                if let Some(sc) = parse_custom_doc_scalar(&raw, f, &nm, &eff)? {
                    visit(Item::Scalar(sc), DocCtx(&nm, fidx, 1))?
                } else if eff.dups != CliDupsPolicy::Default {
                    let docs =
                        parse_docs_with_dups(&raw, f, &nm, &read_opts_from_cli(&eff)?, eff.dups)?;
                    let mut exit = None;
                    for (di, sc) in docs.into_iter().enumerate() {
                        if let Some(ex) = visit(Item::Scalar(sc), DocCtx(&nm, fidx, di as i64 + 1))?
                        {
                            exit = Some(ex);
                            break;
                        }
                    }
                    exit
                } else {
                    visit(Item::Doc(&raw, f), DocCtx(&nm, fidx, 1))?
                }
            }
        };
        if exit.is_some() {
            finish_qg(&mut qg)?;
            return Ok(exit);
        }
    }
    finish_qg(&mut qg)?;
    Ok(None)
}

pub(crate) fn scan_table_to_scalar_rows(
    tbl: &dyn TableSource,
    ex: &dyn Executor,
    lbl: &str,
    out: &mut Vec<ScalarValue>,
) -> Result<(), E> {
    let mut used = 0;
    scan_table_bounded(tbl, ex, lbl, out, &mut used, None)
}

pub(crate) fn emit_analyze(o: &CliOptions, lbl: &str, d: &str, t0: Instant) {
    if o.explain_analyze {
        let _ = writeln!(
            io::stderr().lock(),
            "== {lbl} Analyze ==\n{d} wall_ms={:.3}",
            t0.elapsed().as_secs_f64() * 1000.0
        );
    }
}

pub(crate) fn existing_file_filter_hint(o: &CliOptions, flt: &str) -> Option<String> {
    (o.filter_file.is_none() && o.files.is_empty() && Path::new(flt).is_file()).then(|| {
        format!("'{flt}' is an existing file; pass a filter before the file (e.g. stury '.' {flt}) or use -f {flt} for a script file")
    })
}

pub(crate) fn cross_dialect_hint(o: &CliOptions, src: &str, current: QueryLang) -> Option<String> {
    if let Some(h) = existing_file_filter_hint(o, src) {
        return Some(h);
    }
    if o.explicit_lang {
        return None;
    }
    if current == QueryLang::Jq {
        let t = src.trim();
        if !t.is_empty() && t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            const SUBS: &[&str] = &[
                "validate",
                "fmt",
                "edit",
                "diff",
                "rewrite",
                "merge",
                "inspect",
                "outline",
                "anonymize",
                "synth",
                "pipeline",
                "schema",
                "db",
                "config",
                "completions",
                "help",
                "repl",
                "serve",
                "mcp",
                "lsp",
            ];
            if let Some(sub) = stury::lang::did_you_mean(t, SUBS.iter().copied()) {
                return Some(match o.files.first() {
                    Some(f) => {
                        format!("did you mean the '{sub}' subcommand (e.g. stury {sub} {f})?")
                    }
                    None => {
                        format!("did you mean the '{sub}' subcommand (e.g. stury {sub} --help)?")
                    }
                });
            }
            if !o.files.is_empty() {
                return Some(format!(
                    "'{t}' is not a recognized subcommand (run 'stury --help' for subcommands, or pass --jq if this is a jq filter)"
                ));
            }
        }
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
    } else if current == QueryLang::Jq
        && (t.starts_with("for ")
            || t.starts_with("from ")
            || t.starts_with("input.")
            || t.starts_with("input[")
            || t.starts_with("check ")
            || t.starts_with("check{")
            || t.starts_with("update ")
            || t.starts_with("update{")
            || t.starts_with("shape ")
            || t.starts_with("let ")
            || (t.starts_with("def ") && t.contains('=')))
    {
        "expression looks like sq; pass --sq (or set defaults.query_lang = \"sq\" in stury.toml)"
    } else if current == QueryLang::Sq
        && (t == "."
            || t.starts_with(".[]")
            || t.starts_with(".[")
            || (t.starts_with('.') && b1_alpha)
            || t.contains("| select(")
            || t.starts_with("map("))
    {
        "expression looks like jq; pass --jq"
    } else {
        return None;
    };
    Some(msg.to_owned())
}

pub(crate) fn resolve_filter(o: &CliOptions) -> Result<(String, String), E> {
    if let Some(ref fp) = o.filter_file {
        return Ok((read_text_file(fp, o.max_memory)?, fp.clone()));
    }
    if let Some(ref flt) = o.filter {
        return Ok((flt.clone(), "<top-level>".into()));
    }
    if o.files.is_empty()
        && !o.null_input
        && io::stdin().is_terminal()
        && io::stdout().is_terminal()
    {
        return Err(E::usage(
            "stury: no filter or input provided (run 'stury --help' for usage)",
        ));
    }
    let id = o.lang.default_identity().ok_or_else(|| {
        E::usage(format!(
            "stury: --{} requires a filter/grammar argument",
            o.lang.name()
        ))
    })?;
    Ok((id.into(), "<default>".into()))
}

fn make_query_options(o: &CliOptions) -> QueryOptions {
    let mut qo = QueryOptions::default();
    qo.engine.hash_seed = stury::host::os_seed();
    qo.sql.null_missing_columns = o.null_missing_columns;
    qo.xpath_ns = o.xpath_ns.clone();
    if let Some(d) = o.max_depth {
        qo.sql.max_depth = d.min(stury::lang::sql::MAX_SQL_DEPTH);
    }
    if let Some(m) = o.max_memory {
        #[cfg(not(target_family = "wasm"))]
        let spill_io: Option<Arc<dyn stury::host::SpillIo>> =
            Some(Arc::new(stury::host::TempSpillIo::in_temp_dir(
                (m as u64).saturating_mul(16).max(512 * 1024 * 1024),
            )));
        #[cfg(target_family = "wasm")]
        let spill_io = qo.engine.spill_io;
        qo.engine = EngineConfig {
            memory_limit: m,
            spill_io,
            ..qo.engine
        };
    }
    qo
}

pub(crate) fn make_engine(o: &CliOptions) -> QueryEngine {
    QueryEngine::new().with_options(make_query_options(o))
}

fn parse_jscalars(b: &[u8], n: &str, u: bool) -> Result<Vec<ScalarValue>, E> {
    let mut out = Vec::new();
    for_each_json(b, n, None, None, u, |_, t, _| {
        out.push(t.to_scalar(0));
        Ok(None)
    })?;
    Ok(out)
}

type ResolvedBindings = (Vec<(String, ScalarValue)>, Vec<ScalarValue>);

pub(crate) fn resolve_bindings(o: &CliOptions) -> Result<ResolvedBindings, E> {
    let mut named: Vec<(String, ScalarValue)> = Vec::new();
    let one = |raw: &str, ctx: &str, err: String| -> Result<ScalarValue, E> {
        let mut vs = parse_jscalars(raw.as_bytes(), ctx, true)?;
        (vs.len() == 1)
            .then(|| vs.remove(0))
            .ok_or_else(|| E::usage(err))
    };
    for b in &o.bindings {
        let (k, v) = match b {
            ArgBinding::Str(k, v) => (k.clone(), ScalarValue::Utf8(v.clone())),
            ArgBinding::Json(k, raw) => (
                k.clone(),
                one(
                    raw,
                    &format!("--argjson {k}"),
                    format!("stury: --argjson {k}: expected a single JSON value"),
                )?,
            ),
            ArgBinding::RawFile(k, p) => (
                k.clone(),
                ScalarValue::Utf8(read_text_file(p, o.max_memory)?),
            ),
            ArgBinding::SlurpFile(k, p) => (
                k.clone(),
                ScalarValue::List(parse_jscalars(
                    read_text_file(p, o.max_memory)?.as_bytes(),
                    p,
                    true,
                )?),
            ),
        };
        if let Some(s) = named.iter_mut().find(|(n, _)| n == &k) {
            s.1 = v;
        } else {
            named.push((k, v));
        }
    }
    let mut pos: Vec<ScalarValue> = o
        .positional_args
        .iter()
        .cloned()
        .map(ScalarValue::Utf8)
        .collect();
    for raw in &o.positional_jsonargs {
        pos.push(one(
            raw,
            "--jsonargs",
            format!("stury: --jsonargs: invalid JSON value '{raw}'"),
        )?);
    }
    Ok((named, pos))
}

fn load_table_with_format(
    p: &str,
    f: Option<F>,
    o: &CliOptions,
) -> Result<(Arc<dyn TableSource>, F), E> {
    if super::db::is_dbsty_dir(p) {
        return Ok((super::db::load_dbsty_table(p, None)?, F::Sty));
    }
    let path_opt = (p != "-").then_some(p);
    let mut sub = o.clone();
    sub.from = f;
    let mut src = open_input_cli(path_opt, &sub)?;
    let fmt = src.detect_format(f, path_opt);
    let tbl = table_source_from_input(src, fmt, o, None)?;
    Ok((tbl, fmt))
}

pub(crate) fn load_table(p: &str, f: Option<F>, o: &CliOptions) -> Result<Arc<dyn TableSource>, E> {
    load_table_with_format(p, f, o).map(|(tbl, _)| tbl)
}

pub(crate) fn table_source_from_input(
    src: InputSource,
    fmt: F,
    o: &CliOptions,
    qg: Option<&mut QuarantineGuard>,
) -> Result<Arc<dyn TableSource>, E> {
    table_source_from_input_ex(src, fmt, o, qg, true)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn table_source_for_mode(
    src: InputSource,
    fmt: F,
    o: &CliOptions,
    mode: ReadMode,
    multi_doc: bool,
    jail: Option<&JailedWorkspace>,
    preloaded_proto: Option<&stury::ProtoReadOptions>,
    cancel_tok: &dyn CancelToken,
) -> Result<Arc<dyn TableSource>, E> {
    match mode {
        ReadMode::Rows => table_source_from_input_with_opts(
            src,
            fmt,
            o,
            None,
            true,
            multi_doc,
            jail,
            preloaded_proto,
            cancel_tok,
        ),
        ReadMode::Doc => match fmt {
            F::Parquet
            | F::Orc
            | F::ArrowIpc
            | F::Avro
            | F::Sty
            | F::Sqlite
            | F::Csv
            | F::Tsv
            | F::Xlsx
            | F::Ods => {
                let tbl = table_source_from_input_with_opts(
                    src,
                    fmt,
                    o,
                    None,
                    true,
                    multi_doc,
                    jail,
                    preloaded_proto,
                    cancel_tok,
                )?;
                Ok(Arc::new(DocTableSource::from_table_source(tbl)))
            }
            F::Json
            | F::Jsonc
            | F::Json5
            | F::Ndjson
            | F::Rfc7464
            | F::Logfmt
            | F::Yaml
            | F::Toml
            | F::Hcl
            | F::Xml
            | F::Html
            | F::Markdown
            | F::Ini
            | F::Dotenv
            | F::Properties
            | F::Lua
            | F::Cbor
            | F::MsgPack
            | F::Protobuf
            | F::Textproto
            | _ => {
                let nm = src.name().to_owned();
                let mut raw = src.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
                if jail.is_none() {
                    raw = maybe_expand_xinclude(
                        raw,
                        (nm != "<stdin>").then_some(nm.as_str()),
                        fmt,
                        o,
                    )?;
                }
                let ro = read_opts_from_cli_with_proto(o, jail, preloaded_proto, cancel_tok)?;
                let doc = DocTableSource::from_doc_bytes_with_options(
                    &raw, fmt, &ro, multi_doc, cancel_tok,
                )
                .map_err(|e| map_engine_err(&nm, e))?;
                Ok(Arc::new(doc))
            }
        },
        _ => table_source_from_input_with_opts(
            src,
            fmt,
            o,
            None,
            true,
            multi_doc,
            jail,
            preloaded_proto,
            cancel_tok,
        ),
    }
}

fn with_qg_or_local<T>(
    o: &CliOptions,
    qg: Option<&mut QuarantineGuard>,
    src: InputSource,
    f: impl FnOnce(InputSource, &mut QuarantineGuard) -> Result<T, E>,
) -> Result<Result<T, InputSource>, E> {
    let mut owned = if qg.is_none() {
        QuarantineGuard::open_if_enabled(o)?
    } else {
        None
    };
    let is_local = owned.is_some();
    let Some(guard) = qg.or(owned.as_mut()) else {
        return Ok(Err(src));
    };
    let res = f(src, guard)?;
    if is_local {
        guard.finish()?;
    }
    Ok(Ok(res))
}

pub(crate) fn table_source_from_input_ex(
    src: InputSource,
    fmt: F,
    o: &CliOptions,
    qg: Option<&mut QuarantineGuard>,
    dsv_count_good: bool,
) -> Result<Arc<dyn TableSource>, E> {
    table_source_from_input_with_opts(
        src,
        fmt,
        o,
        qg,
        dsv_count_good,
        true,
        None,
        None,
        cancel::token(),
    )
}

#[allow(clippy::too_many_arguments)]
fn table_source_from_input_with_opts(
    src: InputSource,
    fmt: F,
    o: &CliOptions,
    qg: Option<&mut QuarantineGuard>,
    dsv_count_good: bool,
    multi_doc: bool,
    jail: Option<&JailedWorkspace>,
    preloaded_proto: Option<&stury::ProtoReadOptions>,
    cancel_tok: &dyn CancelToken,
) -> Result<Arc<dyn TableSource>, E> {
    let nm = src.name().to_owned();
    let rt = |e: EngineError| E::rt_at(&nm, e);
    let ra = |s| into_ra_with_cancel(s, o.max_memory, cancel_tok);
    let owned_ra = |v| Arc::new(OwnedReadAt::from_vec(v)) as Arc<dyn ReadAt>;
    match fmt {
        F::Parquet | F::Orc | F::ArrowIpc | F::Avro | F::Sty | F::Logfmt | F::Sqlite => {
            let ro = read_opts_from_cli_with_proto(o, jail, preloaded_proto, cancel_tok)?;
            table_source_from_read_at(ra(src)?, fmt, &ro).map_err(rt)
        }
        F::Markdown => {
            let ro = read_opts_from_cli_with_proto(o, jail, preloaded_proto, cancel_tok)?;
            Ok(Arc::new(
                stury::ops::query::MarkdownTableSource::from_read_at_with_cancel(
                    ra(src)?,
                    &ro,
                    o.all_sheets,
                    cancel_tok,
                )
                .map_err(rt)?,
            ))
        }
        F::Xlsx | F::Ods => {
            let bytes = src.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
            let limits = sheet_limits_from_cli(o);
            let r = SheetReader::open_with_limits(&bytes, limits).map_err(|e| E::rt_at(&nm, e))?;
            let sopts = sheet_read_opts(o, Some(&r));
            if o.all_sheets {
                stury::ops::query::SheetTableSource::from_reader_all_sheets(
                    &r,
                    &sopts,
                    o.null_missing_columns,
                )
                .map_err(rt)
            } else {
                Ok(Arc::new(
                    stury::ops::query::SheetTableSource::from_reader(&r, &sopts).map_err(rt)?,
                ))
            }
        }
        F::Csv | F::Tsv => {
            let co = stury::formats::csv::CsvOptions {
                delimiter: o.delimiter.or((fmt == F::Tsv).then_some(b'\t')),
                quote: o.quote.unwrap_or(b'"'),
                has_header: o.header,
                reject_errors: !o.ragged,
                all_strings: o.all_strings,
                comment: o.comment,
                ..Default::default()
            };
            let reader = match with_qg_or_local(o, qg, src, |s, guard| {
                let raw = s.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
                screen_dsv_bytes(&raw, &nm, dsv_screen_opts(o, fmt, dsv_count_good), guard)
            })? {
                Ok(clean) => owned_ra(clean),
                Err(src) if o.dups == CliDupsPolicy::Refuse && co.has_header.unwrap_or(true) => {
                    let raw = src.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
                    check_dsv_duplicate_headers(
                        &raw,
                        dsv_delim(o, fmt),
                        co.quote,
                        co.comment,
                        &nm,
                    )?;
                    owned_ra(raw)
                }
                Err(src) => ra(src)?,
            };
            Ok(Arc::new(
                CsvTableSource::from_read_at_with_options(reader, co).map_err(rt)?,
            ))
        }
        F::Ndjson | F::Rfc7464 => {
            let reader = if fmt == F::Ndjson {
                match with_qg_or_local(o, qg, src, |s, guard| {
                    let raw = s.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
                    screen_ndjson_bytes(&raw, &nm, jopts(o.max_depth, false), o.max_nodes, guard)
                })? {
                    Ok(clean) => owned_ra(clean),
                    Err(src) => ra(src)?,
                }
            } else {
                ra(src)?
            };
            let ro = read_opts_from_cli_with_proto(o, jail, preloaded_proto, cancel_tok)?;
            table_source_from_read_at(reader, fmt, &ro).map_err(rt)
        }
        other => {
            let mut raw = src.read_all_bounded_with_cancel(o.max_memory, cancel_tok)?;
            if jail.is_none() {
                raw =
                    maybe_expand_xinclude(raw, (nm != "<stdin>").then_some(nm.as_str()), other, o)?;
            }
            if !other.caps().flags.contains(C::READ_TREE) {
                return Err(E::usage(format!(
                    "stury: unsupported input format '{}'",
                    other.name()
                )));
            }
            let ro = read_opts_from_cli_with_proto(o, jail, preloaded_proto, cancel_tok)?;
            enum MultiDocW {
                Src(SourceError),
                Cli(E),
                Stop,
            }
            impl From<SourceError> for MultiDocW {
                fn from(e: SourceError) -> Self {
                    Self::Src(e)
                }
            }
            let mut docs: Vec<Arc<dyn TableSource>> = Vec::new();
            let res = for_each_doc_tape::<MultiDocW>(&raw, other, &ro, |t, _| {
                check_cancel_tok(cancel_tok).map_err(MultiDocW::Cli)?;
                let b = BatchTableSource::from_tree_tape(t)
                    .map_err(|e| MultiDocW::Cli(E::rt_at(&nm, e)))?;
                docs.push(Arc::new(b));
                if !multi_doc {
                    return Err(MultiDocW::Stop);
                }
                Ok(())
            });
            match res {
                Ok(()) | Err(MultiDocW::Stop) => {}
                Err(MultiDocW::Src(s)) => return Err(source_err_with_snippet(&nm, &raw, s, None)),
                Err(MultiDocW::Cli(c)) => return Err(c),
            }
            match docs.len() {
                0 => Ok(Arc::new(BatchTableSource::new(
                    stury::lang::sql::TableSchema::from_pairs([(
                        "value",
                        stury::model::columnar::LogicalType::Variant,
                    )]),
                    Vec::new(),
                ))),
                1 => Ok(docs.pop().unwrap()),
                _ => Ok(Arc::new(UnionTableSource::new_raw(docs, true).map_err(rt)?)),
            }
        }
    }
}

pub(crate) fn prepare_engine(o: &CliOptions) -> Result<QueryEngine, E> {
    let (mut eng, (named, pos)) = (make_engine(o), resolve_bindings(o)?);
    for (k, v) in named {
        eng = eng.with_param(&k, v);
    }
    if o.args_mode_used || !pos.is_empty() {
        eng = eng.with_param("positional", ScalarValue::List(pos));
    }
    for w in &o.with_tables {
        let tbl: Arc<dyn TableSource> = if super::db::is_dbsty_dir(&w.path) {
            super::db::load_dbsty_table(&w.path, Some(&w.name))?
        } else {
            let (raw_tbl, fmt) = load_table_with_format(&w.path, w.format, o)?;
            if o.lang == QueryLang::Sql || o.subcommand == Subcommand::Repl {
                let disp = if w.path == "-" {
                    String::from("<stdin>")
                } else {
                    w.path.clone()
                };
                Arc::new(FileMetaTableSource::new(
                    disp,
                    fmt.name(),
                    raw_tbl,
                    o.with_filename,
                    false,
                    false,
                ))
            } else {
                raw_tbl
            }
        };
        eng = eng.with_table(&w.name, tbl);
    }
    Ok(eng)
}

pub(crate) struct PrimaryTable {
    pub(crate) table: Arc<dyn TableSource>,
    pub(crate) len: Option<u64>,
    pub(crate) fmt: F,
    pub(crate) from_stdin: bool,
}

pub(crate) struct DbAttachResult {
    pub(crate) eng: QueryEngine,
    pub(crate) remaining_files: Vec<String>,
    pub(crate) single_primary: Option<Arc<dyn TableSource>>,
    pub(crate) attached_any: bool,
}

pub(crate) fn attach_dbsty_files(
    o: &CliOptions,
    mut eng: QueryEngine,
) -> Result<DbAttachResult, E> {
    let (mut db_dirs, mut remaining_files) = (Vec::new(), Vec::with_capacity(o.files.len()));
    for fp in &o.files {
        if super::db::is_dbsty_dir(fp) {
            db_dirs.push(fp.as_str());
        } else {
            remaining_files.push(fp.clone());
        }
    }
    if db_dirs.is_empty() {
        return Ok(DbAttachResult {
            eng,
            remaining_files,
            single_primary: None,
            attached_any: false,
        });
    }
    let mut seen: std::collections::BTreeMap<String, &str> = o
        .with_tables
        .iter()
        .map(|w| (w.name.to_ascii_lowercase(), "--with"))
        .collect();
    let (mut total, mut last_src) = (0usize, None);
    for dir in db_dirs {
        let db = super::db::open_db(dir, false, false)?;
        let tx = Arc::new(db.begin_read().map_err(|e| E::rt_at(dir, e))?);
        for def in tx.tables() {
            if let Some(prev) = seen.insert(def.name.to_ascii_lowercase(), dir) {
                return Err(E::usage(format!(
                    "stury: duplicate table '{}' attached from '{dir}' (already registered by '{prev}')",
                    def.name
                )));
            }
            let src: Arc<dyn TableSource> = Arc::new(
                stury::ops::store::DbTableSource::from_read_tx(Arc::clone(&tx), &def.name)
                    .map_err(|e| E::rt_at(dir, e))?,
            );
            eng = eng.with_table(&def.name, Arc::clone(&src));
            (total, last_src) = (total + 1, Some(src));
        }
    }
    Ok(DbAttachResult {
        eng,
        single_primary: (remaining_files.is_empty() && total == 1)
            .then_some(last_src)
            .flatten(),
        remaining_files,
        attached_any: true,
    })
}

pub(crate) fn attach_sqlite_tables(o: &CliOptions, mut eng: QueryEngine) -> Result<QueryEngine, E> {
    if o.sheet.is_some() || o.files.len() != 1 || o.from.is_some_and(|f| f != F::Sqlite) {
        return Ok(eng);
    }
    let fp = &o.files[0];
    if super::db::is_dbsty_dir(fp) {
        return Ok(eng);
    }
    let file = match std::fs::File::open(fp) {
        Ok(f) => f,
        Err(_) => return Ok(eng),
    };
    if !file.metadata().is_ok_and(|m| m.is_file()) {
        return Ok(eng);
    }
    let ra: Arc<dyn ReadAt> = match stury::host::FileReadAt::from_file(file) {
        Ok(r) => Arc::new(r),
        Err(_) => return Ok(eng),
    };
    let mut magic = [0u8; 16];
    if ra.read_exact_at(0, &mut magic).is_err() || &magic != stury::formats::sqlite::SQLITE_MAGIC {
        return Ok(eng);
    }
    let db =
        stury::formats::sqlite::SqliteReader::open(Arc::clone(&ra)).map_err(|e| E::rt_at(fp, e))?;
    let header = *db.header();
    let max_pages = db.page_count();
    let existing: std::collections::BTreeSet<String> = o
        .with_tables
        .iter()
        .map(|w| w.name.to_ascii_lowercase())
        .collect();
    for tbl in db.tables().iter().filter(|t| !t.is_internal) {
        if existing.contains(&tbl.name.to_ascii_lowercase()) {
            continue;
        }
        let tbl_src: Arc<dyn TableSource> =
            Arc::new(stury::ops::query::SqliteTableSource::from_parts(
                Arc::clone(&ra),
                header,
                max_pages,
                tbl.clone(),
            ));
        eng = eng.with_table(&tbl.name, tbl_src);
    }
    Ok(eng)
}

fn wrap_union(
    mut sources: Vec<(String, &'static str, Arc<dyn TableSource>)>,
    with_filename: bool,
    null_missing: bool,
    attach_hidden_meta: bool,
) -> Result<Arc<dyn TableSource>, E> {
    if attach_hidden_meta {
        if sources.len() == 1 {
            let (file, fmt_name, tbl) = sources.pop().unwrap();
            Ok(Arc::new(FileMetaTableSource::new(
                file,
                fmt_name,
                tbl,
                with_filename,
                false,
                false,
            )))
        } else {
            Ok(Arc::new(
                UnionTableSource::new_with_meta(
                    sources,
                    FileMetaMode::attach(with_filename, false, false),
                    null_missing,
                )
                .map_err(E::rt)?,
            ))
        }
    } else if sources.len() == 1 && !with_filename {
        Ok(sources.pop().unwrap().2)
    } else if with_filename {
        let pairs = sources.into_iter().map(|(f, _, s)| (f, s)).collect();
        Ok(Arc::new(
            UnionTableSource::new(pairs, true, null_missing).map_err(E::rt)?,
        ))
    } else {
        let raw = sources.into_iter().map(|(_, _, s)| s).collect();
        Ok(Arc::new(
            UnionTableSource::new_raw(raw, null_missing).map_err(E::rt)?,
        ))
    }
}

pub(crate) fn probe_primary(
    o: &CliOptions,
    tab_only: bool,
    cfg: Option<&ProjectConfig>,
) -> Result<Option<PrimaryTable>, E> {
    if o.null_input || (tab_only && (o.raw_input || o.slurp)) {
        return Ok(None);
    }
    let attach_hidden_meta = o.lang == QueryLang::Sql;
    if !o.files.is_empty() {
        let (mut qg, mut sources) = (
            QuarantineGuard::open_if_enabled(o)?,
            Vec::with_capacity(o.files.len()),
        );
        let (mut total_len, mut first_len, mut first_fmt) = (0u64, None, F::Json);
        for (i, fp) in o.files.iter().enumerate() {
            let eff = resolve_opt_for_file(o, cfg, Some(fp));
            let mut src = open_input_cli(Some(fp), &eff)?;
            let (len, fmt) = (src.byte_len(), src.detect_format(eff.from, Some(fp)));
            if i == 0 {
                (first_len, first_fmt) = (len, fmt);
            }
            if tab_only {
                let starts_obj = matches!(&src, InputSource::Random { reader, .. } if peek_read_at(reader.as_ref(), 4096).ok()
                    .and_then(|h| h.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(&h).iter().find(|c| !c.is_ascii_whitespace()).copied()) == Some(b'{'));
                let ok_nd = fmt == F::Ndjson
                    && eff.dups == CliDupsPolicy::Default
                    && len.is_some_and(|l| eff.max_memory.is_none_or(|c| l < (c as u64) / 2))
                    && starts_obj;
                if !is_table_for(fmt, &eff) && !ok_nd {
                    return Ok(None);
                }
            }
            total_len = total_len.saturating_add(len.unwrap_or(0));
            let tbl = match table_source_from_input(src, fmt, &eff, qg.as_mut()) {
                Ok(t) => t,
                Err(_) if tab_only && fmt == F::Ndjson => return Ok(None),
                Err(e) => return Err(e),
            };
            let disp = if fp == "-" {
                String::from("<stdin>")
            } else {
                fp.clone()
            };
            sources.push((disp, fmt.name(), tbl));
        }
        finish_qg(&mut qg)?;
        let len = if sources.len() == 1 && !o.with_filename {
            first_len
        } else {
            Some(total_len)
        };
        let table = wrap_union(
            sources,
            o.with_filename,
            o.null_missing_columns,
            attach_hidden_meta,
        )?;
        return Ok(Some(PrimaryTable {
            table,
            len,
            fmt: first_fmt,
            from_stdin: false,
        }));
    }
    if !io::stdin().is_terminal() && (!tab_only || o.from.is_some_and(|f| is_table_for(f, o))) {
        let mut src = open_input_cli(None, o)?;
        let fmt = src.detect_format(o.from, None);
        if tab_only && !is_table_for(fmt, o) {
            return Ok(None);
        }
        let b = src.read_all_bounded(o.max_memory)?;
        if !b.is_empty() {
            let n = b.len() as u64;
            let owned = InputSource::Random {
                len: n,
                reader: Arc::new(OwnedReadAt::from_vec(b)),
                name: "<stdin>".into(),
                compression: stury::formats::detect::CompressionKind::None,
                sniff: None,
            };
            let tbl = table_source_from_input(owned, fmt, o, None)?;
            let table = wrap_union(
                vec![("<stdin>".into(), fmt.name(), tbl)],
                o.with_filename,
                o.null_missing_columns,
                attach_hidden_meta,
            )?;
            return Ok(Some(PrimaryTable {
                table,
                len: Some(n),
                fmt,
                from_stdin: true,
            }));
        }
    }
    Ok(None)
}

pub(crate) fn validate_one_file(
    o: &CliOptions,
    fp: Option<&str>,
    pool: &LazyExecutor,
    ro: &ReadOptions,
    qg: Option<&mut QuarantineGuard>,
) -> Result<(), E> {
    cancel::check_cancelled()?;
    let mut src = open_input_cli(fp, o)?;
    let (nm, ex, fmt, sniff) = (
        src.name().to_owned(),
        pool.select(src.byte_len()),
        src.detect_format(o.from, fp),
        src.sniff_info().cloned(),
    );
    if fmt == F::Ndjson && (qg.is_some() || matches!(src, InputSource::Stream { .. })) {
        let (po, mut qg) = (jopts(o.max_depth, false), qg);
        for_each_line(&mut *into_br(src), &nm, true, o.max_memory, |ln, b| {
            cancel::check_cancelled()?;
            if let Some(ref mut g) = qg {
                let _ = screen_ndjson_line(b, ln, &nm, po, o.max_nodes, false, g, |_, _| Ok(()))?;
            } else if o.max_nodes.is_some() || o.dups == CliDupsPolicy::Refuse {
                let t = fjson::build(b, po).map_err(|e| jline_err(&nm, ln, b, e.offset, e.kind))?;
                check_tape_node_cap(&nm, o.max_nodes, &t)?;
                check_tape_dups(&t, o.dups, &nm)?;
            } else {
                fjson::validate(b, po).map_err(|e| jline_err(&nm, ln, b, e.offset, e.kind))?;
            }
            Ok(None)
        })?;
        return Ok(());
    }
    if matches!(fmt, F::Csv | F::Tsv) {
        if let Some(guard) = qg {
            let raw = src.read_all_bounded(o.max_memory)?;
            let _ = screen_dsv_bytes(&raw, &nm, dsv_screen_opts(o, fmt, true), guard)?;
            return Ok(());
        }
        if o.ragged {
            table_source_from_input(src, fmt, o, None)?
                .scan(None, &[], ex, cancel::token())
                .map_err(|e| map_engine_err(&nm, e))?;
            return Ok(());
        }
    }
    if o.max_nodes.is_none()
        && o.max_memory.is_none()
        && o.dups == CliDupsPolicy::Default
        && qg.is_none()
        && !o.canonical_jcs
        && matches!(fmt, F::Ndjson | F::Rfc7464)
        && let InputSource::Random { ref reader, .. } = src
    {
        let po = fjson::ParseOptions {
            max_depth: o.max_depth.unwrap_or(10_000),
            ..Default::default()
        };
        let fr = if fmt == F::Ndjson {
            fjson::Framing::Ndjson
        } else {
            fjson::Framing::Rfc7464
        };
        match fjson::validate_stream_read_at(
            reader.as_ref(),
            fr,
            fjson::StreamOptions {
                parse: po,
                ..Default::default()
            },
            ex,
            cancel::token(),
        ) {
            Ok(_) => return Ok(()),
            Err(e) if cancel::is_source_cancelled(&e) => return Err(cancel::cancelled_error()),
            Err(e) if matches!(e.kind, stury::model::SourceErrorKind::Io(_)) => {
                return Err(map_source_err(&nm, e));
            }
            Err(e) => {
                if let Some(off) = e.offset
                    && let Ok(raw) = src.read_all_bounded(Some(64 * 1024 * 1024))
                {
                    let hint = auto_detect_hint(sniff.as_ref(), o.from, &raw, fmt);
                    let err = jerr(&nm, &raw, off as usize, &e.message, false);
                    return Err(match hint {
                        Some(h) => err.with_hint(h),
                        None => err,
                    });
                }
                return Err(map_source_err(&nm, e));
            }
        }
    }
    if o.max_nodes.is_none()
        && o.max_memory.is_none()
        && o.dups == CliDupsPolicy::Default
        && qg.is_none()
        && fmt == F::Markdown
        && let InputSource::Random { ref reader, .. } = src
    {
        let mut mo = stury::formats::markdown::MarkdownOptions::default();
        if let Some(d) = o.max_depth {
            mo.max_depth = d;
        }
        return stury::formats::markdown::validate_markdown_read_at(
            reader.as_ref(),
            &mo,
            cancel::token(),
        )
        .map_err(|e| {
            let se = stury::model::SourceError::from(e);
            if cancel::is_source_cancelled(&se) {
                cancel::cancelled_error()
            } else {
                map_source_err(&nm, se)
            }
        });
    }
    let raw = maybe_expand_xinclude(src.read_all_bounded(o.max_memory)?, fp, fmt, o)?;
    let hint = auto_detect_hint(sniff.as_ref(), o.from, &raw, fmt);
    let run_validate_bytes = |hint: Option<String>| {
        validate_bytes(&raw, fmt, ro, ex, cancel::token()).map_err(|e| {
            if cancel::is_source_cancelled(&e) {
                cancel::cancelled_error()
            } else {
                source_err_with_snippet(&nm, &raw, e, hint)
            }
        })
    };
    if o.dups != CliDupsPolicy::Default {
        if matches!(fmt, F::Csv | F::Tsv) {
            if o.dups == CliDupsPolicy::Refuse && o.header.unwrap_or(true) {
                check_dsv_duplicate_headers(
                    &raw,
                    dsv_delim(o, fmt),
                    o.quote.unwrap_or(b'"'),
                    o.comment,
                    &nm,
                )?;
            }
            return run_validate_bytes(hint);
        }
        if fmt.caps().flags.contains(C::READ_TREE) {
            validate_dups_bytes(&raw, fmt, &nm, ro, o.dups)?;
            if !(o.canonical_jcs && fmt == F::Json) {
                return Ok(());
            }
        }
    }
    if o.canonical_jcs && fmt == F::Json {
        use stury::formats::json::jcs::{JcsError, validate_jcs};
        let po = fjson::ParseOptions {
            max_depth: o.max_depth.unwrap_or(10_000),
            ..Default::default()
        };
        return validate_jcs(&raw, po).map_err(|e| match e {
            JcsError::NotCanonical { offset, message } => E::rt_at(
                &nm,
                format!("non-canonical JCS at byte {offset}: {message}"),
            ),
            JcsError::Parse(pe) => jerr(&nm, &raw, pe.offset as usize, pe.kind, false),
            JcsError::Write(we) => E::rt_at(&nm, we),
            other => E::rt_at(&nm, other),
        });
    }
    if o.max_nodes.is_none() && matches!(fmt, F::Json | F::Ndjson | F::Rfc7464) {
        let po = fjson::ParseOptions {
            max_depth: o.max_depth.unwrap_or(10_000),
            ..Default::default()
        };
        let r = if fmt == F::Json {
            fjson::validate_parallel(&raw, po, ex, cancel::token())
        } else {
            let fr = if fmt == F::Ndjson {
                fjson::Framing::Ndjson
            } else {
                fjson::Framing::Rfc7464
            };
            fjson::validate_stream(
                &raw,
                fr,
                fjson::StreamOptions {
                    parse: po,
                    ..Default::default()
                },
                ex,
                cancel::token(),
            )
            .map(|_| ())
        };
        return r.map_err(|e| {
            if cancel::is_cancelled() {
                return cancel::cancelled_error();
            }
            let err = jerr(&nm, &raw, e.offset as usize, e.kind, false);
            match hint {
                Some(h) => err.with_hint(h),
                None => err,
            }
        });
    }
    run_validate_bytes(hint)
}

pub(crate) fn run_validate(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if let Some(ex) = handle_empty_walk(o, cfg)? {
        return Ok(ex);
    }
    if !o.null_input && o.files.is_empty() && io::stdin().is_terminal() {
        let mut err = E::usage("stury: validate requires input file(s) or piped stdin");
        if cfg.is_some() {
            err =
                err.with_hint("pass '.' to validate the current directory using stury.toml rules");
        }
        return Err(err);
    }
    if o.explicit_lang {
        return Err(E::usage(format!(
            "stury: validate does not support --{} (use --sq for declarative checks)",
            o.lang.name()
        )));
    }
    let (pool, files) = (LazyExecutor::new(o.threads), input_files(o));
    let mut qg = QuarantineGuard::open_if_enabled(o)?;
    let mut ci = CiSession::start_if(CiSession::is_requested(o), o, cfg)?;
    let single_direct = ci.is_none() && files.len() <= 1;
    let (mut had_runtime, mut had_usage) = (false, false);
    for fp in files {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let target = fp.unwrap_or("<stdin>");
        if let Some(ref mut sess) = ci {
            sess.report.add_target(target);
        }
        if let Err(mut e) =
            validate_one_file(&eff, fp, &pool, &read_opts_from_cli(&eff)?, qg.as_mut())
        {
            if single_direct || is_fatal_batch_err(&e) {
                return Err(e);
            }
            if let Some(ref mut sess) = ci {
                sess.report
                    .push(CiFinding::syntax_error(target, &e.message, e.exit_code));
            } else {
                if !o.redact.is_empty() {
                    e.snippet = None;
                }
                if o.no_filename {
                    e.message = super::strip_diag_filename(&e.message, &o.files);
                }
                print_error(&e, o.color);
                if e.exit_code == EXIT_USAGE {
                    had_usage = true;
                } else {
                    had_runtime = true;
                }
            }
        }
    }
    finish_qg(&mut qg)?;
    if let Some(sess) = ci {
        return sess.finish(o);
    }
    Ok(RunExit::Code(if had_runtime {
        EXIT_RUNTIME
    } else if had_usage {
        EXIT_USAGE
    } else {
        EXIT_OK
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct OneByteRead<'a>(&'a [u8]);
    impl ByteRead for OneByteRead<'_> {
        fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
            if self.0.is_empty() || buf.is_empty() {
                return Ok(0);
            }
            buf[0] = self.0[0];
            self.0 = &self.0[1..];
            Ok(1)
        }
    }

    #[test]
    fn rfc7464_split_utf8_bom_and_truncated_number_recovery() {
        let data = b"\xEF\xBB\xBF\x1E123\x1E{\"ok\":1}\n";
        let mut r = OneByteRead(data);
        let mut seen = Vec::new();
        for_each_rs_stream(&mut r, "<test>", None, true, |idx, ln, rec| {
            seen.push((idx, ln, rec.to_vec()));
            Ok(None)
        })
        .unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].2, b"{\"ok\":1}\n");

        let mut r_strict = OneByteRead(data);
        assert!(
            for_each_rs_stream(&mut r_strict, "<test>", None, false, |_, _, _| Ok(None)).is_err()
        );
    }

    #[test]
    fn proto_bundle_import_jail_comments_and_canonical_dedup() {
        let dir = crate::cli::test_util::TempDir::new("proto_jail");
        let common = dir.join("common.proto");
        std::fs::write(
            &common,
            "syntax = \"proto3\";\nmessage Common { int32 id = 1; }\n",
        )
        .unwrap();
        let main = dir.join("main.proto");
        // Block comment hides fake import; tab/no-space & duplicate canonical spelling dedup cleanly.
        std::fs::write(
            &main,
            "syntax = \"proto3\";\n/* import \"../evil.proto\"; */\nimport\t\"./common.proto\"; import\"common.proto\";\nmessage Main { Common c = 1; }\n",
        )
        .unwrap();
        let (main_src, imports) =
            load_proto_bundle(main.to_str().unwrap(), None, None, cancel::token()).unwrap();
        assert_eq!(
            imports.len(),
            1,
            "expected unique canonical file stored once: {imports:?}"
        );
        let mut resolver = stury::formats::protobuf::MapProtoResolver::new();
        for (k, v) in imports {
            resolver.insert(k, v);
        }
        assert!(
            stury::formats::protobuf::parse_proto(&main_src, Some(("<root>", &mut resolver)))
                .is_ok()
        );

        // Flooding 120+ distinct alias spellings must still store only 1 copy of the file.
        let mut flood = String::from("syntax = \"proto3\";\n");
        for i in 0..120usize {
            let dots = "./".repeat(i + 1);
            flood.push_str(&format!("import \"{dots}common.proto\";\n"));
        }
        flood.push_str("message Flood { Common c = 1; }\n");
        let flood_path = dir.join("flood.proto");
        std::fs::write(&flood_path, &flood).unwrap();
        let (flood_src, flood_imports) = load_proto_bundle(
            flood_path.to_str().unwrap(),
            Some(32_768),
            None,
            cancel::token(),
        )
        .unwrap();
        assert_eq!(flood_imports.len(), 1, "alias flood must not duplicate src");
        let mut flood_resolver = stury::formats::protobuf::MapProtoResolver::new();
        for (k, v) in flood_imports {
            resolver.insert(k.clone(), v.clone());
            flood_resolver.insert(k, v);
        }
        assert!(
            stury::formats::protobuf::parse_proto(
                &flood_src,
                Some(("<root>", &mut flood_resolver))
            )
            .is_ok()
        );

        // Intra-jail symlink inside base_canon must be rejected before canonicalize().
        #[cfg(unix)]
        {
            let link_path = dir.join("link_common.proto");
            std::os::unix::fs::symlink(&common, &link_path).unwrap();
            let sym_main = dir.join("sym_main.proto");
            std::fs::write(
                &sym_main,
                "syntax = \"proto3\";\nimport \"link_common.proto\";\nmessage M { Common c = 1; }\n",
            )
            .unwrap();
            assert!(
                load_proto_bundle(sym_main.to_str().unwrap(), None, None, cancel::token()).is_err(),
                "expected intra-jail symlink import to be rejected"
            );
            assert!(
                load_proto_bundle(link_path.to_str().unwrap(), None, None, cancel::token())
                    .is_err(),
                "expected symlink root --proto to be rejected"
            );
        }

        // Parent traversal import must be rejected explicitly.
        let bad = dir.join("bad.proto");
        std::fs::write(&bad, "syntax = \"proto3\";\nimport \"../escape.proto\";\n").unwrap();
        assert!(load_proto_bundle(bad.to_str().unwrap(), None, None, cancel::token()).is_err());

        // Jailed workspace blocks transitive sensitive imports like `.git/config` and hides host path.
        let git_dir = dir.join(".git");
        std::fs::create_dir_all(&git_dir).unwrap();
        std::fs::write(git_dir.join("config"), "syntax = \"proto3\";\n").unwrap();
        let sens = dir.join("sens.proto");
        std::fs::write(&sens, "syntax = \"proto3\";\nimport \".git/config\";\n").unwrap();
        let ws = JailedWorkspace::from_root(&dir);
        let sens_err =
            load_proto_bundle("sens.proto", None, Some(&ws), cancel::token()).unwrap_err();
        assert!(
            sens_err.message.contains("sensitive"),
            "expected sensitive dir rejection: {}",
            sens_err.message
        );
        assert!(
            !sens_err
                .message
                .contains(ws.canon_root().to_string_lossy().as_ref()),
            "must not leak host workspace path: {}",
            sens_err.message
        );

        // Missing root --proto must error in read_opts_from_cli (never silently fall back).
        let o = CliOptions {
            proto_file: Some(dir.join("missing.proto").to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert!(read_opts_from_cli(&o).is_err());
    }
}
