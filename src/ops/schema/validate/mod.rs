//! 3-tier multi-format Schema Validator (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! - **Tier 1 (`DemandSink`):** Zero-tape streaming RFC 8259 JSON validator with
//!   `SinkAction::SkipSubtree`, fail-fast `SinkAction::Abort`, O(1)-per-depth frame stack, safe
//!   byte-by-byte `Automaton::next_state` + `WhiteSpaceMode` regex stepping, and localized
//!   subtree spooling only for Tier 2/3 descendants.
//! - **Tier 2 (`TreeTape` + XSD 1.0 + `VectorBatch`):** Backtracking combinators, exact
//!   `Decimal128` bounds/`multipleOf`, Unicode scalar-value lengths, RFC format validators,
//!   XSD 1.0 `CountingAutomaton` + namespaces + `xsi:nil`, and `#[cfg(feature = "__columnar")]`
//!   vectorized pushdown over `VectorBatch`.
//! - **Tier 3 (`DynamicScopeStack` + `AnnotState`):** Draft 2019-09 / 2020-12 bookended
//!   `$dynamicRef`/`$recursiveRef` resolution and `unevaluatedProperties`/`unevaluatedItems`
//!   annotation lattice with schema-false discard, cousin isolation, and `max_steps` DoS guard.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
#[cfg(feature = "fmt-xml")]
use alloc::borrow::ToOwned;
use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::fmt::Write as _;

use regex_automata::dfa::Automaton;
use regex_automata::nfa::thompson::pikevm;
use regex_automata::util::start;
use regex_automata::{Anchored, Input};

use crate::formats::json::{self, ParseOptions};
use crate::host::CancelToken;
use crate::model::diag::{SqCheckResult, SqFinding, SqLoc, SqSeverity};
#[cfg(feature = "__columnar")]
use crate::model::write::write_json_escaped_str;
use crate::model::{
    DemandSink, Node, NodeKind as TapeKind, NodeRole as TapeRole, ParseErrorKind, SinkAction,
    TreeTape, datetime, format_validate, node_flags as tape_flags, pointer, unescape_json_string,
};

use super::ir::{
    BinSpec, BinaryEncoding, Constraint, Decimal128, ExecTier, NodeKind, NormalizedPattern,
    NumSpec, POW10_U128, RegexDialect, SchemaDoc, SchemaLiteral, SchemaNode, SchemaNodeId,
    SchemaType, StrSpec, StringFormat, SymbolId, WhiteSpaceMode, hash_decimal_parts,
    json_object_string, node_flags, normalize_pattern, push_json_pointer_seg, splitmix64,
    splitmix64_bytes, tape_children, tape_obj_entries,
};

#[cfg(feature = "__columnar")]
use super::ir::ObjectSpec;

#[cfg(feature = "fmt-xml")]
use super::ir::{
    CounterOp, CountingAutomaton, GlushkovMatch, XsdAttrUseKind, XsdComplexSpec, XsdContentModel,
    XsdProcessContents, XsdSimpleVariety, tape_str, xml_elem_bounds, xml_for_each_attr,
    xml_resolve_qname,
};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{
    ColumnData, ColumnVector, LogicalType, ScalarValue, ValidityBitmap, VectorBatch,
    cmp_decimal_vs_f64,
};
#[cfg(feature = "__columnar")]
use crate::model::write::{JsonSink, write_col_row_json};

/// Default maximum diagnostic errors recorded before stopping.
const DEFAULT_MAX_ERRORS: usize = 64;
/// Default maximum evaluation steps permitted per validation call.
const DEFAULT_MAX_STEPS: usize = 10_000_000;
/// Default maximum instance nesting depth.
const DEFAULT_MAX_DEPTH: usize = 256;
const MAX_DYN_SCOPE_DEPTH: usize = 128;

/// Configuration options controlling schema validation execution and resource limits.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ValidateOptions {
    /// Maximum number of errors recorded before truncating validation (default `64`).
    pub max_errors: usize,
    /// Stop immediately on the first validation failure (default `false`).
    pub fail_fast: bool,
    /// Optional override for JSON Schema `format` assertion enforcement (`None` uses schema setting).
    pub assert_format: Option<bool>,
    /// Maximum schema-evaluation steps permitted before aborting with `truncated = true` (default `10_000_000`).
    pub max_steps: usize,
    /// Maximum container nesting depth permitted during validation (default `256`).
    pub max_depth: usize,
    /// Optional maximum parsed node count enforced by tape-backed validators (JSON, XML, and direct tape; default `None`).
    pub max_nodes: Option<usize>,
}

impl Default for ValidateOptions {
    fn default() -> Self {
        Self {
            max_errors: DEFAULT_MAX_ERRORS,
            fail_fast: false,
            assert_format: None,
            max_steps: DEFAULT_MAX_STEPS,
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: None,
        }
    }
}

impl ValidateOptions {
    /// Returns options configured to stop on the first error (`fail_fast = true`, `max_errors = 1`).
    #[inline]
    #[must_use]
    pub fn fail_fast() -> Self {
        Self {
            max_errors: 1,
            fail_fast: true,
            ..Self::default()
        }
    }
    /// Sets an optional maximum parsed node count limit.
    #[inline]
    #[must_use]
    pub const fn with_max_nodes(mut self, max_nodes: Option<usize>) -> Self {
        self.max_nodes = max_nodes;
        self
    }
}

/// Caller-owned reusable validation scratch buffers and regex caches (zero global state).
#[derive(Default)]
pub struct ValidateScratch {
    pikevm_cache: Option<pikevm::Cache>,
    unescape_buf: Vec<u8>,
    unescape_buf2: Vec<u8>,
    t1_frames: Vec<StreamFrame>,
    unique_elems: Vec<UniqueElem>,
}

impl ValidateScratch {
    /// Creates an empty reusable [`ValidateScratch`] without allocating.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self {
            pikevm_cache: None,
            unescape_buf: Vec::new(),
            unescape_buf2: Vec::new(),
            t1_frames: Vec::new(),
            unique_elems: Vec::new(),
        }
    }
    /// Clears scratch byte buffers while retaining allocated capacities for reuse.
    #[inline]
    pub fn clear(&mut self) {
        self.unescape_buf.clear();
        self.unescape_buf2.clear();
        self.t1_frames.clear();
        self.unique_elems.clear();
    }
}

impl core::fmt::Debug for ValidateScratch {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("ValidateScratch")
            .field("has_pikevm_cache", &self.pikevm_cache.is_some())
            .finish()
    }
}

/// Parallel structured metadata for a single schema validation failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationDetail {
    /// Stable machine-readable rule identifier (e.g. `"type"`, `"required"`, `"minimum"`, `"pattern"`).
    pub rule_id: &'static str,
    /// RFC 6901 JSON Pointer (or XML element path) to the failing instance location.
    pub instance_path: String,
    /// Schema node identifier path (e.g. `"#node/4"`).
    pub schema_path: String,
}

/// Execution counters collected during validation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ValidationStats {
    /// Total schema-node evaluation steps executed.
    pub steps: usize,
    /// Number of unconstrained subtrees pruned via `SinkAction::SkipSubtree` in Tier 1.
    pub skipped_subtrees: usize,
    /// Number of localized Tier 2/3 subtrees spooled from Tier 1 streaming.
    pub spooled_subtrees: usize,
    /// Number of rows evaluated (populated by `validate_batch`).
    pub rows_validated: usize,
}

/// Complete schema validation result pairing [`SqCheckResult`] with structured schema details.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationReport {
    /// `true` iff zero validation errors occurred.
    pub valid: bool,
    /// Structured findings in Layer-3 diagnostic format (zero allocations on valid inputs).
    pub result: SqCheckResult,
    /// Parallel per-finding rule and pointer metadata (aligned 1:1 with `result.findings`).
    pub details: Vec<ValidationDetail>,
    /// Highest execution tier actually invoked during validation.
    pub max_tier_used: ExecTier,
    /// `true` if validation stopped early due to `fail_fast`, `max_errors`, `max_steps`, `max_depth`, `max_nodes`, or cancellation.
    pub truncated: bool,
    /// `true` if validation was aborted via a caller-supplied [`CancelToken`].
    pub cancelled: bool,
    /// Execution statistics.
    pub stats: ValidationStats,
}

impl ValidationReport {
    /// Serializes this validation report to canonical JSON (`{valid, truncated, errors}`).
    #[must_use]
    pub fn to_json_string(&self) -> String {
        json_object_string(|w| {
            w.bool_field("valid", self.valid);
            w.bool_field("truncated", self.truncated);
            w.array_field("errors", |w| {
                for (i, d) in self.details.iter().enumerate() {
                    let msg = self
                        .result
                        .findings
                        .get(i)
                        .map_or(d.rule_id, |f| f.message.as_str());
                    w.elem_obj(|w| {
                        w.str_field("pointer", &d.instance_path);
                        w.str_field("message", msg);
                    });
                }
            });
        })
    }
}

type Span = Option<(usize, usize)>;
use super::ir::SchemaNodeId as Id;
type Doc = SchemaDoc;
type Opts = ValidateOptions;
type Sc = ValidateScratch;
type Ann = AnnotState;
type Rep = ValidationReport;
#[cfg(feature = "__columnar")]
type Col<'a> = ColumnVector<'a>;
#[cfg(feature = "__columnar")]
type Batch<'a> = VectorBatch<'a>;
fn ok_report(max_tier_used: ExecTier, stats: ValidationStats) -> Rep {
    ValidationReport {
        valid: true,
        result: SqCheckResult::default(),
        details: Vec::new(),
        max_tier_used,
        truncated: false,
        cancelled: false,
        stats,
    }
}

// Failure-only diagnostic collector

enum PathSeg {
    Key(String),
    Index(usize),
}

#[derive(Default)]
struct Diag {
    max_errors: usize,
    fail_fast: bool,
    base_offset: usize,
    fmt: &'static str,
    prefix: String,
    path: Vec<PathSeg>,
    result: SqCheckResult,
    details: Vec<ValidationDetail>,
    truncated: bool,
    cancelled: bool,
    silent: bool,
    silent_failed: bool,
}

impl Diag {
    fn new(opts: &ValidateOptions, fmt: &'static str) -> Self {
        Self {
            max_errors: if opts.fail_fast {
                1
            } else {
                opts.max_errors.max(1)
            },
            fail_fast: opts.fail_fast,
            fmt,
            ..Self::default()
        }
    }
    fn sub_opts(&self, opts: &Opts, steps_used: Option<usize>) -> Opts {
        let mut so = opts.clone();
        so.max_errors = self.max_errors.saturating_sub(self.result.error_count);
        if let Some(s) = steps_used {
            so.max_steps = opts.max_steps.saturating_sub(s);
        }
        so
    }
    #[inline(always)]
    fn check_cancel(&mut self, cancel: Option<&dyn CancelToken>) -> bool {
        if self.cancelled || cancel.is_some_and(CancelToken::is_cancelled) {
            self.cancelled = true;
            self.truncated = true;
            return true;
        }
        false
    }
    fn at_limit(&self) -> bool {
        if self.cancelled || self.truncated {
            return true;
        }
        if self.silent {
            self.silent_failed
        } else {
            self.result.error_count >= self.max_errors
        }
    }
    fn push_k(&mut self, k: &str) {
        if !self.silent {
            self.path.push(PathSeg::Key(String::from(k)));
        }
    }
    fn push_i(&mut self, i: usize) {
        if !self.silent {
            self.path.push(PathSeg::Index(i));
        }
    }
    fn pop(&mut self) {
        if !self.silent {
            self.path.pop();
        }
    }
    fn fmt_path(&self) -> String {
        let mut out = self.prefix.clone();
        for seg in &self.path {
            match seg {
                PathSeg::Key(k) => push_json_pointer_seg(&mut out, k),
                PathSeg::Index(i) => {
                    let _ = write!(out, "/{i}");
                }
            }
        }
        out
    }
    #[cold]
    fn trunc_err(&mut self, rule: &'static str, nid: SchemaNodeId, span: Span, msg: &str) {
        self.truncated = true;
        self.err(rule, nid, span, msg);
    }
    fn err(&mut self, rule: &'static str, nid: SchemaNodeId, span: Span, msg: &str) {
        self.err_at(rule, nid, span, None, msg);
    }
    fn err_at(
        &mut self,
        rule: &'static str,
        nid: SchemaNodeId,
        span: Span,
        lc: Option<(usize, usize)>,
        msg: &str,
    ) {
        if self.silent {
            self.silent_failed = true;
            return;
        }
        if self.result.error_count >= self.max_errors {
            self.truncated = true;
            return;
        }
        let loc = span.map(|(o, length)| SqLoc {
            offset: self.base_offset.saturating_add(o),
            length,
            line: lc.map(|(l, _)| l),
            column: lc.map(|(_, c)| c),
            format: Some(String::from(self.fmt)),
            file: None,
        });
        let schema_path = if nid.is_none() {
            String::from("#")
        } else {
            format!("#node/{}", nid.0)
        };
        self.result.push(SqFinding {
            severity: SqSeverity::Error,
            message: String::from(msg),
            loc,
        });
        self.details.push(ValidationDetail {
            rule_id: rule,
            instance_path: self.fmt_path(),
            schema_path,
        });
        self.truncated |= self.result.error_count >= self.max_errors && self.fail_fast;
    }
    #[cfg(feature = "__columnar")]
    #[cold]
    fn err_row(&mut self, row: usize, col: Option<&str>, rule: &'static str, nid: SchemaNodeId) {
        self.push_i(row);
        if let Some(c) = col {
            self.push_k(c);
        }
        self.err(rule, nid, None, rule);
        if col.is_some() {
            self.pop();
        }
        self.pop();
    }
    fn merge(&mut self, rep: ValidationReport, row_pfx: Option<(usize, Option<&str>)>) {
        self.truncated |= rep.truncated;
        self.cancelled |= rep.cancelled;
        for (f, mut d) in rep.result.findings.into_iter().zip(rep.details) {
            if self.result.error_count >= self.max_errors {
                self.truncated = true;
                break;
            }
            if let Some((row, col)) = row_pfx {
                let mut full = format!("/{row}");
                if let Some(c) = col {
                    push_json_pointer_seg(&mut full, c);
                }
                full.push_str(&d.instance_path);
                d.instance_path = full;
            }
            self.result.push(f);
            self.details.push(d);
        }
    }
    fn finish(self, max_tier_used: ExecTier, stats: ValidationStats) -> Rep {
        Rep {
            valid: !self.cancelled && !self.truncated && self.result.is_ok(),
            result: self.result,
            details: self.details,
            max_tier_used,
            truncated: self.truncated || self.cancelled,
            cancelled: self.cancelled,
            stats,
        }
    }
}

// Public Entrypoints

/// Validates raw UTF-8 RFC 8259 JSON bytes against a compiled [`SchemaDoc`].
#[must_use]
pub fn validate_json_bytes(
    doc: &SchemaDoc,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_json_node_with_cancel(doc, doc.root, src, opts, scratch, None)
}

/// Validates raw UTF-8 RFC 8259 JSON bytes against a compiled [`SchemaDoc`] with cooperative cancellation.
#[must_use]
pub fn validate_json_bytes_with_cancel(
    doc: &SchemaDoc,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    validate_json_node_with_cancel(doc, doc.root, src, opts, scratch, cancel)
}

pub(crate) fn cancelled_report(max_tier_used: ExecTier) -> Rep {
    ValidationReport {
        valid: false,
        result: SqCheckResult::default(),
        details: Vec::new(),
        max_tier_used,
        truncated: true,
        cancelled: true,
        stats: ValidationStats::default(),
    }
}

fn validate_json_tape_bytes(
    doc: &SchemaDoc,
    root: SchemaNodeId,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
    syntax_prefix: &str,
) -> ValidationReport {
    let po = ParseOptions {
        max_depth: opts.max_depth.max(1),
        ..ParseOptions::default()
    };
    match json::build_with_options_capped(src, po, opts.max_nodes) {
        Ok(tape) => validate_tape_node(doc, root, &tape, 0, opts, scratch, 0, "", cancel),
        Err(e) if opts.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded => {
            trunc_err(
                opts,
                "json",
                "max-nodes",
                usize::try_from(e.offset).unwrap_or(usize::MAX),
                "node count exceeds max_nodes limit",
                ExecTier::Tier2TapeVec,
            )
        }
        Err(e) if e.kind == ParseErrorKind::DepthExceeded => trunc_err(
            opts,
            "json",
            "max-depth",
            usize::try_from(e.offset).unwrap_or(usize::MAX),
            "max depth exceeded",
            ExecTier::Tier2TapeVec,
        ),
        Err(e) => syntax_err(
            opts,
            "json",
            usize::try_from(e.offset).unwrap_or(usize::MAX),
            &format!("{syntax_prefix}{e}"),
        ),
    }
}

fn finalize_report(
    doc: &SchemaDoc,
    src: Option<&[u8]>,
    mut rep: ValidationReport,
) -> ValidationReport {
    if rep.valid || rep.result.findings.is_empty() {
        return rep;
    }
    if let Some(bytes) = src
        && !bytes.is_empty()
    {
        for f in &mut rep.result.findings {
            if let Some(loc) = &mut f.loc
                && loc.line.is_none()
                && loc.offset <= bytes.len()
            {
                let (line, col) = crate::model::offset_to_line_col(bytes, loc.offset);
                loc.line = Some(line);
                loc.column = Some(col);
            }
        }
    }
    if !doc.node_pointers.is_empty() {
        for d in &mut rep.details {
            if let Some(rest) = d.schema_path.strip_prefix("#node/")
                && let Ok(raw_id) = rest.parse::<u32>()
                && let Some(&sym) = doc.node_pointers.get(&SchemaNodeId(raw_id))
                && let Some(ptr) = doc.symbols.get(sym)
            {
                d.schema_path = if ptr.is_empty() {
                    String::from("#")
                } else {
                    format!("#{ptr}")
                };
            }
        }
    }
    rep
}

pub(crate) fn validate_json_node_with_cancel(
    doc: &SchemaDoc,
    root: SchemaNodeId,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    if root.is_none() || doc.nodes.is_empty() {
        return ok_report(ExecTier::Tier1Stream, ValidationStats::default());
    }
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return cancelled_report(ExecTier::Tier1Stream);
    }
    let rep = if can_stream_node(doc, root) {
        validate_json_tier1(doc, root, src, opts, scratch, cancel)
    } else {
        validate_json_tape_bytes(doc, root, src, opts, scratch, cancel, "JSON syntax error: ")
    };
    finalize_report(doc, Some(src), rep)
}

fn empty_tape_err(opts: &Opts, fmt: &'static str, root: Id) -> Rep {
    let mut d = Diag::new(opts, fmt);
    d.err("empty", root, Some((0, 0)), "empty tape");
    d.finish(ExecTier::Tier2TapeVec, ValidationStats::default())
}

/// Validates a parsed [`TreeTape`] against a compiled [`SchemaDoc`].
#[must_use]
pub fn validate_tape(
    doc: &SchemaDoc,
    tape: &TreeTape<'_>,
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_tape_with_cancel(doc, tape, opts, scratch, None)
}

/// Validates a parsed [`TreeTape`] against a compiled [`SchemaDoc`] with cooperative cancellation.
#[must_use]
pub fn validate_tape_with_cancel(
    doc: &SchemaDoc,
    tape: &TreeTape<'_>,
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    if doc.root.is_none() || doc.nodes.is_empty() {
        return ok_report(ExecTier::Tier1Stream, ValidationStats::default());
    }
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return cancelled_report(ExecTier::Tier2TapeVec);
    }
    if tape.nodes().is_empty() {
        return empty_tape_err(opts, "tape", doc.root);
    }
    if let Some(max_n) = opts.max_nodes
        && tape.nodes().len() > max_n
    {
        return trunc_err(
            opts,
            "tape",
            "max-nodes",
            0,
            "node count exceeds max_nodes limit",
            ExecTier::Tier2TapeVec,
        );
    }
    let rep = validate_tape_node(doc, doc.root, tape, 0, opts, scratch, 0, "", cancel);
    finalize_report(doc, Some(tape.src()), rep)
}

/// Validates raw UTF-8 XML 1.0 + Namespaces bytes against a compiled XSD 1.0 [`SchemaDoc`].
#[cfg(feature = "fmt-xml")]
#[must_use]
pub fn validate_xml_bytes(
    doc: &SchemaDoc,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_xml_node_with_cancel(doc, doc.root, src, opts, scratch, None)
}

/// Validates raw UTF-8 XML 1.0 + Namespaces bytes against a compiled XSD 1.0 [`SchemaDoc`] with cooperative cancellation.
#[cfg(feature = "fmt-xml")]
#[must_use]
pub fn validate_xml_bytes_with_cancel(
    doc: &SchemaDoc,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    validate_xml_node_with_cancel(doc, doc.root, src, opts, scratch, cancel)
}

#[cfg(feature = "fmt-xml")]
pub(crate) fn validate_xml_node_with_cancel(
    doc: &SchemaDoc,
    root: SchemaNodeId,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    if root.is_none() || doc.nodes.is_empty() {
        return ok_report(ExecTier::Tier1Stream, ValidationStats::default());
    }
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return cancelled_report(ExecTier::Tier2TapeVec);
    }
    let stripped = (doc.dialect == super::SchemaDialect::XmlDtd)
        .then(|| super::dtd::strip_doctype_preserving_offsets(src))
        .flatten();
    let effective = stripped.as_deref().unwrap_or(src);
    let rep = match crate::formats::xml::parse_xml_to_tape_with_limits_offset(
        effective,
        opts.max_depth.max(1),
        opts.max_nodes,
    ) {
        Ok((tape, _)) if tape.nodes().is_empty() => empty_tape_err(opts, "xml", root),
        Ok((tape, _)) => validate_tape_node(doc, root, &tape, 0, opts, scratch, 0, "", cancel),
        Err((
            crate::model::diag::EditError::Limit(crate::model::diag::CstLimitError::DepthExceeded),
            off,
        )) => trunc_err(
            opts,
            "xml",
            "max-depth",
            off,
            "max depth exceeded",
            ExecTier::Tier2TapeVec,
        ),
        Err((
            crate::model::diag::EditError::Limit(
                crate::model::diag::CstLimitError::NodeLimitExceeded,
            ),
            off,
        )) if opts.max_nodes.is_some() => trunc_err(
            opts,
            "xml",
            "max-nodes",
            off,
            "node count exceeds max_nodes limit",
            ExecTier::Tier2TapeVec,
        ),
        Err((e, off)) => syntax_err(opts, "xml", off, &format!("XML syntax error: {e:?}")),
    };
    finalize_report(doc, Some(effective), rep)
}

/// Validates a columnar [`VectorBatch`] with explicit column names mapped onto `doc`'s object schema.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn validate_batch_named(
    doc: &SchemaDoc,
    batch: &VectorBatch<'_>,
    col_names: &[&str],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_batch_named_with_cancel(doc, batch, col_names, opts, scratch, None)
}

/// Validates a columnar [`VectorBatch`] with explicit column names mapped onto `doc`'s object
/// schema, stopping early when `cancel` is triggered.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn validate_batch_named_with_cancel(
    doc: &SchemaDoc,
    batch: &VectorBatch<'_>,
    col_names: &[&str],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    finalize_report(
        doc,
        None,
        validate_batch_impl(doc, batch, Some(col_names), opts, scratch, cancel),
    )
}
fn syntax_err(opts: &Opts, fmt: &'static str, off: usize, msg: &str) -> Rep {
    let mut d = Diag::new(opts, fmt);
    d.err("syntax", Id::NONE, Some((off, 1)), msg);
    d.finish(ExecTier::Tier1Stream, ValidationStats::default())
}

fn trunc_err(
    opts: &Opts,
    fmt: &'static str,
    rule: &'static str,
    off: usize,
    msg: &str,
    tier: ExecTier,
) -> Rep {
    let mut d = Diag::new(opts, fmt);
    d.trunc_err(rule, Id::NONE, Some((off, 1)), msg);
    d.finish(tier, ValidationStats::default())
}

// Inline Bitset (reused by Tier 1 required tracking & Tier 3 unevaluated* annotations)

#[derive(Clone, Default)]
struct AnnotState {
    inline: u64,
    spill: Vec<u64>,
    all: bool,
}
impl AnnotState {
    #[inline]
    fn mark(&mut self, i: usize) {
        if self.all {
            return;
        }
        if i < 64 {
            self.inline |= 1u64 << i;
        } else {
            let w = (i / 64) - 1;
            if w >= self.spill.len() {
                self.spill.resize(w + 1, 0);
            }
            self.spill[w] |= 1u64 << (i % 64);
        }
    }
    fn is_marked(&self, i: usize) -> bool {
        self.all
            || if i < 64 {
                ((self.inline >> i) & 1) != 0
            } else {
                self.spill
                    .get((i / 64) - 1)
                    .is_some_and(|&w| ((w >> (i % 64)) & 1) != 0)
            }
    }
    fn merge(&mut self, o: &Self) {
        if o.all {
            self.all = true;
            return;
        }
        if self.all {
            return;
        }
        self.inline |= o.inline;
        if o.spill.len() > self.spill.len() {
            self.spill.resize(o.spill.len(), 0);
        }
        for (d, &s) in self.spill.iter_mut().zip(&o.spill) {
            *d |= s;
        }
    }
}

// Tier 1: Direct DemandSink Streaming JSON Validator
#[inline]
fn node_has_fast_flag(doc: &SchemaDoc, id: SchemaNodeId, flag: u32) -> bool {
    if doc.compiled {
        doc.node(id).is_some_and(|n| (n.flags & flag) != 0)
    } else {
        (doc.compute_node_fast_flags(id, false) & flag) != 0
    }
}
#[inline]
fn can_stream_node(doc: &SchemaDoc, id: SchemaNodeId) -> bool {
    node_has_fast_flag(doc, id, node_flags::CAN_STREAM)
}
#[inline]
fn cont_bit(kind: TapeKind) -> SchemaType {
    if kind == TapeKind::Object {
        SchemaType::OBJECT
    } else {
        SchemaType::ARRAY
    }
}
#[inline]
fn is_unconstrained_container(doc: &Doc, id: Id, kind: TapeKind) -> bool {
    let flag = if kind == TapeKind::Object {
        node_flags::UNCONSTRAINED_OBJ
    } else {
        node_flags::UNCONSTRAINED_ARR
    };
    node_has_fast_flag(doc, id, flag)
}
fn decode_raw_str<'a>(raw: &'a [u8], flags: u16, buf: &'a mut Vec<u8>) -> Cow<'a, str> {
    if (flags & tape_flags::NEEDS_DECODE) != 0 && unescape_json_string(raw, buf).is_ok() {
        String::from_utf8_lossy(buf)
    } else {
        String::from_utf8_lossy(raw)
    }
}

#[derive(Clone, Copy)]
struct UniqueElem {
    hash: u64,
    kind: TapeKind,
    lo: usize,
    len: u32,
    flags: u16,
}

#[derive(Clone, Copy)]
struct UniqueArrState {
    base: usize,
    arr_start: usize,
    has_container: bool,
    dup_found: bool,
}

#[derive(Default)]
struct SeenBits {
    inline: u64,
    spill: Option<Box<[u64]>>,
}
impl SeenBits {
    #[inline]
    fn mark(&mut self, i: usize) {
        if i < 64 {
            self.inline |= 1u64 << i;
        } else {
            self.mark_spill(i);
        }
    }
    #[cold]
    fn mark_spill(&mut self, i: usize) {
        let w = (i / 64) - 1;
        let need = w + 1;
        let cur_len = self.spill.as_ref().map_or(0, |s| s.len());
        if cur_len < need {
            let mut next = vec![0u64; need.max(cur_len.saturating_mul(2))];
            if let Some(old) = self.spill.as_deref() {
                next[..old.len()].copy_from_slice(old);
            }
            self.spill = Some(next.into_boxed_slice());
        }
        if let Some(s) = self.spill.as_deref_mut() {
            s[w] |= 1u64 << (i % 64);
        }
    }
    #[inline]
    fn is_marked(&self, i: usize) -> bool {
        if i < 64 {
            ((self.inline >> i) & 1) != 0
        } else {
            self.spill
                .as_deref()
                .and_then(|s| s.get((i / 64) - 1))
                .is_some_and(|&w| ((w >> (i % 64)) & 1) != 0)
        }
    }
}

enum StreamFrame {
    Obj(
        Id,
        u32,
        u32,
        SeenBits,
        Option<Id>,
        Option<(usize, usize, u16)>,
    ),
    Arr(Id, u32, u32, bool, Option<UniqueArrState>, Id, u32),
    Spool(usize, usize, Id),
    CountOnly(usize),
}

