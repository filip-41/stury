//! `stury pipeline <SPEC_OR_NAME> [--config PATH] [--dry-run] [--explain]` CLI subcommand.
//!
//! Resolves declarative pipeline specs from standalone TOML/YAML/JSON files or `[pipeline.<name>]`
//! sections inside `stury.toml`, attaches file/glob sources, anonymization keys/rules, compiled
//! schemas, quarantine writers, and target format or Hive-partitioned output sinks, then runs
//! the entire pipeline in-process via [`stury::ops::pipeline::run_pipeline`] with zero
//! intermediate serialization.

#![forbid(unsafe_code)]

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use stury::engine::{BatchSink, BudgetPool, EngineError, WriterBatchSink};
use stury::host::{IoError, MonotonicClock};
use stury::model::columnar::{LogicalType, OwnedBatch};
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::FormatBatchWriter;
use stury::ops::anonymize::{parse_key_spec, parse_rules_toml};
use stury::ops::pipeline::{
    CheckOnError, DEFAULT_PIPELINE_MEMORY_BYTES, PipelineError, PipelineResources, PipelineSpec,
    StageSpec, parse_pipeline_from_config, parse_pipeline_spec, run_pipeline as exec_pipeline,
};
use stury::ops::query::TableSource;
use stury::ops::schema::{EmptyResolver, SchemaDialect, SchemaLoadOptions};

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::cancel;
use super::config::{ProjectConfig, find_stury_toml};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK};
use super::glob::expand_local_glob;
use super::input::{Res, probe_primary};
use super::io::{LazyExecutor, detect_format_from_path};
use super::out::{
    OutWriter, build_write_options_for, check_binary_stdout_tty, make_cli_batch_writer,
};
use super::partition_write::PartitionBatchSink;
use super::schema::{detect_schema_dialect, load_schema_bytes, parse_schema_dialect_name};

/// Thin [`BatchSink`] wrapper around [`WriterBatchSink`] that calls [`OutWriter::flush_final`]
/// on completion (committing compressed streams and atomic file writes).
struct FlushingWriterSink(WriterBatchSink<Box<dyn FormatBatchWriter>, OutWriter>);

impl FlushingWriterSink {
    fn new(writer: Box<dyn FormatBatchWriter>, out: OutWriter) -> Self {
        Self(WriterBatchSink::new(writer, out, Vec::new(), Vec::new()))
    }
}

impl BatchSink for FlushingWriterSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        self.0.set_output_meta(names, schema);
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        self.0.push_batch(batch)
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        self.0.finish()?;
        self.0.out_mut().flush_final().map_err(EngineError::Io)
    }
}

/// Deferred [`PartitionBatchSink`] initialized once final output column metadata is known.
struct DeferredPartitionSink {
    out_dir: String,
    fmt: FormatId,
    partition_by: Vec<String>,
    cli_opts: CliOptions,
    inner: Option<PartitionBatchSink>,
    init_err: Option<EngineError>,
}

impl DeferredPartitionSink {
    fn new(
        out_dir: String,
        fmt: FormatId,
        partition_by: Vec<String>,
        cli_opts: CliOptions,
    ) -> Self {
        Self {
            out_dir,
            fmt,
            partition_by,
            cli_opts,
            inner: None,
            init_err: None,
        }
    }
}

impl BatchSink for DeferredPartitionSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        match PartitionBatchSink::new(
            &self.out_dir,
            self.fmt,
            &self.partition_by,
            names,
            schema,
            &self.cli_opts,
        ) {
            Ok(sink) => self.inner = Some(sink),
            Err(e) => {
                self.init_err = Some(EngineError::Source(stury::model::SourceError::new(
                    "pipeline",
                    stury::model::SourceErrorKind::InvalidArgument,
                    e.message,
                )));
            }
        }
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        if let Some(err) = self.init_err.take() {
            return Err(err);
        }
        let Some(ref mut inner) = self.inner else {
            return Err(EngineError::Source(stury::model::SourceError::new(
                "pipeline",
                stury::model::SourceErrorKind::InvalidArgument,
                "partition sink was not initialized with output metadata",
            )));
        };
        inner.push_batch(batch)
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        if let Some(err) = self.init_err.take() {
            return Err(err);
        }
        if let Some(ref mut inner) = self.inner {
            inner.finish()?;
        }
        Ok(())
    }
}

