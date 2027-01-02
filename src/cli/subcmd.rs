//! `fmt`, `diff`, and `merge` CLI subcommands wired onto `formats::dispatch`, `stury::convert`,
//! and `ops::diff`.

#![forbid(unsafe_code)]

use std::fmt::{Display, Write as _};
use std::io::{self, IsTerminal, Write};
use std::sync::{Arc, Mutex};

use stury::engine::{EngineError, PipelineGraph, Sink, WriterBatchSink};
use stury::formats::dispatch::{ReadOptions, for_each_doc_tape, with_doc_tape};
use stury::host::{ByteWrite, IoError, NoopClock, OwnedReadAt};
use stury::model::columnar::ScalarValue;
use stury::model::facts::FactMask;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::ops::diff::{ConflictKind, DiffOp, DiffValue};

use super::RunExit;
use super::args::{CliDupsPolicy, CliFactsPolicy as FP, CliOptions, OutputFormat};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, format_unified_diff};
use super::highlight::maybe_highlight_output;
use super::input::{
    Obj, Res, emit_bytes, has_sheet_read_opts, has_xml_opts, input_files, jopts, map_write_err,
    parse_custom_doc_scalar, read_opts_from_cli, scan_table_to_scalar_rows, ss, su,
    table_source_from_input,
};
use super::io::{InputSource, LazyExecutor, open_input_cli, refuse_compressed_in_place};
#[cfg(not(target_family = "wasm"))]
use super::io::{detect_format_from_path, open_input_raw, write_in_place_atomic};
use super::out::{
    OutWriter, build_write_options_for, check_binary_stdout_tty, compact_json_scalar,
    has_sheet_write_opts, is_batch_only, is_table_output, make_cli_batch_writer,
    make_cli_tree_writer, make_cli_tree_writer_with_ro, resolve_diff_color, resolve_stdout_color,
    table_style,
};
use super::quarantine::{QuarantineGuard, screen_ndjson_bytes};
use super::render::write_scalars_as_table;
use super::report_ci::CiFinding;
use super::table::write_scalars_as_display_table_styled;
use super::transform::{
    REDACTED, any_pointer_matches, apply_dups_to_diff_value, compile_redact_pointers,
    diff_to_merge_patch, parse_docs_with_dups, redact_scalar,
};
use super::xinclude::maybe_expand_xinclude;

struct SharedWrite<W>(Arc<Mutex<W>>);

#[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
fn encode_json_to_bin<'a, S: stury::model::DemandSink, E: Into<stury::model::SourceError>>(
    body: &'a [u8],
    is_ndjson: bool,
    jopts: stury::formats::json::ParseOptions,
    mut sink: S,
    mut reset: impl FnMut(&mut S, &'a [u8]),
    finish: impl FnOnce(S) -> Result<Vec<u8>, E>,
) -> Result<Vec<u8>, stury::model::SourceError> {
    if is_ndjson {
        let mut pos = 0usize;
        while pos < body.len() {
            let e = memchr::memchr(b'\n', &body[pos..]).map_or(body.len(), |i| pos + i);
            let rec = body[pos..e].strip_suffix(b"\r").unwrap_or(&body[pos..e]);
            if !rec
                .iter()
                .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
            {
                reset(&mut sink, rec);
                stury::formats::json::parse(rec, &mut sink, jopts)?;
            }
            pos = e + usize::from(e < body.len());
        }
    } else {
        stury::formats::json::parse(body, &mut sink, jopts)?;
    }
    finish(sink).map_err(Into::into)
}

#[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
fn encode_bin_from_json(
    body: &[u8],
    out_f: F,
    is_ndjson: bool,
    jopts: stury::formats::json::ParseOptions,
    sort_keys: bool,
) -> Result<Vec<u8>, stury::model::SourceError> {
    use stury::formats::cbor::{CborEncodeSink, CborWriteOptions};
    use stury::formats::msgpack::{MsgPackEncodeSink, MsgPackWriteOptions};

    let init: &[u8] = if is_ndjson { &[] } else { body };
    if out_f == F::Cbor {
        let opts = CborWriteOptions {
            deterministic: sort_keys,
            ..Default::default()
        };
        encode_json_to_bin(
            body,
            is_ndjson,
            jopts,
            CborEncodeSink::new(init, opts),
            CborEncodeSink::reset_for_next,
            CborEncodeSink::finish,
        )
    } else {
        let opts = MsgPackWriteOptions {
            sort_keys,
            ..Default::default()
        };
        encode_json_to_bin(
            body,
            is_ndjson,
            jopts,
            MsgPackEncodeSink::new(init, opts),
            MsgPackEncodeSink::reset_for_next,
            MsgPackEncodeSink::finish,
        )
    }
}

#[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
fn try_fast_binary_ndjson_fmt(
    raw: &[u8],
    in_f: F,
    out_f: F,
    o: &CliOptions,
    wo: &stury::model::write::WriteOptions,
    exec: &dyn stury::host::Executor,
) -> Result<Option<Vec<u8>>, stury::model::SourceError> {
    use stury::formats::cbor::{CborOptions, cbor_to_ndjson_parallel};
    use stury::formats::msgpack::{MsgPackOptions, msgpack_to_ndjson_parallel};

    if matches!(o.facts_policy, FP::Strict | FP::Warn) || o.max_nodes.is_some() || o.show_tags {
        return Ok(None);
    }
    if matches!(in_f, F::MsgPack | F::Cbor) && out_f == F::Ndjson {
        if wo.sort_keys
            || wo.ascii
            || wo.color
            || wo.raw_output
            || wo.join_output
            || wo.nul_terminated
            || !wo.compact
        {
            return Ok(None);
        }
        let mut out = Vec::with_capacity(raw.len().saturating_add(raw.len() >> 1));
        if in_f == F::MsgPack {
            let mut mopts = MsgPackOptions::default();
            if let Some(d) = o.max_depth {
                mopts.max_depth = d;
            }
            msgpack_to_ndjson_parallel(raw, mopts, exec, cancel::token(), &mut out)?;
        } else {
            let mut copts = CborOptions::default();
            if let Some(d) = o.max_depth {
                copts.max_depth = d;
            }
            cbor_to_ndjson_parallel(raw, copts, exec, cancel::token(), &mut out)?;
        }
        return Ok(Some(out));
    }
    if matches!(in_f, F::Ndjson | F::Json) && matches!(out_f, F::MsgPack | F::Cbor) {
        let mut jopts = stury::formats::json::ParseOptions::default();
        if let Some(d) = o.max_depth {
            jopts.max_depth = d;
        }
        let body = raw.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(raw);
        if in_f == F::Json {
            return encode_bin_from_json(body, out_f, false, jopts, wo.sort_keys).map(Some);
        }
        let w = exec.parallelism();
        if w <= 1 || body.len() < 64 * 1024 {
            return encode_bin_from_json(body, out_f, true, jopts, wo.sort_keys).map(Some);
        }
        let tgt = (body.len() / (w * 2)).clamp(32 * 1024, 512 * 1024);
        let (mut chunks, mut start) = (Vec::new(), 0usize);
        while start < body.len() {
            let next = (start + tgt).min(body.len());
            let end = if next >= body.len() {
                body.len()
            } else {
                memchr::memchr(b'\n', &body[next..]).map_or(body.len(), |i| next + i + 1)
            };
            chunks.push((start, end));
            start = end;
        }
        let mut out = Vec::with_capacity(body.len());
        for wave in chunks.chunks(w) {
            let slots: Vec<_> = wave.iter().map(|_| Mutex::new(None)).collect();
            exec.run_parallel(wave.len(), &|wid, active| {
                for tid in (wid..wave.len()).step_by(active.max(1)) {
                    let (s, e) = wave[tid];
                    let res = encode_bin_from_json(&body[s..e], out_f, true, jopts, wo.sort_keys);
                    *slots[tid].lock().unwrap_or_else(|e| e.into_inner()) = Some(res);
                }
            });
            for slot in slots {
                let buf = slot
                    .into_inner()
                    .unwrap_or_else(|e| e.into_inner())
                    .expect("worker wrote slot")?;
                out.extend_from_slice(&buf);
            }
        }
        return Ok(Some(out));
    }
    Ok(None)
}

