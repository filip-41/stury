//! CLI integration for `stury check --schema` and `stury schema <infer|impact|migrate|codegen>`.

#![forbid(unsafe_code)]

use std::borrow::Cow;
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs;
use std::io::{self, IsTerminal, Write};
use std::path::{Component, Path, PathBuf};

use stury::engine::EngineError;
use stury::formats::dispatch::for_each_doc_tape;
use stury::host::ByteWrite;
use stury::model::columnar::{ColumnVector, OwnedBatch, ScalarValue as SV};
use stury::model::format::FormatId as F;
use stury::model::{SourceError, SourceErrorKind};
use stury::ops::schema::codegen::{self, CodegenOptions, CodegenTarget, PythonStyle};
use stury::ops::schema::{
    CompatMode, CompatVerdict, InferOptions, SchemaDialect, SchemaDoc, SchemaError, SchemaInferrer,
    SchemaLoadOptions, SchemaResolver, SubsumptionOptions, SubsumptionVerdict, ValidateOptions,
    ValidateScratch, ValidationReport, analyze_impact, analyze_json_schema_impact, load_dtd_schema,
    load_json_schema, load_xsd_schema, parse_ddl_schema_with_options, validate_batch_named,
    validate_json_bytes, validate_tape, validate_xml_bytes, validate_xml_internal_dtd,
};

use super::RunExit;
use super::args::{CliDupsPolicy, CliOptions, OutputFormat, SchemaSubcmd};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, EXIT_RUNTIME};
use super::input::{
    Obj, Res, StrErr, batch_row_struct, finish_qg, for_each_line, handle_empty_walk, input_files,
    into_br, is_fatal_batch_err, map_write_err, read_opts_from_cli, table_source_from_input_ex,
    validate_one_file,
};
use super::io::{
    InputSource, LazyExecutor, has_uri_scheme, open_input_cli, read_file_bounded,
    read_regular_file_capped,
};
use super::out::{OutWriter, compact_json_scalar};
use super::parity::{REDACTED, any_pointer_matches, validate_dups_bytes};
use super::quarantine::{QuarantineGuard, QuarantineProblem, is_circuit_breaker_error};
use super::report_ci::CiFinding;
use super::xinclude::maybe_expand_xinclude;

const MAX_RESOLVED_BYTES: u64 = 16 * 1024 * 1024;
const FS_BASE_URI: &str = "stury-fs://local/root/";

struct FailRow {
    file: String,
    record: Option<u64>,
    rule: String,
    instance_path: String,
    schema_path: String,
    message: String,
}

struct FsResolver {
    base: Option<PathBuf>,
    cap: u64,
    used: Cell<u64>,
}

impl FsResolver {
    fn new(dir: &Path, max_memory: Option<usize>, allow_files: bool) -> Self {
        Self {
            base: allow_files.then(|| fs::canonicalize(dir).ok()).flatten(),
            cap: max_memory.map_or(MAX_RESOLVED_BYTES, |m| MAX_RESOLVED_BYTES.min(m as u64)),
            used: Cell::new(0),
        }
    }
}

impl SchemaResolver for FsResolver {
    fn resolve(&self, uri: &str) -> Option<Cow<'_, [u8]>> {
        let (base, t) = (self.base.as_ref()?, uri.trim());
        let rel = match t.strip_prefix(FS_BASE_URI) {
            Some(rest) => rest,
            None if has_uri_scheme(t) => return None,
            None => t,
        };
        let p = Path::new(rel);
        if rel.is_empty()
            || p.is_absolute()
            || p.components().any(|c| {
                matches!(
                    c,
                    Component::ParentDir | Component::RootDir | Component::Prefix(_)
                )
            })
        {
            return None;
        }
        let canon = fs::canonicalize(base.join(p)).ok()?;
        if !canon.starts_with(base) {
            return None;
        }
        let used = self.used.get();
        let buf = read_regular_file_capped(&canon, self.cap.checked_sub(used)?).ok()?;
        self.used.set(used.saturating_add(buf.len() as u64));
        Some(Cow::Owned(buf))
    }
}