struct T1Sink<'a> {
    doc: &'a SchemaDoc,
    root: Id,
    src: &'a [u8],
    opts: &'a ValidateOptions,
    scratch: &'a mut ValidateScratch,
    cancel: Option<&'a dyn CancelToken>,
    diag: Diag,
    frames: Vec<StreamFrame>,
    stats: ValidationStats,
    nodes: usize,
    tier: ExecTier,
    root_pending: bool,
}

impl T1Sink<'_> {
    #[cold]
    fn fmt_path(&self) -> String {
        let mut out = String::new();
        let mut tmp = Vec::new();
        for f in &self.frames {
            match *f {
                StreamFrame::Obj(_, _, _, _, _, Some((lo, len, flags))) => {
                    let raw = self.src.get(lo..lo.saturating_add(len)).unwrap_or(&[]);
                    let ks = decode_raw_str(raw, flags, &mut tmp);
                    push_json_pointer_seg(&mut out, &ks);
                }
                StreamFrame::Arr(_, _, next_idx, true, _, _, _) => {
                    let _ = write!(out, "/{}", next_idx.saturating_sub(1));
                }
                _ => {}
            }
        }
        out
    }
    #[cold]
    fn patch_paths(&mut self, prev_len: usize) {
        if self.diag.details.len() > prev_len {
            let p = self.fmt_path();
            for d in &mut self.diag.details[prev_len..] {
                d.instance_path.clone_from(&p);
            }
        }
    }
    #[cold]
    fn err(&mut self, rule: &'static str, sid: SchemaNodeId, off: usize) {
        let prev = self.diag.details.len();
        self.diag.err(rule, sid, Some((off, 1)), rule);
        self.patch_paths(prev);
    }
    #[inline]
    fn finish_value(&mut self) {
        match self.frames.last_mut() {
            Some(StreamFrame::Obj(_, _, _, _, _, cur_key)) => *cur_key = None,
            Some(StreamFrame::Arr(_, _, _, in_elem, _, _, _)) => *in_elem = false,
            _ => {}
        }
    }
    #[inline]
    fn step(&mut self) -> bool {
        if self.diag.check_cancel(self.cancel) {
            return false;
        }
        self.stats.steps += 1;
        if self.stats.steps > self.opts.max_steps {
            return self.step_overflow();
        }
        !self.diag.at_limit()
    }
    #[inline]
    fn count_node(&mut self, off: usize) -> bool {
        if let Some(max_n) = self.opts.max_nodes {
            self.nodes = self.nodes.saturating_add(1);
            if self.nodes > max_n {
                return self.node_limit_overflow(off);
            }
        }
        true
    }
    #[cold]
    #[inline(never)]
    fn node_limit_overflow(&mut self, off: usize) -> bool {
        if self.diag.check_cancel(self.cancel) {
            return false;
        }
        let prev = self.diag.details.len();
        self.diag.trunc_err(
            "max-nodes",
            SchemaNodeId::NONE,
            Some((off, 1)),
            "node count exceeds max_nodes limit",
        );
        self.patch_paths(prev);
        false
    }
    #[cold]
    fn step_overflow(&mut self) -> bool {
        let prev = self.diag.details.len();
        self.diag
            .trunc_err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
        self.patch_paths(prev);
        false
    }
    #[inline]
    fn take_expected(&mut self) -> Option<SchemaNodeId> {
        if self.root_pending {
            self.root_pending = false;
            return Some(self.root);
        }
        match self.frames.last_mut() {
            Some(StreamFrame::Obj(_, _, _, _, pending, _)) => pending.take(),
            Some(StreamFrame::Arr(_, arr_idx, index, in_elem, _, _, _)) => {
                let idx = *index;
                *index = index.saturating_add(1);
                *in_elem = true;
                let arr = &self.doc.arr_specs[*arr_idx as usize];
                if arr.prefix_items_len == 0 {
                    arr.items
                } else {
                    self.doc
                        .prefix_items(arr)
                        .get(idx as usize)
                        .copied()
                        .or(arr.items)
                }
            }
            _ => None,
        }
    }
    #[cold]
    fn spool(&mut self, s0: usize, s1: usize, sid: SchemaNodeId) {
        if self.diag.check_cancel(self.cancel) {
            return;
        }
        self.stats.spooled_subtrees += 1;
        self.tier = self.tier.max(ExecTier::Tier2TapeVec);
        let Some(sub) = self.src.get(s0..s1) else {
            self.diag.truncated = true;
            let prev = self.diag.details.len();
            self.diag
                .err("spool", sid, Some((s0, 1)), "subtree slice out of bounds");
            self.patch_paths(prev);
            return;
        };
        let Some(tape) =
            self.parse_spooled_tape(sub, s0, sid, None, "JSON syntax error in spooled subtree")
        else {
            return;
        };
        let mut so = self.diag.sub_opts(self.opts, Some(self.stats.steps));
        so.max_depth = self.opts.max_depth.saturating_sub(self.frames.len());
        let pfx = self.fmt_path();
        let rep = validate_tape_node(
            self.doc,
            sid,
            &tape,
            0,
            &so,
            self.scratch,
            s0,
            &pfx,
            self.cancel,
        );
        self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps);
        self.tier = self.tier.max(rep.max_tier_used);
        self.diag.merge(rep, None);
    }
    #[inline]
    fn record_unique_scalar(&mut self, st: usize, n: u32, k: TapeKind, f: u16) {
        let Some(StreamFrame::Arr(arr_sid, _, _, _, Some(uq), _, _)) = self.frames.last_mut()
        else {
            return;
        };
        if uq.dup_found || uq.has_container {
            return;
        }
        let (arr_sid, base) = (*arr_sid, uq.base);
        let raw = self
            .src
            .get(st..st.saturating_add(n as usize))
            .unwrap_or(&[]);
        let hash = scalar_json_hash(k, raw, f, &mut self.scratch.unescape_buf);
        let cur = UniqueElem {
            hash,
            kind: k,
            lo: st,
            len: n,
            flags: f,
        };
        let prev_len = self.scratch.unique_elems.len() - base;
        if prev_len <= 16 {
            let mut is_dup = false;
            for i in base..base + prev_len {
                let prev = self.scratch.unique_elems[i];
                if prev.hash == hash
                    && scalar_json_eq(
                        self.src,
                        prev,
                        cur,
                        &mut self.scratch.unescape_buf,
                        &mut self.scratch.unescape_buf2,
                    )
                {
                    is_dup = true;
                    break;
                }
            }
            if is_dup {
                if let Some(StreamFrame::Arr(_, _, _, _, Some(uq), _, _)) = self.frames.last_mut() {
                    uq.dup_found = true;
                }
                self.err("uniqueItems", arr_sid, st);
                return;
            }
        }
        self.scratch.unique_elems.push(cur);
    }
    #[cold]
    fn parse_spooled_tape<'b>(
        &mut self,
        sub: &'b [u8],
        base_off: usize,
        sid: Id,
        depth_err_off: Option<usize>,
        syntax_prefix: &str,
    ) -> Option<TreeTape<'b>> {
        let po = ParseOptions {
            max_depth: self.opts.max_depth.saturating_sub(self.frames.len()).max(1),
            ..ParseOptions::default()
        };
        match json::build_with_options_capped(sub, po, self.opts.max_nodes) {
            Ok(t) => Some(t),
            Err(e)
                if self.opts.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded =>
            {
                self.node_limit_overflow(
                    base_off.saturating_add(usize::try_from(e.offset).unwrap_or(0)),
                );
                None
            }
            Err(e) if e.kind == ParseErrorKind::DepthExceeded => {
                if let Some(off) = depth_err_off {
                    self.diag.truncated = true;
                    self.err("max-depth", sid, off);
                } else {
                    let off = base_off.saturating_add(usize::try_from(e.offset).unwrap_or(0));
                    let prev = self.diag.details.len();
                    self.diag
                        .trunc_err("max-depth", sid, Some((off, 1)), "max depth exceeded");
                    self.patch_paths(prev);
                }
                None
            }
            Err(e) => {
                let off = base_off.saturating_add(usize::try_from(e.offset).unwrap_or(0));
                let prev = self.diag.details.len();
                self.diag.trunc_err(
                    "syntax",
                    sid,
                    Some((off, 1)),
                    &format!("{syntax_prefix}: {e}"),
                );
                self.patch_paths(prev);
                None
            }
        }
    }

    #[cold]
    fn finish_unique_large_or_container(
        &mut self,
        arr_sid: Id,
        uq: UniqueArrState,
        close_off: usize,
    ) {
        if self.diag.check_cancel(self.cancel) {
            self.scratch.unique_elems.truncate(uq.base);
            return;
        }
        if uq.dup_found {
            self.scratch.unique_elems.truncate(uq.base);
            return;
        }
        if uq.has_container {
            self.scratch.unique_elems.truncate(uq.base);
            let Some(sub) = self.src.get(uq.arr_start..close_off.saturating_add(1)) else {
                return;
            };
            let rem = self.opts.max_depth.saturating_sub(self.frames.len()).max(1);
            let Some(tape) = self.parse_spooled_tape(
                sub,
                uq.arr_start,
                arr_sid,
                Some(close_off),
                "JSON syntax error",
            ) else {
                return;
            };
            let items = tape_children(&tape, 0);
            match tape_find_dup(
                &tape,
                &items,
                &mut self.scratch.unescape_buf,
                &mut self.scratch.unescape_buf2,
                rem,
            ) {
                Some(Some(_)) => self.err("uniqueItems", arr_sid, close_off),
                Some(None) => {}
                None => {
                    self.diag.truncated = true;
                    self.err("max-depth", arr_sid, close_off);
                }
            }
            return;
        }
        let count = self.scratch.unique_elems.len() - uq.base;
        if count > 16 {
            self.scratch.unique_elems[uq.base..].sort_unstable_by_key(|e| e.hash);
            let end = self.scratch.unique_elems.len();
            'outer: for i in uq.base..end {
                let ei = self.scratch.unique_elems[i];
                for j in (i + 1)..end {
                    let ej = self.scratch.unique_elems[j];
                    if ej.hash != ei.hash {
                        break;
                    }
                    if scalar_json_eq(
                        self.src,
                        ei,
                        ej,
                        &mut self.scratch.unescape_buf,
                        &mut self.scratch.unescape_buf2,
                    ) {
                        self.err("uniqueItems", arr_sid, ej.lo);
                        break 'outer;
                    }
                }
            }
        }
        self.scratch.unique_elems.truncate(uq.base);
    }
    #[inline]
    fn check_contains_scalar(&mut self, dcid: Id, st: usize, n: u32, k: TapeKind, f: u16) {
        let (ps, pf) = (self.diag.silent, self.diag.silent_failed);
        self.diag.silent = true;
        self.diag.silent_failed = false;
        let raw = self
            .src
            .get(st..st.saturating_add(n as usize))
            .unwrap_or(&[]);
        if let Some(&cn) = self.doc.node(dcid) {
            ScalarCtx {
                doc: self.doc,
                opts: self.opts,
                sc: self.scratch,
                diag: &mut self.diag,
            }
            .check_json_scalar_node(dcid, cn, raw, st, k, f);
        } else {
            self.diag.silent_failed = true;
        }
        let matched = !self.diag.silent_failed;
        self.diag.silent = ps;
        self.diag.silent_failed = pf;
        if self.diag.cancelled {
            return;
        }
        if matched
            && let Some(StreamFrame::Arr(_, arr_idx, _, _, _, c_active, c_count)) =
                self.frames.last_mut()
        {
            *c_count = c_count.saturating_add(1);
            let arr = &self.doc.arr_specs[*arr_idx as usize];
            if arr
                .max_contains
                .map_or(*c_count >= arr.min_contains, |m| *c_count > m)
            {
                *c_active = Id::NONE;
            }
        }
    }
    #[inline]
    fn on_key(&mut self, lo: u64, len: u32, flags: u16) -> SinkAction {
        let Some(StreamFrame::Obj(sid, obj_idx, count, seen, pending, cur_key)) =
            self.frames.last_mut()
        else {
            return SinkAction::Continue;
        };
        let (sid, obj_idx, st) = (*sid, *obj_idx, lo as usize);
        *count = count.saturating_add(1);
        *cur_key = None;
        let (cur_cnt, raw) = (
            *count,
            self.src
                .get(st..st.saturating_add(len as usize))
                .unwrap_or(&[]),
        );
        let obj = &self.doc.obj_specs[obj_idx as usize];
        let (skip, pn_check) = if let Some(cobj) = self.doc.compiled_objs.get(obj_idx as usize) {
            let key_bytes: &[u8] = if (flags & tape_flags::NEEDS_DECODE) != 0
                && unescape_json_string(raw, &mut self.scratch.unescape_buf).is_ok()
            {
                &self.scratch.unescape_buf
            } else {
                raw
            };
            let hit = cobj.lookup_bytes(&self.doc.symbols, key_bytes);
            let pn_check = cobj
                .prop_names
                .filter(|_| !(hit.is_some() && cobj.prop_names_all_known_ok));
            let prop_target = hit.and_then(|(ps, ri)| {
                if ri != u32::MAX {
                    seen.mark(ri as usize);
                }
                (!ps.is_none()).then_some(ps)
            });
            let sk = if let Some(ps) = prop_target {
                let is_t = self
                    .doc
                    .node(ps)
                    .is_some_and(|n| (n.flags & node_flags::IS_TRUE) != 0);
                *pending = (!is_t).then_some(ps);
                is_t
            } else if cobj.add_props_is_true {
                *pending = None;
                true
            } else {
                *pending = cobj.add_props;
                false
            };
            (sk, pn_check)
        } else {
            let matched = {
                let ks = decode_raw_str(raw, flags, &mut self.scratch.unescape_buf);
                self.doc.symbols.lookup(&ks).and_then(|sym| {
                    if let Ok(ri) = obj.required.binary_search(&sym) {
                        seen.mark(ri);
                    }
                    obj.find_prop(sym).map(|p| p.schema)
                })
            };
            *pending = matched.or(obj.additional_props);
            let sk = pending.is_none_or(|p| {
                matches!(
                    self.doc.constraint(self.doc.deref_static(p)),
                    Constraint::True
                )
            });
            if sk {
                *pending = None;
            }
            (sk, None)
        };
        if obj
            .max_props
            .is_some_and(|mp| cur_cnt == mp.saturating_add(1))
        {
            self.err("maxProperties", sid, st);
            if self.diag.at_limit() {
                return SinkAction::Abort;
            }
        }
        if let Some(pn) = pn_check {
            if !self.step() {
                return SinkAction::Abort;
            }
            if let Some(StreamFrame::Obj(_, _, _, _, _, ck)) = self.frames.last_mut() {
                *ck = Some((st, len as usize, flags));
            }
            if let Some(&pn_node) = self.doc.node(pn) {
                let prev = self.diag.details.len();
                ScalarCtx {
                    doc: self.doc,
                    opts: self.opts,
                    sc: self.scratch,
                    diag: &mut self.diag,
                }
                .check_json_scalar_node(
                    pn,
                    pn_node,
                    raw,
                    st,
                    TapeKind::String,
                    flags,
                );
                if self.diag.details.len() > prev {
                    self.patch_paths(prev);
                }
            }
            if self.diag.at_limit() {
                return SinkAction::Abort;
            }
            if skip && let Some(StreamFrame::Obj(_, _, _, _, _, ck)) = self.frames.last_mut() {
                *ck = None;
            }
        } else if !skip && let Some(StreamFrame::Obj(_, _, _, _, _, ck)) = self.frames.last_mut() {
            *ck = Some((st, len as usize, flags));
        }
        if skip {
            self.stats.skipped_subtrees += 1;
            if self.opts.max_nodes.is_some() {
                SinkAction::Continue
            } else {
                SinkAction::SkipSubtree
            }
        } else {
            SinkAction::Continue
        }
    }
    #[inline]
    fn cont(&self) -> SinkAction {
        if self.diag.at_limit() {
            SinkAction::Abort
        } else {
            SinkAction::Continue
        }
    }
}

impl DemandSink for T1Sink<'_> {
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, _: ()) {}
    #[inline]
    fn on_scalar(
        &mut self,
        _: (),
        lo: u64,
        n: u32,
        k: TapeKind,
        r: TapeRole,
        f: u16,
    ) -> ((), SinkAction) {
        if !self.count_node(lo as usize) {
            return ((), SinkAction::Abort);
        }
        let is_skipped_obj_val = r != TapeRole::Key
            && self.opts.max_nodes.is_some()
            && matches!(
                self.frames.last(),
                Some(StreamFrame::Obj(_, _, _, _, None, None))
            );
        if matches!(
            self.frames.last(),
            Some(StreamFrame::CountOnly(_) | StreamFrame::Spool(..))
        ) || is_skipped_obj_val
        {
            if self.diag.check_cancel(self.cancel) {
                return ((), SinkAction::Abort);
            }
            return ((), SinkAction::Continue);
        }
        if !self.step() {
            return ((), SinkAction::Abort);
        }
        if r == TapeRole::Key {
            return ((), self.on_key(lo, n, f));
        }
        let st = lo as usize;
        if let Some(StreamFrame::Arr(_, _, _, _, uq, c_active, _)) = self.frames.last() {
            let (has_uq, dcid) = (uq.is_some(), *c_active);
            if has_uq {
                self.record_unique_scalar(st, n, k, f);
                if self.diag.at_limit() {
                    self.finish_value();
                    return ((), SinkAction::Abort);
                }
            }
            if !dcid.is_none() {
                if !self.step() {
                    return ((), SinkAction::Abort);
                }
                self.check_contains_scalar(dcid, st, n, k, f);
            }
        }
        let schema = self.take_expected();
        if let Some(sid) = schema
            && self.step()
        {
            let en = st.saturating_add(n as usize);
            let raw = self.src.get(st..en).unwrap_or(&[]);
            if let Some(&node) = self.doc.node(sid) {
                let (dsid, dnode) = if node.kind == NodeKind::StaticRef {
                    let d = self.doc.deref_static(sid);
                    match self.doc.node(d) {
                        Some(&dn) => (d, dn),
                        None => (sid, node),
                    }
                } else {
                    (sid, node)
                };
                let can_stream = if self.doc.compiled {
                    (dnode.flags & node_flags::CAN_STREAM) != 0
                } else {
                    can_stream_node(self.doc, dsid)
                };
                if can_stream {
                    let prev = self.diag.details.len();
                    ScalarCtx {
                        doc: self.doc,
                        opts: self.opts,
                        sc: self.scratch,
                        diag: &mut self.diag,
                    }
                    .check_json_scalar_node(dsid, dnode, raw, st, k, f);
                    if self.diag.details.len() > prev {
                        self.patch_paths(prev);
                    }
                } else {
                    let handled = self.try_eval_scalar_combinator(sid, raw, st, k, f);
                    if !handled {
                        let adj = usize::from(k == TapeKind::String);
                        self.spool(st.saturating_sub(adj), en.saturating_add(adj), sid);
                    }
                }
            }
        }
        self.finish_value();
        ((), self.cont())
    }
    fn on_open(&mut self, _: (), lo: u64, kind: TapeKind, _role: TapeRole) -> ((), SinkAction) {
        if !self.count_node(lo as usize) {
            return ((), SinkAction::Abort);
        }
        let frames_len = self.frames.len();
        if let Some(StreamFrame::CountOnly(depth)) = self.frames.last_mut() {
            if self.diag.check_cancel(self.cancel) {
                return ((), SinkAction::Abort);
            }
            if frames_len - 1 + *depth < self.opts.max_depth {
                *depth += 1;
                return ((), SinkAction::Continue);
            }
            self.diag.truncated = true;
            self.err("max-depth", SchemaNodeId::NONE, lo as usize);
            return ((), SinkAction::Abort);
        }
        if let Some(StreamFrame::Spool(_, depth, _)) = self.frames.last_mut() {
            if self.diag.check_cancel(self.cancel) {
                return ((), SinkAction::Abort);
            }
            *depth += 1;
            return ((), SinkAction::Continue);
        }
        if self.opts.max_nodes.is_some()
            && matches!(
                self.frames.last(),
                Some(StreamFrame::Obj(_, _, _, _, None, None))
            )
        {
            if self.diag.check_cancel(self.cancel) {
                return ((), SinkAction::Abort);
            }
            if frames_len >= self.opts.max_depth {
                self.diag.truncated = true;
                self.err("max-depth", SchemaNodeId::NONE, lo as usize);
                return ((), SinkAction::Abort);
            }
            self.frames.push(StreamFrame::CountOnly(1));
            return ((), SinkAction::Continue);
        }
        if !self.step() {
            return ((), SinkAction::Abort);
        }
        if self.frames.len() >= self.opts.max_depth {
            self.diag.truncated = true;
            self.err("max-depth", SchemaNodeId::NONE, lo as usize);
            return ((), SinkAction::Abort);
        }
        if let Some(StreamFrame::Arr(_, arr_idx, _, _, uq, c_active, c_count)) =
            self.frames.last_mut()
        {
            if let Some(uq) = uq {
                uq.has_container = true;
            }
            if !c_active.is_none() {
                let dcid = *c_active;
                let matched = self.doc.node(dcid).is_some_and(|cn| {
                    cn.kind == NodeKind::True
                        || (cn.kind == NodeKind::TypeGuard && cn.types.contains(cont_bit(kind)))
                });
                if matched {
                    *c_count = c_count.saturating_add(1);
                    let arr = &self.doc.arr_specs[*arr_idx as usize];
                    if arr
                        .max_contains
                        .map_or(*c_count >= arr.min_contains, |m| *c_count > m)
                    {
                        *c_active = Id::NONE;
                    }
                }
            }
        }
        let schema = self.take_expected();
        let skip = |s: &mut Self, count: bool| {
            s.stats.skipped_subtrees += usize::from(count);
            if s.diag.at_limit() {
                s.finish_value();
                ((), SinkAction::Abort)
            } else if s.opts.max_nodes.is_some() {
                s.frames.push(StreamFrame::CountOnly(1));
                ((), SinkAction::Continue)
            } else {
                s.finish_value();
                ((), SinkAction::SkipSubtree)
            }
        };
        let Some(raw_sid) = schema.filter(|&id| !is_unconstrained_container(self.doc, id, kind))
        else {
            return skip(self, true);
        };
        if !can_stream_node(self.doc, raw_sid) {
            self.frames
                .push(StreamFrame::Spool(lo as usize, 1, raw_sid));
            return ((), SinkAction::Continue);
        }
        let sid = self.doc.deref_static(raw_sid);
        let Some(&node) = self.doc.node(sid) else {
            return skip(self, false);
        };
        if node.kind == NodeKind::False
            || !node.types.contains(cont_bit(kind))
            || matches!(node.kind, NodeKind::Const | NodeKind::Enum)
        {
            let rule = match node.kind {
                NodeKind::False => "false",
                NodeKind::Const => "const",
                NodeKind::Enum => "enum",
                _ => "type",
            };
            self.err(rule, sid, lo as usize);
            return skip(self, false);
        }
        match (kind, node.kind) {
            (TapeKind::Object, NodeKind::Object) => {
                if self
                    .doc
                    .compiled_objs
                    .get(node.payload_a as usize)
                    .is_some_and(|c| !c.dep_reqs.is_empty())
                {
                    self.tier = self.tier.max(ExecTier::Tier2TapeVec);
                }
                self.frames.push(StreamFrame::Obj(
                    sid,
                    node.payload_a,
                    0,
                    SeenBits::default(),
                    None,
                    None,
                ));
                ((), SinkAction::Continue)
            }
            (TapeKind::Array, NodeKind::Array) => {
                let arr = &self.doc.arr_specs[node.payload_a as usize];
                let uq = if arr.unique_items {
                    self.tier = self.tier.max(ExecTier::Tier2TapeVec);
                    Some(UniqueArrState {
                        base: self.scratch.unique_elems.len(),
                        arr_start: lo as usize,
                        has_container: false,
                        dup_found: false,
                    })
                } else {
                    None
                };
                let c_active = match arr.contains {
                    Some(cid) if arr.max_contains.is_some() || arr.min_contains > 0 => {
                        self.doc.deref_static(cid)
                    }
                    _ => Id::NONE,
                };
                self.frames.push(StreamFrame::Arr(
                    sid,
                    node.payload_a,
                    0,
                    false,
                    uq,
                    c_active,
                    0,
                ));
                ((), SinkAction::Continue)
            }
            _ => skip(self, true),
        }
    }
    fn on_close(&mut self, _: (), close_off: u64, _kind: TapeKind) -> ((), SinkAction) {
        if let Some(StreamFrame::CountOnly(depth)) = self.frames.last_mut() {
            *depth -= 1;
            if *depth > 0 {
                return ((), SinkAction::Continue);
            }
        }
        if let Some(StreamFrame::Spool(_, depth, _)) = self.frames.last_mut() {
            *depth -= 1;
            if *depth > 0 {
                return ((), SinkAction::Continue);
            }
        }
        let Some(frame) = self.frames.pop() else {
            return ((), SinkAction::Continue);
        };
        let off = close_off as usize;
        match frame {
            StreamFrame::CountOnly(_) => {}
            StreamFrame::Spool(start, _, schema) => {
                self.spool(start, off.saturating_add(1), schema);
            }
            StreamFrame::Obj(sid, obj_idx, count, seen, _, _) => {
                let obj = &self.doc.obj_specs[obj_idx as usize];
                if count < obj.min_props {
                    self.err("minProperties", sid, off);
                }
                let missing_fast = self
                    .doc
                    .compiled_objs
                    .get(obj_idx as usize)
                    .filter(|c| c.req_len_le64)
                    .map(|c| (seen.inline & c.req_mask_u64) != c.req_mask_u64);
                if missing_fast != Some(false) {
                    for ri in 0..obj.required.len() {
                        if !seen.is_marked(ri) {
                            self.err("required", sid, off);
                            if self.diag.at_limit() {
                                break;
                            }
                        }
                    }
                }
                if !self.diag.at_limit()
                    && let Some(cobj) = self.doc.compiled_objs.get(obj_idx as usize)
                    && !cobj.dep_reqs.is_empty()
                    && !(cobj.dep_all_le64 && (seen.inline & cobj.dep_trig_mask_u64) == 0)
                {
                    'deps: for dr in &cobj.dep_reqs {
                        if !seen.is_marked(dr.trigger_idx as usize) {
                            continue;
                        }
                        let mut missing = (dr.req_mask_u64 & !seen.inline).count_ones();
                        for &ri in &dr.extra_req {
                            if !seen.is_marked(ri as usize) {
                                missing += 1;
                            }
                        }
                        for _ in 0..missing {
                            self.err("dependentRequired", sid, off);
                            if self.diag.at_limit() {
                                break 'deps;
                            }
                        }
                    }
                }
            }
            StreamFrame::Arr(sid, arr_idx, index, _, uq, _, c_count) => {
                let arr = &self.doc.arr_specs[arr_idx as usize];
                if index < arr.min_items {
                    self.err("minItems", sid, off);
                }
                if arr.max_items.is_some_and(|m| index > m) {
                    self.err("maxItems", sid, off);
                }
                if arr.contains.is_some() {
                    if c_count < arr.min_contains {
                        self.err("contains", sid, off);
                    }
                    if !self.diag.at_limit() && arr.max_contains.is_some_and(|m| c_count > m) {
                        self.err("contains", sid, off);
                    }
                }
                if let Some(uq) = uq {
                    if !self.diag.at_limit()
                        && (uq.has_container || self.scratch.unique_elems.len() - uq.base > 16)
                    {
                        self.finish_unique_large_or_container(sid, uq, off);
                    } else {
                        self.scratch.unique_elems.truncate(uq.base);
                    }
                }
            }
        }
        self.finish_value();
        ((), self.cont())
    }
}