impl<W> Clone for SharedWrite<W> {
    fn clone(&self) -> Self {
        Self(Arc::clone(&self.0))
    }
}

impl<W: ByteWrite + Send> ByteWrite for SharedWrite<W> {
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).write(buf)
    }
    fn write_all(&mut self, buf: &[u8]) -> Result<(), IoError> {
        self.0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .write_all(buf)
    }
    fn flush(&mut self) -> Result<(), IoError> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).flush()
    }
}

#[allow(clippy::too_many_arguments)]
fn stream_table_to_batch<W: ByteWrite + Send + 'static>(
    src: InputSource,
    in_f: F,
    out_f: F,
    o: &CliOptions,
    wo: stury::model::write::WriteOptions,
    ex: &LazyExecutor,
    dst: SharedWrite<W>,
    qg: Option<&mut QuarantineGuard>,
) -> Result<Option<RunExit>, E> {
    let (nm, len) = (src.name().to_owned(), src.byte_len());
    let (src, ndjson_fallback_src) =
        if in_f == F::Ndjson && matches!(out_f, F::Parquet | F::Orc | F::Avro) {
            match src {
                InputSource::Random {
                    len,
                    reader,
                    name,
                    compression,
                    sniff,
                } => (
                    InputSource::Random {
                        len,
                        reader: Arc::clone(&reader),
                        name: name.clone(),
                        compression,
                        sniff,
                    },
                    Some(InputSource::Random {
                        len,
                        reader,
                        name,
                        compression,
                        sniff: None,
                    }),
                ),
                other => {
                    let b = other.read_all_bounded(o.max_memory)?;
                    let ra: Arc<dyn stury::host::ReadAt> = Arc::new(OwnedReadAt::from_vec(b));
                    (
                        InputSource::Random {
                            len: ra.len(),
                            reader: Arc::clone(&ra),
                            name: nm.clone(),
                            compression: stury::formats::detect::CompressionKind::None,
                            sniff: None,
                        },
                        Some(InputSource::Random {
                            len: ra.len(),
                            reader: ra,
                            name: nm.clone(),
                            compression: stury::formats::detect::CompressionKind::None,
                            sniff: None,
                        }),
                    )
                }
            }
        } else {
            (src, None)
        };
    let tbl = table_source_from_input(src, in_f, o, qg)?;
    if let Some(fb_src) = ndjson_fallback_src
        && tbl.table_schema().columns.iter().any(|c| {
            matches!(
                c.logical_type.unwrap_dict(),
                stury::model::columnar::LogicalType::Variant
            )
        })
    {
        let raw = fb_src.read_all_bounded(o.max_memory)?;
        let ro = read_opts_from_cli(o)?;
        let docs = parse_docs_with_dups(&raw, in_f, &nm, &ro, o.dups)?;
        let mut w = dst.0.lock().unwrap_or_else(|e| e.into_inner());
        write_scalars_as_table(out_f, wo, docs, o, &mut *w).map_err(|e| E::rt_at(&nm, e))?;
        return Ok(None);
    }
    let exec = ex.select(len);
    let ms = tbl
        .open_source(None, &[], None, None, exec, cancel::token())
        .map_err(|e| {
            if cancel::is_engine_cancelled(&e) {
                cancel::cancelled_error()
            } else {
                E::rt_at(&nm, e)
            }
        })?;
    let cols = tbl.table_schema().columns;
    let names: Vec<String> = cols.iter().map(|c| c.name.clone()).collect();
    let schema = cols.into_iter().map(|c| c.logical_type).collect();
    let writer = make_cli_batch_writer(out_f, wo, o).map_err(|e| E::rt_at(&nm, e))?;
    let sink = WriterBatchSink::new(writer, dst, names, schema).into_parallel_sink();
    match PipelineGraph::new()
        .with_sink(Sink::Custom(sink))
        .execute_dag(&[ms.as_ref()], exec, cancel::token(), &NoopClock)
    {
        Ok(_) => Ok(None),
        Err(EngineError::Io(IoError::BrokenPipe)) => Ok(Some(RunExit::BrokenPipe)),
        Err(e) if cancel::is_engine_cancelled(&e) => Err(cancel::cancelled_error()),
        Err(e) => Err(E::rt_at(&nm, e)),
    }
}

fn capture_orig(
    src: InputSource,
    nm: &str,
    o: &CliOptions,
) -> Result<(InputSource, Option<Vec<u8>>), E> {
    if !(o.check || o.in_place || o.diff_preview) {
        return Ok((src, None));
    }
    let b = src.read_all_bounded(o.max_memory)?;
    let reader = Arc::new(OwnedReadAt::from_vec(b.clone()));
    let next = InputSource::Random {
        len: b.len() as u64,
        reader,
        name: nm.to_owned(),
        compression: stury::formats::detect::CompressionKind::None,
        sniff: None,
    };
    Ok((next, Some(b)))
}

type FormatOneResult = (Vec<u8>, Option<Vec<u8>>, FactMask);

