//! Unified `HandleFormatter`, navigation result rendering, `SqValueSink`,
//! scalar-to-table conversion, and `CliBatchSink`.

#![forbid(unsafe_code)]

use stury::engine::nav::{NavResult, NavValue};
use stury::engine::vm::{
    ValueHandle, ValueTag, VmStore, handle_to_scalar, write_handle_json_checked,
};
use stury::engine::{BatchSink, EngineError, WriterBatchSink};
use stury::host::{ByteWrite, Executor, InlineExecutor, IoError, NeverCancel};
use stury::ir::nav::DisplaySuffix;
use stury::lang::sql::TableSchema;
use stury::model::columnar::{ColumnVector, LogicalType, OwnedBatch, ScalarValue, VectorBatch};
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::{FormatBatchWriter, FormatWriter, WriteError, WriteOptions};
use stury::model::{NodeKind, SourceError, SourceErrorKind, TreeTape};
use stury::ops::query::{BatchTableSource, TableSource};

use super::args::{CliOptions, OutputFormat};
use super::cancel;
use super::input::{batch_phys, batch_row_struct, exit_status, map_engine_err, map_source_err};
use super::out::{
    OutWriter, build_write_options, compact_json_scalar, is_batch_only, is_table_output,
    make_cli_batch_writer, make_cli_tree_writer, resolve_stdout_color, table_style,
};
use super::partition_write::PartitionBatchSink;
use super::table::{
    TableRenderer, TableStyle, project_scalar_rows, write_scalars_as_display_table_styled,
};
use super::transform::{REDACTED, compile_redact_pointers, redact_scalar};

#[inline]
fn is_truthy(v: &ScalarValue) -> bool {
    !matches!(v, ScalarValue::Null | ScalarValue::Bool(false))
}

#[inline]
fn is_json_family(fmt: FormatId) -> bool {
    matches!(fmt, FormatId::Json | FormatId::Ndjson | FormatId::Rfc7464)
}

pub(crate) struct HandleFormatter {
    format: FormatId,
    opts: WriteOptions,
    sink: Option<SqValueSink>,
    fast: bool,
    scratch: String,
    tmp: Vec<u8>,
}

impl HandleFormatter {
    pub(crate) fn for_cli(
        o: &CliOptions,
        format: FormatId,
        opts: WriteOptions,
    ) -> Result<Self, WriteError> {
        let sink = SqValueSink::for_cli_parts(o, format, opts.clone())?;
        let fast = matches!(&sink, SqValueSink::Tree { redact_ptrs, .. } if redact_ptrs.is_empty())
            && is_json_family(format)
            && opts.compact
            && !opts.sort_keys
            && !opts.ascii
            && !opts.color;
        Ok(Self {
            format,
            opts,
            sink: Some(sink),
            fast,
            scratch: String::new(),
            tmp: Vec::new(),
        })
    }

    pub(crate) fn emit(
        &mut self,
        h: ValueHandle,
        st: &VmStore<'_>,
        out: &mut OutWriter,
    ) -> Result<(), WriteError> {
        if self.fast {
            if self.format == FormatId::Rfc7464 {
                out.write_all(&[0x1E])?;
            }
            if !self.try_raw(h, st, out)? {
                self.scratch.clear();
                write_handle_json_checked(h, st, &mut self.scratch, usize::MAX, usize::MAX, None)
                    .map_err(|_| WriteError::UnsupportedValue("JSON serialization failed"))?;
                out.write_all(self.scratch.as_bytes())?;
            }
            if self.opts.nul_terminated {
                out.write_all(&[0])?;
            } else if !self.opts.join_output {
                out.write_all(b"\n")?;
            }
            return out.maybe_flush().map_err(WriteError::Io);
        }
        match self.sink.as_mut().expect("HandleFormatter finished") {
            SqValueSink::Tabular {
                rows, redact_ptrs, ..
            }
            | SqValueSink::DisplayTable {
                rows, redact_ptrs, ..
            } => {
                rows.push(redact_scalar(handle_to_scalar(h, st), redact_ptrs));
                Ok(())
            }
            SqValueSink::Tree {
                writer,
                redact_ptrs,
            } => {
                if !redact_ptrs.is_empty() {
                    writer
                        .write_scalar(&redact_scalar(handle_to_scalar(h, st), redact_ptrs), out)?;
                } else if let Some((tid, nidx)) = h.as_tree_node()
                    && let Some(tape) = st.tape(tid)
                {
                    if nidx == 0 {
                        writer.write_tree(tape, None, out)?;
                    } else if is_json_family(self.format) {
                        stury::model::write::write_tape_json_at(
                            tape,
                            nidx as usize,
                            &self.opts,
                            out,
                        )?;
                    } else {
                        writer.write_scalar(&tape.to_scalar(nidx as usize), out)?;
                    }
                } else {
                    writer.write_scalar(&handle_to_scalar(h, st), out)?;
                }
                out.maybe_flush().map_err(WriteError::Io)
            }
        }
    }

    pub(crate) fn finish(&mut self, out: &mut OutWriter) -> Result<(), WriteError> {
        if let Some(sink) = self.sink.take() {
            sink.finish(out)?;
        }
        Ok(())
    }