fn detect_dialect(path: &str, bytes: &[u8], o: &CliOptions) -> SchemaDialect {
    if o.schema_dtd {
        return SchemaDialect::XmlDtd;
    }
    if let Some(ext) = Path::new(path).extension().and_then(|e| e.to_str()) {
        match ext.to_ascii_lowercase().as_str() {
            "dtd" => return SchemaDialect::XmlDtd,
            "xsd" => return SchemaDialect::Xsd10,
            "sql" | "ddl" => return SchemaDialect::SqlDdl,
            "json" | "schema" => {
                return o.schema_draft.unwrap_or(SchemaDialect::JsonDraft202012);
            }
            _ => {}
        }
    }
    let t = bytes
        .strip_prefix(b"\xEF\xBB\xBF")
        .unwrap_or(bytes)
        .trim_ascii_start();
    if [
        b"<!ELEMENT".as_slice(),
        b"<!ATTLIST",
        b"<!ENTITY",
        b"<!NOTATION",
    ]
    .into_iter()
    .any(|kw| t.starts_with(kw))
    {
        return SchemaDialect::XmlDtd;
    }
    if t.starts_with(b"<") {
        return SchemaDialect::Xsd10;
    }
    let is_ddl = t.starts_with(b"--")
        || t.starts_with(b"/*")
        || [b"CREATE".as_slice(), b"ALTER", b"DROP", b"WITH"]
            .into_iter()
            .any(|kw| {
                t.len() > kw.len()
                    && t[..kw.len()].eq_ignore_ascii_case(kw)
                    && t[kw.len()].is_ascii_whitespace()
            });
    if is_ddl {
        SchemaDialect::SqlDdl
    } else {
        o.schema_draft.unwrap_or(SchemaDialect::JsonDraft202012)
    }
}

struct LoadedRaw {
    doc: SchemaDoc,
    raw: Vec<u8>,
    base_dir: Option<PathBuf>,
    opts: SchemaLoadOptions,
}

fn load_schema_raw(path: &str, o: &CliOptions) -> Result<LoadedRaw, E> {
    let raw = read_file_bounded(path, o.max_memory)?;
    let dir = Path::new(path)
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let resolver = FsResolver::new(dir, o.max_memory, o.schema_file_refs.unwrap_or(true));
    let mut opts = SchemaLoadOptions {
        dialect: o.schema_draft,
        base_uri: Some(String::from(FS_BASE_URI)),
        assert_format: o.schema_format_assert,
        ..SchemaLoadOptions::default()
    };
    if let Some(d) = o.max_depth {
        opts.max_depth = d;
    }
    if let Some(n) = o.max_nodes {
        opts.max_nodes = n;
    }
    let me = |e: SchemaError| E::usage(format!("stury: {path}: {e}"));
    let doc = match detect_dialect(path, &raw, o) {
        SchemaDialect::XmlDtd => load_dtd_schema(&raw, &opts).map_err(me)?,
        SchemaDialect::Xsd10 => load_xsd_schema(&raw, &opts, &resolver).map_err(me)?,
        SchemaDialect::SqlDdl => parse_ddl_schema_with_options(
            core::str::from_utf8(&raw)
                .map_err(|_| E::usage(format!("stury: {path}: non-UTF-8 DDL")))?,
            &opts,
        )
        .map_err(me)?,
        _ => load_json_schema(&raw, &opts, &resolver).map_err(me)?,
    };
    Ok(LoadedRaw {
        doc,
        raw,
        base_dir: resolver.base,
        opts,
    })
}

fn load_schema_doc(path: &str, o: &CliOptions) -> Result<SchemaDoc, E> {
    load_schema_raw(path, o).map(|r| r.doc)
}

pub(crate) fn validate_schema_file(path: &str, o: &CliOptions) -> Result<(), E> {
    load_schema_doc(path, o).map(|_| ())
}

fn validate_opts(o: &CliOptions) -> ValidateOptions {
    let mut vo = ValidateOptions::default();
    vo.assert_format = o.schema_format_assert;
    if let Some(d) = o.max_depth {
        vo.max_depth = d;
    }
    if let Some(s) = o.max_steps {
        vo.max_steps = usize::try_from(s).unwrap_or(usize::MAX);
    }
    vo
}