fn format_one(
    src: InputSource,
    in_f: F,
    out_f: F,
    o: &CliOptions,
    ex: &LazyExecutor,
    qg: Option<&mut QuarantineGuard>,
) -> Result<FormatOneResult, E> {
    let (nm, len) = (src.name().to_owned(), src.byte_len());
    let (ff, tf) = (in_f.caps().flags, out_f.caps().flags);
    let wo = build_write_options_for(o, out_f);
    let at = |e: &dyn Display| E::rt_at(&nm, e);
    let md_table_view = in_f == F::Markdown && o.md_view.is_some();
    let custom_tbl = md_table_view
        || (matches!(in_f, F::Csv | F::Tsv)
            && (qg.is_some()
                || o.ragged
                || o.delimiter.is_some()
                || o.header.is_some()
                || o.quote.is_some()
                || o.all_strings
                || o.comment.is_some()));
    let sheet_to_batch = matches!(in_f, F::Xlsx | F::Ods)
        && !o.all_sheets
        && tf.contains(C::WRITE_BATCH)
        && (is_batch_only(out_f) || matches!(out_f, F::Ndjson | F::Rfc7464));
    let sheet_read_opts = matches!(in_f, F::Xlsx | F::Ods)
        && (o.no_header() || o.sheet.is_some() || o.eval_formulas || has_sheet_read_opts(o));
    let need_custom_tree = o.dups != CliDupsPolicy::Default
        || !o.redact.is_empty()
        || (out_f == F::Xml && o.xml_root.is_some())
        || (out_f == F::Json && o.canonical_jcs)
        || (out_f == F::Yaml && o.out_yaml_schema.or(o.yaml_schema).is_some())
        || (in_f == F::Xml && has_xml_opts(o))
        || (in_f == F::Protobuf && o.proto_file.is_some())
        || (out_f == F::Protobuf && o.proto_file.is_some())
        || (sheet_read_opts && !sheet_to_batch)
        || (matches!(out_f, F::Xlsx | F::Ods) && has_sheet_write_opts(o));
    let table_to_batch = ff.contains(C::READ_TABLE)
        && tf.contains(C::WRITE_BATCH)
        && out_f != F::Json
        && !need_custom_tree
        && (!(ff.contains(C::READ_TREE) && tf.contains(C::WRITE_TREE))
            || (in_f == F::Ndjson && is_batch_only(out_f))
            || sheet_to_batch
            || md_table_view);

    if table_to_batch {
        let (src, orig) = capture_orig(src, &nm, o)?;
        let buf = SharedWrite(Arc::new(Mutex::new(Vec::new())));
        let _ = stream_table_to_batch(src, in_f, out_f, o, wo, ex, buf.clone(), qg)?;
        let out = Arc::try_unwrap(buf.0)
            .map(|m| m.into_inner().unwrap_or_else(|e| e.into_inner()))
            .unwrap_or_else(|a| a.lock().unwrap_or_else(|e| e.into_inner()).clone());
        return Ok((out, orig, FactMask::NONE));
    }

    if !custom_tbl && ff.contains(C::READ_TREE) {
        let mut raw = maybe_expand_xinclude(
            src.read_all_bounded(o.max_memory)?,
            (nm != "<stdin>").then_some(nm.as_str()),
            in_f,
            o,
        )?;
        let orig_for_cmp = if in_f == F::Ndjson
            && let Some(guard) = qg
        {
            let orig_copy = (o.check || o.in_place || o.diff_preview).then(|| raw.clone());
            raw = screen_ndjson_bytes(&raw, &nm, jopts(o.max_depth, false), o.max_nodes, guard)?;
            orig_copy
        } else {
            None
        };
        if need_custom_tree || (o.crlf && matches!(out_f, F::Csv | F::Tsv)) {
            let ro = read_opts_from_cli(o)?;
            let redact_ptrs = compile_redact_pointers(&o.redact);
            let mut docs = if let Some(sc) = parse_custom_doc_scalar(&raw, in_f, &nm, o)? {
                vec![sc]
            } else {
                parse_docs_with_dups(&raw, in_f, &nm, &ro, o.dups)?
            };
            if !redact_ptrs.is_empty() {
                for d in &mut docs {
                    let prev = core::mem::replace(d, ScalarValue::Null);
                    *d = redact_scalar(prev, &redact_ptrs);
                }
            }
            let mut out = Vec::new();
            if is_batch_only(out_f) {
                write_scalars_as_table(out_f, wo, docs, o, &mut out).map_err(|e| at(&e))?;
            } else {
                let mut w = super::out::make_cli_tree_writer_for_input(out_f, in_f, wo, o, &ro)?;
                for d in &docs {
                    w.write_scalar(d, &mut out).map_err(|e| at(&e))?;
                }
                w.finish(&mut out).map_err(|e| at(&e))?;
            }
            return Ok((out, orig_for_cmp.or(Some(raw)), FactMask::NONE));
        }
        #[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
        if let Some(out) = try_fast_binary_ndjson_fmt(&raw, in_f, out_f, o, &wo, ex.select(len))
            .map_err(|e| at(&e))?
        {
            return Ok((out, orig_for_cmp.or(Some(raw)), FactMask::NONE));
        }
        let (fc, tc) = (in_f.caps(), out_f.caps());
        let mut ro = read_opts_from_cli(o)?;
        ro.preserve_facts = o.show_tags
            || (o.facts_policy != FP::Drop
                && !fc.native_facts.is_empty()
                && (matches!(o.facts_policy, FP::Strict | FP::Warn)
                    || !tc.native_facts.is_empty()));
        let (out, rep) = stury::convert(
            &raw,
            in_f,
            out_f,
            Some(&ro),
            &wo,
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .map_err(|e| {
            if o.facts_policy == FP::Strict && e.message().contains("semantic facts") {
                E::rt_at(&nm, format!("--facts-policy strict: {e}"))
                    .with_hint("pass --facts-policy drop to allow dropping unsupported facts")
            } else {
                at(&e)
            }
        })?;
        return Ok((out, orig_for_cmp.or(Some(raw)), rep.dropped_facts));
    }

    let (src, orig) = capture_orig(src, &nm, o)?;
    let tbl = table_source_from_input(src, in_f, o, qg)?;
    let mut rows = Vec::new();
    scan_table_to_scalar_rows(tbl.as_ref(), ex.select(len), &nm, &mut rows)?;
    let redact_ptrs = compile_redact_pointers(&o.redact);
    if !redact_ptrs.is_empty() {
        for r in &mut rows {
            let prev = core::mem::replace(r, ScalarValue::Null);
            *r = redact_scalar(prev, &redact_ptrs);
        }
    }
    let mut out = Vec::new();
    if is_batch_only(out_f) {
        write_scalars_as_table(out_f, wo, rows, o, &mut out).map_err(|e| at(&e))?;
        return Ok((out, orig, FactMask::NONE));
    }
    let mut w = make_cli_tree_writer(out_f, wo, o).map_err(|e| at(&e))?;
    if tf.contains(C::MULTI_DOC) {
        for r in &rows {
            w.write_scalar(r, &mut out).map_err(|e| at(&e))?;
        }
    } else {
        w.write_scalar(&ScalarValue::List(rows), &mut out)
            .map_err(|e| at(&e))?;
    }
    w.finish(&mut out).map_err(|e| at(&e))?;
    Ok((out, orig, FactMask::NONE))
}

pub(crate) fn run_fmt(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let ci_req = o.check && CiSession::is_requested(o);
    if o.walked && o.files.is_empty() {
        if let Some(ci) = CiSession::start_if(ci_req, o, cfg)? {
            return ci.finish(o);
        }
        return Ok(RunExit::Code(EXIT_OK));
    }
    if o.in_place && (o.files.is_empty() || o.files.iter().any(|f| f == "-")) {
        return Err(E::usage("stury: --in-place requires regular file path(s)"));
    }
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage("stury: fmt requires input file(s) or piped stdin"));
    }
    if let Some(OutputFormat::Format(out_f)) = o.to {
        check_binary_stdout_tty(o, out_f)?;
    }
    let mut ci = CiSession::start_if(ci_req, o, cfg)?;
    let mut qg = QuarantineGuard::open_if_enabled(o)?;

    let ex = LazyExecutor::new(o.threads);
    let mut out: Option<OutWriter> = None;
    let mut dirty_any = false;
    let diff_color = resolve_diff_color(o);

    for fp in input_files(o) {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let target_label = fp.unwrap_or("<stdin>");
        if let Some(ref mut sess) = ci {
            sess.report.add_target(target_label);
        }

        let mut src = open_input_cli(fp, &eff)?;
        if o.files.is_empty() && src.is_empty_input()? {
            return Err(E::usage("stury: fmt requires input file(s) or piped stdin"));
        }
        refuse_compressed_in_place(&src, &eff)?;
        let nm = src.name().to_owned();
        let in_f = src.detect_format(eff.from, fp);
        let md_table_view = in_f == F::Markdown && eff.md_view.is_some();
        let markup_to_markdown = eff.to == Some(OutputFormat::Markdown)
            && !md_table_view
            && in_f.caps().flags.contains(C::MARKUP_TREE);
        if is_table_output(&eff) && !markup_to_markdown {
            let mut rows = Vec::new();
            if in_f.caps().flags.contains(C::READ_TABLE)
                && (!matches!(in_f, F::Ndjson | F::Rfc7464 | F::Logfmt)
                    || eff.dups == CliDupsPolicy::Default)
            {
                let tbl = table_source_from_input(src, in_f, &eff, qg.as_mut())?;
                scan_table_to_scalar_rows(tbl.as_ref(), ex.select(None), &nm, &mut rows)?;
            } else {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, in_f, &eff)?;
                rows = parse_docs_with_dups(&raw, in_f, &nm, &read_opts_from_cli(&eff)?, eff.dups)?;
            }
            let redact_ptrs = compile_redact_pointers(&eff.redact);
            if !redact_ptrs.is_empty() {
                for r in &mut rows {
                    let prev = core::mem::replace(r, ScalarValue::Null);
                    *r = redact_scalar(prev, &redact_ptrs);
                }
            }
            let mut buf = Vec::new();
            let tcolor = resolve_stdout_color(&eff, false);
            write_scalars_as_display_table_styled(
                &rows,
                eff.sort_keys,
                tcolor,
                table_style(&eff),
                eff.max_width,
                !eff.out_no_header,
                &mut buf,
            )
            .map_err(|e| E::rt_at(&nm, e))?;
            let w = match out.as_mut() {
                Some(w) => w,
                None => out.insert(OutWriter::for_options(&eff)?),
            };
            if let Some(e) = emit_bytes(&eff, fp, &buf, w)? {
                return Ok(e);
            }
            continue;
        }
        let out_f = match eff.to {
            Some(OutputFormat::Format(f)) => f,
            Some(OutputFormat::Markdown) if markup_to_markdown => F::Markdown,
            Some(OutputFormat::Raw) => {
                return Err(E::usage("stury: fmt does not support '--to raw'"));
            }
            Some(OutputFormat::Table | OutputFormat::Markdown) => unreachable!(),
            None if eff.canonical_jcs => F::Json,
            None if in_f.caps().flags.intersects(C::WRITE_TREE | C::WRITE_BATCH) => in_f,
            None => F::Json,
        };
        check_binary_stdout_tty(&eff, out_f)?;
        let (ff, tf) = (in_f.caps().flags, out_f.caps().flags);
        let stream_direct = !eff.check
            && !eff.in_place
            && !eff.diff_preview
            && !eff.all_sheets
            && eff.dups == CliDupsPolicy::Default
            && eff.redact.is_empty()
            && ff.contains(C::READ_TABLE)
            && tf.contains(C::WRITE_BATCH)
            && out_f != F::Json
            && (!(ff.contains(C::READ_TREE) && tf.contains(C::WRITE_TREE))
                || (in_f == F::Ndjson && is_batch_only(out_f))
                || md_table_view);
        if stream_direct {
            let wo = build_write_options_for(&eff, out_f);
            let writer = out
                .take()
                .map_or_else(|| OutWriter::for_options(&eff), Ok)?;
            let shared = SharedWrite(Arc::new(Mutex::new(writer)));
            if let Some(ex) =
                stream_table_to_batch(src, in_f, out_f, &eff, wo, &ex, shared.clone(), qg.as_mut())?
            {
                return Ok(ex);
            }
            let mut w = Arc::try_unwrap(shared.0)
                .map(|m| m.into_inner().unwrap_or_else(|e| e.into_inner()))
                .unwrap_or_else(|_| OutWriter::new(eff.unbuffered));
            if let Err(e) = w.maybe_flush() {
                return map_write_err(stury::model::write::WriteError::Io(e));
            }
            out = Some(w);
            continue;
        }
        let (fmt_b, orig, dropped) = format_one(src, in_f, out_f, &eff, &ex, qg.as_mut())?;
        if eff.facts_policy == FP::Warn && !dropped.is_empty() {
            let _ = writeln!(
                io::stderr().lock(),
                "stury: warning: {nm}: conversion dropped semantic facts: {dropped}"
            );
        }
        let dirty = orig.as_deref() != Some(fmt_b.as_slice());
        if eff.check {
            if dirty {
                if let Some(ref mut sess) = ci {
                    sess.report.push(CiFinding::error(
                        "fmt.unformatted",
                        target_label,
                        format!("would reformat: {nm}"),
                    ));
                } else {
                    let _ = writeln!(io::stderr().lock(), "would reformat: {nm}");
                }
            }
            dirty_any |= dirty;
        } else if eff.diff_preview {
            dirty_any |= dirty;
            if dirty {
                let udiff =
                    format_unified_diff(&nm, orig.as_deref().unwrap_or(&[]), &fmt_b, diff_color);
                let w = match out.as_mut() {
                    Some(w) => w,
                    None => out.insert(OutWriter::for_options(&eff)?),
                };
                if let Some(e) = emit_bytes(&eff, fp, udiff.as_bytes(), w)? {
                    return Ok(e);
                }
            }
        } else if !eff.in_place || dirty {
            let w = match out.as_mut() {
                Some(w) => w,
                None => out.insert(OutWriter::for_options(&eff)?),
            };
            let highlighted = maybe_highlight_output(&eff, out_f, &fmt_b);
            let to_emit = highlighted.as_deref().unwrap_or(&fmt_b);
            if let Some(e) = emit_bytes(&eff, fp, to_emit, w)? {
                return Ok(e);
            }
        }
    }
    if let Some(ref mut g) = qg {
        g.finish()?;
    }
    if let Some(sess) = ci {
        return sess.finish(o);
    }
    if let Some(mut w) = out
        && let Err(e) = w.flush_final()
    {
        return map_write_err(stury::model::write::WriteError::Io(e));
    }
    Ok(RunExit::Code(if (o.check || o.diff_preview) && dirty_any {
        EXIT_FALSE_OR_DIRTY
    } else {
        EXIT_OK
    }))
}