    fn try_raw(
        &mut self,
        h: ValueHandle,
        st: &VmStore<'_>,
        out: &mut OutWriter,
    ) -> Result<bool, WriteError> {
        if !self.opts.raw_output {
            return Ok(false);
        }
        let raw = if matches!(h.tag(), ValueTag::StrInline | ValueTag::StrSpan) {
            st.str_bytes(&h)
        } else if let Some((tid, idx)) = h.as_tree_node() {
            if let Some(tape) = st.tape(tid) {
                let Some(&n) = tape
                    .nodes()
                    .get(idx as usize)
                    .filter(|n| n.kind() == Some(NodeKind::String))
                else {
                    return Ok(false);
                };
                if (n.flags() & stury::model::node_flags::NEEDS_DECODE) == 0 {
                    tape.raw_bytes(n).unwrap_or(&[])
                } else {
                    self.tmp.clear();
                    let _ = tape.decode_string(n, &mut self.tmp);
                    &self.tmp
                }
            } else if let ScalarValue::Utf8(s) = handle_to_scalar(h, st) {
                self.tmp.clear();
                self.tmp.extend_from_slice(s.as_bytes());
                &self.tmp
            } else {
                return Ok(false);
            }
        } else {
            return Ok(false);
        };
        if self.opts.nul_terminated && raw.contains(&0) {
            return Err(WriteError::UnsupportedValue(
                "string contains NUL under --raw-output0",
            ));
        }
        out.write_all(raw)?;
        Ok(true)
    }
}

/// Emits a [`NavResult`] into `sink`/`out` via `collect_nav_scalars_with`.
pub(crate) fn write_nav_result(
    res: &NavResult,
    tape: &TreeTape<'_>,
    _fmt: FormatId,
    opts: &WriteOptions,
    sink: &mut SqValueSink,
    out: &mut OutWriter,
) -> Result<(u64, Option<bool>), WriteError> {
    #[cfg(feature = "fmt-markdown")]
    if let NavValue::NodeSet(handles) = &res.value
        && let SqValueSink::Tree {
            writer,
            redact_ptrs,
        } = sink
        && writer.format() == FormatId::Markdown
        && res.display_suffix == DisplaySuffix::Default
        && redact_ptrs.is_empty()
        && !opts.raw_output
        && !handles.is_empty()
    {
        let md_opts = stury::formats::markdown::MarkdownWriteOptions {
            base: opts.clone(),
            ..Default::default()
        };
        let (rep, matches_written) =
            stury::formats::markdown::write_markdown_matches(tape, handles, None, &md_opts, out)?;
        out.maybe_flush()?;
        let emitted = rep.bytes_written > 0 && matches_written > 0;
        return Ok((
            if emitted { matches_written as u64 } else { 0 },
            emitted.then_some(true),
        ));
    }
    let mut vals = Vec::new();
    super::eval::collect_nav_scalars_with(res, tape, opts.raw_output, &mut vals, &NeverCancel);
    let (mut em, mut tr) = (0u64, None);
    let raw_lines = matches!(res.value, NavValue::NodeSet(_))
        && matches!(sink, SqValueSink::Tree { .. })
        && matches!(
            res.display_suffix,
            DisplaySuffix::Text | DisplaySuffix::Attr(_) | DisplaySuffix::Html
        );
    if raw_lines {
        for v in &vals {
            if let ScalarValue::Utf8(text) = v {
                out.write_all(text.as_bytes())?;
                out.write_all(b"\n")?;
                out.maybe_flush()?;
                (em, tr) = (em + 1, Some(true));
            }
        }
    } else {
        sink.emit_values(&vals, out, &mut em, &mut tr)?;
    }
    Ok((em, tr))
}

pub(crate) enum SqValueSink {
    Tree {
        writer: Box<dyn FormatWriter>,
        redact_ptrs: Vec<Vec<String>>,
    },
    Tabular {
        format: FormatId,
        wo: WriteOptions,
        rows: Vec<ScalarValue>,
        redact_ptrs: Vec<Vec<String>>,
        cli: Box<CliOptions>,
    },
    DisplayTable {
        rows: Vec<ScalarValue>,
        sort_keys: bool,
        color: bool,
        style: TableStyle,
        max_width: Option<usize>,
        show_header: bool,
        redact_ptrs: Vec<Vec<String>>,
    },
}

impl SqValueSink {
    pub(crate) fn for_cli(o: &CliOptions) -> Result<Self, WriteError> {
        let (fmt, wo) = build_write_options(o);
        Self::for_cli_parts(o, fmt, wo)
    }

    fn for_cli_parts(o: &CliOptions, fmt: FormatId, wo: WriteOptions) -> Result<Self, WriteError> {
        let redact_ptrs = compile_redact_pointers(&o.redact);
        if is_table_output(o) {
            return Ok(Self::DisplayTable {
                rows: Vec::new(),
                sort_keys: wo.sort_keys,
                color: resolve_stdout_color(o, false),
                style: table_style(o),
                max_width: o.max_width,
                show_header: !o.out_no_header,
                redact_ptrs,
            });
        }
        if is_batch_only(fmt) {
            let _ = make_cli_batch_writer(fmt, wo.clone(), o)?;
            return Ok(Self::Tabular {
                format: fmt,
                wo,
                rows: Vec::new(),
                redact_ptrs,
                cli: Box::new(o.clone()),
            });
        }
        Ok(Self::Tree {
            writer: make_cli_tree_writer(fmt, wo, o)?,
            redact_ptrs,
        })
    }

