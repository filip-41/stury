//! Schema evolution impact analyzer and SQL migration planner
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`, `#[cfg(all(feature = "schema-tools", feature = "cst"))]`).

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::json;
use crate::ops::diff::{DiffOp, DiffOptions, diff_tapes};

use super::ir::{
    Constraint, NodeKind, ObjectSpec, SchemaDoc, SchemaLiteral, SchemaNodeId, SchemaType,
    escape_json_pointer_seg,
};
use super::subsumption::{
    SubsumptionOptions, SubsumptionVerdict, is_subschema, is_subschema_nodes,
};
use super::{SchemaError, SchemaLoadOptions, SchemaResolver, load_json_schema};

/// Schema compatibility direction checked during evolution analysis.
#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
#[non_exhaustive]
pub enum CompatMode {
    /// New schema accepts every instance valid under the old schema (`L(old) ⊆ L(new)`).
    Backward,
    /// Old schema accepts every instance valid under the new schema (`L(new) ⊆ L(old)`).
    Forward,
    /// Mutual equivalence (`L(old) ⊆ L(new)` and `L(new) ⊆ L(old)`).
    Full,
}

impl CompatMode {
    /// Returns the canonical lowercase identifier for this compatibility mode.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Backward => "backward",
            Self::Forward => "forward",
            Self::Full => "full",
        }
    }
}

/// High-level compatibility classification for a schema change or overall evolution.
#[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
#[non_exhaustive]
pub enum CompatVerdict {
    /// Change is proven compatible under the requested [`CompatMode`].
    Compatible,
    /// Change could not be proven safe or unsafe within bounded decidable fragment; manual review needed.
    ReviewRequired,
    /// Change is proven breaking with a VM-verified counterexample.
    Breaking,
}

impl CompatVerdict {
    /// Returns the canonical snake_case identifier for this verdict.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Compatible => "compatible",
            Self::ReviewRequired => "review_required",
            Self::Breaking => "breaking",
        }
    }
}

/// Per-container or per-field finding produced by schema evolution impact analysis.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct ImpactFinding {
    /// RFC 6901 JSON Pointer (or column path) of the tightest enclosing changed container.
    pub pointer: String,
    /// Short machine-readable change category (e.g. `"property_added"`, `"required_added"`).
    pub change_kind: String,
    /// Compatibility classification under the analyzed [`CompatMode`].
    pub classification: CompatVerdict,
    /// Underlying directional [`SubsumptionVerdict`] (including VM-verified witness when breaking).
    pub verdict: SubsumptionVerdict,
    /// Concise human-readable summary of the change and its impact.
    pub summary: String,
}

/// One phase of a zero-downtime 3-phase expand-backfill-contract migration plan.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct MigrationPhase {
    /// 1-based phase number (`1` = Expand, `2` = Backfill & Verify, `3` = Contract).
    pub phase: u8,
    /// Human-readable description of the phase goal and safety invariant.
    pub description: String,
    /// Ordered SQL DDL / verification statements for this phase.
    pub sql: Vec<String>,
}

/// Actionable SQL DDL and phased rollout plan derived from a schema [`ImpactReport`].
#[derive(Clone, PartialEq, Eq, Debug, Default)]
pub struct MigrationPlan {
    /// Direct online-safe `ALTER TABLE` statements applicable without downtime.
    pub safe_ddl: Vec<String>,
    /// Multi-phase expand-backfill-contract steps required for breaking or review-required changes.
    pub phases: Vec<MigrationPhase>,
    /// `true` when existing stored data must be scanned/validated (Tier 2) before contracting.
    pub requires_data_scan: bool,
}

/// Complete schema evolution report combining directional subsumption, container findings, and migration plan.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct ImpactReport {
    /// Requested compatibility direction.
    pub mode: CompatMode,
    /// Aggregated compatibility verdict across the entire schema evolution.
    pub verdict: CompatVerdict,
    /// Root-level directional [`SubsumptionVerdict`].
    pub overall: SubsumptionVerdict,
    /// Granular findings correlated to tightest enclosing containers/properties.
    pub findings: Vec<ImpactFinding>,
    /// Synthesized online-safe DDL and/or 3-phase migration plan.
    pub migration: MigrationPlan,
}