enum PipelineOutSink {
    Format(Box<FlushingWriterSink>),
    Partitioned(Box<DeferredPartitionSink>),
}

impl BatchSink for PipelineOutSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        match self {
            Self::Format(s) => s.set_output_meta(names, schema),
            Self::Partitioned(s) => s.set_output_meta(names, schema),
        }
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        match self {
            Self::Format(s) => s.push_batch(batch),
            Self::Partitioned(s) => s.push_batch(batch),
        }
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        match self {
            Self::Format(s) => s.finish(),
            Self::Partitioned(s) => s.finish(),
        }
    }
}

fn resolve_rel_path(base_dir: &Path, raw: &str) -> PathBuf {
    let p = Path::new(raw);
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        base_dir.join(p)
    }
}

fn expand_pipeline_source_paths(base_dir: &Path, pattern: &str) -> Result<Vec<String>, E> {
    if pattern == "-" {
        return Ok(vec![String::from("-")]);
    }
    let joined = resolve_rel_path(base_dir, pattern);
    let pat_str = joined.to_string_lossy().replace('\\', "/");
    let matched = expand_local_glob(&pat_str, None)?;
    if matched.is_empty() {
        return Err(E::usage(format!(
            "stury: pipeline source glob '{pattern}' matched 0 files"
        )));
    }
    Ok(matched)
}

fn load_source_table(
    base_dir: &Path,
    path: &str,
    format: Option<FormatId>,
    table: Option<&str>,
    md_view: Option<&str>,
    base_opts: &CliOptions,
) -> Result<Arc<dyn TableSource>, E> {
    let files = expand_pipeline_source_paths(base_dir, path)?;
    let mut o_src = base_opts.clone();
    o_src.files = files;
    o_src.from = format;
    o_src.sheet = table.map(str::to_owned);
    if let Some(mv) = md_view {
        use stury::formats::markdown::MarkdownView;
        o_src.md_view = Some(match mv.trim().to_ascii_lowercase().as_str() {
            "sections" => MarkdownView::Sections,
            "tables" => MarkdownView::Tables,
            "code" => MarkdownView::Code,
            "links" => MarkdownView::Links,
            other => {
                return Err(E::usage(format!(
                    "stury: invalid pipeline source.md_view '{other}' (expected sections, tables, code, or links)"
                )));
            }
        });
    }
    let primary = probe_primary(&o_src, false, None)?
        .ok_or_else(|| E::usage(format!("stury: pipeline source '{path}' produced no input")))?;
    Ok(primary.table)
}

fn open_pipeline_batch_writer(
    fmt: FormatId,
    table_name: Option<&str>,
    o: &CliOptions,
) -> Result<Box<dyn FormatBatchWriter>, E> {
    if !fmt.caps().flags.contains(CapFlags::WRITE_BATCH) {
        return Err(E::usage(format!(
            "stury: pipeline sink format '{}' does not support columnar batch writes",
            fmt.name()
        )));
    }
    let mut w_cli = o.clone();
    if let Some(t) = table_name {
        w_cli.out_sheet = Some(t.to_owned());
    }
    let wo = build_write_options_for(&w_cli, fmt);
    make_cli_batch_writer(fmt, wo, &w_cli).map_err(E::use_err)
}