impl T1Sink<'_> {
    /// Evaluates a Tier 2 boolean combinator (`oneOf`/`anyOf`/`allOf`/`not`/`if-then-else`)
    /// directly on a raw JSON scalar without spooling a `TreeTape`. Returns `false` if any
    /// descendant requires Tier 3 dynamic scope or exceeds depth (caller falls back to `spool`).
    fn try_eval_scalar_combinator(
        &mut self,
        sid: Id,
        raw: &[u8],
        off: usize,
        kind: TapeKind,
        flags: u16,
    ) -> bool {
        if !self.doc.dyn_refs.is_empty() {
            return false;
        }
        let parsed = ParsedScalar::parse(raw, kind, flags, &mut self.scratch.unescape_buf);
        let prev_details = self.diag.details.len();
        let prev_findings = self.diag.result.findings.len();
        let prev_errors = self.diag.result.error_count;
        let prev_warnings = self.diag.result.warning_count;
        let prev_truncated = self.diag.truncated;
        let prev_steps = self.stats.steps;
        let res = self.eval_scalar_node(sid, &parsed, off, self.frames.len());
        if res.is_none() {
            self.diag.details.truncate(prev_details);
            self.diag.result.findings.truncate(prev_findings);
            self.diag.result.error_count = prev_errors;
            self.diag.result.warning_count = prev_warnings;
            self.diag.truncated = prev_truncated;
            self.stats.steps = prev_steps;
            return false;
        }
        if self.diag.details.len() > prev_details {
            self.patch_paths(prev_details);
        }
        true
    }

    fn eval_scalar_silent(
        &mut self,
        cid: Id,
        sc: &ParsedScalar<'_>,
        off: usize,
        depth: usize,
    ) -> Option<Result<bool, ()>> {
        let (ps, pf) = (self.diag.silent, self.diag.silent_failed);
        (self.diag.silent, self.diag.silent_failed) = (true, false);
        let r = self.eval_scalar_node(cid, sc, off, depth);
        (self.diag.silent, self.diag.silent_failed) = (ps, pf);
        if self.diag.cancelled {
            self.diag.truncated = true;
            return Some(Err(()));
        }
        if self.stats.steps > self.opts.max_steps {
            self.diag.truncated = true;
            if ps {
                self.diag.silent_failed = true;
            } else {
                self.diag
                    .err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
            }
            return Some(Err(()));
        }
        r.map(Ok)
    }

    fn eval_scalar_node(
        &mut self,
        sid: Id,
        sc: &ParsedScalar<'_>,
        off: usize,
        depth: usize,
    ) -> Option<bool> {
        if depth > self.opts.max_depth {
            return None;
        }
        if !self.step() {
            return Some(false);
        }
        let Some(&node) = self.doc.node(sid) else {
            return Some(false);
        };
        self.tier = self.tier.max(node.tier);
        let sp = Some((off, sc.raw_len));
        match node.kind {
            NodeKind::True | NodeKind::OpaqueCheck => Some(true),
            NodeKind::False => {
                self.diag.err("false", sid, sp, "rejected by `false`");
                Some(false)
            }
            NodeKind::StaticRef => self.eval_scalar_node(Id(node.payload_a), sc, off, depth + 1),
            NodeKind::AllOf => {
                let mut ok = true;
                for &cid in self.doc.node_list(node) {
                    if self.diag.at_limit() || self.stats.steps > self.opts.max_steps {
                        return Some(false);
                    }
                    ok &= self.eval_scalar_node(cid, sc, off, depth + 1)?;
                }
                Some(ok)
            }
            NodeKind::AnyOf | NodeKind::OneOf => {
                let want_one = node.kind == NodeKind::OneOf;
                let mut m = 0usize;
                for &cid in self.doc.node_list(node) {
                    match self.eval_scalar_silent(cid, sc, off, depth + 1)? {
                        Err(()) => return Some(false),
                        Ok(true) => {
                            m += 1;
                            if (!want_one && m == 1) || (want_one && m > 1) {
                                break;
                            }
                        }
                        Ok(false) => {}
                    }
                }
                let ok = if want_one { m == 1 } else { m > 0 };
                if !ok {
                    let (r, msg) = if want_one {
                        ("oneOf", "oneOf count != 1")
                    } else {
                        ("anyOf", "failed all `anyOf`")
                    };
                    self.diag.err(r, sid, sp, msg);
                }
                Some(ok)
            }
            NodeKind::Not => {
                match self.eval_scalar_silent(Id(node.payload_a), sc, off, depth + 1)? {
                    Err(()) => Some(false),
                    Ok(false) => Some(true),
                    Ok(true) => {
                        self.diag.err("not", sid, sp, "matched `not`");
                        Some(false)
                    }
                }
            }
            NodeKind::IfThenElse => {
                let cs = self.doc.cond_specs[node.payload_a as usize];
                let Ok(cond) = self.eval_scalar_silent(cs.cond, sc, off, depth + 1)? else {
                    return Some(false);
                };
                match if cond { cs.then_branch } else { cs.else_branch } {
                    Some(b) => self.eval_scalar_node(b, sc, off, depth + 1),
                    None => Some(true),
                }
            }
            NodeKind::TypeGuard
            | NodeKind::Numeric
            | NodeKind::String
            | NodeKind::Binary
            | NodeKind::Const
            | NodeKind::Enum
            | NodeKind::Object
            | NodeKind::Array => {
                let (pe, pf) = (self.diag.result.error_count, self.diag.silent_failed);
                ScalarCtx {
                    doc: self.doc,
                    opts: self.opts,
                    sc: self.scratch,
                    diag: &mut self.diag,
                }
                .check_parsed_scalar(sid, node, sc, off);
                Some(self.diag.result.error_count == pe && self.diag.silent_failed == pf)
            }
            _ => None,
        }
    }
}

fn validate_json_tier1(
    doc: &Doc,
    root: Id,
    src: &[u8],
    opts: &Opts,
    scratch: &mut Sc,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    let mut frames = core::mem::take(&mut scratch.t1_frames);
    frames.clear();
    scratch.unique_elems.clear();
    let mut sink = T1Sink {
        doc,
        root,
        src,
        opts,
        scratch,
        cancel,
        diag: Diag::new(opts, "json"),
        frames,
        stats: ValidationStats::default(),
        nodes: 0,
        tier: ExecTier::Tier1Stream,
        root_pending: true,
    };
    let po = ParseOptions {
        max_depth: opts.max_depth.max(1),
        ..ParseOptions::default()
    };
    if let Err(e) = json::parse_with_options(src, &mut sink, po)
        && e.kind != ParseErrorKind::SinkAborted
    {
        let off = usize::try_from(e.offset).unwrap_or(usize::MAX);
        if e.kind == ParseErrorKind::DepthExceeded {
            sink.diag.trunc_err(
                "max-depth",
                SchemaNodeId::NONE,
                Some((off, 1)),
                "max depth exceeded",
            );
        } else {
            sink.diag.err(
                "syntax",
                SchemaNodeId::NONE,
                Some((off, 1)),
                &format!("JSON syntax error: {e}"),
            );
        }
    }
    let mut reused_frames = sink.frames;
    reused_frames.clear();
    let rep = sink.diag.finish(sink.tier, sink.stats);
    scratch.t1_frames = reused_frames;
    scratch.unique_elems.clear();
    rep
}

// Shared Scalar Validators

#[derive(Clone, Copy)]
enum FastJsonNum {
    /// Exact integer with no `.` or `e`/`E` (`SchemaType::LEX_INT`).
    Int(i64),
    /// Exact normalized decimal with `scale > 0` (`SchemaType::NUMBER`) or `scale == 0` (`SchemaType::MATH_INT`).
    Dec {
        mant: i64,
        scale: u8,
        is_math_int: bool,
    },
    /// Fallback for scientific notation or >18-digit numbers.
    Slow(SchemaType, Option<Decimal128>),
}

impl FastJsonNum {
    #[inline]
    fn parse(raw: &[u8]) -> Self {
        let len = raw.len();
        if len == 0 || len > 19 {
            let (ty, dec) = classify_json_num(raw);
            return Self::Slow(ty, dec);
        }
        let (neg, mut i) = if raw[0] == b'-' {
            (true, 1usize)
        } else {
            (false, 0usize)
        };
        if i >= len || len - i > 18 {
            let (ty, dec) = classify_json_num(raw);
            return Self::Slow(ty, dec);
        }
        let mut mag: i64 = 0;
        while i < len {
            let b = raw[i];
            if b.is_ascii_digit() {
                mag = mag * 10 + i64::from(b - b'0');
                i += 1;
            } else if b == b'.' {
                i += 1;
                let frac_start = i;
                while i < len {
                    let fb = raw[i];
                    if fb.is_ascii_digit() {
                        mag = mag * 10 + i64::from(fb - b'0');
                        i += 1;
                    } else {
                        let (ty, dec) = classify_json_num(raw);
                        return Self::Slow(ty, dec);
                    }
                }
                let mut scale = (i - frac_start) as u8;
                if scale == 0 {
                    let (ty, dec) = classify_json_num(raw);
                    return Self::Slow(ty, dec);
                }
                if mag == 0 {
                    return Self::Dec {
                        mant: 0,
                        scale: 0,
                        is_math_int: true,
                    };
                }
                while scale > 0 && mag % 10 == 0 {
                    mag /= 10;
                    scale -= 1;
                }
                let mant = if neg { -mag } else { mag };
                return Self::Dec {
                    mant,
                    scale,
                    is_math_int: scale == 0,
                };
            } else {
                let (ty, dec) = classify_json_num(raw);
                return Self::Slow(ty, dec);
            }
        }
        Self::Int(if neg { -mag } else { mag })
    }

    #[inline]
    fn schema_type(self) -> SchemaType {
        match self {
            Self::Int(_) => SchemaType::LEX_INT,
            Self::Dec { is_math_int, .. } => {
                if is_math_int {
                    SchemaType::MATH_INT
                } else {
                    SchemaType::NUMBER
                }
            }
            Self::Slow(ty, _) => ty,
        }
    }

    #[inline]
    fn to_decimal(self) -> Option<Decimal128> {
        match self {
            Self::Int(v) => Some(Decimal128 {
                mantissa: i128::from(v),
                scale: 0,
            }),
            Self::Dec { mant, scale, .. } => Some(Decimal128 {
                mantissa: i128::from(mant),
                scale,
            }),
            Self::Slow(_, d) => d,
        }
    }
}

enum ParsedScalarKind<'a> {
    Null,
    Bool(bool),
    Num(FastJsonNum),
    Str(Cow<'a, str>),
    Bytes(&'a [u8]),
}

struct ParsedScalar<'a> {
    kind: ParsedScalarKind<'a>,
    raw_len: usize,
}

impl<'a> ParsedScalar<'a> {
    fn parse(raw: &'a [u8], kind: TapeKind, flags: u16, unesc_buf: &mut Vec<u8>) -> Self {
        let pk = match kind {
            TapeKind::Null => ParsedScalarKind::Null,
            TapeKind::True => ParsedScalarKind::Bool(true),
            TapeKind::False => ParsedScalarKind::Bool(false),
            TapeKind::Number => ParsedScalarKind::Num(FastJsonNum::parse(raw)),
            TapeKind::String => {
                if (flags & tape_flags::NEEDS_DECODE) != 0
                    && unescape_json_string(raw, unesc_buf).is_ok()
                {
                    ParsedScalarKind::Str(Cow::Owned(
                        String::from_utf8_lossy(unesc_buf).into_owned(),
                    ))
                } else {
                    match core::str::from_utf8(raw) {
                        Ok(s) => ParsedScalarKind::Str(Cow::Borrowed(s)),
                        Err(_) => ParsedScalarKind::Str(String::from_utf8_lossy(raw)),
                    }
                }
            }
            TapeKind::Bytes => ParsedScalarKind::Bytes(raw),
            _ => ParsedScalarKind::Null,
        };
        Self {
            kind: pk,
            raw_len: raw.len(),
        }
    }
}

#[inline]
fn scalar_json_hash(kind: TapeKind, raw: &[u8], flags: u16, buf: &mut Vec<u8>) -> u64 {
    match kind {
        TapeKind::Null => splitmix64(1),
        TapeKind::False => splitmix64(2),
        TapeKind::True => splitmix64(3),
        TapeKind::Number => {
            let (m, sc) = match FastJsonNum::parse(raw) {
                FastJsonNum::Int(v) => (i128::from(v), 0u8),
                FastJsonNum::Dec { mant, scale, .. } => (i128::from(mant), scale),
                FastJsonNum::Slow(_, d) => {
                    let n = d.unwrap_or(Decimal128::ZERO).normalize();
                    (n.mantissa, n.scale)
                }
            };
            hash_decimal_parts(m, sc)
        }
        TapeKind::String => {
            let bytes = if (flags & tape_flags::NEEDS_DECODE) != 0
                && unescape_json_string(raw, buf).is_ok()
            {
                buf.as_slice()
            } else {
                raw
            };
            splitmix64(5 ^ splitmix64_bytes(bytes))
        }
        _ => splitmix64(0xFF),
    }
}

fn scalar_json_eq(
    src: &[u8],
    a: UniqueElem,
    b: UniqueElem,
    b1: &mut Vec<u8>,
    b2: &mut Vec<u8>,
) -> bool {
    match (a.kind, b.kind) {
        (k1 @ (TapeKind::Null | TapeKind::True | TapeKind::False), k2) => k1 == k2,
        (TapeKind::Number, TapeKind::Number) => {
            let ra = src.get(a.lo..a.lo + a.len as usize).unwrap_or(&[]);
            let rb = src.get(b.lo..b.lo + b.len as usize).unwrap_or(&[]);
            match (FastJsonNum::parse(ra), FastJsonNum::parse(rb)) {
                (FastJsonNum::Int(x), FastJsonNum::Int(y)) => x == y,
                (FastJsonNum::Int(x), FastJsonNum::Dec { mant, scale, .. })
                | (FastJsonNum::Dec { mant, scale, .. }, FastJsonNum::Int(x)) => {
                    scale == 0 && mant == x
                }
                (
                    FastJsonNum::Dec {
                        mant: m1,
                        scale: s1,
                        ..
                    },
                    FastJsonNum::Dec {
                        mant: m2,
                        scale: s2,
                        ..
                    },
                ) => m1 == m2 && s1 == s2,
                (fa, fb) => matches!(
                    (fa.to_decimal(), fb.to_decimal()),
                    (Some(x), Some(y)) if x.cmp_exact(y) == Ordering::Equal
                ),
            }
        }
        (TapeKind::String, TapeKind::String) => {
            let ra = src.get(a.lo..a.lo + a.len as usize).unwrap_or(&[]);
            let rb = src.get(b.lo..b.lo + b.len as usize).unwrap_or(&[]);
            let sa = if (a.flags & tape_flags::NEEDS_DECODE) != 0
                && unescape_json_string(ra, b1).is_ok()
            {
                b1.as_slice()
            } else {
                ra
            };
            let sb = if (b.flags & tape_flags::NEEDS_DECODE) != 0
                && unescape_json_string(rb, b2).is_ok()
            {
                b2.as_slice()
            } else {
                rb
            };
            sa == sb
        }
        _ => false,
    }
}

fn classify_json_num(raw: &[u8]) -> (SchemaType, Option<Decimal128>) {
    let Ok(s) = core::str::from_utf8(raw) else {
        return (SchemaType::NUMBER, None);
    };
    let dec = Decimal128::from_str_exact(s);
    let ty = match dec {
        Some(d) if d.is_integer() => {
            if !raw.contains(&b'.') && !raw.windows(2).any(|w| matches!(w, b"e-" | b"E-")) {
                SchemaType::LEX_INT
            } else {
                SchemaType::MATH_INT
            }
        }
        _ => SchemaType::NUMBER,
    };
    (ty, dec)
}

#[inline]
fn cmp_dec64_vs_norm(mant: i64, scale: u8, bound: Decimal128) -> Ordering {
    if bound.scale == 0 {
        if bound.mantissa == 0 {
            return mant.cmp(&0);
        }
        if let Some(&p) = POW10_U128.get(usize::from(scale))
            && let Some(scaled) = bound.mantissa.checked_mul(p as i128)
        {
            return i128::from(mant).cmp(&scaled);
        }
    }
    Decimal128 {
        mantissa: i128::from(mant),
        scale,
    }
    .cmp_exact(bound)
}

struct ScalarCtx<'a> {
    doc: &'a SchemaDoc,
    opts: &'a ValidateOptions,
    sc: &'a mut ValidateScratch,
    diag: &'a mut Diag,
}

#[inline]
const fn bound_violated(ord: Ordering, is_min: bool, excl: bool) -> bool {
    match ord {
        Ordering::Less => is_min,
        Ordering::Greater => !is_min,
        Ordering::Equal => excl,
    }
}
#[inline]
const fn bound_rule(is_min: bool, excl: bool) -> &'static str {
    match (is_min, excl) {
        (true, true) => "exclusiveMinimum",
        (true, false) => "minimum",
        (false, true) => "exclusiveMaximum",
        (false, false) => "maximum",
    }
}

impl ScalarCtx<'_> {
    fn e(&mut self, rule: &'static str, sid: SchemaNodeId, sp: Span) {
        self.diag.err(rule, sid, sp, rule);
    }
    #[inline]
    fn check_num_fast(&mut self, num_idx: u32, fast: FastJsonNum, sid: Id, sp: Span) {
        if let Some(cn) = self.doc.compiled_nums.get(num_idx as usize) {
            match fast {
                FastJsonNum::Int(v) if cn.i64_fast_ok => {
                    if cn.fast_min_i64.is_some_and(|lo| v < lo) {
                        self.e(bound_rule(true, cn.min_exclusive), sid, sp);
                    }
                    if cn.fast_max_i64.is_some_and(|hi| v > hi) {
                        self.e(bound_rule(false, cn.max_exclusive), sid, sp);
                    }
                    return;
                }
                FastJsonNum::Dec { mant, scale, .. } if cn.simple_bounds => {
                    if let Some(lo) = cn.min {
                        let ord = cmp_dec64_vs_norm(mant, scale, lo);
                        if ord == Ordering::Less || (cn.min_exclusive && ord == Ordering::Equal) {
                            self.e(bound_rule(true, cn.min_exclusive), sid, sp);
                        }
                    }
                    if let Some(hi) = cn.max {
                        let ord = cmp_dec64_vs_norm(mant, scale, hi);
                        if ord == Ordering::Greater || (cn.max_exclusive && ord == Ordering::Equal)
                        {
                            self.e(bound_rule(false, cn.max_exclusive), sid, sp);
                        }
                    }
                    return;
                }
                _ => {}
            }
        }
        match fast.to_decimal() {
            Some(d) => self.check_num(&self.doc.num_specs[num_idx as usize], d, sid, sp),
            None => self.e("number", sid, sp),
        }
    }
    #[inline]
    fn check_null_bool(
        &mut self,
        sid: Id,
        node: SchemaNode,
        bit: SchemaType,
        lit: SchemaLiteral,
        sp: Span,
    ) {
        if !node.types.contains(bit) {
            self.e("type", sid, sp);
        } else if matches!(node.kind, NodeKind::Const | NodeKind::Enum) {
            self.check_const_enum(sid, &lit, sp);
        }
    }
    #[inline]
    fn check_num_val(&mut self, sid: Id, node: SchemaNode, fast: FastJsonNum, sp: Span) {
        if !node.types.intersects(fast.schema_type()) {
            self.e("type", sid, sp);
        } else if node.kind == NodeKind::Numeric {
            self.check_num_fast(node.payload_a, fast, sid, sp);
        } else if matches!(node.kind, NodeKind::Const | NodeKind::Enum) {
            match fast.to_decimal() {
                Some(d) => self.check_const_enum(sid, &SchemaLiteral::Number(d), sp),
                None => self.e(
                    if node.kind == NodeKind::Const {
                        "const"
                    } else {
                        "enum"
                    },
                    sid,
                    sp,
                ),
            }
        }
    }
    #[inline]
    fn check_str_kind(&mut self, sid: Id, node: SchemaNode, s: &str, sp: Span) {
        match node.kind {
            NodeKind::String => {
                self.check_str(&self.doc.str_specs[node.payload_a as usize], s, sid, sp)
            }
            NodeKind::Const | NodeKind::Enum => self.check_const_enum_str(sid, s, sp),
            _ => {}
        }
    }
    #[inline]
    fn check_bytes_val(&mut self, sid: Id, node: SchemaNode, raw: &[u8], sp: Span) {
        if !node.types.contains(SchemaType::BINARY) {
            self.e("type", sid, sp);
        } else if node.kind == NodeKind::Binary {
            self.check_bin(&self.doc.bin_specs[node.payload_a as usize], raw, sid, sp);
        }
    }
    #[inline]
    fn check_parsed_scalar(
        &mut self,
        sid: Id,
        node: SchemaNode,
        sc: &ParsedScalar<'_>,
        off: usize,
    ) {
        let sp = Some((off, sc.raw_len));
        if node.kind == NodeKind::True {
            return;
        }
        if node.kind == NodeKind::False {
            return self.e("false", sid, sp);
        }
        match &sc.kind {
            ParsedScalarKind::Null => {
                self.check_null_bool(sid, node, SchemaType::NULL, SchemaLiteral::Null, sp)
            }
            ParsedScalarKind::Bool(b) => {
                self.check_null_bool(sid, node, SchemaType::BOOL, SchemaLiteral::Bool(*b), sp)
            }
            ParsedScalarKind::Num(fast) => self.check_num_val(sid, node, *fast, sp),
            ParsedScalarKind::Str(s) if node.types.contains(SchemaType::STRING) => {
                self.check_str_kind(sid, node, s, sp)
            }
            ParsedScalarKind::Str(s)
                if node.types.contains(SchemaType::BINARY) && node.kind == NodeKind::Binary =>
            {
                self.check_bin(
                    &self.doc.bin_specs[node.payload_a as usize],
                    s.as_bytes(),
                    sid,
                    sp,
                )
            }
            ParsedScalarKind::Str(_) => self.e("type", sid, sp),
            ParsedScalarKind::Bytes(raw) => self.check_bytes_val(sid, node, raw, sp),
        }
    }
    #[inline]
    fn check_json_scalar_node(
        &mut self,
        sid: Id,
        node: SchemaNode,
        raw: &[u8],
        off: usize,
        kind: TapeKind,
        flags: u16,
    ) {
        let sp = Some((off, raw.len()));
        if node.kind == NodeKind::True {
            return;
        }
        if node.kind == NodeKind::False {
            return self.e("false", sid, sp);
        }
        match kind {
            TapeKind::Null => {
                self.check_null_bool(sid, node, SchemaType::NULL, SchemaLiteral::Null, sp)
            }
            TapeKind::True | TapeKind::False => self.check_null_bool(
                sid,
                node,
                SchemaType::BOOL,
                SchemaLiteral::Bool(kind == TapeKind::True),
                sp,
            ),
            TapeKind::Number => self.check_num_val(sid, node, FastJsonNum::parse(raw), sp),
            TapeKind::String => {
                let is_str = node.types.contains(SchemaType::STRING);
                let is_bin = !is_str
                    && node.types.contains(SchemaType::BINARY)
                    && node.kind == NodeKind::Binary;
                if !is_str && !is_bin {
                    return self.e("type", sid, sp);
                }
                if is_str {
                    if !matches!(
                        node.kind,
                        NodeKind::String | NodeKind::Const | NodeKind::Enum
                    ) {
                        return;
                    }
                    if node.kind == NodeKind::String
                        && (flags & (tape_flags::PURE_ASCII | tape_flags::NEEDS_DECODE))
                            == tape_flags::PURE_ASCII
                    {
                        let spec = &self.doc.str_specs[node.payload_a as usize];
                        if spec.regex_id.is_none()
                            && spec.format.is_none()
                            && spec.whitespace == WhiteSpaceMode::Preserve
                        {
                            let len = raw.len();
                            if len < spec.min_len_chars as usize {
                                self.e("minLength", sid, sp);
                            }
                            if spec.max_len_chars.is_some_and(|ml| len > ml as usize) {
                                self.e("maxLength", sid, sp);
                            }
                            return;
                        }
                    }
                    if (flags & tape_flags::NEEDS_DECODE) == 0 {
                        if matches!(node.kind, NodeKind::Const | NodeKind::Enum) {
                            return self.check_const_enum_bytes(sid, raw, sp);
                        }
                        if let Ok(s) = core::str::from_utf8(raw) {
                            return self.check_str(
                                &self.doc.str_specs[node.payload_a as usize],
                                s,
                                sid,
                                sp,
                            );
                        }
                    }
                }
                let owned_unesc = ((flags & tape_flags::NEEDS_DECODE) != 0
                    && unescape_json_string(raw, &mut self.sc.unescape_buf).is_ok())
                .then(|| String::from_utf8_lossy(&self.sc.unescape_buf).into_owned());
                let raw_str = match owned_unesc {
                    Some(ref o) => Cow::Borrowed(o.as_str()),
                    None => String::from_utf8_lossy(raw),
                };
                if is_str {
                    self.check_str_kind(sid, node, raw_str.as_ref(), sp);
                } else {
                    self.check_bin(
                        &self.doc.bin_specs[node.payload_a as usize],
                        raw_str.as_bytes(),
                        sid,
                        sp,
                    );
                }
            }
            TapeKind::Bytes => self.check_bytes_val(sid, node, raw, sp),
            _ => {}
        }
    }
    #[inline]
    fn check_const_enum_bytes(&mut self, sid: SchemaNodeId, raw: &[u8], sp: Span) {
        match self.doc.constraint(sid) {
            Constraint::Const(c) if !matches!(c, SchemaLiteral::String(cs) if cs.as_bytes() == raw) =>
            {
                self.e("const", sid, sp);
            }
            Constraint::Enum(ls)
                if !ls
                    .iter()
                    .any(|l| matches!(l, SchemaLiteral::String(cs) if cs.as_bytes() == raw)) =>
            {
                self.e("enum", sid, sp);
            }
            _ => {}
        }
    }
    #[inline]
    fn check_const_enum_str(&mut self, sid: SchemaNodeId, s: &str, sp: Span) {
        self.check_const_enum_bytes(sid, s.as_bytes(), sp);
    }
    fn check_const_enum(&mut self, sid: SchemaNodeId, lit: &SchemaLiteral, sp: Span) {
        match self.doc.constraint(sid) {
            Constraint::Const(c) if c != lit => self.e("const", sid, sp),
            Constraint::Enum(ls) if !ls.contains(lit) => self.e("enum", sid, sp),
            _ => {}
        }
    }
    fn check_num(&mut self, spec: &NumSpec, v: Decimal128, sid: SchemaNodeId, sp: Span) {
        if spec
            .min
            .is_some_and(|lo| bound_violated(v.cmp_exact(lo), true, spec.min_exclusive))
        {
            self.e(bound_rule(true, spec.min_exclusive), sid, sp);
        }
        if spec
            .max
            .is_some_and(|hi| bound_violated(v.cmp_exact(hi), false, spec.max_exclusive))
        {
            self.e(bound_rule(false, spec.max_exclusive), sid, sp);
        }
        if spec
            .multiple_of
            .is_some_and(|m| v.is_multiple_of(m) != Some(true))
        {
            self.e("multipleOf", sid, sp);
        }
        if spec
            .max_total_digits
            .is_some_and(|td| v.total_digits() > td)
        {
            self.e("totalDigits", sid, sp);
        }
        if spec
            .max_fraction_digits
            .is_some_and(|fd| v.fraction_digits() > fd)
        {
            self.e("fractionDigits", sid, sp);
        }
    }
    fn check_str(&mut self, spec: &StrSpec, raw: &str, sid: Id, sp: Span) {
        let norm = normalize_whitespace_cow(raw, spec.whitespace);
        let s = norm.as_ref();
        if spec.min_len_chars > 0 || spec.max_len_chars.is_some() {
            let len = if s.is_ascii() {
                s.len()
            } else {
                s.chars().count()
            };
            if len < spec.min_len_chars as usize {
                self.e("minLength", sid, sp);
            }
            if spec.max_len_chars.is_some_and(|ml| len > ml as usize) {
                self.e("maxLength", sid, sp);
            }
        }
        if let Some(rid) = spec.regex_id {
            match regex_matches_str(
                &self.doc.regex_specs[rid as usize],
                raw,
                spec.whitespace,
                self.sc,
            ) {
                Some(true) => {}
                Some(false) => self.e("pattern", sid, sp),
                None => self.e("pattern-unsupported", sid, sp),
            }
        }
        if self.opts.assert_format.unwrap_or(spec.assert_format)
            && let Some(fmt) = spec.format.and_then(StringFormat::from_u16)
            && !validate_format(fmt, s, self.doc.dialect.is_xml())
        {
            self.e("format", sid, sp);
        }
    }
    fn check_bin(&mut self, spec: &BinSpec, raw: &[u8], sid: Id, sp: Span) {
        let dlen = match spec.encoding {
            BinaryEncoding::Raw => Some(raw.len()),
            BinaryEncoding::Hex
                if raw.len().is_multiple_of(2) && raw.iter().all(u8::is_ascii_hexdigit) =>
            {
                Some(raw.len() / 2)
            }
            BinaryEncoding::Base64 => decoded_b64_len(raw),
            BinaryEncoding::Hex => None,
        };
        let Some(l) = dlen else {
            return self.e("encoding", sid, sp);
        };
        if l < spec.min_bytes as usize {
            self.e("minLength", sid, sp);
        }
        if spec.max_bytes.is_some_and(|mb| l > mb as usize) {
            self.e("maxLength", sid, sp);
        }
    }
}
fn decoded_b64_len(raw: &[u8]) -> Option<usize> {
    let (mut n, mut pad, mut sp) = (0usize, 0usize, false);
    for &b in raw {
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
            continue;
        }
        if b == b'=' {
            (sp, pad) = (true, pad + 1);
            if pad > 2 {
                return None;
            }
        } else if sp || !(b.is_ascii_alphanumeric() || b == b'+' || b == b'/') {
            return None;
        }
        n += 1;
    }
    (n.is_multiple_of(4) && (n / 4) * 3 >= pad).then(|| (n / 4) * 3 - pad)
}
pub(crate) fn normalize_whitespace_cow(s: &str, mode: WhiteSpaceMode) -> Cow<'_, str> {
    let ws = |c: char| matches!(c, '\t' | '\r' | '\n');
    match mode {
        WhiteSpaceMode::Preserve => Cow::Borrowed(s),
        WhiteSpaceMode::Replace if !s.contains(ws) => Cow::Borrowed(s),
        WhiteSpaceMode::Replace => {
            Cow::Owned(s.chars().map(|c| if ws(c) { ' ' } else { c }).collect())
        }
        WhiteSpaceMode::Collapse => {
            let t = s.trim_matches(|c| c == ' ' || ws(c));
            if t.len() == s.len() && !t.contains(ws) && !t.contains("  ") {
                return Cow::Borrowed(s);
            }
            Cow::Owned(
                t.split(|c| c == ' ' || ws(c))
                    .filter(|p| !p.is_empty())
                    .collect::<Vec<_>>()
                    .join(" "),
            )
        }
    }
}
pub(crate) fn regex_matches_str(
    p: &NormalizedPattern,
    raw: &str,
    ws: WhiteSpaceMode,
    sc: &mut Sc,
) -> Option<bool> {
    if ws == WhiteSpaceMode::Preserve
        && let (Some(dfa), Some(mut sid)) = (&p.dfa, p.anchored_start)
    {
        for &b in raw.as_bytes() {
            sid = dfa.next_state(sid, b);
            if dfa.is_dead_state(sid) {
                return Some(false);
            }
        }
        return Some(dfa.is_match_state(dfa.next_eoi_state(sid)));
    }
    let norm = normalize_whitespace_cow(raw, ws);
    let bytes = norm.as_bytes();
    if let Some(dfa) = &p.dfa {
        if !p.anchored {
            return Some(dfa.try_search_fwd(&Input::new(bytes)).ok()?.is_some());
        }
        let mut sid = match p.anchored_start {
            Some(s) => s,
            None => dfa
                .start_state(&start::Config::new().anchored(Anchored::Yes))
                .ok()?,
        };
        for &b in bytes {
            sid = dfa.next_state(sid, b);
            if dfa.is_dead_state(sid) {
                return Some(false);
            }
        }
        return Some(dfa.is_match_state(dfa.next_eoi_state(sid)));
    }
    let vm = p.pikevm.as_ref()?;
    let cache = sc.pikevm_cache.get_or_insert_with(|| vm.create_cache());
    cache.reset(vm);
    Some(vm.is_match(
        cache,
        Input::new(bytes).anchored(if p.anchored {
            Anchored::Yes
        } else {
            Anchored::No
        }),
    ))
}