impl ImpactReport {
    /// Serializes this impact report to canonical snake_case JSON (including counterexample
    /// witness fields when present). Optionally includes top-level `backward`/`forward` booleans.
    #[must_use]
    pub fn to_json_string(&self, directional: Option<(bool, bool)>) -> String {
        use crate::model::write::write_json_escaped_str_sink;
        let mut out = String::from("{\"mode\":\"");
        out.push_str(self.mode.as_str());
        out.push_str("\",\"verdict\":\"");
        out.push_str(self.verdict.as_str());
        out.push('"');
        if let Some((backward, forward)) = directional {
            out.push_str(",\"backward\":");
            out.push_str(if backward { "true" } else { "false" });
            out.push_str(",\"forward\":");
            out.push_str(if forward { "true" } else { "false" });
        }
        out.push_str(",\"requires_data_scan\":");
        out.push_str(if self.migration.requires_data_scan {
            "true"
        } else {
            "false"
        });
        out.push_str(",\"findings\":[");
        for (i, f) in self.findings.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"pointer\":");
            write_json_escaped_str_sink(f.pointer.as_bytes(), false, &mut out);
            out.push_str(",\"change_kind\":");
            write_json_escaped_str_sink(f.change_kind.as_bytes(), false, &mut out);
            out.push_str(",\"classification\":\"");
            out.push_str(f.classification.as_str());
            out.push_str("\",\"summary\":");
            write_json_escaped_str_sink(f.summary.as_bytes(), false, &mut out);
            if let SubsumptionVerdict::No(ce) = &f.verdict {
                out.push_str(",\"witness\":");
                write_json_escaped_str_sink(ce.witness_json.as_bytes(), false, &mut out);
                out.push_str(",\"violated_rule\":");
                write_json_escaped_str_sink(ce.violated_rule.as_bytes(), false, &mut out);
                out.push_str(",\"failing_path\":");
                write_json_escaped_str_sink(ce.failing_path.as_bytes(), false, &mut out);
            }
            out.push('}');
        }
        out.push_str("]}");
        out
    }
}

/// Evaluates compatibility impact and generates a migration plan between two compiled [`SchemaDoc`]s.
#[must_use]
pub fn analyze_impact(
    old: &SchemaDoc,
    new: &SchemaDoc,
    mode: CompatMode,
    opts: &SubsumptionOptions,
) -> ImpactReport {
    let overall = check_dir(
        mode,
        || is_subschema(old, new, opts),
        || is_subschema(new, old, opts),
    );
    let mut findings = Vec::new();
    collect_structural_findings(old, new, mode, opts, &overall, &mut findings);
    if findings.is_empty() && !overall.is_yes() {
        findings.push(ImpactFinding {
            pointer: String::new(),
            change_kind: String::from("root_changed"),
            classification: verdict_to_compat(&overall),
            verdict: overall.clone(),
            summary: describe_verdict("root schema", mode, &overall),
        });
    }
    let verdict = aggregate_compat(&overall, &findings);
    let mut report = ImpactReport {
        mode,
        verdict,
        overall,
        findings,
        migration: MigrationPlan::default(),
    };
    report.migration = plan_migration(old, new, &report);
    report
}

/// Diffs two raw JSON Schema documents via [`diff_tapes`], correlates changed JSON Pointers to
/// their tightest enclosing containers, runs directional [`is_subschema`], and produces an [`ImpactReport`].
pub fn analyze_json_schema_impact(
    old_json: &[u8],
    new_json: &[u8],
    mode: CompatMode,
    load_opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
    sub_opts: &SubsumptionOptions,
) -> Result<ImpactReport, SchemaError> {
    let old_doc = load_json_schema(old_json, load_opts, resolver)?;
    let new_doc = load_json_schema(new_json, load_opts, resolver)?;
    let mut report = analyze_impact(&old_doc, &new_doc, mode, sub_opts);
    if let (Ok(t_old), Ok(t_new)) = (json::build(old_json), json::build(new_json))
        && let Ok(ops) = diff_tapes(&t_old, &t_new, &DiffOptions::default())
    {
        let mut seen: BTreeSet<String> =
            report.findings.iter().map(|f| f.pointer.clone()).collect();
        let cls = verdict_to_compat(&report.overall);
        for op in &ops {
            let raw_path = diff_op_path(op);
            let container = tightest_enclosing_container(raw_path);
            if seen.insert(container.clone()) {
                let change_kind = classify_diff_op(op, raw_path);
                report.findings.push(ImpactFinding {
                    pointer: container.clone(),
                    change_kind: String::from(change_kind),
                    classification: cls,
                    verdict: report.overall.clone(),
                    summary: format!(
                        "schema diff `{change_kind}` at `{raw_path}` (container `{container}`)"
                    ),
                });
            }
        }
        report.verdict = aggregate_compat(&report.overall, &report.findings);
        report.migration = plan_migration(&old_doc, &new_doc, &report);
    }
    Ok(report)
}