fn parse_pipeline_schema_dialect(
    path: &Path,
    bytes: &[u8],
    explicit: Option<&str>,
    o: &CliOptions,
) -> Result<SchemaDialect, E> {
    if let Some(raw) = explicit {
        let trimmed = raw.trim();
        if let Some(d) = parse_schema_dialect_name(trimmed) {
            return Ok(d);
        }
        return match trimmed.to_ascii_lowercase().as_str() {
            "xsd-1.0" => Ok(SchemaDialect::Xsd10),
            "json-draft-04" | "draft-04" => Ok(SchemaDialect::JsonDraft04),
            "json-draft-06" | "draft-06" => Ok(SchemaDialect::JsonDraft06),
            "json-draft-07" | "draft-07" => Ok(SchemaDialect::JsonDraft07),
            "json-draft-2019-09" | "draft-2019-09" => Ok(SchemaDialect::JsonDraft201909),
            "json-draft-2020-12" | "draft-2020-12" => Ok(SchemaDialect::JsonDraft202012),
            other => Err(E::usage(format!(
                "stury: unsupported pipeline check schema dialect '{other}'"
            ))),
        };
    }
    Ok(detect_schema_dialect(
        &path.to_string_lossy(),
        bytes,
        o.schema_draft,
        o.schema_dtd,
    ))
}

fn load_pipeline_spec(
    spec_or_name: &str,
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
) -> Result<(PipelineSpec, PathBuf), E> {
    let cand = Path::new(spec_or_name);
    let looks_like_file = cand.is_file()
        || matches!(
            cand.extension()
                .and_then(|e| e.to_str())
                .map(str::to_ascii_lowercase)
                .as_deref(),
            Some("toml" | "yaml" | "yml" | "json" | "jsonc" | "json5")
        );

    if looks_like_file {
        let raw = fs::read(cand).map_err(|e| E::usage(format!("stury: {spec_or_name}: {e}")))?;
        let fmt = detect_format_from_path(Some(spec_or_name));
        let spec = parse_pipeline_spec(&raw, fmt).map_err(|e| E::usage(format!("stury: {e}")))?;
        let base_dir = cand
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map_or_else(|| PathBuf::from("."), Path::to_path_buf);
        return Ok((spec, base_dir));
    }

    let cfg_path = find_stury_toml(o, cfg).ok_or_else(|| {
        E::usage(format!(
            "stury: pipeline '{spec_or_name}' is neither an existing spec file nor found in any stury.toml (pass --config PATH)"
        ))
    })?;
    let raw =
        fs::read(&cfg_path).map_err(|e| E::usage(format!("stury: {}: {e}", cfg_path.display())))?;
    let spec = parse_pipeline_from_config(&raw, spec_or_name)
        .map_err(|e| E::usage(format!("stury: {e}")))?;
    let base_dir = cfg_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map_or_else(|| PathBuf::from("."), Path::to_path_buf);
    Ok((spec, base_dir))
}

fn map_pipeline_err(e: PipelineError) -> E {
    match e {
        PipelineError::Cancelled => cancel::cancelled_error(),
        PipelineError::Spec(m) => E::usage(format!("stury: pipeline spec error: {m}")),
        PipelineError::Unsupported(m) => E::usage(format!("stury: {m}")),
        PipelineError::ValidationFailed {
            stage_index,
            error_count,
            first_message,
        } => E {
            exit_code: EXIT_FALSE_OR_DIRTY,
            message: format!(
                "stury: pipeline check stage[{stage_index}] failed with {error_count} error(s): {first_message}"
            ),
            snippet: None,
            hint: None,
        },
        other => E::runtime(format!("stury: {other}")),
    }
}