// RFC Format Validators
pub(crate) fn validate_format(fmt: StringFormat, s: &str, xsd: bool) -> bool {
    use StringFormat as F;
    let p2 = |b: &[u8], lo, hi| {
        b.len() == 2 && datetime::parse_ascii_u32(b).is_some_and(|v| (lo..=hi).contains(&v))
    };
    let gy = datetime::valid_xsd_year;
    let tz_body = || datetime::strip_tz(s, false, true).map(|(b, _)| b);
    match fmt {
        F::None | F::Unknown => true,
        F::DateTime => datetime::valid_date_time(s, xsd),
        F::Date if xsd => tz_body().is_some_and(|b| datetime::valid_date(b, true)),
        F::Date => datetime::valid_date(s, false),
        F::Time => datetime::valid_time(s, xsd),
        F::Duration => datetime::valid_duration(s, xsd),
        F::Email | F::IdnEmail => format_validate::valid_email(s, fmt == F::IdnEmail),
        F::Hostname | F::IdnHostname => format_validate::valid_host(s, fmt == F::IdnHostname),
        F::Ipv4 => format_validate::valid_ipv4(s),
        F::Ipv6 => format_validate::valid_ipv6(s),
        F::Uuid => format_validate::valid_uuid(s),
        F::Uri | F::Iri => format_validate::valid_uri(s, false, fmt == F::Iri),
        F::UriReference | F::IriReference | F::AnyUri => {
            format_validate::valid_uri_ref(s, fmt != F::UriReference)
        }
        F::UriTemplate => format_validate::valid_uri_tpl(s),
        F::JsonPointer => pointer::is_valid(s),
        F::RelativeJsonPointer => {
            let d = s.bytes().take_while(u8::is_ascii_digit).count();
            d > 0
                && !(d > 1 && s.as_bytes()[0] == b'0')
                && (&s[d..] == "#" || pointer::is_valid(&s[d..]))
        }
        F::Regex => normalize_pattern(s, RegexDialect::Ecma262, None).is_ok_and(|p| {
            p.capability == super::ir::RegexCapability::NonRegular
                || regex_automata::util::syntax::parse(&p.normalized).is_ok()
        }),
        F::HexBinary => s.len().is_multiple_of(2) && s.bytes().all(|b| b.is_ascii_hexdigit()),
        F::Base64Binary => decoded_b64_len(s.as_bytes()).is_some(),
        #[cfg(feature = "fmt-xml")]
        F::QName => crate::formats::xml::cst::is_valid_qname(s),
        #[cfg(feature = "fmt-xml")]
        F::XmlName => {
            let mut ch = s.chars();
            ch.next()
                .is_some_and(|c| c == ':' || crate::formats::xml::cst::is_ncname_start_char(c))
                && ch.all(|c| c == ':' || crate::formats::xml::cst::is_ncname_char(c))
        }
        #[cfg(feature = "fmt-xml")]
        F::XmlNCName => crate::formats::xml::cst::is_valid_ncname(s),
        #[cfg(feature = "fmt-xml")]
        F::XmlNMToken => {
            !s.is_empty()
                && s.chars()
                    .all(|c| c == ':' || crate::formats::xml::cst::is_ncname_char(c))
        }
        #[cfg(not(feature = "fmt-xml"))]
        F::QName | F::XmlName | F::XmlNCName | F::XmlNMToken => false,
        F::Language => {
            let mut it = s.split('-');
            it.next().is_some_and(|p| {
                (1..=8).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_alphabetic())
            }) && it
                .all(|p| (1..=8).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_alphanumeric()))
        }
        F::GYear => tz_body().is_some_and(gy),
        F::GYearMonth => tz_body()
            .and_then(|b| b.rsplit_once('-'))
            .is_some_and(|(y, m)| gy(y) && p2(m.as_bytes(), 1, 12)),
        F::GMonthDay => tz_body()
            .and_then(|b| b.strip_prefix("--"))
            .is_some_and(|b| {
                let bs = b.as_bytes();
                bs.len() == 5
                    && bs[2] == b'-'
                    && datetime::parse_ascii_u32(&bs[0..2]).is_some_and(|m| {
                        (1..=12).contains(&m) && p2(&bs[3..5], 1, datetime::days_in_month(2000, m))
                    })
            }),
        F::GDay => tz_body()
            .and_then(|b| b.strip_prefix("---"))
            .is_some_and(|b| p2(b.as_bytes(), 1, 31)),
        F::GMonth => tz_body()
            .and_then(|b| b.strip_prefix("--"))
            .is_some_and(|b| p2(b.as_bytes(), 1, 12)),
    }
}
// Shared XSD 1.0 CountingAutomaton Stepper (used by validate & subsumption)

#[cfg(feature = "fmt-xml")]
pub(crate) fn xsd_auto_accepts(auto: &CountingAutomaton, pos: u16, cnts: &[u32], act: u16) -> bool {
    if pos == 0 {
        return auto.nullable;
    }
    auto.accept_positions.contains(&pos)
        && (0..usize::from(auto.num_counters))
            .all(|i| ((act >> i) & 1) == 0 || cnts[i] >= auto.counters[i].min)
}

#[cfg(feature = "fmt-xml")]
#[allow(clippy::too_many_arguments)]
pub(crate) fn xsd_auto_step<'a>(
    d: &Doc,
    a: &'a CountingAutomaton,
    p: u16,
    cs: &mut [u32],
    ac: &mut u16,
    ns: &str,
    l: &str,
    cap: bool,
) -> Option<(u16, &'a GlushkovMatch)> {
    let empty = d.symbols.lookup("").unwrap_or(SymbolId::NONE);
    let sym_ns = d.symbols.lookup(ns).unwrap_or(SymbolId(u32::MAX - 2));
    let tr = a.transitions.iter().find(|tr| {
        tr.from_pos == p
            && tr.counter_ops.iter().all(|&(cid, op)| {
                let (c, k) = (&a.counters[usize::from(cid)], cs[usize::from(cid)]);
                match op {
                    CounterOp::Inc => c.max.is_none_or(|m| k < m),
                    CounterOp::CheckRange => k >= c.min,
                    _ => true,
                }
            })
            && match &tr.matcher {
                GlushkovMatch::Element { qname, .. } => d.qname(*qname) == Some((ns, l)),
                GlushkovMatch::Wildcard(w) => w.ns.matches(sym_ns, empty),
            }
    })?;
    for &(cid, op) in &tr.counter_ops {
        let i = usize::from(cid);
        match op {
            CounterOp::Reset => {
                cs[i] = 1;
                *ac |= 1u16 << cid;
            }
            CounterOp::Inc => {
                let lim = a.counters[i].max.unwrap_or(a.counters[i].min + 1).min(65);
                cs[i] = if cap {
                    cs[i].saturating_add(1).min(lim)
                } else {
                    cs[i].saturating_add(1)
                };
            }
            CounterOp::CheckRange => {
                cs[i] = 0;
                *ac &= !(1u16 << cid);
            }
        }
    }
    Some((tr.to_pos, &tr.matcher))
}

// Tier 2 & Tier 3: TreeTape Evaluator + XSD 1.0

struct DynScope(Vec<u32>);
impl DynScope {
    fn new(doc: &SchemaDoc) -> Self {
        Self(if doc.resources.is_empty() {
            Vec::new()
        } else {
            vec![0]
        })
    }
    fn push(&mut self, r: u32) -> bool {
        if self.0.len() >= MAX_DYN_SCOPE_DEPTH || self.0.last().copied() == Some(r) {
            return false;
        }
        self.0.push(r);
        true
    }
    fn resolve(&self, doc: &SchemaDoc, anc: SymbolId) -> Option<(u32, SchemaNodeId)> {
        self.0.iter().find_map(|&r| {
            doc.resources
                .get(r as usize)?
                .find_dynamic_anchor(anc)
                .map(|t| (r, t))
        })
    }
}

struct TapeVal<'a, 'src> {
    doc: &'a SchemaDoc,
    tape: &'a TreeTape<'src>,
    opts: &'a ValidateOptions,
    sc: &'a mut ValidateScratch,
    cancel: Option<&'a dyn CancelToken>,
    diag: Diag,
    dyn_sc: DynScope,
    stats: ValidationStats,
    tier: ExecTier,
}
#[allow(clippy::too_many_arguments)]
fn validate_tape_node(
    doc: &Doc,
    sid: Id,
    tape: &TreeTape<'_>,
    i: usize,
    opts: &Opts,
    sc: &mut Sc,
    base: usize,
    pfx: &str,
    cancel: Option<&dyn CancelToken>,
) -> Rep {
    let mut diag = Diag::new(opts, if doc.dialect.is_xml() { "xml" } else { "json" });
    (diag.base_offset, diag.prefix) = (base, String::from(pfx));
    let mut tv = TapeVal {
        doc,
        tape,
        opts,
        sc,
        cancel,
        diag,
        dyn_sc: DynScope::new(doc),
        stats: ValidationStats::default(),
        tier: doc.node_tier(sid).max(ExecTier::Tier2TapeVec),
    };
    let _ = tv.eval(sid, i, 0, &mut Ann::default(), false);
    tv.diag.finish(tv.tier, tv.stats)
}