    pub(crate) fn emit_values(
        &mut self,
        vs: &[ScalarValue],
        out: &mut OutWriter,
        em: &mut u64,
        tr: &mut Option<bool>,
    ) -> Result<(), WriteError> {
        for v in vs {
            if matches!(v, ScalarValue::Absent) {
                continue;
            }
            match self {
                Self::Tree {
                    writer,
                    redact_ptrs,
                } => {
                    if redact_ptrs.is_empty() {
                        writer.write_scalar(v, out)?;
                    } else {
                        writer.write_scalar(&redact_scalar(v.clone(), redact_ptrs), out)?;
                    }
                    out.maybe_flush()?;
                }
                Self::Tabular {
                    rows, redact_ptrs, ..
                }
                | Self::DisplayTable {
                    rows, redact_ptrs, ..
                } => {
                    rows.push(if redact_ptrs.is_empty() {
                        v.clone()
                    } else {
                        redact_scalar(v.clone(), redact_ptrs)
                    });
                }
            }
            (*em, *tr) = (*em + 1, Some(is_truthy(v)));
        }
        Ok(())
    }

    pub(crate) fn finish(self, out: &mut OutWriter) -> Result<(), WriteError> {
        match self {
            Self::Tree { mut writer, .. } => writer.finish(out).map(|_| ()),
            Self::Tabular {
                format,
                wo,
                rows,
                cli,
                ..
            } => write_scalars_as_table(format, wo, rows, &cli, out),
            Self::DisplayTable {
                rows,
                sort_keys,
                color,
                style,
                max_width,
                show_header,
                ..
            } => write_scalars_as_display_table_styled(
                &rows,
                sort_keys,
                color,
                style,
                max_width,
                show_header,
                out,
            )
            .map_err(WriteError::Io),
        }
    }
}

pub(crate) fn write_scalars_as_table(
    fmt: FormatId,
    wo: WriteOptions,
    rows: Vec<ScalarValue>,
    o: &CliOptions,
    out: &mut dyn ByteWrite,
) -> Result<(), WriteError> {
    if rows.is_empty() {
        if fmt == FormatId::Parquet {
            return Err(WriteError::UnsupportedValue(
                "cannot write Parquet output with 0 columns (empty result)",
            ));
        }
        let mut w = make_cli_batch_writer(fmt, wo, o)?;
        w.begin(&[], &[], out)?;
        let _ = w.finish(out)?;
        return Ok(());
    }
    let (names, mut trows) = project_scalar_rows(&rows, wo.sort_keys, false);
    let allow_nested = matches!(
        fmt,
        FormatId::Parquet | FormatId::Orc | FormatId::Avro | FormatId::ArrowIpc
    );
    let tys = infer_scalar_column_types(&mut trows, names.len(), allow_nested);
    let sh = TableSchema::from_pairs(names.iter().cloned().zip(tys.iter().cloned()));
    let bs = BatchTableSource::from_rows(sh, &trows)
        .map_err(|_| WriteError::UnsupportedValue("materialize rows failed"))?
        .scan(None, &[], &InlineExecutor, cancel::token())
        .map_err(|_| WriteError::UnsupportedValue("scan rows failed"))?;
    let mut w = make_cli_batch_writer(fmt, wo, o)?;
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    w.begin(&refs, &tys, out)?;
    for b in &bs {
        w.write_batch(b, out)?;
    }
    let _ = w.finish(out)?;
    Ok(())
}

fn finalize_inferred_type(ty: LogicalType) -> LogicalType {
    match ty {
        LogicalType::Null => LogicalType::Utf8,
        LogicalType::List(inner) => LogicalType::List(Box::new(finalize_inferred_type(*inner))),
        LogicalType::Struct(fields) if fields.is_empty() => LogicalType::Variant,
        LogicalType::Struct(fields) => LogicalType::Struct(
            fields
                .iter()
                .map(|(k, v)| (k.clone(), finalize_inferred_type(v.clone())))
                .collect(),
        ),
        other => other,
    }
}

fn infer_scalar_column_types(
    trows: &mut [Vec<ScalarValue>],
    ncols: usize,
    allow_nested: bool,
) -> Vec<LogicalType> {
    use stury::model::columnar::{coerce_scalar_to_type, widen_logical_type};
    let mut tys = vec![LogicalType::Null; ncols];
    for row in trows.iter() {
        for (ty, val) in tys.iter_mut().zip(row) {
            let vty = match val.logical_type() {
                LogicalType::List(_) | LogicalType::Struct(_) if !allow_nested => {
                    LogicalType::Variant
                }
                other => other,
            };
            *ty = widen_logical_type(ty, &vty);
        }
    }
    for ty in &mut tys {
        *ty = finalize_inferred_type(core::mem::replace(ty, LogicalType::Null));
    }
    for row in trows.iter_mut() {
        for (val, ty) in row.iter_mut().zip(&tys) {
            *val = coerce_scalar_to_type(ty, core::mem::replace(val, ScalarValue::Null));
        }
    }
    tys
}

fn format_raw_tsv_cell(v: &ScalarValue) -> String {
    match v {
        ScalarValue::Null | ScalarValue::Absent => String::new(),
        ScalarValue::Bool(b) => if *b { "true" } else { "false" }.into(),
        ScalarValue::Int32(n) => n.to_string(),
        ScalarValue::Int64(n) => n.to_string(),
        ScalarValue::UInt64(n) => n.to_string(),
        ScalarValue::Float64(f) => format!("{f}"),
        ScalarValue::Utf8(s) => s.clone(),
        other => compact_json_scalar(other),
    }
}

