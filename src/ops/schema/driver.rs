//! Unified multi-format schema loading, validation, inference, and impact driver (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::{format, string::String, vec::Vec};

#[cfg(feature = "__columnar")]
use crate::formats::dispatch::read_table_batches;
use crate::formats::dispatch::{ReadOptions, for_each_doc_tape};
use crate::host::CancelToken;
#[cfg(feature = "__columnar")]
use crate::host::{InlineExecutor, NeverCancel};
use crate::model::diag::{SqCheckResult, SqFinding, SqLoc, SqSeverity};
use crate::model::format::FormatId;
use crate::model::{SourceError, SourceErrorKind};

#[cfg(feature = "__columnar")]
use super::validate_batch_named;
#[cfg(feature = "fmt-xml")]
use super::validate_xml_bytes;
#[cfg(all(feature = "schema-tools", feature = "cst"))]
use super::{CompatMode, ImpactReport, SubsumptionOptions, analyze_impact, is_subschema};
use super::{
    ExecTier, SchemaDialect, SchemaDoc, SchemaError, SchemaLoadOptions, SchemaResolver,
    ValidateOptions, ValidateScratch, ValidationDetail, ValidationReport, ValidationStats,
    load_schema, sniff_schema_dialect, validate_json_bytes, validate_tape,
};
#[cfg(feature = "schema-tools")]
use super::{InferOptions, SchemaInferrer};

/// Auto-detects or parses a schema dialect (stripping UTF-8 BOM) and compiles `src` into a [`SchemaDoc`].
pub fn load_schema_auto(
    src: &[u8],
    dialect_name: Option<&str>,
    path_hint: Option<&str>,
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<(SchemaDoc, SchemaDialect), SchemaError> {
    let src = src.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(src);
    let trimmed = dialect_name
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("auto"));
    let (dialect, pin_draft) = if let Some(name) = trimmed {
        let d = SchemaDialect::from_name(name).ok_or_else(|| {
            SchemaError::invalid("#", format!("unsupported schema dialect '{name}' (expected json-schema, sql-ddl, xsd, dtd, proto, or avro)"))
        })?;
        (d, d.is_json() && !name.eq_ignore_ascii_case("json-schema"))
    } else {
        let sniffed = sniff_schema_dialect(src, path_hint);
        let is_avsc = path_hint
            .and_then(|p| p.rsplit(['/', '\\']).next())
            .and_then(|n| n.rsplit_once('.'))
            .is_some_and(|(_, ext)| ext.eq_ignore_ascii_case("avsc"));
        match opts.dialect {
            Some(h)
                if !h.is_json()
                    || sniffed.is_json()
                    || (sniffed == SchemaDialect::Avro && !is_avsc) =>
            {
                (h, h.is_json())
            }
            _ => (sniffed, false),
        }
    };
    let doc = if pin_draft {
        let mut merged = opts.clone();
        merged.dialect = Some(dialect);
        load_schema(src, dialect, &merged, resolver)?
    } else {
        load_schema(src, dialect, opts, resolver)?
    };
    let resolved = doc.dialect;
    Ok((doc, resolved))
}

/// Returns a cancelled [`ValidationReport`] marked truncated at `max_tier_used`.
#[must_use]
pub fn cancelled_report(max_tier_used: ExecTier) -> ValidationReport {
    super::validate::cancelled_report(max_tier_used)
}

fn empty_report(valid: bool, tier: ExecTier, truncated: bool, cancelled: bool) -> ValidationReport {
    ValidationReport {
        valid,
        result: SqCheckResult::default(),
        details: Vec::new(),
        max_tier_used: tier,
        truncated,
        cancelled,
        stats: ValidationStats::default(),
    }
}