impl TapeVal<'_, '_> {
    fn enter(&mut self, sid: Id, sp: Span, d: usize) -> bool {
        if self.diag.check_cancel(self.cancel) || self.diag.truncated {
            return false;
        }
        if d > self.opts.max_depth {
            self.diag
                .trunc_err("max-depth", sid, sp, "max depth exceeded");
            return false;
        }
        self.charge_step()
    }
    #[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
    fn step(&mut self) -> bool {
        if self.diag.check_cancel(self.cancel) || self.diag.truncated {
            return false;
        }
        self.charge_step()
    }
    fn charge_step(&mut self) -> bool {
        self.stats.steps += 1;
        if self.stats.steps > self.opts.max_steps {
            self.diag.truncated = true;
            if !self.diag.silent {
                self.diag
                    .err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
            }
            return false;
        }
        true
    }
    fn span(&self, i: usize) -> Span {
        let nodes = self.tape.nodes();
        let n = *nodes.get(i)?;
        let has_src_offset = |node: crate::model::Node| match node.kind() {
            Some(crate::model::NodeKind::Object | crate::model::NodeKind::Array) => true,
            Some(crate::model::NodeKind::Element) | None => false,
            Some(k) if k.is_inline_typed() => false,
            Some(_) => (node.flags() & tape_flags::IN_ARENA) == 0,
        };
        if has_src_offset(n) {
            return Some((
                usize::try_from(n.lo() & ((1u64 << 40) - 1)).ok()?,
                if n.is_container() { 1 } else { n.n() as usize },
            ));
        }
        // Inline-typed scalars (YAML/TOML ints/floats/dates) and arena-decoded strings do not
        // store a source byte offset in `n.lo()`; fall back to the immediately preceding object
        // key when it has a valid source span so line/column diagnostics point to the right entry.
        if i > 0 {
            let prev = nodes[i - 1];
            if prev.role() == Some(crate::model::NodeRole::Key) && has_src_offset(prev) {
                return Some((
                    usize::try_from(prev.lo() & ((1u64 << 40) - 1)).ok()?,
                    prev.n() as usize,
                ));
            }
        }
        None
    }
    fn fail(&mut self, rule: &'static str, sid: Id, idx: usize, msg: &str) -> bool {
        let sp = self.span(idx);
        let lc = sp.and_then(|(off, _)| {
            let src = self.tape.src();
            (!src.is_empty() && off <= src.len())
                .then(|| crate::model::offset_to_line_col(src, off))
        });
        self.diag.err_at(rule, sid, sp, lc, msg);
        false
    }
    fn check(&mut self, f: impl FnOnce(&mut ScalarCtx<'_>)) -> bool {
        let (pe, pf) = (self.diag.result.error_count, self.diag.silent_failed);
        f(&mut ScalarCtx {
            doc: self.doc,
            opts: self.opts,
            sc: self.sc,
            diag: &mut self.diag,
        });
        self.diag.result.error_count == pe && self.diag.silent_failed == pf
    }
    fn eval_silent_with(
        &mut self,
        sid: Id,
        sp: Span,
        f: impl FnOnce(&mut Self) -> bool,
    ) -> Result<bool, ()> {
        if self.diag.cancelled || self.diag.truncated {
            if self.diag.silent {
                self.diag.silent_failed = true;
            }
            return Err(());
        }
        let (ps, pf) = (self.diag.silent, self.diag.silent_failed);
        (self.diag.silent, self.diag.silent_failed) = (true, false);
        let ok = f(self);
        (self.diag.silent, self.diag.silent_failed) = (ps, pf);
        if self.diag.cancelled {
            self.diag.truncated = true;
            return Err(());
        }
        if self.stats.steps > self.opts.max_steps {
            self.diag.truncated = true;
            if ps {
                self.diag.silent_failed = true;
            } else {
                self.diag
                    .err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
            }
            return Err(());
        }
        if self.diag.truncated {
            if ps {
                self.diag.silent_failed = true;
            } else {
                self.diag.err("max-depth", sid, sp, "max depth exceeded");
            }
            return Err(());
        }
        Ok(ok)
    }
    fn eval_silent(&mut self, sid: Id, idx: usize, d: usize, a: &mut Ann) -> Result<bool, ()> {
        let sp = self.span(idx);
        self.eval_silent_with(sid, sp, |s| s.eval(sid, idx, d, a, false))
    }
    fn eval0(&mut self, sid: Id, idx: usize, d: usize) -> bool {
        self.eval(sid, idx, d, &mut Ann::default(), false)
    }
    fn eval_ref(&mut self, res: Option<u32>, tgt: Id, idx: usize, d: usize, a: &mut Ann) -> bool {
        let p = res.is_some_and(|r| self.dyn_sc.push(r));
        let mut sub = Ann::default();
        let ok = self.eval(tgt, idx, d + 1, &mut sub, false);
        if p {
            self.dyn_sc.0.pop();
        }
        if ok {
            a.merge(&sub);
        }
        ok
    }
    fn eval(&mut self, sid: Id, idx: usize, d: usize, a: &mut Ann, defer: bool) -> bool {
        if !self.enter(sid, self.span(idx), d) {
            return false;
        }
        let Some(&node) = self.doc.node(sid) else {
            return false;
        };
        self.tier = self.tier.max(node.tier);
        let pushed = (node.flags & node_flags::IS_RESOURCE_ROOT) != 0
            && self
                .doc
                .resources
                .iter()
                .position(|r| r.root_node == sid)
                .is_some_and(|r| self.dyn_sc.push(r as u32));
        let ok = self.eval_inner(sid, node, idx, d, a, defer);
        if pushed {
            self.dyn_sc.0.pop();
        }
        ok
    }
    fn eval_inner(
        &mut self,
        sid: Id,
        n: SchemaNode,
        i: usize,
        d: usize,
        a: &mut Ann,
        def: bool,
    ) -> bool {
        let Some(&tn) = self.tape.nodes().get(i) else {
            return false;
        };
        if tn.kind() == Some(TapeKind::Document) {
            return match tape_children(self.tape, i)
                .into_iter()
                .find(|&c| self.tape.nodes()[c].kind() == Some(TapeKind::Element))
            {
                Some(c) => self.eval_inner(sid, n, c, d, a, def),
                None => self.fail("xml-empty", sid, i, "no root XML element"),
            };
        }
        match n.kind {
            NodeKind::True => true,
            NodeKind::OpaqueCheck => {
                if let Some(expr) = self.doc.sym(super::ir::SymbolId(n.payload_a))
                    && tn.kind() == Some(TapeKind::Object)
                {
                    match eval_sql_check_tape(expr, self.tape, i) {
                        Some(true) => {}
                        Some(false) => {
                            return self.fail("check", sid, i, "SQL CHECK constraint violated");
                        }
                        None => {
                            return self.fail(
                                "check-unsupported",
                                sid,
                                i,
                                "unsupported SQL CHECK constraint cannot be evaluated",
                            );
                        }
                    }
                }
                true
            }
            NodeKind::False => self.fail("false", sid, i, "rejected by `false`"),
            NodeKind::StaticRef => self.eval_ref(
                (n.payload_b != u32::MAX).then_some(n.payload_b),
                Id(n.payload_a),
                i,
                d,
                a,
            ),
            NodeKind::DynamicRef => {
                self.tier = ExecTier::Tier3Dynamic;
                let dr = self.doc.dyn_refs[n.payload_a as usize];
                let (r, tgt) = if dr.bookended {
                    self.dyn_sc
                        .resolve(self.doc, dr.anchor)
                        .unwrap_or((dr.init_res, dr.fallback))
                } else {
                    (dr.init_res, dr.fallback)
                };
                self.eval_ref(Some(r), tgt, i, d, a)
            }
            NodeKind::AllOf => self.eval_all_of(n, i, d, a),
            NodeKind::AnyOf => self.eval_any_of(sid, n, i, d, a),
            NodeKind::OneOf => self.eval_one_of(sid, n, i, d, a),
            NodeKind::Not => {
                let Ok(matched) = self.eval_silent(Id(n.payload_a), i, d + 1, &mut Ann::default())
                else {
                    return false;
                };
                !matched || self.fail("not", sid, i, "matched `not`")
            }
            NodeKind::IfThenElse => {
                let cs = self.doc.cond_specs[n.payload_a as usize];
                let mut ca = Ann::default();
                let Ok(cond_ok) = self.eval_silent(cs.cond, i, d + 1, &mut ca) else {
                    return false;
                };
                let br = if cond_ok {
                    a.merge(&ca);
                    cs.then_branch
                } else {
                    cs.else_branch
                };
                br.is_none_or(|b| self.eval_ref(None, b, i, d, a))
            }
            #[cfg(feature = "fmt-xml")]
            NodeKind::XsdElement => self.eval_xsd_elem(sid, n.payload_a, i, d),
            #[cfg(feature = "fmt-xml")]
            NodeKind::XsdComplex => self.eval_xsd_cx(sid, n.payload_a, i, d),
            #[cfg(feature = "fmt-xml")]
            NodeKind::XsdSimple => {
                let t = self.xtext(i);
                self.eval_xsd_simple(sid, &t, self.span(i), d)
            }
            _ => self.eval_leaf(sid, n, tn, i, d, a, def),
        }
    }
    fn eval_all_of(&mut self, node: SchemaNode, idx: usize, d: usize, a: &mut Ann) -> bool {
        let ch = self.doc.node_list(node);
        let same = (node.flags & node_flags::SYNTH_ALL_OF) != 0;
        let (mut def_obj, mut def_arr, mut comb, mut ok) = (None, None, Ann::default(), true);
        for &cid in ch {
            if self.diag.at_limit() {
                ok = false;
                break;
            }
            let defer = same
                && self.doc.node(cid).is_some_and(|cn| match cn.kind {
                    NodeKind::Object
                        if self.doc.obj_specs[cn.payload_a as usize]
                            .unevaluated_props
                            .is_some() =>
                    {
                        def_obj = Some(cn.payload_a);
                        true
                    }
                    NodeKind::Array
                        if self.doc.arr_specs[cn.payload_a as usize]
                            .unevaluated_items
                            .is_some() =>
                    {
                        def_arr = Some(cn.payload_a);
                        true
                    }
                    _ => false,
                });
            let mut ba = Ann::default();
            if self.eval(cid, idx, d + 1, &mut ba, defer) {
                comb.merge(&ba);
            } else {
                ok = false;
            }
        }
        let kind = self.tape.nodes()[idx].kind();
        if let Some(pi) = def_obj
            && kind == Some(TapeKind::Object)
            && !self.diag.at_limit()
        {
            ok &= self.eval_uneval(true, pi, idx, d, &mut comb);
        }
        if let Some(pi) = def_arr
            && kind == Some(TapeKind::Array)
            && !self.diag.at_limit()
        {
            ok &= self.eval_uneval(false, pi, idx, d, &mut comb);
        }
        if ok {
            a.merge(&comb);
        }
        ok
    }
    fn eval_any_of(&mut self, sid: Id, n: SchemaNode, idx: usize, d: usize, a: &mut Ann) -> bool {
        let ch = self.doc.node_list(n);
        #[cfg(feature = "fmt-xml")]
        if self.tape.nodes()[idx].kind() == Some(TapeKind::Element)
            && ch.iter().all(|&c| {
                self.doc
                    .node(c)
                    .is_some_and(|x| x.kind == NodeKind::XsdElement)
            })
        {
            let (ens, eloc) =
                xml_resolve_qname(self.tape, idx, tape_str(self.tape, idx + 1), false);
            return match self.find_xsd_elem_in(ch, ens, eloc) {
                Some(cid) => {
                    self.eval_xsd_elem(cid, self.doc.nodes[cid.0 as usize].payload_a, idx, d + 1)
                }
                None => self.fail("xsd-root-element", sid, idx, "unexpected root XML element"),
            };
        }
        let (mut any, mut merged) = (false, Ann::default());
        for &cid in ch {
            let mut ba = Ann::default();
            let Ok(matched) = self.eval_silent(cid, idx, d + 1, &mut ba) else {
                return false;
            };
            if matched {
                any = true;
                merged.merge(&ba);
                if self.doc.max_tier() != ExecTier::Tier3Dynamic {
                    break;
                }
            }
        }
        if any {
            a.merge(&merged);
            true
        } else {
            self.fail("anyOf", sid, idx, "failed all `anyOf`")
        }
    }
    fn eval_one_of(&mut self, sid: Id, n: SchemaNode, idx: usize, d: usize, a: &mut Ann) -> bool {
        let (mut m, mut win) = (0usize, Ann::default());
        for &cid in self.doc.node_list(n) {
            let mut ba = Ann::default();
            let Ok(matched) = self.eval_silent(cid, idx, d + 1, &mut ba) else {
                return false;
            };
            if matched {
                m += 1;
                if m == 1 {
                    win = ba;
                } else {
                    break;
                }
            }
        }
        if m == 1 {
            a.merge(&win);
            true
        } else {
            self.fail("oneOf", sid, idx, "oneOf count != 1")
        }
    }
    #[allow(clippy::too_many_arguments)]
    fn eval_leaf(
        &mut self,
        sid: Id,
        n: SchemaNode,
        tn: Node,
        i: usize,
        d: usize,
        a: &mut Ann,
        def: bool,
    ) -> bool {
        let (sp, (vty, dec)) = (self.span(i), classify_tape(self.tape, tn));
        if !n.types.intersects(vty) {
            if tn.kind() == Some(TapeKind::String)
                && n.types.contains(SchemaType::BINARY)
                && n.kind == NodeKind::Binary
            {
                let s = self.tape.decode_string_lossy(tn, &mut self.sc.unescape_buf);
                return self.check(|cx| {
                    cx.check_bin(
                        &cx.doc.bin_specs[n.payload_a as usize],
                        s.as_bytes(),
                        sid,
                        sp,
                    )
                });
            }
            return self.fail("type", sid, i, "type mismatch");
        }
        let rem = self.opts.max_depth.saturating_sub(d).max(1);
        match n.kind {
            NodeKind::TypeGuard => true,
            NodeKind::Const => match tape_eq_lit(
                self.tape,
                i,
                &self.doc.literals[n.payload_a as usize],
                &mut self.sc.unescape_buf,
                rem,
            ) {
                Some(true) => true,
                Some(false) => self.fail("const", sid, i, "const mismatch"),
                None => {
                    self.diag.truncated = true;
                    self.fail("max-depth", sid, i, "max depth exceeded")
                }
            },
            NodeKind::Enum => {
                let mut hit_depth = false;
                let matched = match self.doc.constraint(sid) {
                    Constraint::Enum(ls) => ls.iter().any(|l| {
                        match tape_eq_lit(self.tape, i, l, &mut self.sc.unescape_buf, rem) {
                            Some(b) => b,
                            None => {
                                hit_depth = true;
                                false
                            }
                        }
                    }),
                    _ => false,
                };
                if matched {
                    true
                } else if hit_depth {
                    self.diag.truncated = true;
                    self.fail("max-depth", sid, i, "max depth exceeded")
                } else {
                    self.fail("enum", sid, i, "enum mismatch")
                }
            }
            NodeKind::Numeric if vty.intersects(SchemaType::JSON_NUM) => match dec {
                Some(v) => self
                    .check(|cx| cx.check_num(&cx.doc.num_specs[n.payload_a as usize], v, sid, sp)),
                None => self.fail("number", sid, i, "number out of range"),
            },
            NodeKind::String if vty.contains(SchemaType::STRING) => {
                let s = self.tape.decode_string_lossy(tn, &mut self.sc.unescape_buf);
                self.check(|cx| cx.check_str(&cx.doc.str_specs[n.payload_a as usize], &s, sid, sp))
            }
            NodeKind::Binary if vty.contains(SchemaType::BINARY) => {
                let raw = self.tape.raw_bytes(tn).unwrap_or(&[]);
                self.check(|cx| cx.check_bin(&cx.doc.bin_specs[n.payload_a as usize], raw, sid, sp))
            }
            NodeKind::Object if tn.kind() == Some(TapeKind::Object) => {
                self.eval_obj(sid, n.payload_a, i, d, a, def)
            }
            NodeKind::Array if tn.kind() == Some(TapeKind::Array) => {
                self.eval_arr(sid, n.payload_a, n.flags, i, d, a, def)
            }
            _ => true,
        }
    }
    fn eval_obj(&mut self, sid: Id, oi: u32, idx: usize, d: usize, a: &mut Ann, def: bool) -> bool {
        let obj = &self.doc.obj_specs[oi as usize];
        let ms = tape_obj_entries(self.tape, idx, &mut self.sc.unescape_buf);
        let (mut ok, cnt) = (true, ms.len() as u32);
        let has = |sym: SymbolId| {
            self.doc
                .sym(sym)
                .is_some_and(|nm| ms.iter().any(|(k, _, _)| k == nm))
        };
        if cnt < obj.min_props {
            ok &= self.fail("minProperties", sid, idx, "below minProperties");
        }
        if obj.max_props.is_some_and(|mp| cnt > mp) {
            ok &= self.fail("maxProperties", sid, idx, "above maxProperties");
        }
        let req_missing = obj
            .required
            .iter()
            .copied()
            .filter(|&rs| !has(rs))
            .map(|_| "required")
            .chain(
                obj.dep_required
                    .iter()
                    .filter(|dep| has(dep.trigger))
                    .flat_map(|dep| dep.required.iter().copied())
                    .filter(|&rs| !has(rs))
                    .map(|_| "dependentRequired"),
            );
        for rule in req_missing {
            ok &= self.fail(rule, sid, idx, rule);
            if self.diag.at_limit() {
                return false;
            }
        }
        let mut loc = Ann::default();
        for (mi, (key, ki, vi)) in ms.iter().enumerate() {
            if self.diag.at_limit() {
                return false;
            }
            self.diag.push_k(key);
            if let Some(pn) = obj.property_names {
                ok &= self.eval0(pn, *ki, d + 1);
                if self.diag.at_limit() {
                    self.diag.pop();
                    return false;
                }
            }
            let mut matched = false;
            if let Some(p) = self.doc.symbols.lookup(key).and_then(|s| obj.find_prop(s)) {
                (matched, ok) = (true, ok & self.eval0(p.schema, *vi, d + 1));
                loc.mark(mi);
                if self.diag.at_limit() {
                    self.diag.pop();
                    return false;
                }
            }
            for pp in &obj.pattern_props {
                if regex_matches_str(
                    &self.doc.regex_specs[pp.regex_id as usize],
                    key,
                    WhiteSpaceMode::Preserve,
                    self.sc,
                ) == Some(true)
                {
                    (matched, ok) = (true, ok & self.eval0(pp.schema, *vi, d + 1));
                    loc.mark(mi);
                    if self.diag.at_limit() {
                        self.diag.pop();
                        return false;
                    }
                }
            }
            if !matched && let Some(add) = obj.additional_props {
                loc.mark(mi);
                ok &= self.eval0(add, *vi, d + 1);
            }
            self.diag.pop();
        }
        for ds in &obj.dep_schemas {
            if self.diag.at_limit() {
                return false;
            }
            if has(ds.trigger) {
                ok &= self.eval_ref(None, ds.schema, idx, d, &mut loc);
            }
        }
        if !def && obj.unevaluated_props.is_some() && !self.diag.at_limit() {
            ok &= self.eval_uneval(true, oi, idx, d, &mut loc);
        }
        if ok {
            a.merge(&loc);
        }
        ok
    }
    fn eval_uneval(&mut self, is_obj: bool, pi: u32, idx: usize, d: usize, a: &mut Ann) -> bool {
        let uid = if is_obj {
            self.doc.obj_specs[pi as usize].unevaluated_props
        } else {
            self.doc.arr_specs[pi as usize].unevaluated_items
        };
        let Some(uid) = uid else { return true };
        if a.all {
            return true;
        }
        let items: Vec<(Option<String>, usize)> = if is_obj {
            tape_obj_entries(self.tape, idx, &mut self.sc.unescape_buf)
                .into_iter()
                .map(|(k, _, v)| (Some(k), v))
                .collect()
        } else {
            tape_children(self.tape, idx)
                .into_iter()
                .map(|v| (None, v))
                .collect()
        };
        let mut ok = true;
        for (i, (key, vi)) in items.into_iter().enumerate() {
            if !a.is_marked(i) {
                match &key {
                    Some(k) => self.diag.push_k(k),
                    None => self.diag.push_i(i),
                }
                if self.eval0(uid, vi, d + 1) {
                    a.mark(i);
                } else {
                    ok = false;
                }
                self.diag.pop();
                if self.diag.at_limit() {
                    return false;
                }
            }
        }
        ok
    }
    #[allow(clippy::too_many_arguments)]
    fn eval_arr(
        &mut self,
        sid: Id,
        ai: u32,
        fl: u32,
        idx: usize,
        d: usize,
        a: &mut Ann,
        def: bool,
    ) -> bool {
        let (arr, items) = (
            &self.doc.arr_specs[ai as usize],
            tape_children(self.tape, idx),
        );
        let (mut ok, len) = (true, items.len() as u32);
        ok &= len >= arr.min_items || self.fail("minItems", sid, idx, "below minItems");
        ok &= arr.max_items.is_none_or(|m| len <= m)
            || self.fail("maxItems", sid, idx, "above maxItems");
        let (mut loc, pfx) = (Ann::default(), self.doc.prefix_items(arr));
        for (i, &iti) in items.iter().enumerate() {
            if self.diag.at_limit() {
                return false;
            }
            if let Some(tid) = pfx.get(i).copied().or(arr.items) {
                loc.mark(i);
                self.diag.push_i(i);
                ok &= self.eval0(tid, iti, d + 1);
                self.diag.pop();
            }
        }
        loc.all = arr.items.is_some();
        if !self.diag.at_limit()
            && let Some(cid) = arr.contains
        {
            let (mut mc, ann) = (0u32, (fl & node_flags::CONTAINS_ANNOTATES) != 0);
            for (i, &iti) in items.iter().enumerate() {
                let Ok(matched) = self.eval_silent(cid, iti, d + 1, &mut Ann::default()) else {
                    return false;
                };
                if matched {
                    mc += 1;
                    if ann {
                        loc.mark(i);
                    }
                }
            }
            ok &= mc >= arr.min_contains || self.fail("contains", sid, idx, "below minContains");
            ok &= arr.max_contains.is_none_or(|m| mc <= m)
                || self.fail("maxContains", sid, idx, "above maxContains");
        }
        if !self.diag.at_limit() && arr.unique_items && items.len() > 1 {
            let rem = self.opts.max_depth.saturating_sub(d).max(1);
            match tape_find_dup(
                self.tape,
                &items,
                &mut self.sc.unescape_buf,
                &mut self.sc.unescape_buf2,
                rem,
            ) {
                Some(Some(dup_ti)) => {
                    ok &= self.fail("uniqueItems", sid, dup_ti, "duplicate array items");
                }
                Some(None) => {}
                None => {
                    self.diag.truncated = true;
                    ok &= self.fail("max-depth", sid, idx, "max depth exceeded");
                }
            }
        }
        if !def && arr.unevaluated_items.is_some() && !self.diag.at_limit() {
            ok &= self.eval_uneval(false, ai, idx, d, &mut loc);
        }
        if ok {
            a.merge(&loc);
        }
        ok
    }
}

#[cfg(feature = "fmt-xml")]
impl TapeVal<'_, '_> {
    fn xtext(&self, i: usize) -> String {
        let ns = self.tape.nodes();
        if ns.get(i).and_then(|n| n.kind()) != Some(TapeKind::Element) {
            return String::from(tape_str(self.tape, i));
        }
        let ((end, mut c), mut out) = (xml_elem_bounds(self.tape, i), String::new());
        while c < end {
            if ns[c].kind() == Some(TapeKind::Text) {
                out.push_str(tape_str(self.tape, c));
            }
            c = self.tape.next_sibling(c);
        }
        out
    }
    fn eval_xsd_elem(&mut self, sid: Id, ei: u32, idx: usize, d: usize) -> bool {
        let ns = self.tape.nodes();
        if ns.get(idx).and_then(|n| n.kind()) != Some(TapeKind::Element) {
            return self.fail("xsd-element", sid, idx, "expected XML element");
        }
        let sp = &self.doc.xsd_elems[ei as usize];
        let (ens, eloc) = xml_resolve_qname(self.tape, idx, tape_str(self.tape, idx + 1), false);
        if self.doc.qname(sp.qname) != Some((ens, eloc)) {
            return self.fail("xsd-qname", sid, idx, "unexpected element QName");
        }
        if sp.abstract_elem {
            return self.fail("xsd-abstract", sid, idx, "abstract element");
        }
        let b @ (end, first) = xml_elem_bounds(self.tape, idx);
        let mut nil = false;
        xml_for_each_attr(self.tape, idx, end, first, |ki, vi| {
            if xml_resolve_qname(self.tape, idx, tape_str(self.tape, ki), true)
                == ("http://www.w3.org/2001/XMLSchema-instance", "nil")
                && matches!(tape_str(self.tape, vi).trim(), "true" | "1")
            {
                nil = true;
            }
        });
        let mut ok = true;
        self.diag.push_k(eloc);
        if nil {
            ok &= sp.nillable || self.fail("xsd-nillable", sid, idx, "element not nillable");
            if self.diag.at_limit() {
                self.diag.pop();
                return false;
            }
            let mut c = first;
            while c < end {
                if ns[c].kind() == Some(TapeKind::Element)
                    || (ns[c].kind() == Some(TapeKind::Text) && !tape_str(self.tape, c).is_empty())
                {
                    ok &= self.fail("xsd-nil-content", sid, c, "nilled element must be empty");
                    break;
                }
                c = self.tape.next_sibling(c);
            }
            if !self.diag.at_limit()
                && let Some(tn) = self.doc.node(sp.default_type)
                && tn.kind == NodeKind::XsdComplex
            {
                ok &= self.eval_xsd_attrs(
                    sp.default_type,
                    &self.doc.xsd_complex[tn.payload_a as usize],
                    idx,
                    b,
                    d,
                );
            }
        } else {
            ok &= sp
                .fixed_val
                .and_then(|f| self.doc.sym(f))
                .is_none_or(|w| self.xtext(idx).trim() == w)
                || self.fail("xsd-fixed", sid, idx, "fixed value mismatch");
            if !self.diag.at_limit() {
                ok &= self.eval0(sp.default_type, idx, d + 1);
            }
            if !self.diag.at_limit()
                && let Some(id_cs) = self.doc.xsd_id_constraints.get(&ei)
            {
                ok &= self.eval_xsd_id_constraints(sid, id_cs, idx);
            }
        }
        self.diag.pop();
        ok
    }
    fn eval_xsd_id_constraints(
        &mut self,
        sid: Id,
        constraints: &[super::ir::XsdIdConstraint],
        scope_idx: usize,
    ) -> bool {
        use super::ir::XsdIdKind;
        use alloc::collections::BTreeSet;
        let mut ok = true;
        let mut key_sets: BTreeMap<&str, BTreeSet<Vec<String>>> = BTreeMap::new();
        for pass in 0..2 {
            for ic in constraints {
                let is_ref = ic.kind == XsdIdKind::KeyRef;
                if (pass == 0) == is_ref {
                    continue;
                }
                let selected = xsd_select_nodes(self.tape, scope_idx, &ic.selector);
                let mut seen: BTreeSet<Vec<String>> = BTreeSet::new();
                for node_idx in selected {
                    let mut tuple = Vec::with_capacity(ic.fields.len());
                    let mut missing = false;
                    for fpath in &ic.fields {
                        match xsd_eval_field(self.tape, node_idx, fpath) {
                            Some(v) => tuple.push(v),
                            None => {
                                missing = true;
                                break;
                            }
                        }
                    }
                    if missing {
                        if ic.kind == XsdIdKind::Key {
                            ok &= self.fail("xsd-key", sid, node_idx, "missing xs:key field value");
                        }
                        continue;
                    }
                    if is_ref {
                        let ref_name = ic.refer.as_deref().unwrap_or("");
                        if !key_sets.get(ref_name).is_some_and(|ks| ks.contains(&tuple)) {
                            ok &= self.fail(
                                "xsd-keyref",
                                sid,
                                node_idx,
                                "xs:keyref value does not match any referenced key",
                            );
                        }
                    } else if !seen.insert(tuple) {
                        let rule = if ic.kind == XsdIdKind::Key {
                            "xsd-key"
                        } else {
                            "xsd-unique"
                        };
                        ok &= self.fail(rule, sid, node_idx, "duplicate XSD identity key value");
                    }
                }
                if !is_ref && !ic.name.is_empty() {
                    key_sets.insert(ic.name.as_str(), seen);
                }
            }
        }
        ok
    }
    fn eval_xsd_attrs(
        &mut self,
        sid: Id,
        cx: &XsdComplexSpec,
        ei: usize,
        b: (usize, usize),
        d: usize,
    ) -> bool {
        let empty = self.doc.symbols.lookup("").unwrap_or(SymbolId::NONE);
        let (mut seen, mut ok) = (vec![false; cx.attrs.len()], true);
        let mut attrs = Vec::new();
        xml_for_each_attr(self.tape, ei, b.0, b.1, |ki, _| attrs.push(ki));
        for cur in attrs {
            if self.diag.at_limit() {
                return false;
            }
            let ar = tape_str(self.tape, cur);
            if ar == "xmlns" || ar.starts_with("xmlns:") {
                continue;
            }
            let (ans, al) = xml_resolve_qname(self.tape, ei, ar, true);
            if ans == "http://www.w3.org/2001/XMLSchema-instance" {
                continue;
            }
            let av = tape_str(self.tape, cur + 1);
            if let Some(p) = cx
                .attrs
                .iter()
                .position(|a| self.doc.qname(a.qname) == Some((ans, al)))
            {
                seen[p] = true;
                let au = cx.attrs[p];
                if au.use_kind == XsdAttrUseKind::Prohibited {
                    ok &= self.fail("xsd-attr-prohibited", sid, cur, "prohibited attr");
                    continue;
                }
                ok &= au
                    .fixed_val
                    .and_then(|f| self.doc.sym(f))
                    .is_none_or(|w| av.trim() == w)
                    || self.fail("xsd-attr-fixed", sid, cur + 1, "fixed attr mismatch");
                if self.diag.at_limit() {
                    return false;
                }
                self.diag.push_k(al);
                ok &= self.eval_xsd_simple(au.ty, av, self.span(cur + 1), d + 1);
                self.diag.pop();
                if self.diag.at_limit() {
                    return false;
                }
            } else if let Some(ref wc) = cx.attr_wildcard {
                let sym = self
                    .doc
                    .symbols
                    .lookup(ans)
                    .unwrap_or(SymbolId(u32::MAX - 2));
                ok &= wc.ns.matches(sym, empty)
                    || self.fail("xsd-attr-wildcard", sid, cur, "attr wildcard rejected");
            } else {
                ok &= self.fail("xsd-attr-unexpected", sid, cur, "undeclared attribute");
            }
        }
        for (i, au) in cx.attrs.iter().enumerate() {
            if self.diag.at_limit() {
                return false;
            }
            ok &= (au.use_kind != XsdAttrUseKind::Required || seen[i])
                || self.fail("xsd-attr-required", sid, ei, "missing required attr");
        }
        ok
    }
    fn eval_xsd_cx(&mut self, sid: Id, cxi: u32, idx: usize, d: usize) -> bool {
        let cx = &self.doc.xsd_complex[cxi as usize];
        let (ns, b @ (end, first)) = (self.tape.nodes(), xml_elem_bounds(self.tape, idx));
        let mut ok = self.eval_xsd_attrs(sid, cx, idx, b, d);
        if self.diag.at_limit() {
            return false;
        }
        let (mut txt, mut els, mut c) = (String::new(), Vec::new(), first);
        while c < end {
            match (cx.content_kind, ns[c].kind()) {
                (XsdContentModel::Empty, Some(TapeKind::Element)) => {
                    ok &= self.fail("xsd-empty-content", sid, c, "non-empty content")
                }
                (XsdContentModel::Empty, Some(TapeKind::Text)) if !ns[c].is_ws_only() => {
                    ok &= self.fail("xsd-empty-content", sid, c, "non-empty content")
                }
                (XsdContentModel::Simple, Some(TapeKind::Element)) => {
                    ok &= self.fail("xsd-simple-content", sid, c, "element in simpleContent")
                }
                (XsdContentModel::Simple, Some(TapeKind::Text)) => {
                    txt.push_str(tape_str(self.tape, c))
                }
                (
                    XsdContentModel::ElementOnly | XsdContentModel::Mixed,
                    Some(TapeKind::Element),
                ) => els.push(c),
                (XsdContentModel::ElementOnly, Some(TapeKind::Text)) if !ns[c].is_ws_only() => {
                    ok &= self.fail("xsd-element-only", sid, c, "text in element-only")
                }
                _ => {}
            }
            if self.diag.at_limit() {
                return false;
            }
            c = self.tape.next_sibling(c);
        }
        match cx.content_kind {
            XsdContentModel::Empty => ok,
            XsdContentModel::Simple => {
                ok & self.eval_xsd_simple(Id(cx.content_target), &txt, self.span(idx), d + 1)
            }
            XsdContentModel::ElementOnly | XsdContentModel::Mixed => {
                ok & self.run_auto(
                    sid,
                    &self.doc.automata[cx.content_target as usize],
                    idx,
                    &els,
                    d,
                )
            }
        }
    }
    fn run_auto(
        &mut self,
        sid: Id,
        a: &CountingAutomaton,
        pidx: usize,
        ch: &[usize],
        d: usize,
    ) -> bool {
        if a.is_all_group {
            let (mut cnts, mut ok) = (vec![0u32; a.all_items.len()], true);
            for &ci in ch {
                if self.diag.at_limit() {
                    return false;
                }
                let qn = xml_resolve_qname(self.tape, ci, tape_str(self.tape, ci + 1), false);
                let Some(p) = a
                    .all_items
                    .iter()
                    .position(|&(q, _, _, _)| self.doc.qname(q) == Some(qn))
                else {
                    ok &= self.fail("xsd-content-model", sid, ci, "unexpected element in xs:all");
                    continue;
                };
                cnts[p] += 1;
                ok &= a.all_items[p].3.is_none_or(|m| cnts[p] <= m)
                    || self.fail("xsd-max-occurs", sid, ci, "maxOccurs exceeded");
                if self.diag.at_limit() {
                    return false;
                }
                ok &= self.eval0(a.all_items[p].1, ci, d + 1);
                if self.diag.at_limit() {
                    return false;
                }
            }
            if !(ch.is_empty() && a.nullable) {
                for (i, &(_, _, mn, _)) in a.all_items.iter().enumerate() {
                    if self.diag.at_limit() {
                        return false;
                    }
                    ok &= cnts[i] >= mn
                        || self.fail("xsd-min-occurs", sid, pidx, "missing xs:all element");
                }
            }
            return ok;
        }
        let (mut pos, mut cnts, mut act, mut ok) = (0u16, [0u32; 15], 0u16, true);
        for &ci in ch {
            if self.diag.at_limit() {
                return false;
            }
            let (cns, cl) = xml_resolve_qname(self.tape, ci, tape_str(self.tape, ci + 1), false);
            let Some((np, m)) =
                xsd_auto_step(self.doc, a, pos, &mut cnts, &mut act, cns, cl, false)
            else {
                return self.fail("xsd-content-model", sid, ci, "unexpected element");
            };
            pos = np;
            match m {
                GlushkovMatch::Element { elem_node, .. } => ok &= self.eval0(*elem_node, ci, d + 1),
                GlushkovMatch::Wildcard(w) if w.process != XsdProcessContents::Skip => {
                    if let Some(eid) = self.find_global_xsd_elem(cns, cl) {
                        ok &= self.eval0(eid, ci, d + 1);
                    } else if w.process == XsdProcessContents::Strict {
                        ok &= self.fail(
                            "xsd-wildcard-strict",
                            sid,
                            ci,
                            "missing strict wildcard decl",
                        );
                    }
                }
                _ => {}
            }
            if self.diag.at_limit() {
                return false;
            }
        }
        if self.diag.at_limit() {
            return false;
        }
        ok & (xsd_auto_accepts(a, pos, &cnts, act)
            || self.fail("xsd-content-model", sid, pidx, "incomplete content model"))
    }
    fn find_xsd_elem_in(&self, list: &[Id], ns: &str, local: &str) -> Option<Id> {
        list.iter().copied().find(|&eid| {
            self.doc.node(self.doc.deref_static(eid)).is_some_and(|n| {
                n.kind == NodeKind::XsdElement
                    && self
                        .doc
                        .qname(self.doc.xsd_elems[n.payload_a as usize].qname)
                        == Some((ns, local))
            })
        })
    }
    fn find_global_xsd_elem(&self, ns: &str, local: &str) -> Option<Id> {
        let rid = self.doc.deref_static(self.doc.root);
        let rn = self.doc.node(rid)?;
        match rn.kind {
            NodeKind::XsdElement => self.find_xsd_elem_in(&[rid], ns, local),
            NodeKind::AnyOf => self.find_xsd_elem_in(self.doc.node_list(*rn), ns, local),
            _ => None,
        }
    }
    fn eval_xsd_simple(&mut self, nid: Id, raw: &str, sp: Span, d: usize) -> bool {
        if !self.enter(nid, sp, d) {
            return false;
        }
        let sid = self.doc.deref_static(nid);
        let Some(&node) = self.doc.node(sid) else {
            return true;
        };
        if node.kind == NodeKind::False {
            self.diag.err("false", sid, sp, "rejected by false");
            return false;
        }
        if node.kind != NodeKind::XsdSimple {
            return true;
        }
        let spec = &self.doc.xsd_simple[node.payload_a as usize];
        let norm = normalize_whitespace_cow(raw, spec.whitespace);
        let s = norm.as_ref();
        let (ok, fty) = {
            let base_ok = spec
                .base
                .is_none_or(|b| self.eval_xsd_simple(b, s, sp, d + 1));
            if self.diag.at_limit() {
                return false;
            }
            match spec.variety {
                XsdSimpleVariety::Atomic => {
                    let mut ok = base_ok;
                    if let Some(bn) = spec.builtin.and_then(|bi| self.doc.sym(bi))
                        && !match bn {
                            "boolean" => matches!(s, "true" | "false" | "1" | "0"),
                            "decimal" => {
                                Decimal128::from_str_exact(s).is_some() && !s.contains(['e', 'E'])
                            }
                            "float" | "double" => valid_xsd_float_lex(s),
                            _ => true,
                        }
                    {
                        ok = false;
                        self.diag
                            .err("xsd-datatype", sid, sp, "invalid XSD datatype");
                    }
                    (ok, node.types)
                }
                XsdSimpleVariety::List => {
                    let mut ok = base_ok;
                    for tok in s.split_whitespace() {
                        if self.diag.at_limit() || !self.step() {
                            return false;
                        }
                        if let Some(it) = spec.item_type {
                            ok &= self.eval_xsd_simple(it, tok, sp, d + 1);
                            if self.diag.at_limit() {
                                return false;
                            }
                        }
                    }
                    (ok, SchemaType::STRING)
                }
                XsdSimpleVariety::Union => {
                    let mut ok = spec.member_types.is_empty();
                    for &m in &spec.member_types {
                        let Ok(matched) =
                            self.eval_silent_with(m, sp, |v| v.eval_xsd_simple(m, s, sp, d + 1))
                        else {
                            return false;
                        };
                        if matched {
                            ok = true;
                            break;
                        }
                    }
                    if !ok {
                        self.diag.err("xsd-union", sid, sp, "union mismatch");
                        return false;
                    }
                    (base_ok, SchemaType::STRING)
                }
            }
        };
        if self.diag.at_limit() {
            return false;
        }
        ok & spec
            .facets
            .is_none_or(|fid| self.eval_xsd_facet(fid, fty, s, sp))
    }
    fn eval_xsd_facet(&mut self, fid: Id, ty: SchemaType, s: &str, sp: Span) -> bool {
        let Some(&node) = self.doc.node(fid) else {
            return true;
        };
        match node.kind {
            NodeKind::AllOf => {
                let mut ok = true;
                for &c in self.doc.node_list(node) {
                    if self.diag.at_limit() {
                        return false;
                    }
                    ok &= self.eval_xsd_facet(c, ty, s, sp);
                }
                ok
            }
            NodeKind::Numeric => {
                let int_lex_ok = ty != SchemaType::SEMANTIC_INT || {
                    let body = s.strip_prefix(['+', '-']).unwrap_or(s);
                    !body.is_empty() && body.bytes().all(|b| b.is_ascii_digit())
                };
                match int_lex_ok.then(|| Decimal128::from_str_exact(s)).flatten() {
                    Some(d) if ty != SchemaType::SEMANTIC_INT || d.is_integer() => {
                        self.check(|cx| {
                            cx.check_num(&cx.doc.num_specs[node.payload_a as usize], d, fid, sp)
                        })
                    }
                    _ => {
                        self.diag.err("xsd-numeric", fid, sp, "invalid numeric");
                        false
                    }
                }
            }
            NodeKind::String => self
                .check(|cx| cx.check_str(&cx.doc.str_specs[node.payload_a as usize], s, fid, sp)),
            NodeKind::Binary => self.check(|cx| {
                cx.check_bin(
                    &cx.doc.bin_specs[node.payload_a as usize],
                    s.as_bytes(),
                    fid,
                    sp,
                )
            }),
            NodeKind::Array => {
                let arr = &self.doc.arr_specs[node.payload_a as usize];
                let count = s.split_whitespace().count() as u32;
                let mut ok = true;
                if count < arr.min_items {
                    self.diag.err("minLength", fid, sp, "list below minLength");
                    ok = false;
                }
                if arr.max_items.is_some_and(|m| count > m) {
                    self.diag.err("maxLength", fid, sp, "list above maxLength");
                    ok = false;
                }
                ok
            }
            NodeKind::Enum => match self.doc.constraint(fid) {
                Constraint::Enum(ls)
                    if ls.iter().any(|l| match l {
                        SchemaLiteral::String(c) => c == s,
                        SchemaLiteral::Number(d) => {
                            Decimal128::from_str_exact(s).is_some_and(|v| v == *d)
                        }
                        _ => false,
                    }) =>
                {
                    true
                }
                _ => {
                    self.diag.err("enumeration", fid, sp, "XSD enum mismatch");
                    false
                }
            },
            _ => true,
        }
    }
}
#[cfg(feature = "fmt-xml")]
fn valid_xsd_float_lex(s: &str) -> bool {
    if matches!(s, "INF" | "-INF" | "NaN") {
        return true;
    }
    let b = s.as_bytes();
    let digs = |i: &mut usize| -> usize {
        let start = *i;
        while b.get(*i).is_some_and(u8::is_ascii_digit) {
            *i += 1;
        }
        *i - start
    };
    let mut i = usize::from(matches!(b.first(), Some(b'+' | b'-')));
    let int_d = digs(&mut i);
    let frac_d = if b.get(i) == Some(&b'.') {
        i += 1;
        digs(&mut i)
    } else {
        0
    };
    if int_d == 0 && frac_d == 0 {
        return false;
    }
    if matches!(b.get(i), Some(b'e' | b'E')) {
        i += 1 + usize::from(matches!(b.get(i + 1), Some(b'+' | b'-')));
        if digs(&mut i) == 0 {
            return false;
        }
    }
    i == b.len()
}
fn classify_tape(tape: &TreeTape<'_>, tn: Node) -> (SchemaType, Option<Decimal128>) {
    match tn.kind() {
        Some(TapeKind::Null) => (SchemaType::NULL, None),
        Some(TapeKind::True | TapeKind::False) => (SchemaType::BOOL, None),
        Some(TapeKind::Number) => classify_json_num(tape.raw_bytes(tn).unwrap_or(&[])),
        Some(TapeKind::Int) => (
            SchemaType::LEX_INT,
            Some(Decimal128::from_i64(tn.lo() as i64)),
        ),
        Some(TapeKind::Uint) => (
            SchemaType::LEX_INT,
            Some(Decimal128::from_i128(i128::from(tn.lo()))),
        ),
        Some(TapeKind::Float) => {
            let f = f64::from_bits(tn.lo());
            let d = f
                .is_finite()
                .then(|| Decimal128::from_str_exact(&format!("{f}")))
                .flatten();
            (
                if d.is_some_and(Decimal128::is_integer) {
                    SchemaType::MATH_INT
                } else {
                    SchemaType::NUMBER
                },
                d,
            )
        }
        Some(TapeKind::Decimal64) => {
            let sc = ((tn.n() >> 8) & 0xFF) as i8;
            let d = (sc >= 0)
                .then(|| Decimal128::new(i128::from(tn.lo() as i64), sc as u8))
                .flatten();
            let ty = match d.is_some_and(Decimal128::is_integer) {
                true if sc == 0 => SchemaType::LEX_INT,
                true => SchemaType::MATH_INT,
                false => SchemaType::NUMBER,
            };
            (ty, d)
        }
        Some(TapeKind::String | TapeKind::Text | TapeKind::Date32 | TapeKind::Timestamp64) => {
            (SchemaType::STRING, None)
        }
        Some(TapeKind::Bytes) => (SchemaType::BINARY, None),
        Some(TapeKind::Array) => (SchemaType::ARRAY, None),
        Some(TapeKind::Object) => (SchemaType::OBJECT, None),
        Some(TapeKind::Element) => (SchemaType::XML_ELEM, None),
        Some(TapeKind::Attr) => (SchemaType::XML_ATTR, None),
        _ => (SchemaType::EMPTY, None),
    }
}
fn tape_obj_map(tape: &TreeTape<'_>, st: usize, buf: &mut Vec<u8>) -> BTreeMap<String, usize> {
    tape_obj_entries(tape, st, buf)
        .into_iter()
        .map(|(k, _, v)| (k, v))
        .collect()
}

fn is_num_k(k: Option<TapeKind>) -> bool {
    matches!(
        k,
        Some(
            TapeKind::Number
                | TapeKind::Int
                | TapeKind::Uint
                | TapeKind::Float
                | TapeKind::Decimal64
        )
    )
}
fn tape_eq_lit(
    tape: &TreeTape<'_>,
    idx: usize,
    lit: &SchemaLiteral,
    buf: &mut Vec<u8>,
    rem_depth: usize,
) -> Option<bool> {
    if rem_depth == 0 {
        return None;
    }
    let Some(&n) = tape.nodes().get(idx) else {
        return Some(false);
    };
    Some(match (n.kind(), lit) {
        (Some(TapeKind::Null), SchemaLiteral::Null)
        | (Some(TapeKind::True), SchemaLiteral::Bool(true))
        | (Some(TapeKind::False), SchemaLiteral::Bool(false)) => true,
        (k, SchemaLiteral::Number(d)) if is_num_k(k) => classify_tape(tape, n)
            .1
            .is_some_and(|v| v.cmp_exact(*d) == Ordering::Equal),
        (Some(TapeKind::String), SchemaLiteral::String(s)) => {
            tape.decode_string_lossy(n, buf) == *s
        }
        (Some(TapeKind::Bytes), SchemaLiteral::Binary(b)) => {
            tape.raw_bytes(n) == Some(b.as_slice())
        }
        (Some(TapeKind::Array), SchemaLiteral::Array(xs)) => {
            let cs = tape_children(tape, idx);
            if cs.len() != xs.len() {
                return Some(false);
            }
            for (&c, x) in cs.iter().zip(xs) {
                if !tape_eq_lit(tape, c, x, buf, rem_depth - 1)? {
                    return Some(false);
                }
            }
            true
        }
        (Some(TapeKind::Object), SchemaLiteral::Object(es)) => {
            let m = tape_obj_map(tape, idx, buf);
            if m.len() != es.len() {
                return Some(false);
            }
            for (k, v) in es {
                let Some(&vi) = m.get(k) else {
                    return Some(false);
                };
                if !tape_eq_lit(tape, vi, v, buf, rem_depth - 1)? {
                    return Some(false);
                }
            }
            true
        }
        _ => false,
    })
}

fn tape_hash(tape: &TreeTape<'_>, idx: usize, buf: &mut Vec<u8>, rem_depth: usize) -> u64 {
    if rem_depth == 0 {
        return splitmix64(0xFE);
    }
    let Some(&n) = tape.nodes().get(idx) else {
        return 0;
    };
    match n.kind() {
        Some(TapeKind::Null) => splitmix64(1),
        Some(TapeKind::False) => splitmix64(2),
        Some(TapeKind::True) => splitmix64(3),
        k if is_num_k(k) => {
            let d = classify_tape(tape, n)
                .1
                .unwrap_or(Decimal128::ZERO)
                .normalize();
            hash_decimal_parts(d.mantissa, d.scale)
        }
        Some(TapeKind::String) => {
            splitmix64(5 ^ splitmix64_bytes(tape.decode_string_lossy(n, buf).as_bytes()))
        }
        Some(TapeKind::Array) => {
            let cs = tape_children(tape, idx);
            splitmix64(
                7 ^ (cs.len() as u64)
                    ^ cs.iter().fold(0u64, |a, &c| {
                        splitmix64(a.rotate_left(13) ^ tape_hash(tape, c, buf, rem_depth - 1))
                    }),
            )
        }
        Some(TapeKind::Object) => {
            let m = tape_obj_map(tape, idx, buf);
            splitmix64(
                8 ^ (m.len() as u64)
                    ^ m.iter().fold(0u64, |a, (k, &vi)| {
                        a.wrapping_add(splitmix64(
                            splitmix64_bytes(k.as_bytes())
                                ^ tape_hash(tape, vi, buf, rem_depth - 1).rotate_left(7),
                        ))
                    }),
            )
        }
        _ => splitmix64(0xFF),
    }
}
fn tape_eq(
    tape: &TreeTape<'_>,
    a: usize,
    b: usize,
    b1: &mut Vec<u8>,
    b2: &mut Vec<u8>,
    rem_depth: usize,
) -> Option<bool> {
    if rem_depth == 0 {
        return None;
    }
    let (Some(&na), Some(&nb)) = (tape.nodes().get(a), tape.nodes().get(b)) else {
        return Some(false);
    };
    Some(match (na.kind(), nb.kind()) {
        (Some(k1 @ (TapeKind::Null | TapeKind::True | TapeKind::False)), Some(k2)) => k1 == k2,
        (ka, kb) if is_num_k(ka) && is_num_k(kb) => {
            matches!((classify_tape(tape, na).1, classify_tape(tape, nb).1), (Some(x), Some(y)) if x.cmp_exact(y) == Ordering::Equal)
        }
        (Some(TapeKind::String), Some(TapeKind::String)) => {
            tape.decode_string_lossy(na, b1) == tape.decode_string_lossy(nb, b2)
        }
        (Some(TapeKind::Array), Some(TapeKind::Array)) => {
            let (ca, cb) = (tape_children(tape, a), tape_children(tape, b));
            if ca.len() != cb.len() {
                return Some(false);
            }
            for (x, y) in ca.into_iter().zip(cb) {
                if !tape_eq(tape, x, y, b1, b2, rem_depth - 1)? {
                    return Some(false);
                }
            }
            true
        }
        (Some(TapeKind::Object), Some(TapeKind::Object)) => {
            let (ma, mb) = (tape_obj_map(tape, a, b1), tape_obj_map(tape, b, b2));
            if ma.len() != mb.len() {
                return Some(false);
            }
            for (k, &va) in &ma {
                let Some(&vb) = mb.get(k) else {
                    return Some(false);
                };
                if !tape_eq(tape, va, vb, b1, b2, rem_depth - 1)? {
                    return Some(false);
                }
            }
            true
        }
        _ => false,
    })
}
fn tape_find_dup(
    tape: &TreeTape<'_>,
    items: &[usize],
    b1: &mut Vec<u8>,
    b2: &mut Vec<u8>,
    rem: usize,
) -> Option<Option<usize>> {
    if items.len() <= 1 {
        return Some(None);
    }
    let mut hs: Vec<_> = items
        .iter()
        .enumerate()
        .map(|(i, &ti)| (tape_hash(tape, ti, b1, rem), i))
        .collect();
    hs.sort_unstable_by_key(|&(h, _)| h);
    for i in 0..hs.len() {
        for &(hj, j) in &hs[i + 1..] {
            if hj != hs[i].0 {
                break;
            }
            if tape_eq(tape, items[hs[i].1], items[j], b1, b2, rem)? {
                return Some(Some(items[j]));
            }
        }
    }
    Some(None)
}

// Tier 2 Columnar Pushdown (`#[cfg(feature = "__columnar")]`)

#[cfg(feature = "__columnar")]
const MAX_DICT_PUSH: usize = 4096;

#[cfg(feature = "__columnar")]
struct BatchCtx<'a> {
    doc: &'a SchemaDoc,
    opts: &'a ValidateOptions,
    cancel: Option<&'a dyn CancelToken>,
    raw_len: usize,
    sel: Option<&'a [u32]>,
    sel_mask: Option<Vec<u64>>,
    outliers: Option<&'a ValidityBitmap>,
    diag: Diag,
    stats: ValidationStats,
    tier: ExecTier,
}