fn json_mode(o: &CliOptions) -> bool {
    o.schema_json
        .unwrap_or(matches!(o.to, Some(OutputFormat::Format(F::Json))))
}
fn is_col(f: F) -> bool {
    matches!(
        f,
        F::Parquet
            | F::Orc
            | F::ArrowIpc
            | F::Avro
            | F::Sty
            | F::Sqlite
            | F::Csv
            | F::Tsv
            | F::Xlsx
            | F::Ods
    )
}
const fn vstr(v: CompatVerdict) -> &'static str {
    match v {
        CompatVerdict::Compatible => "compatible",
        CompatVerdict::ReviewRequired => "review_required",
        CompatVerdict::Breaking => "breaking",
    }
}
fn write_out(o: &CliOptions, text: &str) -> Res {
    let mut out = OutWriter::for_options(o)?;
    if let Err(e) = out
        .write_all(text.as_bytes())
        .and_then(|()| out.flush_final())
    {
        return map_write_err(stury::model::write::WriteError::Io(e));
    }
    Ok(RunExit::Code(EXIT_OK))
}
fn write_json(o: &CliOptions, val: &SV) -> Res {
    write_out(o, &format!("{}\n", compact_json_scalar(val)))
}
fn emit_cg(o: &CliOptions, doc: &SchemaDoc, target: CodegenTarget) -> Res {
    let mut cg = CodegenOptions::default();
    cg.sql_table_name = o.schema_table.clone();
    cg.rust_serde = o.schema_serde.unwrap_or(false);
    cg.python_style = o.schema_python_style.unwrap_or(PythonStyle::Dataclass);
    if let Some(ref name) = o.schema_name {
        cg.root_name = name.clone();
    }
    let mut s = codegen::emit(doc, target, &cg).map_err(E::rt)?;
    if !s.ends_with('\n') {
        s.push('\n');
    }
    write_out(o, &s)
}

enum ScanColOutcome {
    Rows(Vec<String>, Vec<OwnedBatch>),
    Syntax(String),
}

fn is_syntax_source_err(e: &SourceError) -> bool {
    matches!(
        e.kind,
        SourceErrorKind::Corrupt | SourceErrorKind::TypeMismatch
    )
}

#[allow(clippy::too_many_arguments)]
fn scan_col_checked(
    src: InputSource,
    f: F,
    nm: &str,
    len: Option<u64>,
    o: &CliOptions,
    pool: &LazyExecutor,
    syntax_as_finding: bool,
    qg: Option<&mut QuarantineGuard>,
    dsv_count_good: bool,
) -> Result<ScanColOutcome, E> {
    let tbl = match table_source_from_input_ex(src, f, o, qg, dsv_count_good) {
        Ok(t) => t,
        Err(e) if is_circuit_breaker_error(&e) => return Err(e),
        Err(e)
            if syntax_as_finding
                && e.exit_code == EXIT_RUNTIME
                && e.message.contains("source error:")
                && !e.message.contains("memory") =>
        {
            let pfx = format!("stury: {nm}: ");
            return Ok(ScanColOutcome::Syntax(
                e.message
                    .strip_prefix(&pfx)
                    .unwrap_or(&e.message)
                    .to_owned(),
            ));
        }
        Err(e) => return Err(e),
    };
    let names = tbl
        .table_schema()
        .columns
        .into_iter()
        .map(|c| c.name)
        .collect();
    match tbl.scan(None, &[], pool.select(len), cancel::token()) {
        Ok(bs) => Ok(ScanColOutcome::Rows(names, bs)),
        Err(e) if cancel::is_engine_cancelled(&e) => Err(cancel::cancelled_error()),
        Err(EngineError::Source(se)) if syntax_as_finding && is_syntax_source_err(&se) => {
            Ok(ScanColOutcome::Syntax(se.to_string()))
        }
        Err(e) => Err(E::rt_at(nm, e)),
    }
}

fn push_syntax(file: &str, message: String, out: &mut Vec<FailRow>) {
    let mut msg = message.as_str();
    if let Some(rest) = msg.strip_prefix("stury: ") {
        msg = rest;
    }
    if let Some(rest) = msg.strip_prefix(file) {
        if let Some(after) = rest.strip_prefix(": ") {
            msg = after;
        } else if let Some(after) = rest.strip_prefix(':') {
            msg = after;
        }
    }
    out.push(FailRow {
        file: file.into(),
        record: None,
        rule: "syntax".into(),
        instance_path: String::new(),
        schema_path: "#".into(),
        message: msg.into(),
    });
}