fn col_fully_redacted(col_name: &str, redact_ptrs: &[Vec<String>]) -> bool {
    redact_ptrs
        .iter()
        .any(|p| p.is_empty() || (p.len() == 1 && p[0] == col_name))
}

fn col_nested_redact_ptrs(col_name: &str, redact_ptrs: &[Vec<String>]) -> Vec<Vec<String>> {
    redact_ptrs
        .iter()
        .filter(|p| p.len() > 1 && p[0] == col_name)
        .map(|p| p[1..].to_vec())
        .collect()
}

fn redact_schema_for_ptrs(
    names: &[String],
    schema: &[LogicalType],
    redact_ptrs: &[Vec<String>],
) -> Vec<LogicalType> {
    schema
        .iter()
        .enumerate()
        .map(|(ci, ty)| {
            let fallback;
            let name = match names.get(ci) {
                Some(n) => n.as_str(),
                None => {
                    fallback = format!("col_{ci}");
                    fallback.as_str()
                }
            };
            if col_fully_redacted(name, redact_ptrs) {
                LogicalType::Utf8
            } else if !col_nested_redact_ptrs(name, redact_ptrs).is_empty()
                && matches!(
                    ty,
                    LogicalType::Struct(_) | LogicalType::List(_) | LogicalType::Variant
                )
            {
                LogicalType::Variant
            } else {
                ty.clone()
            }
        })
        .collect()
}

fn redact_batch_columns(batch: &mut OwnedBatch, names: &[String], redact_ptrs: &[Vec<String>]) {
    let raw_len = batch.raw_len();
    for (ci, col) in batch.columns.iter_mut().enumerate() {
        let fallback;
        let name = match names.get(ci) {
            Some(n) => n.as_str(),
            None => {
                fallback = format!("col_{ci}");
                fallback.as_str()
            }
        };
        if col_fully_redacted(name, redact_ptrs) {
            let vals: Vec<ScalarValue> = (0..raw_len)
                .map(|p| {
                    if col.is_absent(p) {
                        ScalarValue::Absent
                    } else {
                        ScalarValue::Utf8(REDACTED.to_owned())
                    }
                })
                .collect();
            if let Some(new_col) = ColumnVector::try_from_scalars(LogicalType::Utf8, &vals) {
                *col = new_col;
            }
            continue;
        }
        let sub_ptrs = col_nested_redact_ptrs(name, redact_ptrs);
        if !sub_ptrs.is_empty() {
            let target_ty = if matches!(
                col.logical_type,
                LogicalType::Struct(_) | LogicalType::List(_) | LogicalType::Variant
            ) {
                LogicalType::Variant
            } else {
                continue;
            };
            let vals: Vec<ScalarValue> = (0..raw_len)
                .map(|p| redact_scalar(col.slice_row_typed_scalar(p), &sub_ptrs))
                .collect();
            if let Some(new_col) = ColumnVector::try_from_scalars(target_ty, &vals) {
                *col = new_col;
            }
        }
    }
}

pub(crate) struct BatchCommon {
    out: OutWriter,
    names: Vec<String>,
    redact_ptrs: Vec<Vec<String>>,
    emitted: u64,
    truthy: Option<bool>,
}

pub(crate) enum CliBatchSink {
    Tree(Box<dyn FormatWriter>, BatchCommon, bool),
    Table {
        inner: WriterBatchSink<Box<dyn FormatBatchWriter>, OutWriter>,
        names: Vec<String>,
        redact_ptrs: Vec<Vec<String>>,
        scalar: bool,
        truthy: Option<bool>,
    },
    DisplayTable(Option<Box<TableRenderer>>, BatchCommon),
    RawTsv {
        common: BatchCommon,
        nul_term: bool,
        join: bool,
    },
}

impl CliBatchSink {
    pub(crate) fn new(
        o: &CliOptions,
        out: OutWriter,
        names: Vec<String>,
        schema: Vec<LogicalType>,
        scalar: bool,
    ) -> Result<Self, WriteError> {
        let redact_ptrs = compile_redact_pointers(&o.redact);
        let mk_common = |out, names, redact_ptrs| BatchCommon {
            out,
            names,
            redact_ptrs,
            emitted: 0,
            truthy: None,
        };
        if is_table_output(o) {
            let ren = TableRenderer::with_options(
                names.clone(),
                resolve_stdout_color(o, false),
                table_style(o),
                o.max_width,
                !o.out_no_header,
            );
            return Ok(Self::DisplayTable(
                Some(Box::new(ren)),
                mk_common(out, names, redact_ptrs),
            ));
        }
        let raw_mode = o.raw_output || matches!(o.to, Some(OutputFormat::Raw));
        if raw_mode
            && !o.ascii_output
            && !scalar
            && names.len() > 1
            && matches!(o.to, None | Some(OutputFormat::Raw))
        {
            return Ok(Self::RawTsv {
                common: mk_common(out, names, redact_ptrs),
                nul_term: o.raw_output0,
                join: o.join_output,
            });
        }
        let eff_scalar = scalar || (raw_mode && names.len() == 1);
        let (fmt, wo) = build_write_options(o);
        let b_ok = fmt.caps().flags.contains(CapFlags::WRITE_BATCH);
        if ((eff_scalar || !redact_ptrs.is_empty()) && !is_batch_only(fmt)) || !b_ok {
            return Ok(Self::Tree(
                make_cli_tree_writer(fmt, wo, o)?,
                mk_common(out, names, redact_ptrs),
                eff_scalar,
            ));
        }
        let eff_schema = if redact_ptrs.is_empty() {
            schema
        } else {
            redact_schema_for_ptrs(&names, &schema, &redact_ptrs)
        };
        Ok(Self::Table {
            inner: WriterBatchSink::new(
                make_cli_batch_writer(fmt, wo, o)?,
                out,
                names.clone(),
                eff_schema,
            ),
            names,
            redact_ptrs,
            scalar: eff_scalar,
            truthy: None,
        })
    }