#[cfg(feature = "__columnar")]
#[inline]
fn is_active_cell(col: &Col<'_>, r: usize) -> bool {
    col.is_valid(r) && !col.is_absent(r)
}

#[cfg(feature = "__columnar")]
enum CellEval {
    Ok,
    Fail(&'static str),
    Cancelled,
    Limit(Rep),
}

#[cfg(feature = "__columnar")]
fn classify_cell_rep(rep: Rep) -> CellEval {
    if rep.cancelled {
        CellEval::Cancelled
    } else if rep.truncated
        && (rep.details.is_empty()
            || rep
                .details
                .iter()
                .any(|d| matches!(d.rule_id, "max-depth" | "max-steps" | "max-nodes")))
    {
        CellEval::Limit(rep)
    } else if rep.valid {
        CellEval::Ok
    } else {
        let rule = rep.details.first().map_or("constraint", |d| d.rule_id);
        CellEval::Fail(rule)
    }
}

#[cfg(feature = "__columnar")]
#[derive(Clone, Copy)]
enum CellKind {
    Absent,
    Null,
    Value(usize),
}

#[cfg(feature = "__columnar")]
#[inline(always)]
fn cell_kind(col: &Col<'_>, r: usize) -> CellKind {
    if col.is_absent(r) {
        return CellKind::Absent;
    }
    if !col.is_valid(r) {
        return CellKind::Null;
    }
    if let ColumnData::Dictionary { keys, values } = &col.data {
        let c = keys.get(r);
        if c >= values.len() || values.is_absent(c) {
            CellKind::Absent
        } else if values.is_null(c) {
            CellKind::Null
        } else {
            CellKind::Value(c)
        }
    } else {
        CellKind::Value(r)
    }
}

#[cfg(feature = "__columnar")]
#[derive(Clone, Copy)]
struct ColCheck<'a> {
    psid: Id,
    sid: Id,
    cn: &'a str,
    is_simple_leaf: bool,
    leaf_null_ok: bool,
    leaf_null_rule: &'static str,
}

#[cfg(feature = "__columnar")]
impl BatchCtx<'_> {
    #[inline]
    fn check_cancel(&mut self) -> bool {
        self.diag.check_cancel(self.cancel)
    }
    fn emit_max_steps(&mut self, row: usize, col: Option<&str>) {
        self.diag.truncated = true;
        self.diag.push_i(row);
        if let Some(c) = col {
            self.diag.push_k(c);
        }
        self.diag
            .err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
        if col.is_some() {
            self.diag.pop();
        }
        self.diag.pop();
    }
    #[inline]
    fn has_step_budget(&mut self, row: usize, col: Option<&str>) -> bool {
        if self.stats.steps >= self.opts.max_steps {
            self.stats.steps = self.stats.steps.saturating_add(1);
            self.emit_max_steps(row, col);
            return false;
        }
        true
    }
    #[inline]
    fn charge_step(&mut self, row: usize, col: Option<&str>) -> bool {
        if !self.has_step_budget(row, col) {
            return false;
        }
        self.stats.steps = self.stats.steps.saturating_add(1);
        true
    }
    #[inline(always)]
    fn active_row(&self, i: usize) -> Option<usize> {
        let r = self.sel.map_or(i, |s| s[i] as usize);
        (r < self.raw_len && !self.outliers.is_some_and(|o| r < o.len() && o.is_valid(r)))
            .then_some(r)
    }
    #[inline(always)]
    fn account_rep(&mut self, rep: &Rep) {
        self.tier = self.tier.max(rep.max_tier_used);
        self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps.max(1));
    }
    #[inline]
    fn fail_fast_opts(&self) -> Opts {
        let mut ff = self.opts.clone();
        ff.fail_fast = true;
        ff.max_errors = 1;
        ff
    }
    fn for_rows_indexed(
        &mut self,
        max_idx: Option<usize>,
        mut f: impl FnMut(&mut Self, usize, usize),
    ) {
        let n = self.sel.map_or(self.raw_len, <[u32]>::len);
        let lim = max_idx.map_or(n, |m| m.min(n));
        for i in 0..lim {
            if self.check_cancel() || self.diag.at_limit() {
                break;
            }
            if let Some(r) = self.active_row(i) {
                f(self, i, r);
                if self.diag.at_limit() {
                    break;
                }
            }
        }
    }
    fn for_rows(&mut self, mut f: impl FnMut(&mut Self, usize)) {
        self.for_rows_indexed(None, |s, _, r| f(s, r));
    }
    fn emit_words(
        &mut self,
        nw: usize,
        col: Option<&str>,
        rule: &'static str,
        sid: Id,
        mut wfn: impl FnMut(usize, u64) -> u64,
    ) -> bool {
        let total_words = self.raw_len.div_ceil(64);
        let nw = nw.min(total_words);
        for wi in 0..nw {
            if self.check_cancel() {
                return false;
            }
            let m = if wi + 1 == total_words && (self.raw_len & 63) != 0 {
                (1u64 << (self.raw_len & 63)) - 1
            } else {
                u64::MAX
            };
            let sel_w = self
                .sel_mask
                .as_deref()
                .map_or(u64::MAX, |sm| sm.get(wi).copied().unwrap_or(0));
            let active_w = m
                & sel_w
                & !self
                    .outliers
                    .and_then(|o| o.words().get(wi).copied())
                    .unwrap_or(0);
            if active_w == 0 {
                continue;
            }
            if !self.charge_step(wi * 64 + active_w.trailing_zeros() as usize, col) {
                return false;
            }
            let mut w = wfn(wi, m) & active_w;
            while w != 0 {
                let r = wi * 64 + w.trailing_zeros() as usize;
                if r >= self.raw_len {
                    break;
                }
                self.diag.err_row(r, col, rule, sid);
                if self.diag.at_limit() {
                    return false;
                }
                w &= w - 1;
            }
        }
        true
    }
    fn eval_row(&mut self, raw: &[u8], row: usize, sc: &mut Sc) {
        if self.check_cancel() || !self.has_step_budget(row, None) {
            return;
        }
        let so = self.diag.sub_opts(self.opts, Some(self.stats.steps));
        let rep = validate_json_bytes_with_cancel(self.doc, raw, &so, sc, self.cancel);
        self.account_rep(&rep);
        self.diag.merge(rep, Some((row, None)));
    }
    fn row_json(col: &Col<'_>, row: usize, out: &mut Vec<u8>) {
        let mut sink = JsonSink::compact_direct(out);
        let _ = write_col_row_json(col, row, 0, &mut sink).and_then(|()| sink.flush_buf());
    }
    fn col_abs(col: Option<&Col<'_>>, wi: usize, m: u64) -> u64 {
        match col {
            None => m,
            Some(c)
                if matches!(
                    c.data,
                    ColumnData::Constant {
                        value: ScalarValue::Absent,
                        ..
                    }
                ) =>
            {
                m
            }
            Some(c) => {
                c.absent()
                    .and_then(|b| b.words().get(wi).copied())
                    .unwrap_or(0)
                    & m
            }
        }
    }
    fn eval_cell_src(
        d: &Doc,
        s: Id,
        src: Option<(&Col<'_>, usize)>,
        o: &Opts,
        sc: &mut Sc,
        b: &mut Vec<u8>,
        cancel: Option<&dyn CancelToken>,
    ) -> Rep {
        let bytes: &[u8] = match src {
            None => b"null",
            Some((c, r)) => {
                b.clear();
                Self::row_json(c, r, b);
                b
            }
        };
        validate_json_tape_bytes(d, s, bytes, o, sc, cancel, "")
    }
    fn eval_cell_classified(
        &mut self,
        psid: Id,
        src: Option<(&Col<'_>, usize)>,
        ff: &mut Opts,
        sc: &mut Sc,
        buf: &mut Vec<u8>,
    ) -> CellEval {
        ff.max_steps = self.opts.max_steps.saturating_sub(self.stats.steps);
        let rep = Self::eval_cell_src(self.doc, psid, src, ff, sc, buf, self.cancel);
        self.account_rep(&rep);
        classify_cell_rep(rep)
    }
    fn fast_obj(
        &mut self,
        sid: Id,
        obj: &ObjectSpec,
        cols: &[(Cow<'_, str>, &Col<'_>)],
        sc: &mut Sc,
    ) {
        let (nw, doc) = (self.raw_len.div_ceil(64), self.doc);
        let find = |nm: &str| cols.iter().find(|(n, _)| n.as_ref() == nm).map(|&(_, c)| c);
        for &rs in &obj.required {
            if self.check_cancel() || self.diag.at_limit() {
                break;
            }
            let c = find(doc.sym(rs).unwrap_or(""));
            self.emit_words(nw, None, "required", sid, |wi, m| Self::col_abs(c, wi, m));
        }
        for dep in &obj.dep_required {
            if self.check_cancel() || self.diag.at_limit() {
                break;
            }
            let Some(tc) = find(doc.sym(dep.trigger).unwrap_or("")) else {
                continue;
            };
            for &rs in &dep.required {
                if self.check_cancel() || self.diag.at_limit() {
                    break;
                }
                let rc = find(doc.sym(rs).unwrap_or(""));
                self.emit_words(nw, None, "dependentRequired", sid, |wi, m| {
                    (!Self::col_abs(Some(tc), wi, m) & m) & Self::col_abs(rc, wi, m)
                });
            }
        }
        for (cn, col) in cols {
            if self.check_cancel() || self.diag.at_limit() {
                break;
            }
            if let Some(ps) = doc
                .symbols
                .lookup(cn)
                .and_then(|s| obj.find_prop(s))
                .map(|p| p.schema)
                .or(obj.additional_props)
            {
                self.validate_col(ps, cn, col, sc);
            }
        }
        if !self.diag.at_limit() && (obj.min_props > 0 || obj.max_props.is_some()) {
            self.for_rows(|s, r| {
                if !s.charge_step(r, None) {
                    return;
                }
                let p = cols.iter().filter(|(_, c)| !c.is_absent(r)).count() as u32;
                if p < obj.min_props {
                    s.diag.err_row(r, None, "minProperties", sid);
                }
                if obj.max_props.is_some_and(|m| p > m) {
                    s.diag.err_row(r, None, "maxProperties", sid);
                }
            });
        }
    }
    fn validate_col_distinct(&mut self, ck: ColCheck<'_>, col: &Col<'_>, sc: &mut Sc) -> bool {
        #[allow(clippy::type_complexity)]
        let (is_dict, val_col, items): (
            bool,
            &Col<'_>,
            Vec<(Option<usize>, usize, usize)>,
        ) = match &col.data {
            ColumnData::Constant { value, .. } => {
                if matches!(value, ScalarValue::Absent) {
                    return true;
                }
                let n = self.sel.map_or(self.raw_len, <[u32]>::len);
                let is_const_null = matches!(value, ScalarValue::Null);
                let check_null = is_const_null
                    || col.validity().is_some_and(|v| {
                        v.count_nulls() > col.absent().map_or(0, ValidityBitmap::count_valid)
                    });
                let (mut first_val, mut first_null) = (None, None);
                for i in 0..n {
                    if self.check_cancel() {
                        return true;
                    }
                    let Some(r) = self.active_row(i) else {
                        continue;
                    };
                    match cell_kind(col, r) {
                        CellKind::Absent => continue,
                        CellKind::Value(_) => {
                            first_val.get_or_insert((i, r));
                        }
                        CellKind::Null => {
                            first_null.get_or_insert((i, r));
                        }
                    }
                    if (is_const_null || first_val.is_some())
                        && (!check_null || first_null.is_some())
                    {
                        break;
                    }
                }
                let mut items = Vec::with_capacity(2);
                if let Some((pv, rv)) = first_val {
                    items.push((Some(rv), rv, pv));
                }
                if let Some((pn, rn)) = first_null {
                    items.push((None, rn, pn));
                }
                items.sort_unstable_by_key(|&(_, _, pos)| pos);
                (false, col, items)
            }
            ColumnData::Dictionary { values, .. } if values.len() <= MAX_DICT_PUSH => {
                let mut seen = vec![0u64; values.len().div_ceil(64)];
                let mut seen_null = false;
                let mut used = Vec::new();
                self.for_rows_indexed(None, |_, pos, r| match cell_kind(col, r) {
                    CellKind::Absent => {}
                    CellKind::Null => {
                        if !seen_null {
                            seen_null = true;
                            used.push((None, r, pos));
                        }
                    }
                    CellKind::Value(c) => {
                        let (word, bit) = (&mut seen[c >> 6], 1u64 << (c & 63));
                        if (*word & bit) == 0 {
                            *word |= bit;
                            used.push((Some(c), r, pos));
                        }
                    }
                });
                (true, values.as_ref(), used)
            }
            _ => return false,
        };
        if self.diag.cancelled || items.is_empty() {
            return true;
        }
        let mut ff = self.fail_fast_opts();
        let (mut b, mut null_err, mut val_err, mut code_err, mut has_err) = (
            Vec::new(),
            None::<&'static str>,
            false,
            Vec::<u8>::new(),
            false,
        );
        let stop_on_first = self.opts.fail_fast
            || self
                .diag
                .max_errors
                .saturating_sub(self.diag.result.error_count)
                <= 1;
        let emit_errors = |s: &mut Self,
                           max_idx: Option<usize>,
                           null_err: Option<&'static str>,
                           val_err: bool,
                           code_err: &[u8]| {
            s.for_rows_indexed(max_idx, |s, _, r| match cell_kind(col, r) {
                CellKind::Absent => {}
                CellKind::Null => {
                    if let Some(rule) = null_err {
                        s.diag.err_row(r, Some(ck.cn), rule, ck.sid);
                    }
                }
                CellKind::Value(idx) => {
                    let bad = if is_dict {
                        code_err.get(idx).copied().unwrap_or(0) != 0
                    } else {
                        val_err
                    };
                    if bad {
                        s.diag.err_row(r, Some(ck.cn), "constraint", ck.sid);
                    }
                }
            });
        };
        for &(item, r0, pos0) in &items {
            if stop_on_first && has_err {
                break;
            }
            if self.check_cancel() {
                return true;
            }
            if self.stats.steps >= self.opts.max_steps {
                if has_err {
                    emit_errors(self, Some(pos0), null_err, val_err, &code_err);
                }
                if !self.diag.at_limit() {
                    self.stats.steps = self.stats.steps.saturating_add(1);
                    self.emit_max_steps(r0, Some(ck.cn));
                }
                self.diag.truncated = true;
                return true;
            }
            if item.is_none() && ck.is_simple_leaf {
                self.stats.steps = self.stats.steps.saturating_add(1);
                if !ck.leaf_null_ok {
                    null_err = Some(ck.leaf_null_rule);
                    has_err = true;
                }
                continue;
            }
            match self.eval_cell_classified(
                ck.psid,
                item.map(|i| (val_col, i)),
                &mut ff,
                sc,
                &mut b,
            ) {
                CellEval::Cancelled => {
                    self.diag.cancelled = true;
                    self.diag.truncated = true;
                    return true;
                }
                CellEval::Limit(rep) => {
                    if has_err {
                        emit_errors(self, Some(pos0), null_err, val_err, &code_err);
                    }
                    if !self.diag.at_limit() {
                        self.diag.merge(rep, Some((r0, Some(ck.cn))));
                    }
                    self.diag.truncated = true;
                    return true;
                }
                CellEval::Ok => {}
                CellEval::Fail(rule) => {
                    has_err = true;
                    match item {
                        None => null_err = Some(rule),
                        Some(c) if is_dict => {
                            if code_err.is_empty() {
                                code_err.resize(val_col.len(), 0);
                            }
                            code_err[c] = 1;
                        }
                        Some(_) => val_err = true,
                    }
                }
            }
        }
        if has_err {
            emit_errors(self, None, null_err, val_err, &code_err);
        }
        true
    }
    fn validate_col(&mut self, psid: Id, cn: &str, col: &Col<'_>, sc: &mut Sc) {
        let sid = self.doc.deref_static(psid);
        let Some(&node) = self.doc.node(sid) else {
            return;
        };
        if matches!(node.kind, NodeKind::True | NodeKind::OpaqueCheck) {
            return;
        }
        if node.kind == NodeKind::False {
            return self.for_rows(|s, r| {
                if !matches!(cell_kind(col, r), CellKind::Absent) && s.charge_step(r, Some(cn)) {
                    s.diag.err_row(r, Some(cn), "false", sid);
                }
            });
        }
        let is_simple_leaf = matches!(
            node.kind,
            NodeKind::TypeGuard
                | NodeKind::Const
                | NodeKind::Enum
                | NodeKind::Numeric
                | NodeKind::String
                | NodeKind::Binary
                | NodeKind::Object
                | NodeKind::Array
        );
        let leaf_null_ok = is_simple_leaf
            && node.types.contains(SchemaType::NULL)
            && match self.doc.constraint(sid) {
                Constraint::Const(c) => *c == SchemaLiteral::Null,
                Constraint::Enum(ls) => ls.contains(&SchemaLiteral::Null),
                _ => true,
            };
        let leaf_null_rule = if !node.types.contains(SchemaType::NULL) {
            "type"
        } else if node.kind == NodeKind::Const {
            "const"
        } else {
            "enum"
        };
        let ck = ColCheck {
            psid,
            sid,
            cn,
            is_simple_leaf,
            leaf_null_ok,
            leaf_null_rule,
        };
        if self.validate_col_distinct(ck, col, sc) {
            return;
        }
        if is_simple_leaf && !leaf_null_ok {
            if !col.is_fast_all_valid()
                && let Some(vbm) = col.validity()
                && col
                    .absent()
                    .is_none_or(|a| vbm.count_nulls() > a.count_valid())
            {
                let nw = self.raw_len.div_ceil(64).min(vbm.words().len());
                let ab = col.absent().map(|a| a.words());
                if !self.emit_words(nw, Some(cn), leaf_null_rule, sid, |wi, m| {
                    (!vbm.words()[wi]) & !ab.and_then(|a| a.get(wi).copied()).unwrap_or(0) & m
                }) {
                    return;
                }
            }
            if let ColumnData::Dictionary { keys, values } = &col.data
                && !values.is_fast_all_valid()
            {
                self.for_rows(|s, r| {
                    if is_active_cell(col, r)
                        && {
                            let c = keys.get(r);
                            c < values.len() && values.is_null(c)
                        }
                        && s.charge_step(r, Some(cn))
                    {
                        s.diag.err_row(r, Some(cn), leaf_null_rule, sid);
                    }
                });
                if self.diag.at_limit() {
                    return;
                }
            }
        }
        let doc = self.doc;
        if node.kind == NodeKind::Numeric
            && let Some(sp) = doc.num_specs.get(node.payload_a as usize)
            && sp.max_total_digits.is_none()
            && sp.max_fraction_digits.is_none()
            && self.pushdown_num(sid, cn, col, node.types, sp)
        {
            return;
        }
        if node.kind == NodeKind::String
            && node.types.contains(SchemaType::STRING)
            && col.logical_type == LogicalType::Utf8
            && let ColumnData::StringView { views, buffers } = &col.data
            && let Some(spec) = doc.str_specs.get(node.payload_a as usize)
        {
            let bufs = buffers.as_slice();
            self.for_rows(|s, r| {
                if !is_active_cell(col, r) || !s.charge_step(r, Some(cn)) {
                    return;
                }
                let Ok(val) = core::str::from_utf8(views[r].as_bytes(bufs)) else {
                    s.diag.err_row(r, Some(cn), "type", sid);
                    return;
                };
                s.diag.push_i(r);
                s.diag.push_k(cn);
                ScalarCtx {
                    doc: s.doc,
                    opts: s.opts,
                    sc,
                    diag: &mut s.diag,
                }
                .check_str(spec, val, sid, None);
                s.diag.pop();
                s.diag.pop();
            });
            return;
        }
        if node.kind == NodeKind::TypeGuard {
            let want = match col.logical_type.unwrap_dict() {
                LogicalType::Null => SchemaType::NULL,
                LogicalType::Bool => SchemaType::BOOL,
                LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64 => {
                    SchemaType::LEX_INT
                }
                LogicalType::Utf8 | LogicalType::Date32 | LogicalType::Timestamp64 { .. } => {
                    SchemaType::STRING
                }
                LogicalType::Binary => SchemaType::BINARY,
                LogicalType::List(_) => SchemaType::ARRAY,
                LogicalType::Struct(_) => SchemaType::OBJECT,
                _ => SchemaType::EMPTY,
            };
            if !want.is_empty() && node.types.contains(want) {
                let n = self.sel.map_or(self.raw_len, <[u32]>::len);
                if let Some(r0) = (0..n).filter_map(|i| self.active_row(i)).find(|&r| {
                    matches!(cell_kind(col, r), CellKind::Value(_))
                        || (leaf_null_ok && matches!(cell_kind(col, r), CellKind::Null))
                }) {
                    let _ = self.charge_step(r0, Some(cn));
                }
                return;
            }
        }
        let (mut ff, mut b, mut null_cache) = (
            self.fail_fast_opts(),
            Vec::new(),
            None::<Option<&'static str>>,
        );
        self.for_rows(|s, r| match cell_kind(col, r) {
            CellKind::Absent => {}
            CellKind::Null => {
                if is_simple_leaf {
                    return;
                }
                match null_cache {
                    Some(None) => {
                        let _ = s.charge_step(r, Some(cn));
                    }
                    Some(Some(rule)) => {
                        if s.charge_step(r, Some(cn)) {
                            s.diag.err_row(r, Some(cn), rule, sid);
                        }
                    }
                    None if s.has_step_budget(r, Some(cn)) => {
                        match s.eval_cell_classified(psid, None, &mut ff, sc, &mut b) {
                            CellEval::Cancelled => {
                                s.diag.cancelled = true;
                                s.diag.truncated = true;
                            }
                            CellEval::Limit(rep) => {
                                s.diag.merge(rep, Some((r, Some(cn))));
                                s.diag.truncated = true;
                            }
                            CellEval::Ok => null_cache = Some(None),
                            CellEval::Fail(rule) => {
                                null_cache = Some(Some(rule));
                                s.diag.err_row(r, Some(cn), rule, sid);
                            }
                        }
                    }
                    None => {}
                }
            }
            CellKind::Value(_) if s.has_step_budget(r, Some(cn)) => {
                let so = s.diag.sub_opts(s.opts, Some(s.stats.steps));
                let rep =
                    Self::eval_cell_src(s.doc, psid, Some((col, r)), &so, sc, &mut b, s.cancel);
                s.account_rep(&rep);
                if !rep.valid {
                    s.diag.merge(rep, Some((r, Some(cn))));
                }
            }
            CellKind::Value(_) => {}
        });
    }
    fn pushdown_num(&mut self, s: Id, cn: &str, c: &Col<'_>, ty: SchemaType, sp: &NumSpec) -> bool {
        let ib = |d: Option<Decimal128>, delta: i128| match d {
            None => Some(None),
            Some(v) => {
                let n = v.normalize();
                (n.scale == 0)
                    .then(|| n.mantissa.checked_add(delta))?
                    .map(Some)
            }
        };
        let mult_i128 = match sp.multiple_of {
            None => Some(None),
            Some(m) => {
                let n = m.normalize();
                if n.scale == 0 && n.mantissa > 0 {
                    Some(Some(n.mantissa))
                } else {
                    None
                }
            }
        };
        let vw = c.validity().map(|v| v.words());
        let aw = c.absent().map(|a| a.words());
        let mut run = |len: usize, bad: &dyn Fn(usize) -> bool| {
            let lim = len.min(self.raw_len);
            self.emit_words(lim.div_ceil(64), Some(cn), "bounds", s, |ci, _| {
                let mut m = (ci * 64..(ci * 64 + 64).min(lim))
                    .fold(0u64, |acc, i| acc | (u64::from(bad(i)) << (i - ci * 64)));
                if let Some(w) = vw {
                    m &= w.get(ci).copied().unwrap_or(0);
                }
                if let Some(w) = aw {
                    m &= !w.get(ci).copied().unwrap_or(0);
                }
                m
            });
            true
        };
        let ibs = || {
            ib(sp.min, i128::from(sp.min_exclusive))
                .zip(ib(sp.max, -i128::from(sp.max_exclusive)))
                .zip(mult_i128)
        };
        macro_rules! flat_int {
            ($vs:expr) => {
                ibs().is_some_and(|((lo, hi), mul)| {
                    run($vs.len(), &|i| {
                        let v = i128::from($vs[i]);
                        lo.is_some_and(|l| v < l)
                            | hi.is_some_and(|h| v > h)
                            | mul.is_some_and(|m| v % m != 0)
                    })
                })
            };
        }
        match &c.data {
            ColumnData::FlatI64(vs)
                if ty.contains(SchemaType::LEX_INT) && c.logical_type == LogicalType::Int64 =>
            {
                flat_int!(vs)
            }
            ColumnData::FlatI32(vs)
                if ty.contains(SchemaType::LEX_INT) && c.logical_type == LogicalType::Int32 =>
            {
                flat_int!(vs)
            }
            ColumnData::FlatU64(vs)
                if ty.contains(SchemaType::LEX_INT) && c.logical_type == LogicalType::UInt64 =>
            {
                flat_int!(vs)
            }
            ColumnData::FlatI128(vs)
                if matches!(c.logical_type, LogicalType::Decimal { scale, .. } if (0..=38).contains(&scale))
                    && (ty.contains(SchemaType::JSON_NUM)
                        || (matches!(c.logical_type, LogicalType::Decimal { scale: 0, .. })
                            && ty.contains(SchemaType::LEX_INT))) =>
            {
                let LogicalType::Decimal { scale, .. } = c.logical_type else {
                    return false;
                };
                let sc_u8 = scale as u8;
                run(vs.len(), &|i| {
                    let Some(v) = Decimal128::new(vs[i], sc_u8) else {
                        return true;
                    };
                    sp.min
                        .is_some_and(|lo| bound_violated(v.cmp_exact(lo), true, sp.min_exclusive))
                        || sp.max.is_some_and(|hi| {
                            bound_violated(v.cmp_exact(hi), false, sp.max_exclusive)
                        })
                        || sp
                            .multiple_of
                            .is_some_and(|m| v.is_multiple_of(m) != Some(true))
                })
            }
            ColumnData::FlatF64(vs)
                if sp.multiple_of.is_none() && ty.contains(SchemaType::JSON_NUM) =>
            {
                run(vs.len(), &|i| {
                    let v = vs[i];
                    !v.is_finite()
                        || sp.min.is_some_and(|lo| {
                            cmp_decimal_vs_f64(lo.mantissa, lo.scale as i8, v).is_some_and(|o| {
                                bound_violated(o.reverse(), true, sp.min_exclusive)
                            })
                        })
                        || sp.max.is_some_and(|hi| {
                            cmp_decimal_vs_f64(hi.mantissa, hi.scale as i8, v).is_some_and(|o| {
                                bound_violated(o.reverse(), false, sp.max_exclusive)
                            })
                        })
                })
            }
            _ => false,
        }
    }
}

#[cfg(feature = "__columnar")]
fn validate_batch_impl(
    doc: &Doc,
    batch: &Batch<'_>,
    names: Option<&[&str]>,
    opts: &Opts,
    sc: &mut Sc,
    cancel: Option<&dyn CancelToken>,
) -> Rep {
    let stats = ValidationStats {
        rows_validated: batch.len(),
        ..ValidationStats::default()
    };
    if doc.root.is_none() || doc.nodes.is_empty() {
        return ok_report(ExecTier::Tier2TapeVec, stats);
    }
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return cancelled_report(ExecTier::Tier2TapeVec);
    }
    let root_id = doc.deref_static(doc.root);
    if batch.is_empty() || doc.node(root_id).is_none() {
        return ok_report(ExecTier::Tier2TapeVec, stats);
    }
    let eff_obj = doc
        .root_object_node(true)
        .filter(|&(osid, _)| doc.dyn_refs.is_empty() || osid == doc.root);
    let raw_len = batch.raw_len();
    let sel_mask = batch.sel.as_deref().map(|sel| {
        let mut words = vec![0u64; raw_len.div_ceil(64)];
        for &r in sel {
            let r = r as usize;
            if r < raw_len {
                words[r >> 6] |= 1u64 << (r & 63);
            }
        }
        words
    });
    let mut ctx = BatchCtx {
        doc,
        opts,
        cancel,
        raw_len,
        sel: batch.sel.as_deref(),
        sel_mask,
        outliers: batch.outlier_mask.as_ref(),
        diag: Diag::new(opts, "columnar"),
        stats: ValidationStats::default(),
        tier: ExecTier::Tier2TapeVec,
    };
    if batch.has_outliers() {
        for r in 0..ctx.raw_len {
            if ctx.check_cancel() || ctx.diag.at_limit() {
                break;
            }
            if batch.is_outlier(r)
                && ctx
                    .sel_mask
                    .as_deref()
                    .is_none_or(|sm| ((sm[r >> 6] >> (r & 63)) & 1) != 0)
                && let Some(raw) = batch.outlier_raw_bytes(r as u32)
            {
                ctx.eval_row(raw, r, sc);
                if !ctx.diag.cancelled {
                    ctx.stats.rows_validated += 1;
                }
            }
        }
    }
    if ctx.diag.at_limit() {
        return ctx.diag.finish(ctx.tier, ctx.stats);
    }
    let cols: Vec<(Cow<'_, str>, &Col<'_>)> = match (names, eff_obj) {
        (Some(ns), _) => ns
            .iter()
            .map(|&s| Cow::Borrowed(s))
            .zip(&batch.columns)
            .collect(),
        (None, Some((_, oi))) => {
            let ps = &doc.obj_specs[oi as usize].props;
            batch
                .columns
                .iter()
                .enumerate()
                .map(|(i, c)| {
                    let name = ps
                        .get(i)
                        .and_then(|p| doc.sym(p.name))
                        .map(Cow::Borrowed)
                        .unwrap_or_else(|| {
                            let mut k = i;
                            loop {
                                let cand = format!("__extra_col_{k}");
                                if doc.symbols.lookup(&cand).is_none() {
                                    break Cow::Owned(cand);
                                }
                                k += 1;
                            }
                        });
                    (name, c)
                })
                .collect()
        }
        (None, None) => batch
            .columns
            .iter()
            .enumerate()
            .map(|(i, c)| (Cow::Owned(format!("c{i}")), c))
            .collect(),
    };
    if let Some((osid, oi)) = eff_obj {
        let obj = &doc.obj_specs[oi as usize];
        if obj.pattern_props.is_empty()
            && obj.dep_schemas.is_empty()
            && obj.unevaluated_props.is_none()
            && obj.property_names.is_none()
        {
            ctx.fast_obj(osid, obj, &cols, sc);
            if !ctx.diag.cancelled && !ctx.diag.at_limit() {
                // Also evaluate any sibling SQL DDL CHECK constraints attached to root AllOf.
                if let Some(rn) = doc.node(root_id)
                    && rn.kind == NodeKind::AllOf
                {
                    let ids = doc.node_list(*rn);
                    for &cid in ids {
                        let csid = doc.deref_static(cid);
                        if let Some(cn) = doc.node(csid)
                            && cn.kind == NodeKind::OpaqueCheck
                            && let Some(expr) = doc.sym(super::ir::SymbolId(cn.payload_a))
                        {
                            ctx.for_rows(|s, row| match eval_sql_check_batch(expr, &cols, row) {
                                Some(true) => {}
                                Some(false) => s.diag.err_row(row, None, "check", csid),
                                None => s.diag.err_row(row, None, "check-unsupported", csid),
                            });
                        }
                    }
                }
            }
            if !ctx.diag.cancelled && !ctx.diag.at_limit() {
                ctx.stats.rows_validated = batch.len();
            }
            return ctx.diag.finish(ctx.tier, ctx.stats);
        }
    }
    let mut buf = Vec::new();
    ctx.for_rows(|s, row| {
        buf.clear();
        if cols.len() == 1 && eff_obj.is_none() && names.is_none() {
            BatchCtx::row_json(cols[0].1, row, &mut buf);
        } else {
            buf.push(b'{');
            for (cn, col) in cols.iter().filter(|(_, c)| !c.is_absent(row)) {
                if buf.len() > 1 {
                    buf.push(b',');
                }
                write_json_escaped_str(cn.as_bytes(), false, &mut buf);
                buf.push(b':');
                BatchCtx::row_json(col, row, &mut buf);
            }
            buf.push(b'}');
        }
        s.eval_row(&buf, row, sc);
        if !s.diag.cancelled {
            s.stats.rows_validated += 1;
        }
    });
    if !ctx.diag.cancelled && !ctx.diag.at_limit() {
        ctx.stats.rows_validated = batch.len();
    }
    ctx.diag
        .finish(doc.max_tier().max(ExecTier::Tier2TapeVec), ctx.stats)
}