/// Classifies a parser [`SourceError`] into `(rule_id, message, truncated)` for validation reports.
#[must_use]
pub fn classify_source_error(
    fmt: FormatId,
    e: &SourceError,
    eff_nodes: Option<usize>,
) -> (&'static str, String, bool) {
    const DEPTH_PATS: &[&str] = &[
        "depth exceeded",
        "depth limit",
        "nesting depth",
        "exceeds max_depth",
        "exceeds --max-depth",
    ];
    const NODE_PATS: &[&str] = &[
        "node count",
        "node limit",
        "node or scalar",
        "exceeds max_nodes",
        "exceeds --max-nodes",
    ];
    let is_depth = matches!(
        e.kind,
        SourceErrorKind::Corrupt | SourceErrorKind::OutOfMemory
    ) && DEPTH_PATS.iter().any(|p| e.message.contains(p));
    let is_node = NODE_PATS.iter().any(|p| e.message.contains(p))
        || (matches!(fmt, FormatId::Cbor | FormatId::MsgPack)
            && e.message.contains("limit exceeded"));
    if is_depth {
        ("max-depth", format!("{} {}", fmt.name(), e.message), true)
    } else if e.kind == SourceErrorKind::OutOfMemory && eff_nodes.is_some() && is_node {
        ("max-nodes", format!("{} {}", fmt.name(), e.message), true)
    } else {
        (
            "syntax",
            format!("{} syntax error: {}", fmt.name(), e.message),
            false,
        )
    }
}

#[doc(hidden)]
pub fn source_error_report(
    fmt: FormatId,
    e: &SourceError,
    eff_nodes: Option<usize>,
    opts: &ValidateOptions,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    if e.kind == SourceErrorKind::Cancelled || cancel.is_some_and(CancelToken::is_cancelled) {
        return cancelled_report(ExecTier::Tier2TapeVec);
    }
    let (rule_id, message, trunc) = classify_source_error(fmt, e, eff_nodes);
    let loc = e
        .offset
        .and_then(|o| usize::try_from(o).ok())
        .map(|offset| SqLoc {
            offset,
            length: 1,
            line: None,
            column: None,
            format: Some(String::from(fmt.name())),
            file: None,
        });
    let mut rep = empty_report(
        false,
        ExecTier::Tier2TapeVec,
        trunc || opts.fail_fast,
        false,
    );
    rep.result.push(SqFinding {
        severity: SqSeverity::Error,
        message,
        loc,
    });
    rep.details.push(ValidationDetail {
        rule_id,
        instance_path: String::new(),
        schema_path: String::from("#"),
    });
    rep
}

fn merge_report(acc: &mut ValidationReport, sub: ValidationReport, opts: &ValidateOptions) -> bool {
    acc.valid &= sub.valid;
    acc.max_tier_used = acc.max_tier_used.max(sub.max_tier_used);
    acc.truncated |= sub.truncated;
    acc.cancelled |= sub.cancelled;
    acc.stats.steps = acc.stats.steps.saturating_add(sub.stats.steps);
    acc.stats.skipped_subtrees = acc
        .stats
        .skipped_subtrees
        .saturating_add(sub.stats.skipped_subtrees);
    acc.stats.spooled_subtrees = acc
        .stats
        .spooled_subtrees
        .saturating_add(sub.stats.spooled_subtrees);
    acc.stats.rows_validated = acc
        .stats
        .rows_validated
        .saturating_add(sub.stats.rows_validated);
    let limit = if opts.fail_fast { 1 } else { opts.max_errors };
    for (finding, detail) in sub.result.findings.into_iter().zip(sub.details) {
        if acc.details.len() >= limit {
            acc.truncated = true;
            break;
        }
        acc.result.push(finding);
        acc.details.push(detail);
    }
    acc.cancelled || (!acc.valid && (opts.fail_fast || limit == 0 || acc.details.len() >= limit))
}

fn step_validate(
    acc: &mut ValidationReport,
    vo_eff: &ValidateOptions,
    cancel: Option<&dyn CancelToken>,
    run: impl FnOnce(&ValidateOptions) -> ValidationReport,
) -> bool {
    if cancel.is_some_and(CancelToken::is_cancelled) {
        (acc.valid, acc.truncated, acc.cancelled) = (false, true, true);
        return true;
    }
    let limit = if vo_eff.fail_fast {
        1
    } else {
        vo_eff.max_errors
    };
    let mut vo_sub = vo_eff.clone();
    vo_sub.max_errors = limit.saturating_sub(acc.details.len());
    merge_report(acc, run(&vo_sub), vo_eff)
}