    pub(crate) const fn emitted(&self) -> u64 {
        match self {
            Self::Tree(_, c, _) | Self::DisplayTable(_, c) | Self::RawTsv { common: c, .. } => {
                c.emitted
            }
            Self::Table { inner, .. } => inner.rows_written(),
        }
    }

    pub(crate) const fn last_truthy(&self) -> Option<bool> {
        match self {
            Self::Tree(_, c, _) | Self::DisplayTable(_, c) | Self::RawTsv { common: c, .. } => {
                c.truthy
            }
            Self::Table { truthy: tr, .. } => *tr,
        }
    }

    /// Drains all batches from `src` into this sink, mapping `BrokenPipe` cleanly and returning
    /// the CLI exit status (honoring `-e`/`--exit-status`).
    pub(crate) fn drain_source(
        mut self,
        src: &dyn TableSource,
        ex: &dyn Executor,
        ctx: &str,
        exit_status_flag: bool,
    ) -> super::input::Res {
        let ms = src
            .open_source(None, &[], None, None, ex, cancel::token())
            .map_err(|e| map_engine_err(ctx, e))?;
        let types = ms.schema().to_vec();
        let (mut cursor, mut batch) = (ms.new_cursor(), VectorBatch::new_with_schema(&types, 0));
        let map_sink = |e: EngineError| match e {
            EngineError::Io(IoError::BrokenPipe) => Ok(super::RunExit::BrokenPipe),
            other => Err(super::diag::CliError::rt(other)),
        };
        while cursor
            .next_batch(&mut batch, cancel::token())
            .map_err(|e| map_source_err(ctx, e))?
        {
            if batch.is_empty() {
                continue;
            }
            let owned = core::mem::replace(&mut batch, VectorBatch::new_with_schema(&types, 0));
            if let Err(e) = self.push_batch(owned) {
                return map_sink(e);
            }
        }
        match self.finish() {
            Ok(()) => Ok(super::RunExit::Code(exit_status(
                exit_status_flag,
                self.emitted(),
                self.last_truthy(),
            ))),
            Err(e) => map_sink(e),
        }
    }
}