pub(crate) fn run_pipeline(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.files.is_empty() {
        return Err(E::usage(
            "stury: pipeline requires <SPEC_FILE_OR_NAME> (see 'stury help pipeline')",
        ));
    }
    if o.files.len() > 1 {
        return Err(E::usage(format!(
            "stury: pipeline takes a single <SPEC_OR_NAME> argument, unexpected '{}'",
            o.files[1]
        )));
    }

    let (mut spec, base_dir) = load_pipeline_spec(&o.files[0], o, cfg)?;
    if let Some(mem) = o.max_memory {
        spec.max_memory = Some(mem);
    }
    if let Some(ref out_file) = o.output_file {
        spec.sink.path = out_file.clone();
    }
    if let Some(OutputFormat::Format(fmt)) = o.to {
        spec.sink.format = Some(fmt);
    }

    if o.merge_dry_run {
        let mut out = io::stdout().lock();
        let _ = write!(out, "{}", spec.format_explain());
        return Ok(RunExit::Code(EXIT_OK));
    }
    if o.explain && !o.explain_analyze {
        let mut se = io::stderr().lock();
        let _ = write!(se, "{}", spec.format_explain());
        return Ok(RunExit::Code(EXIT_OK));
    }

    if spec.source.path.is_empty() {
        return Err(E::usage("stury: pipeline spec is missing [source].path"));
    }

    // 1. Load primary source table.
    let primary = load_source_table(
        &base_dir,
        &spec.source.path,
        spec.source.format,
        spec.source.effective_table(),
        spec.source.md_view.as_deref(),
        o,
    )?;
    let mut resources = PipelineResources::new(primary);

    // 2. Preload per-stage resources (with tables, anonymize keys/rules, schemas, quarantine sinks).
    for (idx, stage) in spec.stages.iter().enumerate() {
        match stage {
            StageSpec::Query(q) => {
                if !q.with_tables.is_empty() {
                    let mut map = BTreeMap::new();
                    for (alias, wspec) in &q.with_tables {
                        let tsrc = load_source_table(
                            &base_dir,
                            &wspec.path,
                            wspec.format,
                            wspec.table.as_deref(),
                            None,
                            o,
                        )?;
                        map.insert(alias.clone(), tsrc);
                    }
                    resources.with_tables.insert(idx, map);
                }
            }
            StageSpec::Anonymize(a) => {
                if let Some(ref env_name) = a.key_env {
                    let raw = env::var(env_name).map_err(|_| {
                        E::usage(format!(
                            "stury: pipeline anonymize stage[{idx}] environment variable '{env_name}' is not set"
                        ))
                    })?;
                    let key = parse_key_spec(&raw).map_err(|e| E::usage(format!("stury: {e}")))?;
                    resources.anon_keys.insert(idx, key);
                }
                if let Some(ref rf) = a.rules_file {
                    let rpath = resolve_rel_path(&base_dir, rf);
                    let content = fs::read_to_string(&rpath)
                        .map_err(|e| E::usage(format!("stury: {}: {e}", rpath.display())))?;
                    let extra =
                        parse_rules_toml(&content).map_err(|e| E::usage(format!("stury: {e}")))?;
                    resources.anon_extra_rules.insert(idx, extra);
                }
            }
            StageSpec::Check(c) => {
                if let Some(ref sp) = c.schema {
                    let spath = resolve_rel_path(&base_dir, sp);
                    let bytes = fs::read(&spath)
                        .map_err(|e| E::usage(format!("stury: {}: {e}", spath.display())))?;
                    let dialect =
                        parse_pipeline_schema_dialect(&spath, &bytes, c.dialect.as_deref(), o)?;
                    #[allow(clippy::field_reassign_with_default)]
                    let opts = {
                        let mut opts = SchemaLoadOptions::default();
                        opts.dialect = Some(dialect);
                        opts
                    };
                    let doc = load_schema_bytes(&bytes, dialect, &opts, &EmptyResolver)
                        .map_err(|e| E::usage(format!("stury: schema {}: {e}", spath.display())))?;
                    resources.schemas.insert(idx, Arc::new(doc));
                }
                if c.on_error == CheckOnError::Quarantine
                    && let Some(ref qp) = c.quarantine
                {
                    let qpath = resolve_rel_path(&base_dir, qp);
                    let qpath_str = qpath.to_string_lossy().into_owned();
                    let qfmt = c
                        .quarantine_format
                        .or_else(|| detect_format_from_path(Some(&qpath_str)))
                        .unwrap_or(FormatId::Ndjson);
                    let mut q_cli = o.clone();
                    q_cli.output_file = Some(qpath_str);
                    q_cli.out_sheet = None;
                    let q_out = OutWriter::for_options(&q_cli)?;
                    let q_writer = open_pipeline_batch_writer(qfmt, None, &q_cli)?;
                    resources
                        .quarantine_sinks
                        .insert(idx, Box::new(FlushingWriterSink::new(q_writer, q_out)));
                }
            }
            _ => {}
        }
    }

    // 3. Configure output sink (direct FormatBatchWriter or Hive-partitioned PartitionBatchSink).
    // Resolve `spec.sink.path` against `base_dir` ONLY when CLI `-o` was not provided; CLI `-o`
    // paths are always interpreted relative to CWD.
    let sink_path_resolved = if let Some(ref out_file) = o.output_file {
        if out_file.is_empty() || out_file == "-" {
            None
        } else {
            Some(out_file.clone())
        }
    } else if spec.sink.path.is_empty() || spec.sink.path == "-" {
        None
    } else {
        Some(
            resolve_rel_path(&base_dir, &spec.sink.path)
                .to_string_lossy()
                .into_owned(),
        )
    };
    let out_fmt = spec
        .sink
        .format
        .or_else(|| detect_format_from_path(sink_path_resolved.as_deref()))
        .unwrap_or(FormatId::Ndjson);

    let mut sink_cli = o.clone();
    sink_cli.output_file = sink_path_resolved.clone();
    sink_cli.to = Some(OutputFormat::Format(out_fmt));
    if spec.sink.partition_by.is_empty() {
        check_binary_stdout_tty(&sink_cli, out_fmt)?;
    }

    let mut sink = if !spec.sink.partition_by.is_empty() {
        let out_dir = sink_path_resolved.ok_or_else(|| {
            E::usage("stury: pipeline sink.partition_by requires a non-empty sink.path directory")
        })?;
        PipelineOutSink::Partitioned(Box::new(DeferredPartitionSink::new(
            out_dir,
            out_fmt,
            spec.sink.partition_by.clone(),
            sink_cli,
        )))
    } else {
        let out_w = OutWriter::for_options(&sink_cli)?;
        let bw = open_pipeline_batch_writer(out_fmt, spec.sink.table.as_deref(), &sink_cli)?;
        PipelineOutSink::Format(Box::new(FlushingWriterSink::new(bw, out_w)))
    };

    // 4. Execute in-process under a single shared BudgetPool + CancelToken.
    let limit = spec.max_memory.unwrap_or(DEFAULT_PIPELINE_MEMORY_BYTES);
    let budget = Arc::new(BudgetPool::new(limit, None));
    let ex = LazyExecutor::new(o.threads);
    let clock = MonotonicClock::new();

    match exec_pipeline(
        &spec,
        resources,
        Some(budget),
        ex.select(None),
        cancel::token(),
        &clock,
        &mut sink,
    ) {
        Ok(report) => {
            if o.explain_analyze {
                let mut se = io::stderr().lock();
                let _ = writeln!(
                    se,
                    "{}== Execution Report ==\nrows_in={} rows_out={} quarantined={} peak_mem_bytes={}",
                    spec.format_explain(),
                    report.rows_in,
                    report.rows_out,
                    report.rows_quarantined,
                    report.peak_memory_bytes
                );
            }
            Ok(RunExit::Code(EXIT_OK))
        }
        Err(PipelineError::Engine(EngineError::Io(IoError::BrokenPipe))) => Ok(RunExit::BrokenPipe),
        Err(e) => Err(map_pipeline_err(e)),
    }
}