/// Validates raw document `bytes` in `format` against `doc`, honoring limits and `cancel`.
pub fn validate_bytes(
    doc: &SchemaDoc,
    bytes: &[u8],
    format: FormatId,
    opts: &ValidateOptions,
    read_opts: &ReadOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return empty_report(false, ExecTier::Tier2TapeVec, true, true);
    }
    let eff_depth = read_opts
        .max_depth
        .map_or(opts.max_depth, |r| opts.max_depth.min(r));
    let eff_nodes = match (opts.max_nodes, read_opts.max_nodes) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    };
    let (mut vo_eff, mut ro_eff) = (opts.clone(), read_opts.clone());
    (vo_eff.max_depth, vo_eff.max_nodes) = (eff_depth, eff_nodes);
    (ro_eff.max_depth, ro_eff.max_nodes, ro_eff.preserve_facts) =
        (Some(eff_depth), eff_nodes, false);
    match format {
        FormatId::Json => validate_json_bytes(doc, bytes, &vo_eff, scratch, cancel),
        #[cfg(feature = "fmt-xml")]
        FormatId::Xml => validate_xml_bytes(doc, bytes, &vo_eff, scratch, cancel),
        #[cfg(feature = "__columnar")]
        f if f.is_columnar_table_format() => {
            let tb = match read_table_batches(
                bytes,
                f,
                &ro_eff,
                &InlineExecutor,
                cancel.unwrap_or(&NeverCancel),
            ) {
                Ok(tb) => tb,
                Err(e) => return source_error_report(f, &e, eff_nodes, &vo_eff, cancel),
            };
            let names: Vec<&str> = tb.names.iter().map(String::as_str).collect();
            let mut acc = empty_report(true, ExecTier::Tier1Stream, false, false);
            for batch in &tb.batches {
                if step_validate(&mut acc, &vo_eff, cancel, |vo| {
                    validate_batch_named(doc, batch, &names, vo, scratch, cancel)
                }) {
                    break;
                }
            }
            acc
        }
        other => {
            enum Stop {
                Source(SourceError),
                Early,
            }
            impl From<SourceError> for Stop {
                fn from(e: SourceError) -> Self {
                    Self::Source(e)
                }
            }
            let mut acc = empty_report(true, ExecTier::Tier1Stream, false, false);
            let res = for_each_doc_tape::<Stop>(bytes, other, &ro_eff, |tape, _| {
                if step_validate(&mut acc, &vo_eff, cancel, |vo| {
                    validate_tape(doc, tape, vo, scratch, cancel)
                }) {
                    return Err(Stop::Early);
                }
                Ok(())
            });
            if let Err(Stop::Source(e)) = res {
                let err_rep = source_error_report(other, &e, eff_nodes, &vo_eff, cancel);
                if acc.details.is_empty() && acc.valid && !acc.cancelled {
                    return err_rep;
                }
                let _ = merge_report(&mut acc, err_rep, &vo_eff);
            }
            acc
        }
    }
}

#[cfg(feature = "schema-tools")]
fn source_err_to_schema_err(e: SourceError) -> SchemaError {
    match e.kind {
        SourceErrorKind::OutOfMemory => SchemaError::OutOfMemory,
        SourceErrorKind::Cancelled => SchemaError::LimitExceeded { limit: "cancelled" },
        _ => SchemaError::Syntax {
            dialect: SchemaDialect::JsonDraft202012,
            offset: e.offset.and_then(|o| usize::try_from(o).ok()).unwrap_or(0),
            message: format!("{e}"),
        },
    }
}