#[cfg(feature = "schema-tools")]
pub(crate) fn validate_tape_node_bool(doc: &Doc, sid: Id, tape: &TreeTape<'_>) -> bool {
    let opts = ValidateOptions {
        fail_fast: true,
        max_errors: 1,
        ..ValidateOptions::default()
    };
    let mut sc = ValidateScratch::default();
    validate_tape_node(doc, sid, tape, 0, &opts, &mut sc, 0, "", None).valid
}

#[cfg(feature = "fmt-xml")]
fn xsd_local_name(qname: &str) -> &str {
    qname.rsplit_once(':').map_or(qname, |(_, l)| l)
}

#[cfg(feature = "fmt-xml")]
fn xsd_select_nodes(tape: &TreeTape<'_>, scope_idx: usize, xpath: &str) -> Vec<usize> {
    use alloc::collections::BTreeSet;
    const MAX_XSD_SCAN_STEPS: usize = 200_000;
    let mut out = Vec::new();
    let mut seen_out = BTreeSet::new();
    let mut steps = 0usize;
    for alt in xpath.split('|') {
        let path = alt.trim();
        let mut nodes = vec![scope_idx];
        let mut rest = path;
        let mut deep = false;
        while !rest.is_empty() && steps < MAX_XSD_SCAN_STEPS {
            if let Some(r) = rest.strip_prefix(".//") {
                deep = true;
                rest = r;
            } else if let Some(r) = rest.strip_prefix("//") {
                deep = true;
                rest = r;
            } else if let Some(r) = rest.strip_prefix("./") {
                deep = false;
                rest = r;
            } else if rest == "." {
                break;
            } else {
                let (seg, next_rest) = match rest.find('/') {
                    Some(p) => (&rest[..p], &rest[p + 1..]),
                    None => (rest, ""),
                };
                let target = xsd_local_name(seg.trim());
                let mut next = Vec::new();
                let mut seen_step = BTreeSet::new();
                for &n in &nodes {
                    if steps >= MAX_XSD_SCAN_STEPS {
                        break;
                    }
                    if deep {
                        let mut stack = vec![n];
                        while let Some(cur) = stack.pop() {
                            steps += 1;
                            if steps >= MAX_XSD_SCAN_STEPS {
                                break;
                            }
                            if cur != n {
                                let loc = xsd_local_name(tape_str(tape, cur + 1));
                                if (target == "*" || loc == target) && seen_step.insert(cur) {
                                    next.push(cur);
                                }
                            }
                            let (end, first) = xml_elem_bounds(tape, cur);
                            let mut children = Vec::new();
                            let mut c = first;
                            while c < end {
                                steps += 1;
                                if steps >= MAX_XSD_SCAN_STEPS {
                                    break;
                                }
                                if tape.nodes()[c].kind() == Some(TapeKind::Element) {
                                    children.push(c);
                                }
                                c = tape.next_sibling(c);
                            }
                            for &ch in children.iter().rev() {
                                stack.push(ch);
                            }
                        }
                    } else {
                        let (end, first) = xml_elem_bounds(tape, n);
                        let mut c = first;
                        while c < end {
                            steps += 1;
                            if steps >= MAX_XSD_SCAN_STEPS {
                                break;
                            }
                            if tape.nodes()[c].kind() == Some(TapeKind::Element) {
                                let loc = xsd_local_name(tape_str(tape, c + 1));
                                if (target == "*" || loc == target) && seen_step.insert(c) {
                                    next.push(c);
                                }
                            }
                            c = tape.next_sibling(c);
                        }
                    }
                }
                nodes = next;
                deep = false;
                if let Some(r) = next_rest.strip_prefix('/') {
                    deep = true;
                    rest = r;
                } else {
                    rest = next_rest;
                }
            }
        }
        for n in nodes {
            if seen_out.insert(n) {
                out.push(n);
            }
        }
    }
    out
}

#[cfg(feature = "fmt-xml")]
fn xsd_eval_field(tape: &TreeTape<'_>, node_idx: usize, field_xpath: &str) -> Option<String> {
    for alt in field_xpath.split('|') {
        let f = alt.trim();
        let f = f.strip_prefix("./").unwrap_or(f);
        if f == "." {
            return Some(xsd_elem_text(tape, node_idx).trim().to_owned());
        }
        if let Some(attr_name) = f.strip_prefix('@') {
            let target = xsd_local_name(attr_name);
            let (end, first) = xml_elem_bounds(tape, node_idx);
            let mut found = None;
            xml_for_each_attr(tape, node_idx, end, first, |ki, vi| {
                if found.is_none() && xsd_local_name(tape_str(tape, ki)) == target {
                    found = Some(tape_str(tape, vi).trim().to_owned());
                }
            });
            if found.is_some() {
                return found;
            }
            continue;
        }
        if let Some((elem_part, attr_part)) = f.rsplit_once("/@") {
            let eff_elem = if elem_part.ends_with('/') {
                format!("{elem_part}/*")
            } else {
                elem_part.to_owned()
            };
            let hits = xsd_select_nodes(tape, node_idx, &eff_elem);
            for h in hits {
                if let Some(v) = xsd_eval_field(tape, h, &format!("@{attr_part}")) {
                    return Some(v);
                }
            }
            continue;
        }
        let hits = xsd_select_nodes(tape, node_idx, f);
        if let Some(&h) = hits.first() {
            return Some(xsd_elem_text(tape, h).trim().to_owned());
        }
    }
    None
}

#[cfg(feature = "fmt-xml")]
fn xsd_elem_text(tape: &TreeTape<'_>, idx: usize) -> String {
    let (end, first) = xml_elem_bounds(tape, idx);
    let mut out = String::new();
    let mut c = first;
    while c < end {
        if tape.nodes()[c].kind() == Some(TapeKind::Text) {
            out.push_str(tape_str(tape, c));
        }
        c = tape.next_sibling(c);
    }
    out
}

#[derive(Clone, Debug)]
enum SqlChkVal {
    Null,
    Bool(bool),
    Int(i128),
    Float(f64),
    Str(String),
}

fn eval_sql_check_tape(expr: &str, tape: &TreeTape<'_>, obj_idx: usize) -> Option<bool> {
    eval_sql_check_with(expr, &|col_name| {
        let nodes = tape.nodes();
        let end = obj_idx + nodes[obj_idx].n() as usize;
        let mut c = obj_idx + 1;
        let mut scratch = Vec::new();
        let mut found: Option<Option<SqlChkVal>> = None;
        while c < end {
            let vi = tape.next_sibling(c);
            if vi >= end {
                break;
            }
            let k_cow =
                crate::model::write::decode_tape_str(tape, c, &mut scratch).unwrap_or_default();
            if k_cow.eq_ignore_ascii_case(col_name) {
                let vn = nodes[vi];
                found = Some(match vn.kind()? {
                    TapeKind::Null => Some(SqlChkVal::Null),
                    TapeKind::True => Some(SqlChkVal::Bool(true)),
                    TapeKind::False => Some(SqlChkVal::Bool(false)),
                    TapeKind::Int => Some(SqlChkVal::Int(i128::from(vn.lo() as i64))),
                    TapeKind::Uint => Some(SqlChkVal::Int(i128::from(vn.lo()))),
                    TapeKind::Float => Some(SqlChkVal::Float(f64::from_bits(vn.lo()))),
                    TapeKind::Number => {
                        let raw = tape
                            .raw_bytes(vn)
                            .and_then(|b| core::str::from_utf8(b).ok())
                            .unwrap_or("");
                        if let Ok(iv) = raw.parse::<i128>() {
                            Some(SqlChkVal::Int(iv))
                        } else if let Ok(fv) = raw.parse::<f64>() {
                            Some(SqlChkVal::Float(fv))
                        } else {
                            Some(SqlChkVal::Null)
                        }
                    }
                    TapeKind::String => Some(SqlChkVal::Str(
                        crate::model::write::decode_tape_str(tape, vi, &mut scratch)
                            .unwrap_or_default(),
                    )),
                    _ => None,
                });
            }
            c = tape.next_sibling(vi);
        }
        found.unwrap_or(Some(SqlChkVal::Null))
    })
}

#[cfg(feature = "__columnar")]
fn eval_sql_check_batch(expr: &str, cols: &[(Cow<'_, str>, &Col<'_>)], row: usize) -> Option<bool> {
    eval_sql_check_with(expr, &|col_name| {
        let Some((_, col)) = cols.iter().find(|(n, _)| n.eq_ignore_ascii_case(col_name)) else {
            return Some(SqlChkVal::Null);
        };
        if col.is_absent(row) || !col.is_valid(row) {
            return Some(SqlChkVal::Null);
        }
        match col.slice_row_typed_scalar(row) {
            crate::model::columnar::ScalarValue::Null => Some(SqlChkVal::Null),
            crate::model::columnar::ScalarValue::Bool(b) => Some(SqlChkVal::Bool(b)),
            crate::model::columnar::ScalarValue::Int32(x) => Some(SqlChkVal::Int(i128::from(x))),
            crate::model::columnar::ScalarValue::Int64(x) => Some(SqlChkVal::Int(i128::from(x))),
            crate::model::columnar::ScalarValue::UInt64(x) => Some(SqlChkVal::Int(i128::from(x))),
            crate::model::columnar::ScalarValue::Int128(x) => Some(SqlChkVal::Int(x)),
            crate::model::columnar::ScalarValue::Float64(x) => Some(SqlChkVal::Float(x)),
            crate::model::columnar::ScalarValue::Decimal128 { value, scale, .. } => {
                if scale == 0 {
                    Some(SqlChkVal::Int(value))
                } else {
                    Some(SqlChkVal::Float(
                        (value as f64) / libm::pow(10.0, f64::from(scale)),
                    ))
                }
            }
            crate::model::columnar::ScalarValue::Utf8(s) => Some(SqlChkVal::Str(s)),
            _ => None,
        }
    })
}

const MAX_SQL_CHK_DEPTH: usize = 64;

struct SqlChkParser<'a> {
    src: &'a str,
    s: &'a [u8],
    i: usize,
    depth: usize,
    lookup: &'a dyn Fn(&str) -> Option<SqlChkVal>,
}