fn report_issues(rep: &ValidationReport) -> Vec<(&str, &str, &str, String)> {
    if rep.valid {
        return Vec::new();
    }
    if rep.details.is_empty() {
        return vec![("validation", "", "", "validation failed".into())];
    }
    rep.details
        .iter()
        .enumerate()
        .map(|(i, d)| {
            let msg = rep
                .result
                .findings
                .get(i)
                .map_or_else(|| d.rule_id.to_owned(), |f| f.message.clone());
            (
                d.rule_id,
                d.instance_path.as_str(),
                d.schema_path.as_str(),
                msg,
            )
        })
        .collect()
}

fn push_fails(file: &str, rec: Option<u64>, rep: &ValidationReport, out: &mut Vec<FailRow>) {
    for (rule, ip, sp, message) in report_issues(rep) {
        out.push(FailRow {
            file: file.into(),
            record: rec,
            rule: rule.into(),
            instance_path: ip.into(),
            schema_path: sp.into(),
            message,
        });
    }
}

fn quarantine_report(
    g: &mut QuarantineGuard,
    rec: u64,
    nm: &str,
    raw: &[u8],
    r: &ValidationReport,
) -> Result<(), E> {
    if r.valid {
        g.record_good();
        return Ok(());
    }
    let issues = report_issues(r);
    let probs: Vec<QuarantineProblem<'_>> = issues
        .iter()
        .map(|(code, ptr, _, msg)| QuarantineProblem {
            pointer: ptr,
            code,
            message: msg,
        })
        .collect();
    g.record_bad(
        rec,
        &format!("{nm}:{rec}:1"),
        raw,
        "Invalid input",
        422,
        &probs,
    )
}