/// Infers a compiled [`SchemaDoc`] from raw document `bytes` in `format`.
#[cfg(feature = "schema-tools")]
pub fn infer_bytes(
    bytes: &[u8],
    format: FormatId,
    infer_opts: InferOptions,
    read_opts: &ReadOptions,
    cancel: Option<&dyn CancelToken>,
) -> Result<SchemaDoc, SchemaError> {
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return Err(SchemaError::LimitExceeded { limit: "cancelled" });
    }
    match format {
        FormatId::Json => {
            let mut inf = SchemaInferrer::new(infer_opts);
            inf.observe_json(bytes)?;
            inf.finish()
        }
        FormatId::Ndjson => {
            let (mut inf, mut recs) = (SchemaInferrer::new(infer_opts), Vec::new());
            for line in bytes
                .split(|&b| b == b'\n')
                .map(<[u8]>::trim_ascii)
                .filter(|t| !t.is_empty())
            {
                inf.observe_json(line)?;
                recs.push(line);
            }
            inf.finish_two_pass_json(&recs, &ValidateOptions::default())
        }
        #[cfg(feature = "__columnar")]
        f if f.is_columnar_table_format() => {
            let tb = read_table_batches(
                bytes,
                f,
                read_opts,
                &InlineExecutor,
                cancel.unwrap_or(&NeverCancel),
            )
            .map_err(source_err_to_schema_err)?;
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return Err(SchemaError::LimitExceeded { limit: "cancelled" });
            }
            let names: Vec<&str> = tb.names.iter().map(String::as_str).collect();
            let mut inf = SchemaInferrer::new(infer_opts);
            for b in &tb.batches {
                inf.observe_batch(b, &names)?;
            }
            inf.finish()
        }
        other => {
            enum Stop {
                Source(SourceError),
                Schema(SchemaError),
            }
            impl From<SourceError> for Stop {
                fn from(e: SourceError) -> Self {
                    Self::Source(e)
                }
            }
            let mut inf = SchemaInferrer::new(infer_opts);
            match for_each_doc_tape::<Stop>(bytes, other, read_opts, |tape, _| {
                if cancel.is_some_and(CancelToken::is_cancelled) {
                    return Err(Stop::Schema(SchemaError::LimitExceeded {
                        limit: "cancelled",
                    }));
                }
                inf.observe_tape(tape).map_err(Stop::Schema)
            }) {
                Ok(()) => inf.finish(),
                Err(Stop::Source(e)) => Err(source_err_to_schema_err(e)),
                Err(Stop::Schema(e)) => Err(e),
            }
        }
    }
}

/// Structural schema [`ImpactReport`] paired with directional [`is_subschema`] flags.
#[cfg(all(feature = "schema-tools", feature = "cst"))]
#[derive(Debug, Clone)]
pub struct ImpactWithSubsumption {
    /// Structural impact report and SQL migration plan.
    pub report: ImpactReport,
    /// `true` iff `old <= new`.
    pub backward_compatible: bool,
    /// `true` iff `new <= old`.
    pub forward_compatible: bool,
}

#[cfg(all(feature = "schema-tools", feature = "cst"))]
impl ImpactWithSubsumption {
    /// Serializes the impact report to canonical JSON with subsumption flags.
    #[must_use]
    pub fn to_json_string(&self) -> String {
        self.report
            .to_json_string(Some((self.backward_compatible, self.forward_compatible)))
    }
}

/// Runs [`analyze_impact`] alongside directional [`is_subschema`] checks (`old <= new`, `new <= old`).
#[cfg(all(feature = "schema-tools", feature = "cst"))]
#[must_use]
pub fn analyze_impact_with_subsumption(
    old: &SchemaDoc,
    new: &SchemaDoc,
    mode: CompatMode,
    sub_opts: &SubsumptionOptions,
) -> ImpactWithSubsumption {
    let report = analyze_impact(old, new, mode, sub_opts);
    let (backward_compatible, forward_compatible) = match mode {
        CompatMode::Backward => (
            report.overall.is_yes(),
            is_subschema(new, old, sub_opts).is_yes(),
        ),
        CompatMode::Forward => (
            is_subschema(old, new, sub_opts).is_yes(),
            report.overall.is_yes(),
        ),
        CompatMode::Full => {
            if report.overall.is_yes() {
                (true, true)
            } else {
                (
                    is_subschema(old, new, sub_opts).is_yes(),
                    is_subschema(new, old, sub_opts).is_yes(),
                )
            }
        }
    };
    ImpactWithSubsumption {
        report,
        backward_compatible,
        forward_compatible,
    }
}