impl BatchSink for CliBatchSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        match self {
            Self::Tree(_, c, _) | Self::RawTsv { common: c, .. } => {
                c.names = names.to_vec();
            }
            Self::Table {
                inner,
                names: dst_names,
                redact_ptrs,
                ..
            } => {
                *dst_names = names.to_vec();
                if redact_ptrs.is_empty() {
                    inner.set_output_meta(names, schema);
                } else {
                    let rschema = redact_schema_for_ptrs(names, schema, redact_ptrs);
                    inner.set_output_meta(names, &rschema);
                }
            }
            Self::DisplayTable(renderer, c) => {
                c.names = names.to_vec();
                if let Some(ren) = renderer.as_mut() {
                    ren.set_headers(names.to_vec());
                }
            }
        }
    }

    fn push_batch(&mut self, mut batch: OwnedBatch) -> Result<(), EngineError> {
        match self {
            Self::Tree(writer, c, scalar) => {
                for r in 0..batch.len() {
                    let sv = if *scalar {
                        let Some(col) = batch.columns.first() else {
                            continue;
                        };
                        col.slice_row_typed_scalar(batch_phys(&batch, r))
                    } else {
                        batch_row_struct(&batch, r, &c.names)
                    };
                    if matches!(sv, ScalarValue::Absent) {
                        continue;
                    }
                    let sv = if c.redact_ptrs.is_empty() {
                        sv
                    } else {
                        redact_scalar(sv, &c.redact_ptrs)
                    };
                    writer.write_scalar(&sv, &mut c.out)?;
                    c.out.maybe_flush().map_err(WriteError::Io)?;
                    (c.emitted, c.truthy) = (c.emitted + 1, Some(is_truthy(&sv)));
                }
                Ok(())
            }
            Self::Table {
                inner,
                names,
                redact_ptrs,
                scalar,
                truthy,
            } => {
                if !batch.is_empty() {
                    if !redact_ptrs.is_empty() {
                        redact_batch_columns(&mut batch, names, redact_ptrs);
                    }
                    if *scalar && let Some(col) = batch.columns.first() {
                        for r in (0..batch.len()).rev() {
                            let sv = col.slice_row_typed_scalar(batch_phys(&batch, r));
                            if !matches!(sv, ScalarValue::Absent) {
                                *truthy = Some(is_truthy(&sv));
                                break;
                            }
                        }
                    } else {
                        *truthy = Some(true);
                    }
                }
                inner.push_batch(batch)
            }
            Self::DisplayTable(renderer, c) => {
                if !batch.is_empty() {
                    if let Some(ren) = renderer.as_mut() {
                        if c.redact_ptrs.is_empty() {
                            ren.push_batch(&batch, &mut c.out).map_err(WriteError::Io)?;
                        } else {
                            let mut row = Vec::with_capacity(batch.columns.len());
                            for r in 0..batch.len() {
                                row.clear();
                                match redact_scalar(
                                    batch_row_struct(&batch, r, &c.names),
                                    &c.redact_ptrs,
                                ) {
                                    ScalarValue::Struct(fs) => {
                                        row.extend(fs.into_iter().map(|(_, v)| v))
                                    }
                                    other => row.resize(batch.columns.len(), other),
                                }
                                ren.push_row(&row, &mut c.out).map_err(WriteError::Io)?;
                            }
                        }
                    }
                    (c.emitted, c.truthy) = (c.emitted + batch.len() as u64, Some(true));
                }
                Ok(())
            }
            Self::RawTsv {
                common: c,
                nul_term,
                join,
            } => {
                let emit_cell = |out: &mut OutWriter,
                                 ci: usize,
                                 val: &ScalarValue|
                 -> Result<(), EngineError> {
                    if ci > 0 {
                        out.write_all(b"\t").map_err(WriteError::Io)?;
                    }
                    let cell = format_raw_tsv_cell(val);
                    if *nul_term && cell.as_bytes().contains(&0) {
                        return Err(WriteError::UnsupportedValue(
                            "value contains NUL under --raw-output0",
                        )
                        .into());
                    }
                    out.write_all(cell.as_bytes()).map_err(WriteError::Io)?;
                    Ok(())
                };
                for r in 0..batch.len() {
                    if c.redact_ptrs.is_empty() {
                        let p = batch_phys(&batch, r);
                        for (ci, col) in batch.columns.iter().enumerate() {
                            emit_cell(&mut c.out, ci, &col.slice_row_typed_scalar(p))?;
                        }
                    } else {
                        let redacted =
                            redact_scalar(batch_row_struct(&batch, r, &c.names), &c.redact_ptrs);
                        let cells: Vec<ScalarValue> = match redacted {
                            ScalarValue::Struct(fs) => fs.into_iter().map(|(_, v)| v).collect(),
                            other => vec![other; batch.columns.len()],
                        };
                        for (ci, val) in cells.iter().enumerate() {
                            emit_cell(&mut c.out, ci, val)?;
                        }
                    }
                    if *nul_term {
                        c.out.write_all(&[0]).map_err(WriteError::Io)?;
                    } else if !*join {
                        c.out.write_all(b"\n").map_err(WriteError::Io)?;
                    }
                    c.out.maybe_flush().map_err(WriteError::Io)?;
                    (c.emitted, c.truthy) = (c.emitted + 1, Some(true));
                }
                Ok(())
            }
        }
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        let out = match self {
            Self::Tree(writer, c, _) => {
                let _ = writer.finish(&mut c.out)?;
                &mut c.out
            }
            Self::Table { inner, .. } => {
                inner.finish()?;
                inner.out_mut()
            }
            Self::DisplayTable(renderer, c) => {
                if let Some(ren) = renderer.take() {
                    ren.finish(&mut c.out).map_err(WriteError::Io)?;
                }
                &mut c.out
            }
            Self::RawTsv { common: c, .. } => &mut c.out,
        };
        Ok(out.flush_final().map_err(WriteError::Io)?)
    }
}

/// Eager or metadata-deferred Hive-partitioned sink state backing [`OutputBatchSink::Partitioned`].
pub(crate) enum PartitionSinkState {
    Ready(Box<PartitionBatchSink>),
    Deferred {
        out_dir: String,
        fmt: FormatId,
        partition_by: Vec<String>,
        cli_opts: Box<CliOptions>,
        init_err: Option<EngineError>,
    },
}

/// Unified CLI columnar output [`BatchSink`] used by SQL execution, declarative pipelines, and
/// quarantine writers.
///
/// Supports rich [`CliBatchSink`], direct [`WriterBatchSink`] with [`OutWriter::flush_final`],
/// and eager or metadata-deferred [`PartitionBatchSink`].
pub(crate) enum OutputBatchSink {
    Cli(Box<CliBatchSink>),
    Writer(Box<WriterBatchSink<Box<dyn FormatBatchWriter>, OutWriter>>),
    Partitioned(PartitionSinkState),
}

impl OutputBatchSink {
    pub(crate) fn cli(sink: CliBatchSink) -> Self {
        Self::Cli(Box::new(sink))
    }

    pub(crate) fn writer(writer: Box<dyn FormatBatchWriter>, out: OutWriter) -> Self {
        Self::Writer(Box::new(WriterBatchSink::new(
            writer,
            out,
            Vec::new(),
            Vec::new(),
        )))
    }

    pub(crate) fn partitioned(sink: PartitionBatchSink) -> Self {
        Self::Partitioned(PartitionSinkState::Ready(Box::new(sink)))
    }

    pub(crate) fn deferred_partitioned(
        out_dir: String,
        fmt: FormatId,
        partition_by: Vec<String>,
        cli_opts: CliOptions,
    ) -> Self {
        Self::Partitioned(PartitionSinkState::Deferred {
            out_dir,
            fmt,
            partition_by,
            cli_opts: Box::new(cli_opts),
            init_err: None,
        })
    }