struct PhaseAcc {
    exp: Vec<String>,
    bkf: Vec<String>,
    ctr: Vec<String>,
    scan: bool,
}

impl PhaseAcc {
    fn new(scan: bool) -> Self {
        Self {
            exp: Vec::new(),
            bkf: Vec::new(),
            ctr: Vec::new(),
            scan,
        }
    }
    fn push(&mut self, e: String, b: String, c: String) {
        self.scan = true;
        self.exp.push(e);
        self.bkf.push(b);
        self.ctr.push(c);
    }
    fn into_plan(self, safe_ddl: Vec<String>) -> MigrationPlan {
        let phases = if self.exp.is_empty() && self.bkf.is_empty() && self.ctr.is_empty() {
            Vec::new()
        } else {
            vec![
                MigrationPhase {
                    phase: 1,
                    description: String::from("Expand: add nullable shadow columns/constraints"),
                    sql: self.exp,
                },
                MigrationPhase {
                    phase: 2,
                    description: String::from(
                        "Backfill & Tier 2 Data Scan: migrate and verify rows",
                    ),
                    sql: self.bkf,
                },
                MigrationPhase {
                    phase: 3,
                    description: String::from(
                        "Contract: validate constraints and swap/drop columns",
                    ),
                    sql: self.ctr,
                },
            ]
        };
        MigrationPlan {
            safe_ddl,
            phases,
            requires_data_scan: self.scan,
        }
    }
}

fn prop_ptr(name: &str) -> String {
    format!("/properties/{}", escape_json_pointer_seg(name))
}