impl<'a> SqlChkParser<'a> {
    fn ws(&mut self) {
        while self.i < self.s.len() && self.s[self.i].is_ascii_whitespace() {
            self.i += 1;
        }
    }
    fn eat_kw(&mut self, kw: &str) -> bool {
        self.ws();
        let rem = &self.s[self.i..];
        if rem.len() >= kw.len()
            && rem[..kw.len()].eq_ignore_ascii_case(kw.as_bytes())
            && !rem
                .get(kw.len())
                .is_some_and(|&c| c.is_ascii_alphanumeric() || c == b'_')
        {
            self.i += kw.len();
            true
        } else {
            false
        }
    }
    fn eat_op(&mut self, op: &[u8]) -> bool {
        self.ws();
        if self.s[self.i..].starts_with(op) {
            self.i += op.len();
            true
        } else {
            false
        }
    }
    fn parse_or(&mut self) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH {
            return None;
        }
        self.depth += 1;
        let res = (|| {
            let mut lhs = self.parse_and()?;
            while self.eat_kw("OR") {
                let rhs = self.parse_and()?;
                lhs = match (lhs, rhs) {
                    (SqlChkVal::Bool(true), _) | (_, SqlChkVal::Bool(true)) => {
                        SqlChkVal::Bool(true)
                    }
                    (SqlChkVal::Bool(false), SqlChkVal::Bool(false)) => SqlChkVal::Bool(false),
                    _ => SqlChkVal::Null,
                };
            }
            Some(lhs)
        })();
        self.depth -= 1;
        res
    }
    fn parse_and(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_not()?;
        while self.eat_kw("AND") {
            let rhs = self.parse_not()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Bool(false), _) | (_, SqlChkVal::Bool(false)) => SqlChkVal::Bool(false),
                (SqlChkVal::Bool(true), SqlChkVal::Bool(true)) => SqlChkVal::Bool(true),
                _ => SqlChkVal::Null,
            };
        }
        Some(lhs)
    }
    fn parse_not(&mut self) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH {
            return None;
        }
        if self.eat_kw("NOT") {
            self.depth += 1;
            let inner = self.parse_not();
            self.depth -= 1;
            return Some(match inner? {
                SqlChkVal::Bool(b) => SqlChkVal::Bool(!b),
                SqlChkVal::Null => SqlChkVal::Null,
                _ => return None,
            });
        }
        self.parse_cmp()
    }
    fn parse_cmp(&mut self) -> Option<SqlChkVal> {
        let lhs = self.parse_bitor()?;
        if self.eat_kw("IS") {
            let neg = self.eat_kw("NOT");
            if self.eat_kw("NULL") {
                let is_null = matches!(lhs, SqlChkVal::Null);
                return Some(SqlChkVal::Bool(if neg { !is_null } else { is_null }));
            }
            if self.eat_kw("TRUE") {
                return match lhs {
                    SqlChkVal::Bool(b) => Some(SqlChkVal::Bool(if neg { !b } else { b })),
                    SqlChkVal::Null => Some(SqlChkVal::Bool(neg)),
                    _ => None,
                };
            }
            if self.eat_kw("FALSE") {
                return match lhs {
                    SqlChkVal::Bool(b) => Some(SqlChkVal::Bool(if neg { b } else { !b })),
                    SqlChkVal::Null => Some(SqlChkVal::Bool(neg)),
                    _ => None,
                };
            }
            return None;
        }
        let save = self.i;
        let neg = self.eat_kw("NOT");
        if self.eat_kw("IN") {
            if !self.eat_op(b"(") {
                return None;
            }
            let mut saw_null = false;
            let mut matched = false;
            if !self.eat_op(b")") {
                loop {
                    let elem = self.parse_bitor()?;
                    match Self::eval_cmp_vals("=", &lhs, &elem)? {
                        SqlChkVal::Bool(true) => matched = true,
                        SqlChkVal::Null => saw_null = true,
                        _ => {}
                    }
                    if self.eat_op(b",") {
                        continue;
                    }
                    if !self.eat_op(b")") {
                        return None;
                    }
                    break;
                }
            }
            let res = if matched {
                SqlChkVal::Bool(!neg)
            } else if saw_null || matches!(lhs, SqlChkVal::Null) {
                SqlChkVal::Null
            } else {
                SqlChkVal::Bool(neg)
            };
            return Some(res);
        }
        if self.eat_kw("BETWEEN") {
            let lo = self.parse_bitor()?;
            if !self.eat_kw("AND") {
                return None;
            }
            let hi = self.parse_bitor()?;
            let ge = Self::eval_cmp_vals(">=", &lhs, &lo)?;
            let le = Self::eval_cmp_vals("<=", &lhs, &hi)?;
            let inside = match (ge, le) {
                (SqlChkVal::Bool(false), _) | (_, SqlChkVal::Bool(false)) => SqlChkVal::Bool(false),
                (SqlChkVal::Bool(true), SqlChkVal::Bool(true)) => SqlChkVal::Bool(true),
                _ => SqlChkVal::Null,
            };
            return Some(match inside {
                SqlChkVal::Bool(b) => SqlChkVal::Bool(if neg { !b } else { b }),
                SqlChkVal::Null => SqlChkVal::Null,
                _ => return None,
            });
        }
        let is_like = self.eat_kw("LIKE");
        let is_ilike = !is_like && self.eat_kw("ILIKE");
        if is_like || is_ilike {
            let pat = self.parse_bitor()?;
            let esc = if self.eat_kw("ESCAPE") {
                match self.parse_bitor()? {
                    SqlChkVal::Str(s) if s.chars().count() == 1 => s.chars().next(),
                    SqlChkVal::Null => return Some(SqlChkVal::Null),
                    _ => return None,
                }
            } else {
                None
            };
            return match (lhs, pat) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => Some(SqlChkVal::Null),
                (SqlChkVal::Str(s), SqlChkVal::Str(p)) => {
                    let m = sql_chk_like(&s, &p, esc, is_ilike);
                    Some(SqlChkVal::Bool(if neg { !m } else { m }))
                }
                _ => None,
            };
        }
        if neg {
            self.i = save;
            return Some(lhs);
        }
        let op = if self.eat_op(b"<=") {
            "<="
        } else if self.eat_op(b">=") {
            ">="
        } else if self.eat_op(b"<>") || self.eat_op(b"!=") {
            "!="
        } else if self.eat_op(b"=") {
            "="
        } else if self.eat_op(b"<") {
            "<"
        } else if self.eat_op(b">") {
            ">"
        } else {
            return Some(lhs);
        };
        let rhs = self.parse_bitor()?;
        Self::eval_cmp_vals(op, &lhs, &rhs)
    }
    fn eval_cmp_vals(op: &str, lhs: &SqlChkVal, rhs: &SqlChkVal) -> Option<SqlChkVal> {
        let res = match (lhs, rhs) {
            (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => return Some(SqlChkVal::Null),
            (SqlChkVal::Int(a), SqlChkVal::Int(b)) => match op {
                "=" => a == b,
                "!=" => a != b,
                "<" => a < b,
                "<=" => a <= b,
                ">" => a > b,
                ">=" => a >= b,
                _ => return None,
            },
            (SqlChkVal::Float(a), SqlChkVal::Float(b)) => Self::cmp_f64(op, *a, *b)?,
            (SqlChkVal::Int(a), SqlChkVal::Float(b)) => Self::cmp_f64(op, *a as f64, *b)?,
            (SqlChkVal::Float(a), SqlChkVal::Int(b)) => Self::cmp_f64(op, *a, *b as f64)?,
            (SqlChkVal::Str(a), SqlChkVal::Str(b)) => match op {
                "=" => a == b,
                "!=" => a != b,
                "<" => a < b,
                "<=" => a <= b,
                ">" => a > b,
                ">=" => a >= b,
                _ => return None,
            },
            (SqlChkVal::Bool(a), SqlChkVal::Bool(b)) => match op {
                "=" => a == b,
                "!=" => a != b,
                _ => return None,
            },
            _ => return None,
        };
        Some(SqlChkVal::Bool(res))
    }
    fn cmp_f64(op: &str, a: f64, b: f64) -> Option<bool> {
        Some(match op {
            "=" => a == b,
            "!=" => a != b,
            "<" => a < b,
            "<=" => a <= b,
            ">" => a > b,
            ">=" => a >= b,
            _ => return None,
        })
    }
    fn parse_bitor(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_bitxor()?;
        loop {
            self.ws();
            // Do not consume `||` string concatenation here.
            if self.s.get(self.i) == Some(&b'|') && self.s.get(self.i + 1) != Some(&b'|') {
                self.i += 1;
            } else {
                break;
            }
            let rhs = self.parse_bitxor()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => SqlChkVal::Null,
                (SqlChkVal::Int(a), SqlChkVal::Int(b)) => SqlChkVal::Int(a | b),
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn parse_bitxor(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_bitand()?;
        while self.eat_op(b"^") {
            let rhs = self.parse_bitand()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => SqlChkVal::Null,
                (SqlChkVal::Int(a), SqlChkVal::Int(b)) => SqlChkVal::Int(a ^ b),
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn parse_bitand(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_shift()?;
        while self.eat_op(b"&") {
            let rhs = self.parse_shift()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => SqlChkVal::Null,
                (SqlChkVal::Int(a), SqlChkVal::Int(b)) => SqlChkVal::Int(a & b),
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn parse_shift(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_add()?;
        loop {
            let is_shl = self.eat_op(b"<<");
            let is_shr = !is_shl && self.eat_op(b">>");
            if !is_shl && !is_shr {
                break;
            }
            let rhs = self.parse_add()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => SqlChkVal::Null,
                (SqlChkVal::Int(a), SqlChkVal::Int(b)) => {
                    let sh = u32::try_from(b).ok().filter(|&n| n < 128)?;
                    SqlChkVal::Int(if is_shl { a << sh } else { a >> sh })
                }
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn parse_add(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_mul()?;
        loop {
            let op = if self.eat_op(b"||") {
                b'|'
            } else if self.eat_op(b"+") {
                b'+'
            } else if self.eat_op(b"-") {
                b'-'
            } else {
                break;
            };
            let rhs = self.parse_mul()?;
            lhs = match (op, lhs, rhs) {
                (_, SqlChkVal::Null, _) | (_, _, SqlChkVal::Null) => SqlChkVal::Null,
                (b'|', SqlChkVal::Str(mut a), SqlChkVal::Str(b)) => {
                    a.push_str(&b);
                    SqlChkVal::Str(a)
                }
                (b'+' | b'-', SqlChkVal::Int(a), SqlChkVal::Int(b)) => {
                    SqlChkVal::Int(if op == b'+' {
                        a.checked_add(b)?
                    } else {
                        a.checked_sub(b)?
                    })
                }
                (b'+' | b'-', SqlChkVal::Float(a), SqlChkVal::Float(b)) => {
                    SqlChkVal::Float(if op == b'+' { a + b } else { a - b })
                }
                (b'+' | b'-', SqlChkVal::Int(a), SqlChkVal::Float(b)) => {
                    SqlChkVal::Float(if op == b'+' {
                        a as f64 + b
                    } else {
                        a as f64 - b
                    })
                }
                (b'+' | b'-', SqlChkVal::Float(a), SqlChkVal::Int(b)) => {
                    SqlChkVal::Float(if op == b'+' {
                        a + b as f64
                    } else {
                        a - b as f64
                    })
                }
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn parse_mul(&mut self) -> Option<SqlChkVal> {
        let mut lhs = self.parse_atom()?;
        loop {
            let op = if self.eat_op(b"*") {
                b'*'
            } else if self.eat_op(b"/") {
                b'/'
            } else if self.eat_op(b"%") {
                b'%'
            } else {
                break;
            };
            let rhs = self.parse_atom()?;
            lhs = match (lhs, rhs) {
                (SqlChkVal::Null, _) | (_, SqlChkVal::Null) => SqlChkVal::Null,
                (SqlChkVal::Int(a), SqlChkVal::Int(b)) => match op {
                    b'*' => SqlChkVal::Int(a.checked_mul(b)?),
                    b'/' if b != 0 => SqlChkVal::Int(a.checked_div(b)?),
                    b'%' if b != 0 => SqlChkVal::Int(a.checked_rem(b)?),
                    _ => return None,
                },
                (SqlChkVal::Float(a), SqlChkVal::Float(b)) => Self::mul_f64(op, a, b)?,
                (SqlChkVal::Int(a), SqlChkVal::Float(b)) => Self::mul_f64(op, a as f64, b)?,
                (SqlChkVal::Float(a), SqlChkVal::Int(b)) => Self::mul_f64(op, a, b as f64)?,
                _ => return None,
            };
        }
        Some(lhs)
    }
    fn mul_f64(op: u8, a: f64, b: f64) -> Option<SqlChkVal> {
        Some(SqlChkVal::Float(match op {
            b'*' => a * b,
            b'/' if b != 0.0 => a / b,
            b'%' if b != 0.0 => a % b,
            _ => return None,
        }))
    }
    fn parse_atom(&mut self) -> Option<SqlChkVal> {
        let mut val = self.parse_primary()?;
        while self.eat_op(b"::") {
            let ty_name = self.parse_sql_type_name()?;
            val = eval_sql_chk_cast(&val, &ty_name, false)?;
        }
        Some(val)
    }
    fn parse_primary(&mut self) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH {
            return None;
        }
        self.ws();
        if self.i >= self.s.len() {
            return None;
        }
        if self.eat_kw("CASE") {
            return self.parse_case();
        }
        if self.eat_op(b"(") {
            let v = self.parse_or()?;
            if !self.eat_op(b")") {
                return None;
            }
            return Some(v);
        }
        if self.eat_op(b"-") {
            self.depth += 1;
            let inner = self.parse_atom();
            self.depth -= 1;
            return match inner? {
                SqlChkVal::Int(n) => Some(SqlChkVal::Int(n.checked_neg()?)),
                SqlChkVal::Float(n) => Some(SqlChkVal::Float(-n)),
                SqlChkVal::Null => Some(SqlChkVal::Null),
                _ => None,
            };
        }
        if self.eat_op(b"+") {
            self.depth += 1;
            let inner = self.parse_atom();
            self.depth -= 1;
            return match inner? {
                v @ (SqlChkVal::Int(_) | SqlChkVal::Float(_) | SqlChkVal::Null) => Some(v),
                _ => None,
            };
        }
        if self.eat_op(b"~") {
            self.depth += 1;
            let inner = self.parse_atom();
            self.depth -= 1;
            return match inner? {
                SqlChkVal::Int(n) => Some(SqlChkVal::Int(!n)),
                SqlChkVal::Null => Some(SqlChkVal::Null),
                _ => None,
            };
        }
        if self.eat_kw("TRUE") {
            return Some(SqlChkVal::Bool(true));
        }
        if self.eat_kw("FALSE") {
            return Some(SqlChkVal::Bool(false));
        }
        if self.eat_kw("NULL") {
            return Some(SqlChkVal::Null);
        }
        let b = self.s[self.i];
        if b == b'\'' {
            self.i += 1;
            let mut out = String::new();
            let mut seg_start = self.i;
            while self.i < self.s.len() {
                if self.s[self.i] == b'\'' {
                    out.push_str(&self.src[seg_start..self.i]);
                    if self.s.get(self.i + 1) == Some(&b'\'') {
                        out.push('\'');
                        self.i += 2;
                        seg_start = self.i;
                        continue;
                    }
                    self.i += 1;
                    return Some(SqlChkVal::Str(out));
                }
                self.i += 1;
            }
            return None;
        }
        if b.is_ascii_digit() {
            let start = self.i;
            let mut is_float = false;
            while self.i < self.s.len() && self.s[self.i].is_ascii_digit() {
                self.i += 1;
            }
            if self.s.get(self.i) == Some(&b'.') {
                is_float = true;
                self.i += 1;
                while self.i < self.s.len() && self.s[self.i].is_ascii_digit() {
                    self.i += 1;
                }
            }
            if matches!(self.s.get(self.i), Some(b'e' | b'E')) {
                is_float = true;
                self.i += 1;
                if matches!(self.s.get(self.i), Some(b'+' | b'-')) {
                    self.i += 1;
                }
                let exp_start = self.i;
                while self.i < self.s.len() && self.s[self.i].is_ascii_digit() {
                    self.i += 1;
                }
                if self.i == exp_start {
                    return None;
                }
            }
            let num_s = &self.src[start..self.i];
            if !is_float && let Ok(iv) = num_s.parse::<i128>() {
                return Some(SqlChkVal::Int(iv));
            }
            return num_s.parse::<f64>().ok().map(SqlChkVal::Float);
        }
        if b == b'"' || b == b'`' {
            let q = b;
            self.i += 1;
            let start = self.i;
            while self.i < self.s.len() && self.s[self.i] != q {
                self.i += 1;
            }
            if self.i >= self.s.len() {
                return None;
            }
            let name = &self.src[start..self.i];
            self.i += 1;
            return (self.lookup)(name);
        }
        if b.is_ascii_alphabetic() || b == b'_' {
            let start = self.i;
            while self.i < self.s.len()
                && (self.s[self.i].is_ascii_alphanumeric() || self.s[self.i] == b'_')
            {
                self.i += 1;
            }
            let name = &self.src[start..self.i];
            self.ws();
            if self.s.get(self.i) == Some(&b'(') {
                if name.eq_ignore_ascii_case("CAST") || name.eq_ignore_ascii_case("TRY_CAST") {
                    return self.parse_cast_call(name.eq_ignore_ascii_case("TRY_CAST"));
                }
                return self.parse_fn_call(name);
            }
            return (self.lookup)(name);
        }
        None
    }
    fn parse_sql_type_name(&mut self) -> Option<String> {
        self.ws();
        let start = self.i;
        while self.i < self.s.len()
            && (self.s[self.i].is_ascii_alphanumeric() || self.s[self.i] == b'_')
        {
            self.i += 1;
        }
        if self.i == start {
            return None;
        }
        let mut ty = self.src[start..self.i].to_ascii_lowercase();
        // Consume multi-word SQL type names like `DOUBLE PRECISION` / `CHARACTER VARYING`.
        if ty == "double" {
            let _ = self.eat_kw("PRECISION");
        } else if ty == "character" && self.eat_kw("VARYING") {
            ty = String::from("varchar");
        }
        // Optional `(precision[, scale])` parameter suffix.
        if self.eat_op(b"(") {
            let mut depth = 1usize;
            while self.i < self.s.len() && depth > 0 {
                match self.s[self.i] {
                    b'(' => depth += 1,
                    b')' => depth -= 1,
                    _ => {}
                }
                self.i += 1;
            }
            if depth != 0 {
                return None;
            }
        }
        Some(ty)
    }
    fn parse_cast_call(&mut self, try_cast: bool) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH || !self.eat_op(b"(") {
            return None;
        }
        self.depth += 1;
        let res = (|| {
            let val = self.parse_or()?;
            if !self.eat_kw("AS") {
                return None;
            }
            let ty_name = self.parse_sql_type_name()?;
            if !self.eat_op(b")") {
                return None;
            }
            eval_sql_chk_cast(&val, &ty_name, try_cast)
        })();
        self.depth -= 1;
        res
    }
    fn parse_case(&mut self) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH {
            return None;
        }
        self.depth += 1;
        let res = (|| {
            let save = self.i;
            let operand = if self.eat_kw("WHEN") {
                self.i = save;
                None
            } else {
                Some(self.parse_or()?)
            };
            let mut result: Option<SqlChkVal> = None;
            while self.eat_kw("WHEN") {
                let cond_or_val = self.parse_or()?;
                if !self.eat_kw("THEN") {
                    return None;
                }
                let then_val = self.parse_or()?;
                if result.is_none() {
                    let matched = match &operand {
                        Some(op) => matches!(
                            Self::eval_cmp_vals("=", op, &cond_or_val),
                            Some(SqlChkVal::Bool(true))
                        ),
                        None => matches!(cond_or_val, SqlChkVal::Bool(true)),
                    };
                    if matched {
                        result = Some(then_val);
                    }
                }
            }
            let else_val = if self.eat_kw("ELSE") {
                self.parse_or()?
            } else {
                SqlChkVal::Null
            };
            if !self.eat_kw("END") {
                return None;
            }
            Some(result.unwrap_or(else_val))
        })();
        self.depth -= 1;
        res
    }
    fn parse_fn_call(&mut self, name: &str) -> Option<SqlChkVal> {
        if self.depth >= MAX_SQL_CHK_DEPTH || !self.eat_op(b"(") {
            return None;
        }
        self.depth += 1;
        let args = (|| {
            let mut out = Vec::new();
            if !self.eat_op(b")") {
                loop {
                    out.push(self.parse_or()?);
                    if self.eat_op(b",") {
                        continue;
                    }
                    if !self.eat_op(b")") {
                        return None;
                    }
                    break;
                }
            }
            Some(out)
        })();
        self.depth -= 1;
        let args = args?;
        eval_sql_chk_fn(name, &args)
    }
}

fn eval_sql_chk_fn(name: &str, args: &[SqlChkVal]) -> Option<SqlChkVal> {
    let lname = name.to_ascii_lowercase();
    match lname.as_str() {
        "coalesce" if !args.is_empty() => {
            for a in args {
                if !matches!(a, SqlChkVal::Null) {
                    return Some(a.clone());
                }
            }
            Some(SqlChkVal::Null)
        }
        "ifnull" | "nvl" if args.len() == 2 => {
            if !matches!(args[0], SqlChkVal::Null) {
                Some(args[0].clone())
            } else {
                Some(args[1].clone())
            }
        }
        "if" if args.len() == 3 => match args[0] {
            SqlChkVal::Bool(true) => Some(args[1].clone()),
            SqlChkVal::Bool(false) | SqlChkVal::Null => Some(args[2].clone()),
            _ => None,
        },
        "nullif" if args.len() == 2 => {
            if matches!(args[0], SqlChkVal::Null) {
                return Some(SqlChkVal::Null);
            }
            if matches!(
                SqlChkParser::eval_cmp_vals("=", &args[0], &args[1]),
                Some(SqlChkVal::Bool(true))
            ) {
                Some(SqlChkVal::Null)
            } else {
                Some(args[0].clone())
            }
        }
        "concat" => {
            let mut out = String::new();
            for a in args {
                match a {
                    SqlChkVal::Null => {}
                    SqlChkVal::Str(s) => out.push_str(s),
                    SqlChkVal::Int(n) => {
                        let _ = write!(out, "{n}");
                    }
                    SqlChkVal::Float(f) => {
                        let _ = write!(out, "{f}");
                    }
                    SqlChkVal::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
                }
            }
            Some(SqlChkVal::Str(out))
        }
        _ => {
            // Validate recognized function name and arity BEFORE propagating NULL, so
            // unrecognized non-strict SQL functions (e.g. IFNULL/NVL) stay opaque (`None`).
            let arity_ok = match lname.as_str() {
                "length" | "char_length" | "character_length" | "len" | "octet_length"
                | "byte_length" | "lower" | "upper" | "abs" | "floor" | "ceil" | "ceiling"
                | "trunc" | "round" => args.len() == 1,
                "trim" | "ltrim" | "rtrim" => matches!(args.len(), 1 | 2),
                "substr" | "substring" => matches!(args.len(), 2 | 3),
                "left" | "right" | "starts_with" | "ends_with" | "contains" | "instr"
                | "strpos" | "mod" | "pow" | "power" => args.len() == 2,
                "replace" => args.len() == 3,
                _ => false,
            };
            if !arity_ok {
                return None;
            }
            if args.iter().any(|a| matches!(a, SqlChkVal::Null)) {
                return Some(SqlChkVal::Null);
            }
            match (lname.as_str(), args) {
                ("length" | "char_length" | "character_length" | "len", [SqlChkVal::Str(s)]) => {
                    Some(SqlChkVal::Int(s.chars().count() as i128))
                }
                ("octet_length" | "byte_length", [SqlChkVal::Str(s)]) => {
                    Some(SqlChkVal::Int(s.len() as i128))
                }
                ("lower", [SqlChkVal::Str(s)]) => Some(SqlChkVal::Str(s.to_lowercase())),
                ("upper", [SqlChkVal::Str(s)]) => Some(SqlChkVal::Str(s.to_uppercase())),
                ("trim", [SqlChkVal::Str(s)]) => Some(SqlChkVal::Str(String::from(s.trim()))),
                ("ltrim", [SqlChkVal::Str(s)]) => {
                    Some(SqlChkVal::Str(String::from(s.trim_start())))
                }
                ("rtrim", [SqlChkVal::Str(s)]) => Some(SqlChkVal::Str(String::from(s.trim_end()))),
                ("trim", [SqlChkVal::Str(s), SqlChkVal::Str(cs)]) => Some(SqlChkVal::Str(
                    String::from(s.trim_matches(|c| cs.contains(c))),
                )),
                ("ltrim", [SqlChkVal::Str(s), SqlChkVal::Str(cs)]) => Some(SqlChkVal::Str(
                    String::from(s.trim_start_matches(|c| cs.contains(c))),
                )),
                ("rtrim", [SqlChkVal::Str(s), SqlChkVal::Str(cs)]) => Some(SqlChkVal::Str(
                    String::from(s.trim_end_matches(|c| cs.contains(c))),
                )),
                ("substr" | "substring", [SqlChkVal::Str(s), SqlChkVal::Int(pos)]) => {
                    Some(SqlChkVal::Str(sql_chk_substr(s, *pos, None)))
                }
                (
                    "substr" | "substring",
                    [SqlChkVal::Str(s), SqlChkVal::Int(pos), SqlChkVal::Int(len)],
                ) => Some(SqlChkVal::Str(sql_chk_substr(s, *pos, Some(*len)))),
                ("left", [SqlChkVal::Str(s), SqlChkVal::Int(n)]) => {
                    let take = usize::try_from((*n).max(0)).unwrap_or(usize::MAX);
                    Some(SqlChkVal::Str(s.chars().take(take).collect()))
                }
                ("right", [SqlChkVal::Str(s), SqlChkVal::Int(n)]) => {
                    let chars: Vec<char> = s.chars().collect();
                    let take = usize::try_from((*n).max(0)).unwrap_or(usize::MAX);
                    let start = chars.len().saturating_sub(take);
                    Some(SqlChkVal::Str(chars[start..].iter().collect()))
                }
                ("starts_with", [SqlChkVal::Str(s), SqlChkVal::Str(p)]) => {
                    Some(SqlChkVal::Bool(s.starts_with(p.as_str())))
                }
                ("ends_with", [SqlChkVal::Str(s), SqlChkVal::Str(p)]) => {
                    Some(SqlChkVal::Bool(s.ends_with(p.as_str())))
                }
                ("contains", [SqlChkVal::Str(s), SqlChkVal::Str(p)]) => {
                    Some(SqlChkVal::Bool(s.contains(p.as_str())))
                }
                ("instr" | "strpos", [SqlChkVal::Str(h), SqlChkVal::Str(n)]) => {
                    let pos = h
                        .find(n.as_str())
                        .map_or(0, |b| h[..b].chars().count() as i128 + 1);
                    Some(SqlChkVal::Int(pos))
                }
                ("replace", [SqlChkVal::Str(s), SqlChkVal::Str(from), SqlChkVal::Str(to)]) => {
                    Some(SqlChkVal::Str(s.replace(from.as_str(), to.as_str())))
                }
                ("abs", [SqlChkVal::Int(n)]) => n.checked_abs().map(SqlChkVal::Int),
                ("abs", [SqlChkVal::Float(f)]) => Some(SqlChkVal::Float(f.abs())),
                ("floor", [SqlChkVal::Int(n)]) => Some(SqlChkVal::Int(*n)),
                ("floor", [SqlChkVal::Float(f)]) => Some(SqlChkVal::Float(libm::floor(*f))),
                ("ceil" | "ceiling", [SqlChkVal::Int(n)]) => Some(SqlChkVal::Int(*n)),
                ("ceil" | "ceiling", [SqlChkVal::Float(f)]) => {
                    Some(SqlChkVal::Float(libm::ceil(*f)))
                }
                ("trunc", [SqlChkVal::Int(n)]) => Some(SqlChkVal::Int(*n)),
                ("trunc", [SqlChkVal::Float(f)]) => Some(SqlChkVal::Float(libm::trunc(*f))),
                ("round", [SqlChkVal::Int(n)]) => Some(SqlChkVal::Int(*n)),
                ("round", [SqlChkVal::Float(f)]) => Some(SqlChkVal::Float(libm::round(*f))),
                ("mod", [SqlChkVal::Int(a), SqlChkVal::Int(b)]) if *b != 0 => {
                    a.checked_rem(*b).map(SqlChkVal::Int)
                }
                ("mod", [SqlChkVal::Float(a), SqlChkVal::Float(b)]) if *b != 0.0 => {
                    Some(SqlChkVal::Float(*a % *b))
                }
                ("mod", [SqlChkVal::Int(a), SqlChkVal::Float(b)]) if *b != 0.0 => {
                    Some(SqlChkVal::Float((*a as f64) % *b))
                }
                ("mod", [SqlChkVal::Float(a), SqlChkVal::Int(b)]) if *b != 0 => {
                    Some(SqlChkVal::Float(*a % (*b as f64)))
                }
                ("pow" | "power", [a, b]) => {
                    let fa = match *a {
                        SqlChkVal::Int(n) => n as f64,
                        SqlChkVal::Float(f) => f,
                        _ => return None,
                    };
                    let fb = match *b {
                        SqlChkVal::Int(n) => n as f64,
                        SqlChkVal::Float(f) => f,
                        _ => return None,
                    };
                    Some(SqlChkVal::Float(libm::pow(fa, fb)))
                }
                _ => None,
            }
        }
    }
}

fn eval_sql_chk_cast(val: &SqlChkVal, ty_name: &str, try_cast: bool) -> Option<SqlChkVal> {
    if matches!(val, SqlChkVal::Null) {
        return Some(SqlChkVal::Null);
    }
    let fail = || {
        if try_cast {
            Some(SqlChkVal::Null)
        } else {
            None
        }
    };
    match ty_name {
        "text" | "varchar" | "char" | "character" | "string" | "clob" => {
            let s = match val {
                SqlChkVal::Str(s) => s.clone(),
                SqlChkVal::Int(n) => format!("{n}"),
                SqlChkVal::Float(f) => format!("{f}"),
                SqlChkVal::Bool(b) => String::from(if *b { "true" } else { "false" }),
                SqlChkVal::Null => unreachable!(),
            };
            Some(SqlChkVal::Str(s))
        }
        "int" | "integer" | "bigint" | "smallint" | "tinyint" | "int2" | "int4" | "int8" => {
            match val {
                SqlChkVal::Int(n) => Some(SqlChkVal::Int(*n)),
                SqlChkVal::Float(f) if f.is_finite() => {
                    Some(SqlChkVal::Int(libm::trunc(*f) as i128))
                }
                SqlChkVal::Bool(b) => Some(SqlChkVal::Int(i128::from(*b))),
                SqlChkVal::Str(s) => match s.trim().parse::<i128>() {
                    Ok(n) => Some(SqlChkVal::Int(n)),
                    Err(_) => fail(),
                },
                _ => fail(),
            }
        }
        "double" | "float" | "real" | "numeric" | "decimal" | "float4" | "float8" => match val {
            SqlChkVal::Float(f) => Some(SqlChkVal::Float(*f)),
            SqlChkVal::Int(n) => Some(SqlChkVal::Float(*n as f64)),
            SqlChkVal::Bool(b) => Some(SqlChkVal::Float(if *b { 1.0 } else { 0.0 })),
            SqlChkVal::Str(s) => match s.trim().parse::<f64>() {
                Ok(f) => Some(SqlChkVal::Float(f)),
                Err(_) => fail(),
            },
            SqlChkVal::Null => unreachable!(),
        },
        "bool" | "boolean" => match val {
            SqlChkVal::Bool(b) => Some(SqlChkVal::Bool(*b)),
            SqlChkVal::Int(n) => Some(SqlChkVal::Bool(*n != 0)),
            SqlChkVal::Str(s) => match s.trim().to_ascii_lowercase().as_str() {
                "true" | "t" | "1" | "yes" => Some(SqlChkVal::Bool(true)),
                "false" | "f" | "0" | "no" => Some(SqlChkVal::Bool(false)),
                _ => fail(),
            },
            _ => fail(),
        },
        _ => None,
    }
}

fn sql_chk_substr(s: &str, pos: i128, len: Option<i128>) -> String {
    let chars: Vec<char> = s.chars().collect();
    let total = chars.len() as i128;
    // Standard SQLite/Postgres/DuckDB 1-based substr indexing.
    let mut start = if pos > 0 {
        pos - 1
    } else if pos < 0 {
        total.saturating_add(pos)
    } else {
        -1
    };
    let mut take = match len {
        Some(l) if l <= 0 => return String::new(),
        Some(l) => l,
        None => total,
    };
    if start < 0 {
        if len.is_some() {
            take = take.saturating_add(start);
        }
        start = 0;
    }
    if take <= 0 || start >= total {
        return String::new();
    }
    let st = start as usize;
    let end = start.saturating_add(take).min(total) as usize;
    chars[st..end].iter().collect()
}

fn sql_chk_like(text: &str, pat: &str, escape: Option<char>, ci: bool) -> bool {
    let t: Vec<char> = if ci {
        text.to_lowercase().chars().collect()
    } else {
        text.chars().collect()
    };
    let p_src: Vec<char> = if ci {
        pat.to_lowercase().chars().collect()
    } else {
        pat.chars().collect()
    };
    let escape = escape.map(|c| {
        if ci {
            c.to_lowercase().next().unwrap_or(c)
        } else {
            c
        }
    });
    let mut p: Vec<(bool, char)> = Vec::with_capacity(p_src.len());
    let mut i = 0;
    while i < p_src.len() {
        if escape == Some(p_src[i]) && i + 1 < p_src.len() {
            p.push((true, p_src[i + 1]));
            i += 2;
        } else {
            p.push((false, p_src[i]));
            i += 1;
        }
    }
    let (mut ti, mut pi) = (0usize, 0usize);
    let (mut star_pi, mut star_ti) = (None::<usize>, 0usize);
    while ti < t.len() {
        if pi < p.len() && !p[pi].0 && p[pi].1 == '%' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if pi < p.len() && ((!p[pi].0 && p[pi].1 == '_') || p[pi].1 == t[ti]) {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }
    while pi < p.len() && !p[pi].0 && p[pi].1 == '%' {
        pi += 1;
    }
    pi == p.len()
}

fn eval_sql_check_with(expr: &str, lookup: &dyn Fn(&str) -> Option<SqlChkVal>) -> Option<bool> {
    let mut p = SqlChkParser {
        src: expr,
        s: expr.as_bytes(),
        i: 0,
        depth: 0,
        lookup,
    };
    let val = p.parse_or()?;
    p.ws();
    if p.i != p.s.len() {
        return None;
    }
    match val {
        SqlChkVal::Bool(b) => Some(b),
        SqlChkVal::Null => Some(true), // SQL CHECK passes on UNKNOWN/NULL
        _ => None,
    }
}

#[cfg(test)]
mod tests;