pub(crate) fn run_check_schema(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if let Some(ex) = handle_empty_walk(o, cfg)? {
        return Ok(ex);
    }
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: check --schema requires input file(s) or piped stdin",
        ));
    }
    let mut schema_cache: BTreeMap<String, SchemaDoc> = BTreeMap::new();
    if let Some(ref sp) = o.schema_path {
        schema_cache.insert(sp.clone(), load_schema_doc(sp, o)?);
    }
    let mut ci = CiSession::start_if(CiSession::is_requested(o), o, cfg)?;
    let mut qg = QuarantineGuard::open_if_enabled(o)?;
    let (pool, mut sc) = (LazyExecutor::new(o.threads), ValidateScratch::new());
    let (mut fails, files) = (Vec::new(), input_files(o));
    let nfiles = files.len() as u64;
    let mut primary_schema = o.schema_path.clone();
    let mut primary_dialect = primary_schema
        .as_deref()
        .and_then(|sp| schema_cache.get(sp))
        .map(|d| d.dialect.as_str());

    for fp in files {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let target = fp.unwrap_or("<stdin>");
        if let Some(ref mut sess) = ci {
            sess.report.add_target(target);
        }
        let ro = read_opts_from_cli(&eff)?;
        let Some(ref sp) = eff.schema_path else {
            if eff.schema_dtd {
                let src = open_input_cli(fp, &eff)?;
                let nm = src.name().to_owned();
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, F::Xml, &eff)?;
                if primary_dialect.is_none() {
                    primary_dialect = Some(SchemaDialect::XmlDtd.as_str());
                }
                match validate_xml_internal_dtd(&raw) {
                    Ok(rep) => push_fails(&nm, None, &rep, &mut fails),
                    Err(e) => push_syntax(&nm, e.to_string(), &mut fails),
                }
                continue;
            }
            if let Err(e) = validate_one_file(&eff, fp, &pool, &ro, qg.as_mut()) {
                if is_fatal_batch_err(&e) {
                    return Err(e);
                }
                push_syntax(target, e.message, &mut fails);
            }
            continue;
        };
        if !schema_cache.contains_key(sp) {
            schema_cache.insert(sp.clone(), load_schema_doc(sp, &eff)?);
        }
        let doc = &schema_cache[sp];
        if primary_schema.is_none() {
            (primary_schema, primary_dialect) = (Some(sp.clone()), Some(doc.dialect.as_str()));
        }
        let vo = validate_opts(&eff);
        let mut src = open_input_cli(fp, &eff)?;
        let (nm, len, fmt) = (
            src.name().to_owned(),
            src.byte_len(),
            src.detect_format(eff.from, fp),
        );
        match fmt {
            F::Json | F::Xml => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, fmt, &eff)?;
                if eff.dups == CliDupsPolicy::Refuse
                    && let Err(e) = validate_dups_bytes(&raw, fmt, &nm, &ro, eff.dups)
                {
                    push_syntax(&nm, e.message, &mut fails);
                } else {
                    let r = if fmt == F::Json {
                        validate_json_bytes(doc, &raw, &vo, &mut sc)
                    } else {
                        validate_xml_bytes(doc, &raw, &vo, &mut sc)
                    };
                    push_fails(&nm, None, &r, &mut fails);
                }
            }
            F::Ndjson => {
                for_each_line(&mut *into_br(src), &nm, true, eff.max_memory, |ln, line| {
                    cancel::check_cancelled()?;
                    if eff.dups == CliDupsPolicy::Refuse
                        && let Err(e) = validate_dups_bytes(line, F::Json, &nm, &ro, eff.dups)
                    {
                        if let Some(ref mut g) = qg {
                            let prob = [QuarantineProblem {
                                pointer: "",
                                code: "duplicate.key",
                                message: &e.message,
                            }];
                            g.record_bad(
                                ln as u64,
                                &format!("{nm}:{ln}:1"),
                                line,
                                "Bad record",
                                400,
                                &prob,
                            )?;
                        } else {
                            push_syntax(&nm, e.message, &mut fails);
                        }
                        return Ok(None);
                    }
                    let r = validate_json_bytes(doc, line, &vo, &mut sc);
                    if let Some(ref mut g) = qg {
                        quarantine_report(g, ln as u64, &nm, line, &r)?;
                    } else {
                        push_fails(&nm, Some(ln as u64), &r, &mut fails);
                    }
                    Ok(None)
                })?;
            }
            f if is_col(f) => {
                let q_on = qg.is_some();
                match scan_col_checked(src, f, &nm, len, &eff, &pool, true, qg.as_mut(), !q_on)? {
                    ScanColOutcome::Rows(names, bs) => {
                        if let Some(ref mut g) = qg {
                            let mut rec_no = 0u64;
                            for b in &bs {
                                for r in 0..b.len() {
                                    cancel::check_cancelled()?;
                                    rec_no += 1;
                                    let json = compact_json_scalar(&batch_row_struct(b, r, &names));
                                    let rep =
                                        validate_json_bytes(doc, json.as_bytes(), &vo, &mut sc);
                                    quarantine_report(g, rec_no, &nm, json.as_bytes(), &rep)?;
                                }
                            }
                        } else {
                            let refs: Vec<&str> = names.iter().map(String::as_str).collect();
                            for (bi, b) in bs.iter().enumerate() {
                                push_fails(
                                    &nm,
                                    Some((bi + 1) as u64),
                                    &validate_batch_named(doc, b, &refs, &vo, &mut sc),
                                    &mut fails,
                                );
                            }
                        }
                    }
                    ScanColOutcome::Syntax(msg) => push_syntax(&nm, msg, &mut fails),
                }
            }
            other => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, other, &eff)?;
                let mut idx = 0u64;
                if let Err(e) = for_each_doc_tape::<SourceError>(&raw, other, &ro, |t, _| {
                    idx += 1;
                    push_fails(
                        &nm,
                        (idx > 1).then_some(idx),
                        &validate_tape(doc, t, &vo, &mut sc),
                        &mut fails,
                    );
                    Ok(())
                }) {
                    if is_syntax_source_err(&e) {
                        push_syntax(&nm, e.to_string(), &mut fails);
                    } else {
                        return Err(E::rt_at(&nm, e));
                    }
                }
            }
        }
    }
    finish_qg(&mut qg)?;

    if !o.redact.is_empty() {
        for r in &mut fails {
            if any_pointer_matches(&r.instance_path, &o.redact) {
                r.message = format!("{} ({REDACTED})", r.rule);
            }
        }
    }
    if let Some(mut sess) = ci {
        for r in &fails {
            let mut f = if r.rule == "syntax" {
                CiFinding::syntax_error(&r.file, &r.message, EXIT_RUNTIME)
            } else {
                CiFinding {
                    pointer: r.instance_path.clone(),
                    record_id: r.record,
                    line: r.record.map_or(0, |rec| rec as usize),
                    ..CiFinding::error(format!("schema.{}", r.rule), &r.file, &r.message)
                }
            };
            f.schema_path = r.schema_path.clone();
            sess.report.push(f);
        }
        return sess.finish(o);
    }

    let valid = fails.is_empty();
    if json_mode(o) {
        let errs = fails
            .iter()
            .map(|r| {
                Obj::new()
                    .s("file", &r.file)
                    .s("rule", &r.rule)
                    .s("instance_path", &r.instance_path)
                    .s("schema_path", &r.schema_path)
                    .s("message", &r.message)
                    .opt_u("record", r.record)
                    .build()
            })
            .collect();
        let rep = Obj::new()
            .b("valid", valid)
            .s("schema", primary_schema.as_deref().unwrap_or(""))
            .s("dialect", primary_dialect.unwrap_or("json-schema"))
            .u("files_checked", nfiles)
            .u("error_count", fails.len() as u64)
            .list("errors", errs)
            .build();
        if let RunExit::BrokenPipe = write_json(o, &rep)? {
            return Ok(RunExit::BrokenPipe);
        }
    } else if !valid {
        let mut se = io::stderr().lock();
        for r in &fails {
            let loc = if r.instance_path.is_empty() {
                "<root>"
            } else {
                &r.instance_path
            };
            let pfx = match (o.no_filename, r.record) {
                (true, Some(rec)) => format!("{rec}: "),
                (true, None) => String::new(),
                (false, Some(rec)) => format!("{}:{rec}: ", r.file),
                (false, None) => format!("{}: ", r.file),
            };
            let _ = writeln!(se, "{pfx}{loc}: [{}] {}", r.rule, r.message);
        }
    }
    Ok(RunExit::Code(if valid {
        EXIT_OK
    } else {
        EXIT_FALSE_OR_DIRTY
    }))
}