/// Synthesizes direct safe `ALTER TABLE` statements and/or a 3-phase expand-backfill-contract
/// [`MigrationPlan`] from `old`, `new`, and an [`ImpactReport`].
#[must_use]
pub fn plan_migration(old: &SchemaDoc, new: &SchemaDoc, report: &ImpactReport) -> MigrationPlan {
    let tbl = infer_table_name(new)
        .or_else(|| infer_table_name(old))
        .unwrap_or_else(|| String::from("records"));
    let qtbl = sql_ident(&tbl);
    let mut safe_ddl = Vec::new();
    let mut p = PhaseAcc::new(report.verdict != CompatVerdict::Compatible);
    let non_breaking = report.verdict != CompatVerdict::Breaking;

    if let (Some(o1), Some(o2)) = (root_object_spec(old), root_object_spec(new)) {
        let (m1, m2) = (prop_map(old, o1), prop_map(new, o2));
        let (r1, r2) = (req_set(old, o1), req_set(new, o2));
        for (name, &nid2) in m2.iter().filter(|(k, _)| !m1.contains_key(*k)) {
            let (qname, ty, is_req) = (
                sql_ident(name),
                infer_sql_type(new, nid2),
                r2.contains(name),
            );
            let def_sql = new
                .meta
                .get(&nid2)
                .and_then(|m| m.default_literal)
                .and_then(|lid| new.literals.get(lid as usize))
                .and_then(sql_default_literal);
            let ptr = prop_ptr(name);
            let prop_breaking = report
                .findings
                .iter()
                .any(|f| f.pointer == ptr && f.classification == CompatVerdict::Breaking);
            if non_breaking && !prop_breaking && (!is_req || def_sql.is_some()) {
                let tail = def_sql
                    .filter(|_| is_req)
                    .map_or(String::new(), |d| format!(" NOT NULL DEFAULT {d}"));
                safe_ddl.push(format!("ALTER TABLE {qtbl} ADD COLUMN {qname} {ty}{tail};"));
            } else {
                let c_sql = if is_req {
                    format!("ALTER TABLE {qtbl} ALTER COLUMN {qname} SET NOT NULL;")
                } else {
                    format!("-- Phase 3: enforce schema constraints on {qtbl}.{qname}")
                };
                p.push(
                    format!(
                        "ALTER TABLE {qtbl} ADD COLUMN {qname} {ty}; -- nullable during expand"
                    ),
                    format!("-- Backfill {qtbl}.{qname} and verify with Tier 2 schema validator"),
                    c_sql,
                );
            }
        }
        for name in m1.keys().filter(|k| !m2.contains_key(*k)) {
            let qname = sql_ident(name);
            p.push(
                format!("-- Phase 1: stop writing {qtbl}.{qname} in producers"),
                format!("-- Phase 2: confirm no active readers depend on {qtbl}.{qname}"),
                format!("ALTER TABLE {qtbl} DROP COLUMN {qname};"),
            );
        }
        for (name, &nid1) in &m1 {
            let Some(&nid2) = m2.get(name) else { continue };
            let qname = sql_ident(name);
            match (r1.contains(name), r2.contains(name)) {
                (true, false) if non_breaking => safe_ddl.push(format!(
                    "ALTER TABLE {qtbl} ALTER COLUMN {qname} DROP NOT NULL;"
                )),
                (true, false) => p.push(
                    format!("-- Phase 1: allow NULL readers for {qtbl}.{qname}"),
                    format!("-- Phase 2: verify readers tolerate NULL in {qtbl}.{qname}"),
                    format!("ALTER TABLE {qtbl} ALTER COLUMN {qname} DROP NOT NULL;"),
                ),
                (false, true) => {
                    let qchk = sql_ident(&format!("chk_{tbl}_{name}_nn"));
                    p.push(
                        format!("ALTER TABLE {qtbl} ADD CONSTRAINT {qchk} CHECK ({qname} IS NOT NULL) NOT VALID;"),
                        format!("-- Backfill NULLs in {qtbl}.{qname} and run Tier 2 scan"),
                        format!("ALTER TABLE {qtbl} VALIDATE CONSTRAINT {qchk};"),
                    );
                    p.ctr.push(format!(
                        "ALTER TABLE {qtbl} ALTER COLUMN {qname} SET NOT NULL;"
                    ));
                }
                _ => {}
            }
            let ptr = prop_ptr(name);
            if let Some(f) = report.findings.iter().find(|f| f.pointer == ptr) {
                let (ty1, ty2) = (infer_sql_type(old, nid1), infer_sql_type(new, nid2));
                if f.classification == CompatVerdict::Compatible && non_breaking {
                    if ty1 == ty2 {
                        continue;
                    }
                    if is_online_safe_type_widen(&ty1, &ty2) {
                        safe_ddl.push(format!(
                            "ALTER TABLE {qtbl} ALTER COLUMN {qname} TYPE {ty2};"
                        ));
                        continue;
                    }
                }
                let qv2 = sql_ident(&format!("{name}__v2"));
                p.push(
                    format!("ALTER TABLE {qtbl} ADD COLUMN {qv2} {ty2};"),
                    format!("-- Dual-write & backfill {qtbl}.{qname} -> {qv2}; verify with Tier 2"),
                    format!(
                        "ALTER TABLE {qtbl} DROP COLUMN {qname}; ALTER TABLE {qtbl} RENAME COLUMN {qv2} TO {qname};"
                    ),
                );
            }
        }
    } else if p.scan {
        p.push(
            format!("-- Phase 1: deploy dual-schema reader for {qtbl}"),
            format!("-- Phase 2: backfill {qtbl} payloads and verify via Tier 2 schema check"),
            format!("-- Phase 3: enforce new {qtbl} schema strictly"),
        );
    }
    p.into_plan(safe_ddl)
}