fn join_usizes(xs: &[usize]) -> String {
    let mut s = String::from("[");
    for (i, &v) in xs.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        let _ = write!(s, "{v}");
    }
    s.push(']');
    s
}

fn lookup_dv_pointer<'a>(root: &'a DiffValue, ptr: &str) -> Option<&'a DiffValue> {
    let mut cur = root;
    for seg_opt in stury::model::pointer::decode_iter(ptr)? {
        let seg = seg_opt?;
        cur = match cur {
            DiffValue::Object(es) => &es.iter().find(|(k, _)| k == &seg)?.1,
            DiffValue::Array(xs) => xs.get(stury::model::pointer::parse_array_index(&seg)?)?,
            _ => return None,
        };
    }
    Some(cur)
}

#[inline]
fn lookup_tape_pointer(tape: &stury::model::TreeTape<'_>, ptr: &str) -> Option<DiffValue> {
    stury::model::pointer::lookup_tape(tape, ptr).map(|i| DiffValue::from_tape(tape, i))
}

enum LeftLookup {
    Doc(DiffValue),
    Removed(Vec<Option<DiffValue>>),
}

impl LeftLookup {
    fn get(&self, op_idx: usize, path: &str) -> Option<&DiffValue> {
        match self {
            Self::Doc(d) => lookup_dv_pointer(d, path),
            Self::Removed(vs) => vs.get(op_idx).and_then(Option::as_ref),
        }
    }
}