pub(crate) fn run_schema(o: &CliOptions, sub: SchemaSubcmd) -> Res {
    match sub {
        SchemaSubcmd::Infer => run_infer(o),
        SchemaSubcmd::Impact => run_impact(o),
        SchemaSubcmd::Migrate => run_migrate(o),
        SchemaSubcmd::Codegen => run_codegen(o),
    }
}

fn add_fail_paths(r: &ValidationReport, fails: &mut BTreeSet<String>) {
    if !r.valid {
        if r.details.is_empty() {
            fails.insert(String::new());
        } else {
            fails.extend(r.details.iter().map(|x| x.instance_path.clone()));
        }
    }
}

fn run_infer(o: &CliOptions) -> Res {
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: schema infer requires input file(s) or piped stdin",
        ));
    }
    let dl = o.schema_dialect.as_deref().map(str::to_ascii_lowercase);
    let target = match dl.as_deref() {
        None | Some("json-schema" | "json" | "json-schema-2020-12") => {
            CodegenTarget::JsonSchema202012
        }
        Some("sql-ddl" | "sql" | "ddl") => CodegenTarget::SqlDdl,
        Some(x) => return Err(E::usage(format!("stury: --dialect: invalid '{x}'"))),
    };
    let mut io_opts = InferOptions::default();
    io_opts.two_pass = o.schema_two_pass;
    let (mut inf, pool, ro) = (
        SchemaInferrer::new(io_opts),
        LazyExecutor::new(o.threads),
        read_opts_from_cli(o)?,
    );
    let (mut js, mut bs, mut ts, mut buf_bytes) = (Vec::new(), Vec::new(), Vec::new(), 0usize);
    let mut charge = |add: usize, nm: &str| -> Result<(), E> {
        buf_bytes = buf_bytes.saturating_add(add);
        if let Some(lim) = o.max_memory
            && buf_bytes > lim
        {
            return Err(E::rt_at(
                nm,
                format!("two-pass buffer exceeds --max-memory ({lim} bytes)"),
            ));
        }
        Ok(())
    };
    for fp in input_files(o) {
        let mut src = open_input_cli(fp, o)?;
        let (nm, len, fmt) = (
            src.name().to_owned(),
            src.byte_len(),
            src.detect_format(o.from, fp),
        );
        match fmt {
            F::Json => {
                let raw = src.read_all_bounded(o.max_memory)?;
                inf.observe_json(&raw).map_err(|e| E::rt_at(&nm, e))?;
                if o.schema_two_pass {
                    charge(raw.len(), &nm)?;
                    js.push(raw);
                }
            }
            F::Ndjson => {
                for_each_line(&mut *into_br(src), &nm, true, o.max_memory, |_, line| {
                    inf.observe_json(line).map_err(|e| E::rt_at(&nm, e))?;
                    if o.schema_two_pass {
                        charge(line.len(), &nm)?;
                        js.push(line.to_vec());
                    }
                    Ok(None)
                })?;
            }
            f if is_col(f) => {
                let ScanColOutcome::Rows(names, batches) =
                    scan_col_checked(src, f, &nm, len, o, &pool, false, None, true)?
                else {
                    unreachable!()
                };
                let refs: Vec<&str> = names.iter().map(String::as_str).collect();
                for b in &batches {
                    inf.observe_batch(b, &refs).map_err(|e| E::rt_at(&nm, e))?;
                }
                if o.schema_two_pass {
                    let col_bytes = batches
                        .iter()
                        .flat_map(|b| b.columns.iter())
                        .map(ColumnVector::estimated_bytes)
                        .fold(0usize, usize::saturating_add)
                        .saturating_add(names.iter().map(String::len).sum());
                    charge(col_bytes, &nm)?;
                    bs.push((names, batches));
                }
            }
            _ => {
                let raw = src.read_all_bounded(o.max_memory)?;
                for_each_doc_tape::<StrErr>(&raw, fmt, &ro, |t, _| {
                    inf.observe_tape(t).map_err(|e| StrErr(e.to_string()))
                })
                .map_err(|e| E::rt_at(&nm, e.0))?;
                if o.schema_two_pass {
                    charge(raw.len(), &nm)?;
                    ts.push((fmt, raw));
                }
            }
        }
    }
    let vo = validate_opts(o);
    let doc = if !o.schema_two_pass {
        inf.finish().map_err(E::rt)?
    } else if bs.is_empty() && ts.is_empty() {
        let refs: Vec<&[u8]> = js.iter().map(Vec::as_slice).collect();
        inf.finish_two_pass_json(&refs, &vo).map_err(E::rt)?
    } else {
        let mut sc = ValidateScratch::new();
        inf.finish_two_pass_with(|d| -> Result<Vec<String>, SchemaError> {
            let mut f = BTreeSet::new();
            for r in &js {
                add_fail_paths(&validate_json_bytes(d, r, &vo, &mut sc), &mut f);
            }
            for (n, bs) in &bs {
                let refs: Vec<&str> = n.iter().map(String::as_str).collect();
                for b in bs {
                    add_fail_paths(&validate_batch_named(d, b, &refs, &vo, &mut sc), &mut f);
                }
            }
            for (fmt, raw) in &ts {
                for_each_doc_tape::<SourceError>(raw, *fmt, &ro, |t, _| {
                    add_fail_paths(&validate_tape(d, t, &vo, &mut sc), &mut f);
                    Ok(())
                })
                .map_err(|e| SchemaError::InvalidSchema {
                    path: String::new(),
                    message: e.to_string(),
                })?;
            }
            Ok(f.into_iter().collect())
        })
        .map_err(E::rt)?
    };
    emit_cg(o, &doc, target)
}