fn check_dir(
    mode: CompatMode,
    bwd: impl FnOnce() -> SubsumptionVerdict,
    fwd: impl FnOnce() -> SubsumptionVerdict,
) -> SubsumptionVerdict {
    match mode {
        CompatMode::Backward => bwd(),
        CompatMode::Forward => fwd(),
        CompatMode::Full => {
            let v = bwd();
            if v.is_yes() { fwd() } else { v }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn eval_missing_prop(
    src: &SchemaDoc,
    src_obj: &ObjectSpec,
    dst: &SchemaDoc,
    dst_nid: SchemaNodeId,
    is_req: bool,
    overall: &SubsumptionVerdict,
    opts: &SubsumptionOptions,
) -> SubsumptionVerdict {
    if is_req {
        return if overall.is_yes() {
            SubsumptionVerdict::Yes
        } else {
            overall.clone()
        };
    }
    let closed = src_obj.additional_props.is_some_and(|ap| {
        src.node(src.deref_static(ap))
            .is_some_and(|n| n.kind == NodeKind::False)
    });
    if closed {
        SubsumptionVerdict::Yes
    } else if let Some(ap) = src_obj.additional_props {
        is_subschema_nodes(src, ap, dst, dst_nid, opts)
    } else if dst
        .node(dst.deref_static(dst_nid))
        .is_some_and(|n| n.kind == NodeKind::True)
    {
        SubsumptionVerdict::Yes
    } else {
        overall.clone()
    }
}

fn collect_structural_findings(
    old: &SchemaDoc,
    new: &SchemaDoc,
    mode: CompatMode,
    opts: &SubsumptionOptions,
    overall: &SubsumptionVerdict,
    out: &mut Vec<ImpactFinding>,
) {
    let (Some(o1), Some(o2)) = (root_object_spec(old), root_object_spec(new)) else {
        return;
    };
    let (m1, m2, r1, r2) = (
        prop_map(old, o1),
        prop_map(new, o2),
        req_set(old, o1),
        req_set(new, o2),
    );
    let mut push = |pointer, kind: &str, verdict: SubsumptionVerdict, summary| {
        out.push(ImpactFinding {
            pointer,
            change_kind: String::from(kind),
            classification: verdict_to_compat(&verdict),
            verdict,
            summary,
        });
    };
    for (diff, kind, compat_mode, msg) in [
        (
            r2.difference(&r1).collect::<Vec<_>>(),
            "required_added",
            CompatMode::Forward,
            "became required",
        ),
        (
            r1.difference(&r2).collect::<Vec<_>>(),
            "required_removed",
            CompatMode::Backward,
            "is no longer required",
        ),
    ] {
        for name in diff {
            let v = if mode == compat_mode || overall.is_yes() {
                SubsumptionVerdict::Yes
            } else {
                overall.clone()
            };
            push(
                format!("/required/{}", escape_json_pointer_seg(name)),
                kind,
                v,
                format!("property `{name}` {msg}"),
            );
        }
    }
    for (name, &nid2) in m2.iter().filter(|(k, _)| !m1.contains_key(*k)) {
        let is_req = r2.contains(name);
        let v = check_dir(
            mode,
            || eval_missing_prop(old, o1, new, nid2, is_req, overall, opts),
            || {
                o1.additional_props.map_or(SubsumptionVerdict::Yes, |ap| {
                    is_subschema_nodes(new, nid2, old, ap, opts)
                })
            },
        );
        let adj = if is_req { "required" } else { "optional" };
        push(
            prop_ptr(name),
            "property_added",
            v,
            format!("added {adj} property `{name}`"),
        );
    }
    for (name, &nid1) in m1.iter().filter(|(k, _)| !m2.contains_key(*k)) {
        let v = check_dir(
            mode,
            || {
                o2.additional_props.map_or(SubsumptionVerdict::Yes, |ap| {
                    is_subschema_nodes(old, nid1, new, ap, opts)
                })
            },
            || eval_missing_prop(new, o2, old, nid1, r1.contains(name), overall, opts),
        );
        push(
            prop_ptr(name),
            "property_removed",
            v,
            format!("removed property `{name}`"),
        );
    }
    for (name, &nid1) in &m1 {
        let Some(&nid2) = m2.get(name) else {
            continue;
        };
        let bwd = is_subschema_nodes(old, nid1, new, nid2, opts);
        let fwd = is_subschema_nodes(new, nid2, old, nid1, opts);
        if bwd.is_yes() && fwd.is_yes() {
            continue;
        }
        let kind = match (bwd.is_yes(), fwd.is_yes()) {
            (true, false) => "constraint_widened",
            (false, true) => "constraint_tightened",
            _ => "constraint_changed",
        };
        let v = check_dir(mode, || bwd, || fwd);
        let summary = describe_verdict(&format!("property `{name}` ({kind})"), mode, &v);
        push(prop_ptr(name), kind, v, summary);
    }
}

fn verdict_to_compat(v: &SubsumptionVerdict) -> CompatVerdict {
    match v {
        SubsumptionVerdict::Yes => CompatVerdict::Compatible,
        SubsumptionVerdict::No(_) => CompatVerdict::Breaking,
        SubsumptionVerdict::Unknown(_) => CompatVerdict::ReviewRequired,
    }
}

fn aggregate_compat(overall: &SubsumptionVerdict, findings: &[ImpactFinding]) -> CompatVerdict {
    findings
        .iter()
        .map(|f| f.classification)
        .fold(verdict_to_compat(overall), core::cmp::max)
}

fn describe_verdict(subject: &str, mode: CompatMode, verdict: &SubsumptionVerdict) -> String {
    match verdict {
        SubsumptionVerdict::Yes => format!("{subject} is {mode:?}-compatible"),
        SubsumptionVerdict::No(ce) => format!(
            "{subject} breaks {mode:?} compatibility (rule `{}`; witness: {})",
            ce.violated_rule, ce.witness_json
        ),
        SubsumptionVerdict::Unknown(reason) => {
            format!("{subject} requires manual review ({mode:?}): {reason:?}")
        }
    }
}

fn sql_ident(id: &str) -> String {
    format!("\"{}\"", id.replace('"', "\"\""))
}

fn sql_default_literal(lit: &SchemaLiteral) -> Option<String> {
    Some(match lit {
        SchemaLiteral::Bool(b) => String::from(if *b { "TRUE" } else { "FALSE" }),
        SchemaLiteral::Number(d) => format!("{d}"),
        SchemaLiteral::String(s) => format!("'{}'", s.replace('\'', "''")),
        _ => return None,
    })
}

fn is_online_safe_type_widen(ty1: &str, ty2: &str) -> bool {
    let vc = |t: &str| {
        t.strip_prefix("VARCHAR(")?
            .strip_suffix(')')?
            .parse::<u32>()
            .ok()
    };
    ty1 == ty2
        || match (vc(ty1), vc(ty2)) {
            (Some(n1), Some(n2)) => n2 >= n1,
            (Some(_), None) => ty2 == "TEXT",
            _ => false,
        }
}

fn root_object_spec(doc: &SchemaDoc) -> Option<&ObjectSpec> {
    match doc.constraint(doc.deref_static(doc.root)) {
        Constraint::Object(o) => Some(o),
        Constraint::AllOf(list) => {
            list.iter()
                .find_map(|&cid| match doc.constraint(doc.deref_static(cid)) {
                    Constraint::Object(o) => Some(o),
                    _ => None,
                })
        }
        _ => None,
    }
}

fn prop_map(doc: &SchemaDoc, obj: &ObjectSpec) -> BTreeMap<String, SchemaNodeId> {
    obj.props
        .iter()
        .filter_map(|p| doc.sym(p.name).map(|n| (String::from(n), p.schema)))
        .collect()
}

fn req_set(doc: &SchemaDoc, obj: &ObjectSpec) -> BTreeSet<String> {
    obj.required
        .iter()
        .filter_map(|&s| doc.sym(s).map(String::from))
        .collect()
}

fn infer_table_name(doc: &SchemaDoc) -> Option<String> {
    let m = doc.meta.get(&doc.root)?;
    doc.sym(m.name_hint.or(m.title)?).map(String::from)
}

fn infer_sql_type(doc: &SchemaDoc, id: SchemaNodeId) -> String {
    let id = doc.deref_static(id);
    let Some(node) = doc.node(id) else {
        return String::from("JSONB");
    };
    let nn = node.types.without(SchemaType::NULL);
    if nn == SchemaType::BOOL {
        String::from("BOOLEAN")
    } else if !nn.is_empty() && nn.without(SchemaType::SEMANTIC_INT).is_empty() {
        String::from("BIGINT")
    } else if !nn.is_empty() && nn.without(SchemaType::JSON_NUM).is_empty() {
        if let Constraint::Numeric(ns) = doc.constraint(id)
            && let (Some(p), Some(s)) = (ns.max_total_digits, ns.max_fraction_digits)
        {
            format!("NUMERIC({p}, {s})")
        } else {
            String::from("DOUBLE PRECISION")
        }
    } else if nn == SchemaType::STRING {
        match doc.constraint(id) {
            Constraint::String(ss) if ss.max_len_chars.is_some() => {
                format!("VARCHAR({})", ss.max_len_chars.unwrap())
            }
            _ => String::from("TEXT"),
        }
    } else if nn == SchemaType::BINARY {
        String::from("BYTEA")
    } else {
        String::from("JSONB")
    }
}

fn diff_op_path(op: &DiffOp) -> &str {
    match op {
        DiffOp::Add { path, .. }
        | DiffOp::Remove { path }
        | DiffOp::Replace { path, .. }
        | DiffOp::Move { path, .. }
        | DiffOp::Copy { path, .. }
        | DiffOp::Test { path, .. } => path.as_str(),
    }
}

fn classify_diff_op(op: &DiffOp, path: &str) -> &'static str {
    let (a, r, c) = if path.contains("/required") {
        ("required_added", "required_removed", "required_changed")
    } else if path.contains("/properties/") {
        ("property_added", "property_removed", "constraint_changed")
    } else {
        (
            "constraint_added",
            "constraint_removed",
            "constraint_changed",
        )
    };
    match op {
        DiffOp::Add { .. } => a,
        DiffOp::Remove { .. } => r,
        _ => c,
    }
}

fn tightest_enclosing_container(path: &str) -> String {
    let mut segs = path.split('/').filter(|s| !s.is_empty());
    match (segs.next(), segs.next()) {
        (
            Some(
                s0 @ ("properties" | "$defs" | "definitions" | "patternProperties"
                | "dependentSchemas" | "prefixItems" | "allOf" | "anyOf" | "oneOf"),
            ),
            Some(s1),
        ) => format!("/{s0}/{s1}"),
        _ => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::schema::{EmptyResolver, load_ddl_schema};

    #[test]
    fn backward_forward_full_compat_and_migration_plan() {
        // Closed schema (additionalProperties: false): adding optional `email` + widening `bio` is Backward-compatible!
        let v1 = br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": "users",
            "type": "object",
            "required": ["id"],
            "properties": {
                "id": { "type": "integer", "minimum": 1 },
                "bio": { "type": "string", "maxLength": 100 }
            },
            "additionalProperties": false
        }"##;
        let v2_safe = br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": "users",
            "type": "object",
            "required": ["id"],
            "properties": {
                "id": { "type": "integer", "minimum": 1 },
                "bio": { "type": "string", "maxLength": 200 },
                "email": { "type": "string", "maxLength": 128 }
            },
            "additionalProperties": false
        }"##;
        let rep_bwd = analyze_json_schema_impact(
            v1,
            v2_safe,
            CompatMode::Backward,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
            &SubsumptionOptions::default(),
        )
        .unwrap();
        assert_eq!(rep_bwd.verdict, CompatVerdict::Compatible, "{rep_bwd:?}");
        assert!(rep_bwd.overall.is_yes());
        assert!(!rep_bwd.migration.requires_data_scan);
        assert!(
            rep_bwd
                .migration
                .safe_ddl
                .iter()
                .any(|s| s.contains("ADD COLUMN \"email\" VARCHAR(128)"))
        );

        // Open schema: adding a typed optional property `email` IS breaking under Backward mode
        // because old instances could carry `{"id":1,"email":null}`!
        let open_v1 =
            br##"{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}"##;
        let open_v2 = br##"{"type":"object","required":["id"],"properties":{"id":{"type":"integer"},"email":{"type":"string"}}}"##;
        let rep_open = analyze_json_schema_impact(
            open_v1,
            open_v2,
            CompatMode::Backward,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
            &SubsumptionOptions::default(),
        )
        .unwrap();
        assert_eq!(rep_open.verdict, CompatVerdict::Breaking);
        assert!(rep_open.overall.is_no());

        // Under Forward mode, v2 -> v1 is breaking (e.g. `email` or bio length > 100 fails v1)!
        let rep_fwd = analyze_json_schema_impact(
            v1,
            v2_safe,
            CompatMode::Forward,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
            &SubsumptionOptions::default(),
        )
        .unwrap();
        assert_eq!(rep_fwd.verdict, CompatVerdict::Breaking);
        assert!(rep_fwd.overall.is_no());

        // v3 adds a REQUIRED column `tenant_id` and tightens `id` minimum -> Breaking Backward + 3-phase plan!
        let v3_break = br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": "users",
            "type": "object",
            "required": ["id", "tenant_id"],
            "properties": {
                "id": { "type": "integer", "minimum": 10 },
                "bio": { "type": "string", "maxLength": 100 },
                "tenant_id": { "type": "string", "maxLength": 64 }
            },
            "additionalProperties": false
        }"##;
        let rep_full = analyze_json_schema_impact(
            v1,
            v3_break,
            CompatMode::Full,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
            &SubsumptionOptions::default(),
        )
        .unwrap();
        assert_eq!(rep_full.verdict, CompatVerdict::Breaking);
        assert!(rep_full.migration.requires_data_scan);
        assert_eq!(rep_full.migration.phases.len(), 3);
        assert!(
            rep_full.migration.phases[0]
                .sql
                .iter()
                .any(|s| s.contains("ADD COLUMN \"tenant_id\""))
        );
        assert!(
            rep_full.migration.phases[2]
                .sql
                .iter()
                .any(|s| s.contains("SET NOT NULL"))
        );
    }

    #[test]
    fn ddl_impact_detects_safe_widening_and_opaque_review_required() {
        let d1 = load_ddl_schema(
            "CREATE TABLE orders (id BIGINT NOT NULL, qty INT NOT NULL CHECK (qty >= 1))",
        )
        .unwrap();
        let d2 = load_ddl_schema("CREATE TABLE orders (id BIGINT NOT NULL, qty INT NOT NULL CHECK (qty >= 0), note TEXT)").unwrap();
        let rep = analyze_impact(
            &d1,
            &d2,
            CompatMode::Backward,
            &SubsumptionOptions::default(),
        );
        assert_eq!(rep.verdict, CompatVerdict::Compatible);
        assert!(
            rep.migration
                .safe_ddl
                .iter()
                .any(|s| s.contains("ADD COLUMN \"note\" TEXT"))
        );

        let d3 = load_ddl_schema(
            "CREATE TABLE orders (id BIGINT NOT NULL, qty INT NOT NULL, CHECK (qty >= id))",
        )
        .unwrap();
        let rep_opq = analyze_impact(
            &d1,
            &d3,
            CompatMode::Backward,
            &SubsumptionOptions::default(),
        );
        assert_eq!(rep_opq.verdict, CompatVerdict::ReviewRequired);
        assert!(rep_opq.migration.requires_data_scan);
    }

    #[test]
    fn safe_ddl_guards_defaults_quoting_rfc6901_and_no_table_rewrite() {
        let sub_opts = SubsumptionOptions::default();
        let load_opts = SchemaLoadOptions::default();

        // Breaking open-schema Backward add must NOT put ADD COLUMN in safe_ddl
        let o1 = br#"{"title":"my\"tbl","type":"object","properties":{"id":{"type":"integer"}}}"#;
        let o2 = br#"{"title":"my\"tbl","type":"object","properties":{"id":{"type":"integer"},"a/b~c":{"type":"string"}}}"#;
        let rep_open = analyze_json_schema_impact(
            o1,
            o2,
            CompatMode::Backward,
            &load_opts,
            &EmptyResolver,
            &sub_opts,
        )
        .unwrap();
        assert_eq!(rep_open.verdict, CompatVerdict::Breaking);
        assert!(
            rep_open.migration.safe_ddl.is_empty(),
            "{:?}",
            rep_open.migration
        );
        assert!(
            rep_open
                .findings
                .iter()
                .any(|f| f.pointer == "/properties/a~1b~0c")
        );
        assert!(
            rep_open.migration.phases[0]
                .sql
                .iter()
                .any(|s| s.contains("\"my\"\"tbl\""))
        );

        // Required column WITH default emits NOT NULL DEFAULT <val> when compatible
        let d1 = br#"{"title":"users","type":"object","required":["id"],"properties":{"id":{"type":"integer"}},"additionalProperties":false}"#;
        let d2 = br#"{"title":"users","type":"object","required":["id"],"properties":{"id":{"type":"number"},"role":{"type":"string","default":"user"}},"additionalProperties":false}"#;
        let rep_wid = analyze_json_schema_impact(
            d1,
            d2,
            CompatMode::Backward,
            &load_opts,
            &EmptyResolver,
            &sub_opts,
        )
        .unwrap();
        assert_eq!(rep_wid.verdict, CompatVerdict::Compatible);
        // BIGINT -> DOUBLE PRECISION must NOT be in safe_ddl (table-rewriting cast!)
        assert!(
            !rep_wid
                .migration
                .safe_ddl
                .iter()
                .any(|s| s.contains("ALTER COLUMN \"id\" TYPE")),
            "{:?}",
            rep_wid.migration
        );
        assert!(rep_wid.migration.requires_data_scan);

        // Required column with default in direct plan_migration (compatible verdict)
        let r1 = load_json_schema(d1, &load_opts, &EmptyResolver).unwrap();
        let r2 = load_json_schema(
            br#"{"title":"users","type":"object","required":["id","role"],"properties":{"id":{"type":"integer"},"role":{"type":"string","default":"guest"}},"additionalProperties":false}"#,
            &load_opts,
            &EmptyResolver,
        )
        .unwrap();
        let compat_rep = ImpactReport {
            mode: CompatMode::Backward,
            verdict: CompatVerdict::Compatible,
            overall: SubsumptionVerdict::Yes,
            findings: Vec::new(),
            migration: MigrationPlan::default(),
        };
        let plan = plan_migration(&r1, &r2, &compat_rep);
        assert!(
            plan.safe_ddl
                .iter()
                .any(|s| s.contains("ADD COLUMN \"role\" TEXT NOT NULL DEFAULT 'guest';")),
            "{plan:?}"
        );
    }
}