fn parse_dv(b: &[u8], fmt: F, nm: &str, ro: &ReadOptions) -> Result<DiffValue, E> {
    with_doc_tape::<_, stury::model::SourceError>(b, fmt, ro, |t, _| Ok(DiffValue::from_tape(t, 0)))
        .map_err(|e| E::rt_at(nm, e))
}

fn parse_multi_dv(b: &[u8], fmt: F, nm: &str, ro: &ReadOptions) -> Result<Vec<DiffValue>, E> {
    let mut docs = Vec::new();
    for_each_doc_tape::<stury::model::SourceError>(b, fmt, ro, |t, _| {
        docs.push(DiffValue::from_tape(t, 0));
        Ok(())
    })
    .map_err(|e| E::rt_at(nm, e))?;
    Ok(docs)
}

fn diff_ops_to_json(ops: &[DiffOp], left: &LeftLookup, redact: &[String]) -> String {
    let items: Vec<ScalarValue> = ops
        .iter()
        .enumerate()
        .map(|(i, op)| match op {
            DiffOp::Add { path, value } => Obj::new()
                .s("op", "add")
                .s("path", path.as_str())
                .f("value", value.to_scalar())
                .build(),
            DiffOp::Remove { path } => {
                let mut o = Obj::new().s("op", "remove").s("path", path.as_str());
                if let Some(old) = left.get(i, path) {
                    let old_val = if any_pointer_matches(path, redact) {
                        ScalarValue::Utf8(REDACTED.to_owned())
                    } else {
                        old.to_scalar()
                    };
                    o = o.f("old_value", old_val);
                }
                o.build()
            }
            DiffOp::Replace {
                path,
                old_value,
                value,
            } => {
                let mut o = Obj::new().s("op", "replace").s("path", path.as_str());
                if let Some(old) = old_value {
                    o = o.f("old_value", old.to_scalar());
                }
                o.f("value", value.to_scalar()).build()
            }
            DiffOp::Move { from, path } => Obj::new()
                .s("op", "move")
                .s("from", from.as_str())
                .s("path", path.as_str())
                .build(),
            DiffOp::Copy { from, path } => Obj::new()
                .s("op", "copy")
                .s("from", from.as_str())
                .s("path", path.as_str())
                .build(),
            DiffOp::Test { path, value } => Obj::new()
                .s("op", "test")
                .s("path", path.as_str())
                .f("value", value.to_scalar())
                .build(),
        })
        .collect();
    format!("{}\n", compact_json_scalar(&ScalarValue::List(items)))
}

fn finish_diff_bytes(o: &CliOptions, text: &[u8], eq: bool, out: &mut OutWriter) -> Res {
    if !text.is_empty()
        && let Some(ex) = emit_bytes(o, None, text, out)?
    {
        return Ok(ex);
    }
    if let Err(e) = out.flush_final() {
        return map_write_err(stury::model::write::WriteError::Io(e));
    }
    Ok(RunExit::Code(if eq {
        EXIT_OK
    } else {
        EXIT_FALSE_OR_DIRTY
    }))
}

fn finish_diff_table(
    o: &CliOptions,
    rows: &[ScalarValue],
    color: bool,
    eq: bool,
    out: &mut OutWriter,
) -> Res {
    if let Err(e) = write_scalars_as_display_table_styled(
        rows,
        false,
        color,
        table_style(o),
        o.max_width,
        !o.out_no_header,
        out,
    )
    .and_then(|()| out.flush_final())
    {
        return map_write_err(stury::model::write::WriteError::Io(e));
    }
    Ok(RunExit::Code(if eq {
        EXIT_OK
    } else {
        EXIT_FALSE_OR_DIRTY
    }))
}

fn push_colored_ln(buf: &mut String, color: bool, ansi: &str, line: &str) {
    if color {
        let _ = writeln!(buf, "{ansi}{line}\x1b[0m");
    } else {
        let _ = writeln!(buf, "{line}");
    }
}