fn require_two<'a>(o: &'a CliOptions, sub: &str) -> Result<(&'a str, &'a str), E> {
    let [a, b] = o.files.as_slice() else {
        return Err(E::usage(format!(
            "stury: usage: stury schema {sub} <OLD> <NEW>"
        )));
    };
    Ok((a, b))
}

fn run_impact(o: &CliOptions) -> Res {
    let (old_p, new_p) = require_two(o, "impact")?;
    let mraw = o.schema_mode.as_deref().map(str::to_ascii_lowercase);
    let (mode, ms) = match mraw.as_deref() {
        None | Some("backward") => (CompatMode::Backward, "backward"),
        Some("forward") => (CompatMode::Forward, "forward"),
        Some("full") => (CompatMode::Full, "full"),
        Some(x) => return Err(E::usage(format!("stury: --mode: invalid '{x}'"))),
    };
    let (old_s, new_s) = (load_schema_raw(old_p, o)?, load_schema_raw(new_p, o)?);
    let sub = SubsumptionOptions::default();
    let rep = if let Some(dir) = old_s.base_dir.as_deref()
        && old_s.base_dir == new_s.base_dir
        && old_s.doc.dialect.is_json()
        && new_s.doc.dialect.is_json()
    {
        let resolver = FsResolver::new(dir, o.max_memory, o.schema_file_refs.unwrap_or(true));
        analyze_json_schema_impact(&old_s.raw, &new_s.raw, mode, &old_s.opts, &resolver, &sub)
            .map_err(|e| E::usage(format!("stury: schema impact: {e}")))?
    } else {
        analyze_impact(&old_s.doc, &new_s.doc, mode, &sub)
    };
    let res = if json_mode(o) {
        let fs = rep
            .findings
            .iter()
            .map(|f| {
                let mut obj = Obj::new()
                    .s("pointer", &f.pointer)
                    .s("change_kind", &f.change_kind)
                    .s("classification", vstr(f.classification))
                    .s("summary", &f.summary);
                if let SubsumptionVerdict::No(ce) = &f.verdict {
                    obj = obj
                        .s("witness", &ce.witness_json)
                        .s("violated_rule", &ce.violated_rule)
                        .s("failing_path", &ce.failing_path);
                }
                obj.build()
            })
            .collect();
        write_json(
            o,
            &Obj::new()
                .s("mode", ms)
                .s("verdict", vstr(rep.verdict))
                .list("findings", fs)
                .b("requires_data_scan", rep.migration.requires_data_scan)
                .build(),
        )?
    } else {
        let mut buf = format!("mode: {ms}\nverdict: {}\n", vstr(rep.verdict));
        for f in &rep.findings {
            let p = if f.pointer.is_empty() {
                "<root>"
            } else {
                &f.pointer
            };
            let _ = writeln!(
                buf,
                "  [{}] {p} ({}): {}",
                vstr(f.classification),
                f.change_kind,
                f.summary
            );
        }
        write_out(o, &buf)?
    };
    if let RunExit::BrokenPipe = res {
        return Ok(RunExit::BrokenPipe);
    }
    Ok(RunExit::Code(if rep.verdict == CompatVerdict::Compatible {
        EXIT_OK
    } else {
        EXIT_FALSE_OR_DIRTY
    }))
}