    pub(crate) const fn emitted(&self) -> u64 {
        match self {
            Self::Cli(s) => s.emitted(),
            Self::Writer(w) => w.rows_written(),
            Self::Partitioned(PartitionSinkState::Ready(p)) => p.emitted(),
            Self::Partitioned(PartitionSinkState::Deferred { .. }) => 0,
        }
    }

    pub(crate) const fn last_truthy(&self) -> Option<bool> {
        match self {
            Self::Cli(s) => s.last_truthy(),
            Self::Writer(w) => {
                if w.rows_written() > 0 {
                    Some(true)
                } else {
                    None
                }
            }
            Self::Partitioned(PartitionSinkState::Ready(p)) => {
                if p.emitted() > 0 {
                    Some(true)
                } else {
                    None
                }
            }
            Self::Partitioned(PartitionSinkState::Deferred { .. }) => None,
        }
    }
}

impl BatchSink for OutputBatchSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        match self {
            Self::Cli(s) => s.set_output_meta(names, schema),
            Self::Writer(w) => w.set_output_meta(names, schema),
            Self::Partitioned(PartitionSinkState::Ready(p)) => p.set_output_meta(names, schema),
            Self::Partitioned(state) => {
                let res = match state {
                    PartitionSinkState::Deferred {
                        out_dir,
                        fmt,
                        partition_by,
                        cli_opts,
                        ..
                    } => PartitionBatchSink::new(
                        out_dir,
                        *fmt,
                        partition_by,
                        names,
                        schema,
                        cli_opts,
                    ),
                    PartitionSinkState::Ready(_) => unreachable!(),
                };
                match res {
                    Ok(sink) => *state = PartitionSinkState::Ready(Box::new(sink)),
                    Err(e) => {
                        if let PartitionSinkState::Deferred { init_err, .. } = state {
                            *init_err = Some(EngineError::Source(SourceError::new(
                                "pipeline",
                                SourceErrorKind::InvalidArgument,
                                e.message,
                            )));
                        }
                    }
                }
            }
        }
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        match self {
            Self::Cli(s) => s.push_batch(batch),
            Self::Writer(w) => w.push_batch(batch),
            Self::Partitioned(PartitionSinkState::Ready(p)) => p.push_batch(batch),
            Self::Partitioned(PartitionSinkState::Deferred { init_err, .. }) => {
                Err(init_err.take().unwrap_or_else(|| {
                    EngineError::Source(SourceError::new(
                        "pipeline",
                        SourceErrorKind::InvalidArgument,
                        "partition sink was not initialized with output metadata",
                    ))
                }))
            }
        }
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        match self {
            Self::Cli(s) => s.finish(),
            Self::Writer(w) => {
                w.finish()?;
                w.out_mut().flush_final().map_err(EngineError::Io)
            }
            Self::Partitioned(PartitionSinkState::Ready(p)) => p.finish(),
            Self::Partitioned(PartitionSinkState::Deferred { init_err, .. }) => {
                match init_err.take() {
                    Some(err) => Err(err),
                    None => Ok(()),
                }
            }
        }
    }
}

#[cfg(all(test, feature = "fmt-markdown"))]
mod tests {
    use super::*;
    use stury::engine::nav::NavResult;
    use stury::formats::markdown::parse_markdown;