pub(crate) fn run_diff(o: &CliOptions) -> Res {
    use stury::ops::diff::{
        DEFAULT_MAX_DEPTH, DiffOp as DO, DiffOptions, DiffValue as DV, diff_batches, diff_tapes,
        diff_to_json_patch, diff_values,
    };
    if o.files.len() != 2 {
        return Err(E::usage(
            "stury: diff expects two inputs: stury diff [OPTIONS] OLD NEW",
        ));
    }
    let (po, pn) = (o.files[0].as_str(), o.files[1].as_str());
    let (mut so, mut sn) = (open_input_cli(Some(po), o)?, open_input_cli(Some(pn), o)?);
    let (fo, fn_) = (
        so.detect_format(o.from, Some(po)),
        sn.detect_format(o.from, Some(pn)),
    );
    let (pool, mut out) = (LazyExecutor::new(o.threads), OutWriter::for_options(o)?);
    let color = resolve_stdout_color(o, false);

    if !o.keys.is_empty()
        && !o.emit_patch
        && !o.emit_merge_patch
        && fo.caps().flags.contains(C::READ_TABLE)
        && fn_.caps().flags.contains(C::READ_TABLE)
    {
        let (lt, rt) = (
            table_source_from_input(so, fo, o, None)?,
            table_source_from_input(sn, fn_, o, None)?,
        );
        let cols = lt.table_schema().columns;
        let keys: Vec<usize> = o
            .keys
            .iter()
            .map(|k| {
                cols.iter()
                    .position(|c| c.name == *k)
                    .or_else(|| k.parse::<usize>().ok().filter(|&i| i < cols.len()))
                    .ok_or_else(|| E::usage(format!("stury: diff --key '{k}' not found in '{po}'")))
            })
            .collect::<Result<_, _>>()?;
        let ex = pool.select(None);
        let lbs = lt.scan(None, &[], ex, cancel::token()).map_err(|e| {
            if cancel::is_engine_cancelled(&e) {
                cancel::cancelled_error()
            } else {
                E::rt_at(po, e)
            }
        })?;
        let rbs = rt.scan(None, &[], ex, cancel::token()).map_err(|e| {
            if cancel::is_engine_cancelled(&e) {
                cancel::cancelled_error()
            } else {
                E::rt_at(pn, e)
            }
        })?;
        let r = diff_batches(
            &lbs,
            &rbs,
            &keys,
            &stury::ops::diff::ColumnarDiffOptions::default(),
        )
        .map_err(E::rt)?;
        let eq = r.added.is_empty() && r.removed.is_empty() && r.modified.is_empty();
        let cname = |ci: usize| {
            cols.get(ci)
                .map_or_else(|| format!("col_{ci}"), |c| c.name.clone())
        };
        if is_table_output(o) {
            let mut rows = Vec::with_capacity(r.added.len() + r.removed.len() + r.modified.len());
            for (lbl, idxs) in [("+ added", &r.added), ("- removed", &r.removed)] {
                for &ri in idxs {
                    rows.push(ScalarValue::Struct(vec![
                        ss("status", lbl),
                        su("row", ri as u64),
                        ss("changed_columns", ""),
                    ]));
                }
            }
            for m in &r.modified {
                let cnames: Vec<String> = m.changed_columns.iter().map(|&ci| cname(ci)).collect();
                rows.push(ScalarValue::Struct(vec![
                    ss("status", "~ modified"),
                    ss("row", format!("{} -> {}", m.left_row, m.right_row)),
                    ss("changed_columns", cnames.join(", ")),
                ]));
            }
            return finish_diff_table(o, &rows, color, eq, &mut out);
        }
        if !matches!(o.to, Some(OutputFormat::Format(F::Json)))
            && (io::stdout().is_terminal() || o.stat)
        {
            let mut text = String::new();
            for &ri in &r.added {
                push_colored_ln(&mut text, color, "\x1b[32m", &format!("+ row {ri}"));
            }
            for &ri in &r.removed {
                push_colored_ln(&mut text, color, "\x1b[31m", &format!("- row {ri}"));
            }
            for m in &r.modified {
                let cnames: Vec<&str> = m
                    .changed_columns
                    .iter()
                    .map(|&ci| cols.get(ci).map_or("?", |c| c.name.as_str()))
                    .collect();
                push_colored_ln(
                    &mut text,
                    color,
                    "\x1b[33m",
                    &format!(
                        "~ row {} -> {}: changed [{}]",
                        m.left_row,
                        m.right_row,
                        cnames.join(", ")
                    ),
                );
            }
            if o.stat || !eq {
                let _ = writeln!(
                    text,
                    "+{} added, -{} removed, ~{} modified, {} unchanged",
                    r.added.len(),
                    r.removed.len(),
                    r.modified.len(),
                    r.unchanged
                );
            }
            return finish_diff_bytes(o, text.as_bytes(), eq, &mut out);
        }
        // Guardrail #2: preserve exact compact JSON on piped non-TTY or `--to json`, with zero `{:?}`.
        let mods: Vec<String> = r
            .modified
            .iter()
            .map(|m| {
                let cs: Vec<String> = m
                    .changed_columns
                    .iter()
                    .map(|&ci| compact_json_scalar(&ScalarValue::Utf8(cname(ci))))
                    .collect();
                format!(
                    "{{\"left_row\":{},\"right_row\":{},\"changed_columns\":[{}]}}",
                    m.left_row,
                    m.right_row,
                    cs.join(",")
                )
            })
            .collect();
        let s = format!(
            "{{\"added\":{},\"removed\":{},\"modified\":[{}],\"unchanged\":{}}}\n",
            join_usizes(&r.added),
            join_usizes(&r.removed),
            mods.join(","),
            r.unchanged
        );
        return finish_diff_bytes(o, s.as_bytes(), eq, &mut out);
    }

    if o.keys.len() > 1 {
        return Err(E::usage(
            "stury: composite --key with multiple columns is only supported for tabular diffs (CSV/TSV/Parquet/Arrow/STY/XLSX/ODS)",
        ));
    }

    let dopts = DiffOptions {
        array_key: o.keys.first().map(String::as_str),
        detect_moves: !o.no_moves,
        max_depth: o.max_depth.unwrap_or(DEFAULT_MAX_DEPTH),
        include_old_values: !o.emit_patch,
        ignore_paths: o.ignore_paths.clone(),
        ..Default::default()
    };
    let ro = read_opts_from_cli(o)?;
    let load_dv = |src: InputSource, fmt: F, p: &str| -> Result<DV, E> {
        let fl = fmt.caps().flags;
        if fl.contains(C::READ_TREE) {
            let bytes = src.read_all_bounded(o.max_memory)?;
            if o.dups != CliDupsPolicy::Default {
                let mut docs = parse_docs_with_dups(&bytes, fmt, p, &ro, o.dups)?;
                let sc = if docs.len() == 1 {
                    docs.pop().unwrap()
                } else {
                    ScalarValue::List(docs)
                };
                return apply_dups_to_diff_value(DV::from_scalar(&sc), o.dups, p);
            }
            if !fl.contains(C::MULTI_DOC) {
                return parse_dv(&bytes, fmt, p, &ro);
            }
            let mut docs = parse_multi_dv(&bytes, fmt, p, &ro)?;
            return Ok(if docs.len() == 1 {
                docs.pop().unwrap()
            } else {
                DV::Array(docs)
            });
        }
        let mut rows = Vec::new();
        let tbl = table_source_from_input(src, fmt, o, None)?;
        scan_table_to_scalar_rows(tbl.as_ref(), pool.select(None), p, &mut rows)?;
        Ok(DV::from_scalar(&ScalarValue::List(rows)))
    };
    if o.emit_merge_patch {
        let (l, r) = (load_dv(so, fo, po)?, load_dv(sn, fn_, pn)?);
        let eq = l == r;
        let mp = diff_to_merge_patch(&l, &r);
        let sc = redact_scalar(mp.to_scalar(), &compile_redact_pointers(&o.redact));
        let text = format!("{}\n", compact_json_scalar(&sc));
        return finish_diff_bytes(o, text.as_bytes(), eq, &mut out);
    }
    let single_tree = |fl: C| fl.contains(C::READ_TREE) && !fl.contains(C::MULTI_DOC);
    // Two single trees diff straight off their tapes; removed old values are resolved directly on
    // the left tape (falling back to full materialization only for non-object/array roots like XML).
    let (mut ops, left) = if o.dups == CliDupsPolicy::Default
        && single_tree(fo.caps().flags)
        && single_tree(fn_.caps().flags)
    {
        let (bo, bn) = (
            so.read_all_bounded(o.max_memory)?,
            sn.read_all_bounded(o.max_memory)?,
        );
        with_doc_tape::<_, stury::model::SourceError>(&bo, fo, &ro, |to, _| {
            Ok(
                with_doc_tape::<_, stury::model::SourceError>(&bn, fn_, &ro, |tn, _| {
                    Ok(diff_tapes(to, tn, &dopts))
                })
                .map_err(|e| E::rt_at(pn, e))
                .and_then(|r| r.map_err(E::rt))
                .map(|ops| {
                    let has_rem =
                        !o.emit_patch && ops.iter().any(|op| matches!(op, DO::Remove { .. }));
                    let left = if !has_rem {
                        LeftLookup::Removed(Vec::new())
                    } else if matches!(
                        to.nodes().first().and_then(|n| n.kind()),
                        Some(stury::model::NodeKind::Object | stury::model::NodeKind::Array)
                    ) {
                        let vals: Vec<Option<DV>> = ops
                            .iter()
                            .map(|op| match op {
                                DO::Remove { path } => lookup_tape_pointer(to, path),
                                _ => None,
                            })
                            .collect();
                        LeftLookup::Removed(vals)
                    } else {
                        LeftLookup::Doc(DV::from_tape(to, 0))
                    };
                    (ops, left)
                }),
            )
        })
        .map_err(|e| E::rt_at(po, e))??
    } else {
        let (l, r) = (load_dv(so, fo, po)?, load_dv(sn, fn_, pn)?);
        (
            diff_values(&l, &r, &dopts).map_err(E::rt)?,
            LeftLookup::Doc(l),
        )
    };
    if !o.redact.is_empty() {
        for op in &mut ops {
            match op {
                DO::Add { path, value } | DO::Test { path, value }
                    if any_pointer_matches(path, &o.redact) =>
                {
                    *value = DV::String(REDACTED.to_owned());
                }
                DO::Replace {
                    path,
                    old_value,
                    value,
                } if any_pointer_matches(path, &o.redact) => {
                    if old_value.is_some() {
                        *old_value = Some(DV::String(REDACTED.to_owned()));
                    }
                    *value = DV::String(REDACTED.to_owned());
                }
                _ => {}
            }
        }
    }
    let sc = |v: &DV| compact_json_scalar(&v.to_scalar());
    if !o.emit_patch && is_table_output(o) {
        let rows: Vec<ScalarValue> = ops
            .iter()
            .enumerate()
            .map(|(i, op)| {
                let (kind, path, old_s, new_s) = match op {
                    DO::Add { path, value } => ("add", path.as_str(), String::new(), sc(value)),
                    DO::Remove { path } => (
                        "remove",
                        path.as_str(),
                        if any_pointer_matches(path, &o.redact) {
                            format!("\"{REDACTED}\"")
                        } else {
                            left.get(i, path).map(sc).unwrap_or_default()
                        },
                        String::new(),
                    ),
                    DO::Replace {
                        path,
                        old_value,
                        value,
                    } => (
                        "replace",
                        path.as_str(),
                        old_value.as_ref().map(sc).unwrap_or_default(),
                        sc(value),
                    ),
                    DO::Move { from, path } => ("move", path.as_str(), from.clone(), String::new()),
                    DO::Copy { from, path } => ("copy", path.as_str(), from.clone(), String::new()),
                    DO::Test { path, value } => ("test", path.as_str(), String::new(), sc(value)),
                };
                ScalarValue::Struct(vec![
                    ss("op", kind),
                    ss("path", path),
                    ss("old", old_s),
                    ss("new", new_s),
                ])
            })
            .collect();
        return finish_diff_table(o, &rows, color, ops.is_empty(), &mut out);
    }
    let text = if o.emit_patch {
        format!("{}\n", diff_to_json_patch(&ops).map_err(E::rt)?)
    } else if matches!(o.to, Some(OutputFormat::Format(F::Json))) {
        diff_ops_to_json(&ops, &left, &o.redact)
    } else {
        let (mut added, mut removed, mut modified) = (0usize, 0usize, 0usize);
        let mut out_s = String::new();
        for (i, op) in ops.iter().enumerate() {
            let (ansi, line) = match op {
                DO::Add { path, value } => {
                    added += 1;
                    ("\x1b[32m", format!("+ {path}: {}", sc(value)))
                }
                DO::Remove { path } => {
                    removed += 1;
                    let line = if any_pointer_matches(path, &o.redact) {
                        format!("- {path}: \"{REDACTED}\"")
                    } else {
                        match left.get(i, path) {
                            Some(old) => format!("- {path}: {}", sc(old)),
                            None => format!("- {path}"),
                        }
                    };
                    ("\x1b[31m", line)
                }
                DO::Replace {
                    path,
                    old_value: Some(old),
                    value,
                } => {
                    modified += 1;
                    (
                        "\x1b[33m",
                        format!("~ {path}: {} -> {}", sc(old), sc(value)),
                    )
                }
                DO::Replace { path, value, .. } => {
                    modified += 1;
                    ("\x1b[33m", format!("~ {path}: {}", sc(value)))
                }
                DO::Move { from, path } => {
                    modified += 1;
                    ("\x1b[36m", format!("> {from} -> {path}"))
                }
                DO::Copy { from, path } => {
                    added += 1;
                    ("\x1b[36m", format!("= {from} -> {path}"))
                }
                DO::Test { path, value } => ("\x1b[36m", format!("? {path}: {}", sc(value))),
            };
            push_colored_ln(&mut out_s, color, ansi, &line);
        }
        if o.stat && !ops.is_empty() {
            let _ = writeln!(
                out_s,
                "+{added} added, -{removed} removed, ~{modified} modified"
            );
        }
        out_s
    };
    finish_diff_bytes(o, text.as_bytes(), ops.is_empty(), &mut out)
}