fn run_migrate(o: &CliOptions) -> Res {
    let (old_p, new_p) = require_two(o, "migrate")?;
    let (old_doc, mut new_doc) = (load_schema_doc(old_p, o)?, load_schema_doc(new_p, o)?);
    if let Some(ref tbl) = o.schema_table {
        let sym = new_doc.symbols.intern(tbl);
        new_doc.meta.entry(new_doc.root).or_default().name_hint = Some(sym);
    }
    let rep = analyze_impact(
        &old_doc,
        &new_doc,
        CompatMode::Backward,
        &SubsumptionOptions::default(),
    );
    let plan = &rep.migration;
    if json_mode(o) {
        let phases = plan
            .phases
            .iter()
            .map(|p| {
                Obj::new()
                    .u("phase", u64::from(p.phase))
                    .s("description", &p.description)
                    .strs("sql", &p.sql)
                    .build()
            })
            .collect();
        return write_json(
            o,
            &Obj::new()
                .s("verdict", vstr(rep.verdict))
                .b("requires_data_scan", plan.requires_data_scan)
                .strs("safe_ddl", &plan.safe_ddl)
                .list("phases", phases)
                .build(),
        );
    }
    let mut buf = String::new();
    let mut sec = |hdr: &str, stmts: &[String]| {
        if !buf.is_empty() {
            buf.push('\n');
        }
        let _ = writeln!(buf, "-- {hdr}\n{}", stmts.join("\n"));
    };
    if !plan.safe_ddl.is_empty() {
        sec("Safe online DDL", &plan.safe_ddl);
    }
    for ph in &plan.phases {
        sec(&format!("Phase {}: {}", ph.phase, ph.description), &ph.sql);
    }
    write_out(
        o,
        if buf.is_empty() {
            "-- No migration statements required.\n"
        } else {
            &buf
        },
    )
}

fn run_codegen(o: &CliOptions) -> Res {
    let [schema_path] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury schema codegen <SCHEMA> --target <TARGET>",
        ));
    };
    let raw = o
        .schema_target
        .as_deref()
        .ok_or_else(|| E::usage("stury: schema codegen requires --target"))?;
    let target = match raw.to_ascii_lowercase().as_str() {
        "rust" | "rs" => CodegenTarget::Rust,
        "ts" | "typescript" => CodegenTarget::TypeScript,
        "python" | "py" => CodegenTarget::Python,
        "sql" | "sql-ddl" | "ddl" => CodegenTarget::SqlDdl,
        "json-schema" | "json" | "jsonschema" => CodegenTarget::JsonSchema202012,
        x => return Err(E::usage(format!("stury: --target: unknown '{x}'"))),
    };
    emit_cg(o, &load_schema_doc(schema_path, o)?, target)
}