    #[test]
    fn write_nav_result_markdown_truthiness_and_match_count() {
        let (tape, _) = parse_markdown(
            b"# Title\n\nPara 1.\n\nPara 2.\n",
            &stury::formats::markdown::MarkdownOptions::default(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        let make_sink = || SqValueSink::Tree {
            writer: Box::new(
                stury::formats::markdown::MarkdownWriter::new(Default::default()).unwrap(),
            ),
            redact_ptrs: Vec::new(),
        };
        let opts = WriteOptions::default();
        let mut out = OutWriter::sink();
        let mut sink = make_sink();

        // Non-matching out-of-bounds handle emits 0 bytes and returns `None` (never `Some(false)`).
        let empty = NavResult {
            value: NavValue::NodeSet(vec![u32::MAX]),
            display_suffix: DisplaySuffix::Default,
            normalized_paths: Vec::new(),
        };
        let (em0, tr0) = write_nav_result(
            &empty,
            &tape,
            FormatId::Markdown,
            &opts,
            &mut sink,
            &mut out,
        )
        .unwrap();
        assert_eq!(em0, 0);
        assert_eq!(tr0, None);

        // Two distinct paragraph/heading nodes return count 2 and `Some(true)`.
        let handles: Vec<u32> = tape
            .nodes()
            .iter()
            .enumerate()
            .filter_map(|(i, n)| {
                (n.kind() == Some(NodeKind::Element)
                    && tape
                        .nodes()
                        .get(i + 1)
                        .and_then(|&t| tape.raw_bytes(t))
                        .is_some_and(|b| b == b"p"))
                .then_some(i as u32)
            })
            .collect();
        assert_eq!(handles.len(), 2);
        let nonempty = NavResult {
            value: NavValue::NodeSet(handles),
            display_suffix: DisplaySuffix::Default,
            normalized_paths: Vec::new(),
        };
        let (em2, tr2) = write_nav_result(
            &nonempty,
            &tape,
            FormatId::Markdown,
            &opts,
            &mut sink,
            &mut out,
        )
        .unwrap();
        assert_eq!(em2, 2);
        assert_eq!(tr2, Some(true));
    }
}

#[cfg(test)]
mod redact_and_tabular_tests {
    use super::*;
    use crate::cli::test_util::TempDir;

    #[test]
    fn raw_tsv_and_batch_only_table_sink_enforce_redact() {
        let dir = TempDir::new("render-redact");

        let names = vec!["name".to_owned(), "secret".to_owned(), "ssn".to_owned()];
        let schema = vec![LogicalType::Utf8, LogicalType::Utf8, LogicalType::Int64];
        let mk_batch = || {
            let mut b = VectorBatch::new_with_schema(&schema, 2);
            b.columns[0] = ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[
                    ScalarValue::Utf8("alice".into()),
                    ScalarValue::Utf8("bob".into()),
                ],
            )
            .unwrap();
            b.columns[1] = ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[
                    ScalarValue::Utf8("top-secret-1".into()),
                    ScalarValue::Utf8("top-secret-2".into()),
                ],
            )
            .unwrap();
            b.columns[2] = ColumnVector::try_from_scalars(
                LogicalType::Int64,
                &[ScalarValue::Int64(123456789), ScalarValue::Int64(987654321)],
            )
            .unwrap();
            b.raw_len = 2;
            b
        };

        // 1. RawTsv sink must redact matching columns.
        let tsv_path = dir.join("out.tsv");
        let o_raw = CliOptions {
            raw_output: true,
            redact: vec!["/secret".into(), "/ssn".into()],
            output_file: Some(tsv_path.to_string_lossy().into_owned()),
            ..CliOptions::default()
        };
        let out_raw = OutWriter::for_options(&o_raw).unwrap();
        let mut raw_sink =
            CliBatchSink::new(&o_raw, out_raw, names.clone(), schema.clone(), false).unwrap();
        assert!(matches!(raw_sink, CliBatchSink::RawTsv { .. }));
        raw_sink.push_batch(mk_batch()).unwrap();
        raw_sink.finish().unwrap();
        let tsv = std::fs::read_to_string(&tsv_path).unwrap();
        assert!(!tsv.contains("top-secret-1"), "leaked secret: {tsv}");
        assert!(!tsv.contains("123456789"), "leaked ssn: {tsv}");
        assert_eq!(
            tsv,
            format!("alice\t{REDACTED}\t{REDACTED}\nbob\t{REDACTED}\t{REDACTED}\n")
        );

        // 2. Batch-only Table sink (STY) must redact matching columns before WriterBatchSink.
        let sty_path = dir.join("out.sty");
        let o_sty = CliOptions {
            to: Some(OutputFormat::Format(FormatId::Sty)),
            redact: vec!["/secret".into(), "/ssn".into()],
            output_file: Some(sty_path.to_string_lossy().into_owned()),
            ..CliOptions::default()
        };
        let out_sty = OutWriter::for_options(&o_sty).unwrap();
        let mut sty_sink =
            CliBatchSink::new(&o_sty, out_sty, names.clone(), schema.clone(), false).unwrap();
        assert!(matches!(sty_sink, CliBatchSink::Table { .. }));
        sty_sink.push_batch(mk_batch()).unwrap();
        sty_sink.finish().unwrap();

        let sty_bytes = std::fs::read(&sty_path).unwrap();
        assert!(
            !sty_bytes.windows(12).any(|w| w == b"top-secret-1"),
            "STY output leaked secret string"
        );
        // Verify readable back with redacted values.
        let src = super::super::io::InputSource::from_bytes(sty_bytes, "out.sty");
        let tbl =
            super::super::input::table_source_from_input(src, FormatId::Sty, &o_sty, None).unwrap();
        let batches = tbl
            .scan(None, &[], &InlineExecutor, cancel::token())
            .unwrap();
        assert_eq!(batches.len(), 1);
        assert_eq!(
            batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8("alice".into())
        );
        assert_eq!(
            batches[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(REDACTED.into())
        );
        assert_eq!(
            batches[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Utf8(REDACTED.into())
        );
    }

    #[test]
    fn sq_value_sink_tabular_preserves_out_sheet_option() {
        let dir = TempDir::new("render-sheet");
        let db_path = dir.join("out.sqlite");
        let o = CliOptions {
            to: Some(OutputFormat::Format(FormatId::Sqlite)),
            out_sheet: Some("custom_tbl".into()),
            output_file: Some(db_path.to_string_lossy().into_owned()),
            ..CliOptions::default()
        };
        let mut out = OutWriter::for_options(&o).unwrap();
        let mut sink = SqValueSink::for_cli(&o).unwrap();
        let (mut em, mut tr) = (0u64, None);
        sink.emit_values(
            &[ScalarValue::Struct(vec![(
                Box::from("k"),
                ScalarValue::Int64(7),
            )])],
            &mut out,
            &mut em,
            &mut tr,
        )
        .unwrap();
        sink.finish(&mut out).unwrap();
        out.flush_final().unwrap();

        let bytes = std::fs::read(&db_path).unwrap();
        let db = stury::formats::sqlite::SqliteReader::open(stury::host::SliceReadAt::new(&bytes))
            .unwrap();
        assert!(
            db.find_table("custom_tbl").is_some(),
            "expected custom_tbl in sqlite tables, got {:?}",
            db.tables()
        );
    }
}