fn conflict_kind_label(k: ConflictKind) -> &'static str {
    match k {
        ConflictKind::ModifyModify => "modify/modify",
        ConflictKind::DeleteModify => "delete/modify",
        ConflictKind::AddAdd => "add/add",
        ConflictKind::TypeChange => "type-change",
        ConflictKind::ArrayConcurrentEdit => "concurrent-array-edit",
    }
}

#[cfg(not(target_family = "wasm"))]
pub(crate) fn merge_conflicts_to_scalars(
    conflicts: &[stury::ops::diff::MergeConflict],
) -> Vec<ScalarValue> {
    conflicts
        .iter()
        .map(|c| {
            Obj::new()
                .s("path", c.path.as_str())
                .s("kind", conflict_kind_label(c.kind))
                .build()
        })
        .collect()
}

pub(crate) fn run_merge(o: &CliOptions) -> Res {
    use stury::ops::diff::{
        ConflictStrategy as CS, DEFAULT_MAX_DEPTH, MergeOptions, MergeResult, merge_cst,
        merge_values,
    };
    if o.merge_install_git || o.merge_uninstall_git {
        #[cfg(not(target_family = "wasm"))]
        return super::merge_git::run_merge_git_install(o);
        #[cfg(target_family = "wasm")]
        return Err(super::wasm_unsupported("merge --install-git"));
    }
    #[cfg(target_family = "wasm")]
    if o.merge_git {
        return Err(super::wasm_unsupported("merge --git"));
    }
    if o.files.len() != 3 {
        return Err(E::usage(
            "stury: merge expects three inputs: stury merge [OPTIONS] BASE OURS THEIRS",
        ));
    }
    let (pb, po, pt) = (
        o.files[0].as_str(),
        o.files[1].as_str(),
        o.files[2].as_str(),
    );
    #[cfg(not(target_family = "wasm"))]
    if o.merge_git {
        for p in [pb, po, pt] {
            super::merge_git::check_packaged_extension(p)?;
        }
    }
    #[cfg(not(target_family = "wasm"))]
    let (sb, mut so, st) = if o.merge_git {
        (
            open_input_raw(Some(pb), o.max_memory, o.from)?,
            open_input_raw(Some(po), o.max_memory, o.from)?,
            open_input_raw(Some(pt), o.max_memory, o.from)?,
        )
    } else {
        (
            open_input_cli(Some(pb), o)?,
            open_input_cli(Some(po), o)?,
            open_input_cli(Some(pt), o)?,
        )
    };
    #[cfg(target_family = "wasm")]
    let (sb, mut so, st) = (
        open_input_cli(Some(pb), o)?,
        open_input_cli(Some(po), o)?,
        open_input_cli(Some(pt), o)?,
    );
    if o.merge_git {
        refuse_compressed_in_place(&sb, o)?;
        refuse_compressed_in_place(&so, o)?;
        refuse_compressed_in_place(&st, o)?;
    } else if o.in_place {
        refuse_compressed_in_place(&so, o)?;
    }
    let strategy = if o.merge_git && o.merge_strategy == CS::Fail {
        CS::Markers
    } else {
        o.merge_strategy
    };
    #[cfg(not(target_family = "wasm"))]
    let explicit_or_ext = o.from.or_else(|| detect_format_from_path(Some(po)));
    let non_git_fmt = if o.merge_git {
        None
    } else {
        Some(so.detect_format(o.from, Some(po)))
    };
    let (base, ours, theirs) = (
        sb.read_all_bounded(o.max_memory)?,
        so.read_all_bounded(o.max_memory)?,
        st.read_all_bounded(o.max_memory)?,
    );
    #[cfg(not(target_family = "wasm"))]
    let fmt = if o.merge_git {
        super::merge_git::check_git_merge_buffer(pb, &base, explicit_or_ext)?;
        super::merge_git::check_git_merge_buffer(po, &ours, explicit_or_ext)?;
        super::merge_git::check_git_merge_buffer(pt, &theirs, explicit_or_ext)?;
        match explicit_or_ext {
            Some(f) => f,
            None => super::merge_git::sniff_merge_format(&base, &ours, &theirs)?,
        }
    } else {
        non_git_fmt.unwrap_or(F::Json)
    };
    #[cfg(target_family = "wasm")]
    let fmt = non_git_fmt.unwrap_or(F::Json);
    if !o.merge_git {
        check_binary_stdout_tty(o, fmt)?;
    }
    if strategy == CS::Markers && !fmt.caps().flags.contains(C::HAS_CST) {
        return Err(E::usage(format!(
            "stury: merge --strategy markers is not supported for non-CST format '{}'",
            fmt.name()
        )));
    }
    let mopts = MergeOptions {
        strategy,
        diff3: o.merge_diff3,
        base_label: o.merge_base_label.as_deref(),
        ours_label: o.merge_ours_label.as_deref(),
        theirs_label: o.merge_theirs_label.as_deref(),
        marker_size: o.merge_marker_size.unwrap_or(7),
        array_key: o.keys.first().map(String::as_str),
        max_depth: o.max_depth.unwrap_or(DEFAULT_MAX_DEPTH),
        ..Default::default()
    };
    let mut out = OutWriter::for_options(o)?;
    let emit_merged = |out: &mut OutWriter, bytes: &[u8]| -> Result<Option<RunExit>, E> {
        #[cfg(not(target_family = "wasm"))]
        if o.merge_git {
            write_in_place_atomic(po, bytes)?;
            return Ok(None);
        }
        let highlighted = maybe_highlight_output(o, fmt, bytes);
        let to_emit = highlighted.as_deref().unwrap_or(bytes);
        if let Some(ex) = emit_bytes(o, Some(po), to_emit, out)? {
            return Ok(Some(ex));
        }
        if !o.in_place
            && let Err(e) = out.flush_final()
        {
            return map_write_err(stury::model::write::WriteError::Io(e)).map(Some);
        }
        Ok(None)
    };
    let log_cs = |cs: &[stury::ops::diff::MergeConflict]| {
        let mut se = io::stderr().lock();
        for c in cs {
            let _ = writeln!(
                se,
                "stury: conflict at {} ({}): {}",
                c.path,
                conflict_kind_label(c.kind),
                c.message
            );
            if let Some(ref b) = c.base {
                let _ = writeln!(se, "  base:   {}", compact_json_scalar(&b.to_scalar()));
            }
            if let Some(ref ov) = c.ours {
                let _ = writeln!(se, "  ours:   {}", compact_json_scalar(&ov.to_scalar()));
            }
            if let Some(ref tv) = c.theirs {
                let _ = writeln!(se, "  theirs: {}", compact_json_scalar(&tv.to_scalar()));
            }
        }
    };
    if fmt.caps().flags.contains(C::HAS_CST) {
        return match merge_cst(&base, &ours, &theirs, fmt, &mopts).map_err(E::rt)? {
            MergeResult::Clean(b) => {
                Ok(emit_merged(&mut out, &b)?.unwrap_or(RunExit::Code(EXIT_OK)))
            }
            MergeResult::Conflicts { output, conflicts } => {
                log_cs(&conflicts);
                if strategy == CS::Markers
                    && let Some(ex) = emit_merged(&mut out, &output)?
                {
                    return Ok(ex);
                }
                Ok(RunExit::Code(EXIT_FALSE_OR_DIRTY))
            }
        };
    }
    if fmt.caps().flags.contains(C::READ_TREE | C::WRITE_TREE) {
        let ro = read_opts_from_cli(o)?;
        let (vb, vo, vt, multi) = if fmt.caps().flags.contains(C::MULTI_DOC) {
            let mut db = parse_multi_dv(&base, fmt, pb, &ro)?;
            let mut do_ = parse_multi_dv(&ours, fmt, po, &ro)?;
            let mut dt = parse_multi_dv(&theirs, fmt, pt, &ro)?;
            let is_multi = matches!(fmt, F::Ndjson | F::Rfc7464)
                || db.len() != 1
                || do_.len() != 1
                || dt.len() != 1;
            if is_multi {
                (
                    DiffValue::Array(db),
                    DiffValue::Array(do_),
                    DiffValue::Array(dt),
                    true,
                )
            } else {
                (db.remove(0), do_.remove(0), dt.remove(0), false)
            }
        } else {
            (
                parse_dv(&base, fmt, pb, &ro)?,
                parse_dv(&ours, fmt, po, &ro)?,
                parse_dv(&theirs, fmt, pt, &ro)?,
                false,
            )
        };
        let (m, cs) = merge_values(&vb, &vo, &vt, &mopts).map_err(E::rt)?;
        if !cs.is_empty() {
            log_cs(&cs);
            return Ok(RunExit::Code(EXIT_FALSE_OR_DIRTY));
        }
        let mut buf = Vec::new();
        let mut w = make_cli_tree_writer_with_ro(fmt, build_write_options_for(o, fmt), o, &ro)?;
        if multi && let DiffValue::Array(ref items) = m {
            for item in items {
                w.write_scalar(&item.to_scalar(), &mut buf).map_err(E::rt)?;
            }
            w.finish(&mut buf).map_err(E::rt)?;
        } else {
            w.write_scalar(&m.to_scalar(), &mut buf)
                .and_then(|_| w.finish(&mut buf))
                .map_err(E::rt)?;
        }
        return Ok(emit_merged(&mut out, &buf)?.unwrap_or(RunExit::Code(EXIT_OK)));
    }
    Err(E::usage(format!(
        "stury: merge does not support format '{}'",
        fmt.name()
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diff_ops_to_json_redacts_removed_old_value() {
        let ops = vec![
            DiffOp::Remove {
                path: "/auth/token".into(),
            },
            DiffOp::Remove {
                path: "/public".into(),
            },
        ];
        let left = LeftLookup::Removed(vec![
            Some(DiffValue::String("super-secret-token".into())),
            Some(DiffValue::String("visible-value".into())),
        ]);
        let json = diff_ops_to_json(&ops, &left, &["/auth".into()]);
        assert!(
            !json.contains("super-secret-token"),
            "removed secret leaked: {json}"
        );
        assert!(
            json.contains(REDACTED),
            "expected redacted placeholder in: {json}"
        );
        assert!(
            json.contains("visible-value"),
            "non-matching path should remain intact: {json}"
        );
    }
}
