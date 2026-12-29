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
    SchemaType, StrSpec, StringFormat, SymbolId, WhiteSpaceMode, hash_decimal_parts, node_flags,
    normalize_pattern, push_json_pointer_seg, splitmix64, splitmix64_bytes,
};

#[cfg(feature = "__columnar")]
use super::ir::ObjectSpec;

#[cfg(feature = "fmt-xml")]
use super::ir::{
    CounterOp, CountingAutomaton, GlushkovMatch, XsdAttrUseKind, XsdComplexSpec, XsdContentModel,
    XsdProcessContents, XsdSimpleVariety,
};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{
    ColumnData, ColumnVector, DictKeys, LogicalType, ScalarValue, ValidityBitmap, VectorBatch,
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
        use crate::model::write::write_json_escaped_str_sink;
        let mut out = String::from("{\"valid\":");
        out.push_str(if self.valid { "true" } else { "false" });
        out.push_str(",\"truncated\":");
        out.push_str(if self.truncated { "true" } else { "false" });
        out.push_str(",\"errors\":[");
        for (i, d) in self.details.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            let msg = self
                .result
                .findings
                .get(i)
                .map_or(d.rule_id, |f| f.message.as_str());
            out.push_str("{\"pointer\":");
            write_json_escaped_str_sink(d.instance_path.as_bytes(), false, &mut out);
            out.push_str(",\"message\":");
            write_json_escaped_str_sink(msg.as_bytes(), false, &mut out);
            out.push('}');
        }
        out.push_str("]}");
        out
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
    fn err(&mut self, rule: &'static str, nid: SchemaNodeId, span: Span, msg: &str) {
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
            line: None,
            column: None,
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

#[cfg(feature = "schema-tools")]
pub(crate) fn validate_json_node(
    doc: &SchemaDoc,
    root: SchemaNodeId,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_json_node_with_cancel(doc, root, src, opts, scratch, None)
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
    if can_stream_node(doc, root) {
        return validate_json_tier1(doc, root, src, opts, scratch, cancel);
    }
    let po = ParseOptions {
        max_depth: opts.max_depth.max(1),
        ..ParseOptions::default()
    };
    match json::build_with_options_capped(src, po, opts.max_nodes) {
        Ok(tape) => validate_tape_node(doc, root, &tape, 0, opts, scratch, 0, "", cancel),
        Err(e) if opts.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded => {
            max_nodes_err(
                opts,
                "json",
                usize::try_from(e.offset).unwrap_or(usize::MAX),
                ExecTier::Tier2TapeVec,
            )
        }
        Err(e) if e.kind == ParseErrorKind::DepthExceeded => {
            let mut d = Diag::new(opts, "json");
            d.truncated = true;
            let off = usize::try_from(e.offset).unwrap_or(usize::MAX);
            d.err("max-depth", Id::NONE, Some((off, 1)), "max depth exceeded");
            d.finish(ExecTier::Tier2TapeVec, ValidationStats::default())
        }
        Err(e) => syntax_err(
            opts,
            "json",
            usize::try_from(e.offset).unwrap_or(usize::MAX),
            &format!("JSON syntax error: {e}"),
        ),
    }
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
        return max_nodes_err(opts, "tape", 0, ExecTier::Tier2TapeVec);
    }
    validate_tape_node(doc, doc.root, tape, 0, opts, scratch, 0, "", cancel)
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

#[cfg(all(feature = "schema-tools", feature = "fmt-xml"))]
pub(crate) fn validate_xml_node(
    doc: &SchemaDoc,
    root: SchemaNodeId,
    src: &[u8],
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_xml_node_with_cancel(doc, root, src, opts, scratch, None)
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
    match crate::formats::xml::parse_xml_to_tape_with_limits_offset(
        effective,
        opts.max_depth.max(1),
        opts.max_nodes,
    ) {
        Ok((tape, _)) if tape.nodes().is_empty() => empty_tape_err(opts, "xml", root),
        Ok((tape, _)) => validate_tape_node(doc, root, &tape, 0, opts, scratch, 0, "", cancel),
        Err((
            crate::model::diag::EditError::Limit(crate::model::diag::CstLimitError::DepthExceeded),
            off,
        )) => {
            let mut d = Diag::new(opts, "xml");
            d.truncated = true;
            d.err("max-depth", Id::NONE, Some((off, 1)), "max depth exceeded");
            d.finish(ExecTier::Tier2TapeVec, ValidationStats::default())
        }
        Err((
            crate::model::diag::EditError::Limit(
                crate::model::diag::CstLimitError::NodeLimitExceeded,
            ),
            off,
        )) if opts.max_nodes.is_some() => max_nodes_err(opts, "xml", off, ExecTier::Tier2TapeVec),
        Err((e, off)) => syntax_err(opts, "xml", off, &format!("XML syntax error: {e:?}")),
    }
}

/// Validates a columnar [`VectorBatch`] against a compiled [`SchemaDoc`].
#[cfg(feature = "__columnar")]
#[must_use]
pub fn validate_batch(
    doc: &SchemaDoc,
    batch: &VectorBatch<'_>,
    opts: &ValidateOptions,
    scratch: &mut ValidateScratch,
) -> ValidationReport {
    validate_batch_impl(doc, batch, None, opts, scratch, None)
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
    validate_batch_impl(doc, batch, Some(col_names), opts, scratch, cancel)
}
fn syntax_err(opts: &Opts, fmt: &'static str, off: usize, msg: &str) -> Rep {
    let mut d = Diag::new(opts, fmt);
    d.err("syntax", Id::NONE, Some((off, 1)), msg);
    d.finish(ExecTier::Tier1Stream, ValidationStats::default())
}

fn max_nodes_err(opts: &Opts, fmt: &'static str, off: usize, tier: ExecTier) -> Rep {
    let mut d = Diag::new(opts, fmt);
    d.truncated = true;
    d.err(
        "max-nodes",
        Id::NONE,
        Some((off, 1)),
        "node count exceeds max_nodes limit",
    );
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
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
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
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
            return false;
        }
        self.diag.truncated = true;
        let prev = self.diag.details.len();
        self.diag.err(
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
        self.diag.truncated = true;
        let prev = self.diag.details.len();
        self.diag
            .err("max-steps", SchemaNodeId::NONE, None, "step limit exceeded");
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
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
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
        let po = ParseOptions {
            max_depth: self.opts.max_depth.saturating_sub(self.frames.len()).max(1),
            ..ParseOptions::default()
        };
        let tape = match json::build_with_options_capped(sub, po, self.opts.max_nodes) {
            Ok(t) => t,
            Err(e)
                // Defense-in-depth if a spooled subtree hits the node cap independently of T1Sink.
                if self.opts.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded =>
            {
                let off = s0.saturating_add(usize::try_from(e.offset).unwrap_or(0));
                self.node_limit_overflow(off);
                return;
            }
            Err(e) if e.kind == ParseErrorKind::DepthExceeded => {
                self.diag.truncated = true;
                let off = s0.saturating_add(usize::try_from(e.offset).unwrap_or(0));
                let prev = self.diag.details.len();
                self.diag
                    .err("max-depth", sid, Some((off, 1)), "max depth exceeded");
                self.patch_paths(prev);
                return;
            }
            Err(e) => {
                self.diag.truncated = true;
                let off = s0.saturating_add(usize::try_from(e.offset).unwrap_or(0));
                let prev = self.diag.details.len();
                self.diag.err(
                    "syntax",
                    sid,
                    Some((off, 1)),
                    &format!("JSON syntax error in spooled subtree: {e}"),
                );
                self.patch_paths(prev);
                return;
            }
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
    fn finish_unique_large_or_container(
        &mut self,
        arr_sid: Id,
        uq: UniqueArrState,
        close_off: usize,
    ) {
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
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
            let po = ParseOptions {
                max_depth: rem,
                ..ParseOptions::default()
            };
            let tape = match json::build_with_options_capped(sub, po, self.opts.max_nodes) {
                Ok(t) => t,
                Err(e)
                    // Defense-in-depth if uniqueItems tape rebuild hits the node cap independently.
                    if self.opts.max_nodes.is_some()
                        && e.kind == ParseErrorKind::NodeLimitExceeded =>
                {
                    let off = uq
                        .arr_start
                        .saturating_add(usize::try_from(e.offset).unwrap_or(0));
                    self.node_limit_overflow(off);
                    return;
                }
                Err(e) if e.kind == ParseErrorKind::DepthExceeded => {
                    self.diag.truncated = true;
                    self.err("max-depth", arr_sid, close_off);
                    return;
                }
                Err(e) => {
                    self.diag.truncated = true;
                    let off = uq
                        .arr_start
                        .saturating_add(usize::try_from(e.offset).unwrap_or(0));
                    let prev = self.diag.details.len();
                    self.diag.err(
                        "syntax",
                        arr_sid,
                        Some((off, 1)),
                        &format!("JSON syntax error: {e}"),
                    );
                    self.patch_paths(prev);
                    return;
                }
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
            if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
                self.diag.cancelled = true;
                self.diag.truncated = true;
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
            if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
                self.diag.cancelled = true;
                self.diag.truncated = true;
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
            if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
                self.diag.cancelled = true;
                self.diag.truncated = true;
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
            if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
                self.diag.cancelled = true;
                self.diag.truncated = true;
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
            sink.diag.truncated = true;
            sink.diag.err(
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
        F::QName => s.split_once(':').map_or_else(
            || valid_xml_name(s, false),
            |(p, l)| valid_xml_name(p, false) && valid_xml_name(l, false),
        ),
        F::XmlName => valid_xml_name(s, true),
        F::XmlNCName => valid_xml_name(s, false),
        F::XmlNMToken => !s.is_empty() && s.chars().all(xml_name_ch),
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
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) fn xml_name_start(c: char, col: bool) -> bool {
    (col && c == ':')
        || c == '_'
        || c.is_ascii_alphabetic()
        || matches!(c as u32,
        0xC0..=0xD6 | 0xD8..=0xF6 | 0xF8..=0x2FF | 0x370..=0x37D | 0x37F..=0x1FFF | 0x200C..=0x200D
        | 0x2070..=0x218F | 0x2C00..=0x2FEF | 0x3001..=0xD7FF | 0xF900..=0xFDCF | 0xFDF0..=0xFFFD | 0x10000..=0xEFFFF)
}
#[cfg_attr(not(feature = "fmt-xml"), allow(dead_code))]
pub(crate) fn xml_name_ch(c: char) -> bool {
    xml_name_start(c, true)
        || c.is_ascii_digit()
        || matches!(c, '-' | '.' | '\u{00B7}')
        || matches!(c as u32, 0x0300..=0x036F | 0x203F..=0x2040)
}
fn valid_xml_name(s: &str, col: bool) -> bool {
    let mut ch = s.chars();
    ch.next().is_some_and(|c| xml_name_start(c, col))
        && ch.all(|c| (col || c != ':') && xml_name_ch(c))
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
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
            return false;
        }
        if self.diag.truncated {
            return false;
        }
        if d > self.opts.max_depth {
            self.diag.truncated = true;
            self.diag.err("max-depth", sid, sp, "max depth exceeded");
            return false;
        }
        self.charge_step()
    }
    fn step(&mut self) -> bool {
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
            return false;
        }
        if self.diag.truncated {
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
        let n = *self.tape.nodes().get(i)?;
        Some((
            usize::try_from(n.lo() & ((1u64 << 40) - 1)).ok()?,
            if n.is_container() { 1 } else { n.n() as usize },
        ))
    }
    fn fail(&mut self, rule: &'static str, sid: Id, idx: usize, msg: &str) -> bool {
        let sp = self.span(idx);
        self.diag.err(rule, sid, sp, msg);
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
    fn eval_silent(&mut self, sid: Id, idx: usize, d: usize, a: &mut Ann) -> Result<bool, ()> {
        if self.diag.cancelled || self.diag.truncated {
            if self.diag.silent {
                self.diag.silent_failed = true;
            }
            return Err(());
        }
        let (ps, pf) = (self.diag.silent, self.diag.silent_failed);
        (self.diag.silent, self.diag.silent_failed) = (true, false);
        let ok = self.eval(sid, idx, d, a, false);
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
                self.diag
                    .err("max-depth", sid, self.span(idx), "max depth exceeded");
            }
            return Err(());
        }
        Ok(ok)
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
            NodeKind::True | NodeKind::OpaqueCheck => true,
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
            let qn = self.xqn(idx, self.xs(idx + 1), false);
            for &cid in ch {
                let cn = self.doc.nodes[cid.0 as usize];
                if self
                    .doc
                    .qname(self.doc.xsd_elems[cn.payload_a as usize].qname)
                    == Some(qn)
                {
                    return self.eval_xsd_elem(cid, cn.payload_a, idx, d + 1);
                }
            }
            return self.fail("xsd-root-element", sid, idx, "unexpected root XML element");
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
impl<'a> TapeVal<'a, '_> {
    fn xbounds(&self, idx: usize) -> (usize, usize) {
        let ns = self.tape.nodes();
        (
            (idx + (ns[idx].n() as usize).max(1)).min(ns.len()),
            self.tape
                .first_content(u32::try_from(idx).unwrap_or(u32::MAX)),
        )
    }
    fn xs(&self, i: usize) -> &'a str {
        self.tape
            .nodes()
            .get(i)
            .and_then(|&n| self.tape.raw_bytes(n))
            .and_then(|b| core::str::from_utf8(b).ok())
            .unwrap_or("")
    }
    fn xqn(&self, ei: usize, raw: &'a str, attr: bool) -> (&'a str, &'a str) {
        let find = |want: &str| -> &'a str {
            let (Ok(e32), Some(sc)) = (u32::try_from(ei), self.tape.ns_scopes()) else {
                return "";
            };
            let mut hit = "";
            for (pid, uid) in sc.in_scope_namespaces(e32) {
                if sc
                    .prefix_bytes(pid)
                    .and_then(|b| core::str::from_utf8(b).ok())
                    == Some(want)
                {
                    hit = sc
                        .uri_bytes(uid)
                        .and_then(|b| core::str::from_utf8(b).ok())
                        .unwrap_or("");
                }
            }
            hit
        };
        match raw.split_once(':') {
            Some(("xml", l)) => ("http://www.w3.org/XML/1998/namespace", l),
            Some((p, l)) => (find(p), l),
            None => (if attr { "" } else { find("") }, raw),
        }
    }
    fn xtext(&self, i: usize) -> String {
        let ns = self.tape.nodes();
        if ns.get(i).and_then(|n| n.kind()) != Some(TapeKind::Element) {
            return String::from(self.xs(i));
        }
        let ((end, mut c), mut out) = (self.xbounds(i), String::new());
        while c < end {
            if ns[c].kind() == Some(TapeKind::Text) {
                out.push_str(self.xs(c));
            }
            c = self.tape.next_sibling(c);
        }
        out
    }
    fn xattrs(&self, ei: usize, b: (usize, usize)) -> Vec<usize> {
        let (ns, lim, mut out, mut c) = (self.tape.nodes(), b.1.min(b.0), Vec::new(), ei + 2);
        while c + 1 < lim
            && ns[c].role() == Some(TapeRole::Key)
            && ns[c + 1].kind() == Some(TapeKind::Attr)
        {
            out.push(c);
            c += 2;
        }
        out
    }
    fn eval_xsd_elem(&mut self, sid: Id, ei: u32, idx: usize, d: usize) -> bool {
        let ns = self.tape.nodes();
        if ns.get(idx).and_then(|n| n.kind()) != Some(TapeKind::Element) {
            return self.fail("xsd-element", sid, idx, "expected XML element");
        }
        let sp = &self.doc.xsd_elems[ei as usize];
        let (ens, eloc) = self.xqn(idx, self.xs(idx + 1), false);
        if self.doc.qname(sp.qname) != Some((ens, eloc)) {
            return self.fail("xsd-qname", sid, idx, "unexpected element QName");
        }
        if sp.abstract_elem {
            return self.fail("xsd-abstract", sid, idx, "abstract element");
        }
        let b @ (end, first) = self.xbounds(idx);
        let nil = self.xattrs(idx, b).into_iter().any(|c| {
            self.xqn(idx, self.xs(c), true) == ("http://www.w3.org/2001/XMLSchema-instance", "nil")
                && matches!(self.xs(c + 1).trim(), "true" | "1")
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
                    || (ns[c].kind() == Some(TapeKind::Text) && !self.xs(c).is_empty())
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
        }
        self.diag.pop();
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
        for cur in self.xattrs(ei, b) {
            if self.diag.at_limit() {
                return false;
            }
            let ar = self.xs(cur);
            if ar == "xmlns" || ar.starts_with("xmlns:") {
                continue;
            }
            let (ans, al) = self.xqn(ei, ar, true);
            if ans == "http://www.w3.org/2001/XMLSchema-instance" {
                continue;
            }
            let av = self.xs(cur + 1);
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
        let (ns, b @ (end, first)) = (self.tape.nodes(), self.xbounds(idx));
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
                (XsdContentModel::Simple, Some(TapeKind::Text)) => txt.push_str(self.xs(c)),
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
                let qn = self.xqn(ci, self.xs(ci + 1), false);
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
            let (cns, cl) = self.xqn(ci, self.xs(ci + 1), false);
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
    fn find_global_xsd_elem(&self, ns: &str, local: &str) -> Option<Id> {
        let rid = self.doc.deref_static(self.doc.root);
        let rn = self.doc.node(rid)?;
        let check = |eid: Id| {
            let n = self.doc.node(self.doc.deref_static(eid))?;
            (n.kind == NodeKind::XsdElement
                && self
                    .doc
                    .qname(self.doc.xsd_elems[n.payload_a as usize].qname)
                    == Some((ns, local)))
            .then_some(eid)
        };
        match rn.kind {
            NodeKind::XsdElement => check(rid),
            NodeKind::AnyOf => self.doc.node_list(*rn).iter().find_map(|&cid| check(cid)),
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
                    if self.diag.cancelled || self.diag.truncated {
                        if self.diag.silent {
                            self.diag.silent_failed = true;
                        }
                        return false;
                    }
                    let (ps, pf) = (self.diag.silent, self.diag.silent_failed);
                    let mut ok = spec.member_types.is_empty();
                    for &m in &spec.member_types {
                        (self.diag.silent, self.diag.silent_failed) = (true, false);
                        let matched = self.eval_xsd_simple(m, s, sp, d + 1);
                        (self.diag.silent, self.diag.silent_failed) = (ps, pf);
                        if self.diag.cancelled {
                            self.diag.truncated = true;
                            return false;
                        }
                        if self.stats.steps > self.opts.max_steps {
                            self.diag.truncated = true;
                            if ps {
                                self.diag.silent_failed = true;
                            } else {
                                self.diag.err(
                                    "max-steps",
                                    SchemaNodeId::NONE,
                                    None,
                                    "step limit exceeded",
                                );
                            }
                            return false;
                        }
                        if self.diag.truncated {
                            if ps {
                                self.diag.silent_failed = true;
                            } else {
                                self.diag.err("max-depth", m, sp, "max depth exceeded");
                            }
                            return false;
                        }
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
fn tape_children(tape: &TreeTape<'_>, idx: usize) -> Vec<usize> {
    let end = idx.saturating_add((tape.nodes()[idx].n() as usize).max(1));
    let (mut out, mut c) = (Vec::new(), idx + 1);
    while c < end {
        out.push(c);
        c = tape.next_sibling(c);
    }
    out
}
fn tape_obj_entries(t: &TreeTape<'_>, st: usize, b: &mut Vec<u8>) -> Vec<(String, usize, usize)> {
    let end = st.saturating_add((t.nodes()[st].n() as usize).max(1));
    let (mut out, mut c) = (Vec::new(), st + 1);
    while c + 1 < end {
        let k = t.decode_string_lossy(t.nodes()[c], b);
        let vi = t.next_sibling(c);
        if vi >= end {
            break;
        }
        out.push((k, c, vi));
        c = t.next_sibling(vi);
    }
    out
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
impl BatchCtx<'_> {
    #[inline]
    fn check_cancel(&mut self) -> bool {
        if self.diag.cancelled || self.cancel.is_some_and(CancelToken::is_cancelled) {
            self.diag.cancelled = true;
            self.diag.truncated = true;
            return true;
        }
        false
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
            let r = self.sel.map_or(i, |s| s[i] as usize);
            if r < self.raw_len && !self.outliers.is_some_and(|o| r < o.len() && o.is_valid(r)) {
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
        self.tier = self.tier.max(rep.max_tier_used);
        self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps.max(1));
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
    #[allow(clippy::too_many_arguments)]
    fn eval_cell(
        d: &Doc,
        s: Id,
        c: &Col<'_>,
        r: usize,
        o: &Opts,
        sc: &mut Sc,
        b: &mut Vec<u8>,
        cancel: Option<&dyn CancelToken>,
    ) -> Rep {
        b.clear();
        Self::row_json(c, r, b);
        let po = ParseOptions {
            max_depth: o.max_depth.max(1),
            ..ParseOptions::default()
        };
        match json::build_with_options_capped(b, po, o.max_nodes) {
            Ok(t) => validate_tape_node(d, s, &t, 0, o, sc, 0, "", cancel),
            Err(e) if o.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded => {
                max_nodes_err(
                    o,
                    "json",
                    usize::try_from(e.offset).unwrap_or(usize::MAX),
                    ExecTier::Tier2TapeVec,
                )
            }
            Err(e) if e.kind == ParseErrorKind::DepthExceeded => {
                let mut diag = Diag::new(o, "json");
                diag.truncated = true;
                let off = usize::try_from(e.offset).unwrap_or(usize::MAX);
                diag.err("max-depth", Id::NONE, Some((off, 1)), "max depth exceeded");
                diag.finish(ExecTier::Tier2TapeVec, ValidationStats::default())
            }
            Err(e) => syntax_err(
                o,
                "json",
                usize::try_from(e.offset).unwrap_or(usize::MAX),
                &format!("{e}"),
            ),
        }
    }
    fn eval_null_cell(
        d: &Doc,
        s: Id,
        o: &Opts,
        sc: &mut Sc,
        cancel: Option<&dyn CancelToken>,
    ) -> Rep {
        let po = ParseOptions {
            max_depth: o.max_depth.max(1),
            ..ParseOptions::default()
        };
        match json::build_with_options_capped(b"null", po, o.max_nodes) {
            Ok(t) => validate_tape_node(d, s, &t, 0, o, sc, 0, "", cancel),
            Err(e) if o.max_nodes.is_some() && e.kind == ParseErrorKind::NodeLimitExceeded => {
                max_nodes_err(
                    o,
                    "json",
                    usize::try_from(e.offset).unwrap_or(usize::MAX),
                    ExecTier::Tier2TapeVec,
                )
            }
            Err(e) => syntax_err(
                o,
                "json",
                usize::try_from(e.offset).unwrap_or(usize::MAX),
                &format!("{e}"),
            ),
        }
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
    fn emit_const_errors(
        &mut self,
        col: &Col<'_>,
        cn: &str,
        sid: Id,
        max_idx: Option<usize>,
        null_err: Option<&'static str>,
        val_err: bool,
    ) {
        self.for_rows_indexed(max_idx, |s, _, r| {
            if col.is_absent(r) {
                return;
            }
            if !col.is_valid(r) {
                if let Some(rule) = null_err {
                    s.diag.err_row(r, Some(cn), rule, sid);
                }
            } else if val_err {
                s.diag.err_row(r, Some(cn), "constraint", sid);
            }
        });
    }
    #[allow(clippy::too_many_arguments)]
    fn emit_dict_errors(
        &mut self,
        col: &Col<'_>,
        keys: &DictKeys,
        values: &Col<'_>,
        cn: &str,
        sid: Id,
        max_idx: Option<usize>,
        null_err: Option<&'static str>,
        code_err: &[u8],
    ) {
        self.for_rows_indexed(max_idx, |s, _, r| {
            if col.is_absent(r) {
                return;
            }
            if !col.is_valid(r) {
                if let Some(rule) = null_err {
                    s.diag.err_row(r, Some(cn), rule, sid);
                }
                return;
            }
            let c = keys.get(r);
            if c < values.len() && !values.is_absent(c) {
                if values.is_null(c) {
                    if let Some(rule) = null_err {
                        s.diag.err_row(r, Some(cn), rule, sid);
                    }
                } else if code_err.get(c).copied().unwrap_or(0) != 0 {
                    s.diag.err_row(r, Some(cn), "constraint", sid);
                }
            }
        });
    }
    #[allow(clippy::too_many_arguments)]
    fn validate_col_constant(
        &mut self,
        psid: Id,
        sid: Id,
        cn: &str,
        col: &Col<'_>,
        value: &ScalarValue,
        is_simple_leaf: bool,
        leaf_null_ok: bool,
        leaf_null_rule: &'static str,
        sc: &mut Sc,
    ) {
        if matches!(value, ScalarValue::Absent) {
            return;
        }
        let n = self.sel.map_or(self.raw_len, <[u32]>::len);
        let is_const_null = matches!(value, ScalarValue::Null);
        let check_null = is_const_null
            || col.validity().is_some_and(|v| {
                v.count_nulls() > col.absent().map_or(0, ValidityBitmap::count_valid)
            });
        let mut first_val: Option<(usize, usize)> = None;
        let mut first_null: Option<(usize, usize)> = None;
        for i in 0..n {
            if self.check_cancel() {
                return;
            }
            let r = self.sel.map_or(i, |s| s[i] as usize);
            if r >= self.raw_len
                || self.outliers.is_some_and(|o| r < o.len() && o.is_valid(r))
                || col.is_absent(r)
            {
                continue;
            }
            if col.is_valid(r) {
                if first_val.is_none() {
                    first_val = Some((i, r));
                }
            } else if first_null.is_none() {
                first_null = Some((i, r));
            }
            if (is_const_null || first_val.is_some()) && (!check_null || first_null.is_some()) {
                break;
            }
        }
        let (items, len) = match (first_val, first_null) {
            (None, None) => return,
            (Some((pv, rv)), None) => ([(false, rv, pv), (false, 0, 0)], 1),
            (None, Some((pn, rn))) => ([(true, rn, pn), (false, 0, 0)], 1),
            (Some((pv, rv)), Some((pn, rn))) if pv <= pn => ([(false, rv, pv), (true, rn, pn)], 2),
            (Some((pv, rv)), Some((pn, rn))) => ([(true, rn, pn), (false, rv, pv)], 2),
        };
        let mut ff = self.opts.clone();
        ff.fail_fast = true;
        ff.max_errors = 1;
        let mut b = Vec::new();
        let mut null_err: Option<&'static str> = None;
        let mut val_err = false;
        let stop_on_first = self.opts.fail_fast
            || self
                .diag
                .max_errors
                .saturating_sub(self.diag.result.error_count)
                <= 1;
        for &(is_null, r0, pos0) in &items[..len] {
            let has_err = null_err.is_some() || val_err;
            if stop_on_first && has_err {
                break;
            }
            if self.check_cancel() {
                return;
            }
            if self.stats.steps >= self.opts.max_steps {
                if has_err {
                    self.emit_const_errors(col, cn, sid, Some(pos0), null_err, val_err);
                }
                if !self.diag.at_limit() {
                    self.stats.steps = self.stats.steps.saturating_add(1);
                    self.emit_max_steps(r0, Some(cn));
                }
                self.diag.truncated = true;
                return;
            }
            if is_null && is_simple_leaf {
                self.stats.steps = self.stats.steps.saturating_add(1);
                if !leaf_null_ok {
                    null_err = Some(leaf_null_rule);
                }
                continue;
            }
            ff.max_steps = self.opts.max_steps.saturating_sub(self.stats.steps);
            let rep = if is_null {
                Self::eval_null_cell(self.doc, psid, &ff, sc, self.cancel)
            } else {
                Self::eval_cell(self.doc, psid, col, r0, &ff, sc, &mut b, self.cancel)
            };
            self.tier = self.tier.max(rep.max_tier_used);
            self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps.max(1));
            match classify_cell_rep(rep) {
                CellEval::Cancelled => {
                    self.diag.cancelled = true;
                    self.diag.truncated = true;
                    return;
                }
                CellEval::Limit(rep) => {
                    if has_err {
                        self.emit_const_errors(col, cn, sid, Some(pos0), null_err, val_err);
                    }
                    if !self.diag.at_limit() {
                        self.diag.merge(rep, Some((r0, Some(cn))));
                    }
                    self.diag.truncated = true;
                    return;
                }
                CellEval::Ok => {}
                CellEval::Fail(rule) => {
                    if is_null {
                        null_err = Some(rule);
                    } else {
                        val_err = true;
                    }
                }
            }
        }
        if null_err.is_some() || val_err {
            self.emit_const_errors(col, cn, sid, None, null_err, val_err);
        }
    }
    #[allow(clippy::too_many_arguments)]
    fn validate_col_dict_push(
        &mut self,
        psid: Id,
        sid: Id,
        cn: &str,
        col: &Col<'_>,
        keys: &DictKeys,
        values: &Col<'_>,
        is_simple_leaf: bool,
        leaf_null_ok: bool,
        leaf_null_rule: &'static str,
        sc: &mut Sc,
    ) {
        #[derive(Copy, Clone)]
        enum DictItem {
            Null,
            Code(usize),
        }
        let mut seen = vec![0u64; values.len().div_ceil(64)];
        let mut seen_null = false;
        let mut used: Vec<(DictItem, usize, usize)> = Vec::new();
        self.for_rows_indexed(None, |_, pos, r| {
            if col.is_absent(r) {
                return;
            }
            if !col.is_valid(r) {
                if !seen_null {
                    seen_null = true;
                    used.push((DictItem::Null, r, pos));
                }
                return;
            }
            let c = keys.get(r);
            if c < values.len() {
                if values.is_absent(c) {
                    return;
                }
                if values.is_null(c) {
                    if !seen_null {
                        seen_null = true;
                        used.push((DictItem::Null, r, pos));
                    }
                    return;
                }
                let word = &mut seen[c >> 6];
                let bit = 1u64 << (c & 63);
                if (*word & bit) == 0 {
                    *word |= bit;
                    used.push((DictItem::Code(c), r, pos));
                }
            }
        });
        if self.diag.cancelled || used.is_empty() {
            return;
        }
        let mut ff = self.opts.clone();
        ff.fail_fast = true;
        ff.max_errors = 1;
        let mut b = Vec::new();
        let mut null_err: Option<&'static str> = None;
        let mut code_err: Vec<u8> = Vec::new();
        let mut has_err = false;
        let stop_on_first = self.opts.fail_fast
            || self
                .diag
                .max_errors
                .saturating_sub(self.diag.result.error_count)
                <= 1;
        for &(item, r0, pos0) in &used {
            if stop_on_first && has_err {
                break;
            }
            if self.check_cancel() {
                return;
            }
            if self.stats.steps >= self.opts.max_steps {
                if has_err {
                    self.emit_dict_errors(
                        col,
                        keys,
                        values,
                        cn,
                        sid,
                        Some(pos0),
                        null_err,
                        &code_err,
                    );
                }
                if !self.diag.at_limit() {
                    self.stats.steps = self.stats.steps.saturating_add(1);
                    self.emit_max_steps(r0, Some(cn));
                }
                self.diag.truncated = true;
                return;
            }
            match item {
                DictItem::Null if is_simple_leaf => {
                    self.stats.steps = self.stats.steps.saturating_add(1);
                    if !leaf_null_ok {
                        null_err = Some(leaf_null_rule);
                        has_err = true;
                    }
                }
                DictItem::Null => {
                    ff.max_steps = self.opts.max_steps.saturating_sub(self.stats.steps);
                    let rep = Self::eval_null_cell(self.doc, psid, &ff, sc, self.cancel);
                    self.tier = self.tier.max(rep.max_tier_used);
                    self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps.max(1));
                    match classify_cell_rep(rep) {
                        CellEval::Cancelled => {
                            self.diag.cancelled = true;
                            self.diag.truncated = true;
                            return;
                        }
                        CellEval::Limit(rep) => {
                            if has_err {
                                self.emit_dict_errors(
                                    col,
                                    keys,
                                    values,
                                    cn,
                                    sid,
                                    Some(pos0),
                                    null_err,
                                    &code_err,
                                );
                            }
                            if !self.diag.at_limit() {
                                self.diag.merge(rep, Some((r0, Some(cn))));
                            }
                            self.diag.truncated = true;
                            return;
                        }
                        CellEval::Ok => {}
                        CellEval::Fail(rule) => {
                            null_err = Some(rule);
                            has_err = true;
                        }
                    }
                }
                DictItem::Code(c) => {
                    ff.max_steps = self.opts.max_steps.saturating_sub(self.stats.steps);
                    let rep =
                        Self::eval_cell(self.doc, psid, values, c, &ff, sc, &mut b, self.cancel);
                    self.tier = self.tier.max(rep.max_tier_used);
                    self.stats.steps = self.stats.steps.saturating_add(rep.stats.steps.max(1));
                    match classify_cell_rep(rep) {
                        CellEval::Cancelled => {
                            self.diag.cancelled = true;
                            self.diag.truncated = true;
                            return;
                        }
                        CellEval::Limit(rep) => {
                            if has_err {
                                self.emit_dict_errors(
                                    col,
                                    keys,
                                    values,
                                    cn,
                                    sid,
                                    Some(pos0),
                                    null_err,
                                    &code_err,
                                );
                            }
                            if !self.diag.at_limit() {
                                self.diag.merge(rep, Some((r0, Some(cn))));
                            }
                            self.diag.truncated = true;
                            return;
                        }
                        CellEval::Ok => {}
                        CellEval::Fail(_) => {
                            if code_err.is_empty() {
                                code_err.resize(values.len(), 0);
                            }
                            code_err[c] = 1;
                            has_err = true;
                        }
                    }
                }
            }
        }
        if has_err {
            self.emit_dict_errors(col, keys, values, cn, sid, None, null_err, &code_err);
        }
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
                if col.is_absent(r) {
                    return;
                }
                if col.is_valid(r)
                    && let ColumnData::Dictionary { keys, values } = &col.data
                {
                    let c = keys.get(r);
                    if c >= values.len() || values.is_absent(c) {
                        return;
                    }
                }
                if !s.charge_step(r, Some(cn)) {
                    return;
                }
                s.diag.err_row(r, Some(cn), "false", sid);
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
        if let ColumnData::Constant { value, .. } = &col.data {
            self.validate_col_constant(
                psid,
                sid,
                cn,
                col,
                value,
                is_simple_leaf,
                leaf_null_ok,
                leaf_null_rule,
                sc,
            );
            return;
        }
        if let ColumnData::Dictionary { keys, values } = &col.data
            && values.len() <= MAX_DICT_PUSH
        {
            self.validate_col_dict_push(
                psid,
                sid,
                cn,
                col,
                keys,
                values,
                is_simple_leaf,
                leaf_null_ok,
                leaf_null_rule,
                sc,
            );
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
                    if is_active_cell(col, r) {
                        let c = keys.get(r);
                        if c < values.len() && values.is_null(c) {
                            if !s.charge_step(r, Some(cn)) {
                                return;
                            }
                            s.diag.err_row(r, Some(cn), leaf_null_rule, sid);
                        }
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
                if !is_active_cell(col, r) {
                    return;
                }
                if !s.charge_step(r, Some(cn)) {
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
                let mut r0 = None;
                for i in 0..n {
                    let r = self.sel.map_or(i, |s| s[i] as usize);
                    if r >= self.raw_len
                        || self.outliers.is_some_and(|o| r < o.len() && o.is_valid(r))
                        || col.is_absent(r)
                        || (!leaf_null_ok && !col.is_valid(r))
                    {
                        continue;
                    }
                    if col.is_valid(r)
                        && let ColumnData::Dictionary { keys, values } = &col.data
                    {
                        let c = keys.get(r);
                        if c >= values.len()
                            || values.is_absent(c)
                            || (!leaf_null_ok && values.is_null(c))
                        {
                            continue;
                        }
                    }
                    r0 = Some(r);
                    break;
                }
                if let Some(r0) = r0 {
                    let _ = self.charge_step(r0, Some(cn));
                }
                return;
            }
        }
        let mut ff = self.opts.clone();
        ff.fail_fast = true;
        ff.max_errors = 1;
        let mut b = Vec::new();
        let mut null_cache: Option<Option<&'static str>> = None;
        self.for_rows(|s, r| {
            if col.is_absent(r) {
                return;
            }
            let is_null_row = if !col.is_valid(r) {
                true
            } else if let ColumnData::Dictionary { keys, values } = &col.data {
                let c = keys.get(r);
                if c >= values.len() || values.is_absent(c) {
                    return;
                }
                values.is_null(c)
            } else {
                false
            };
            if is_null_row {
                if is_simple_leaf {
                    return;
                }
                match null_cache {
                    Some(None) => {
                        let _ = s.charge_step(r, Some(cn));
                        return;
                    }
                    Some(Some(rule)) => {
                        if !s.charge_step(r, Some(cn)) {
                            return;
                        }
                        s.diag.err_row(r, Some(cn), rule, sid);
                        return;
                    }
                    None => {
                        if !s.has_step_budget(r, Some(cn)) {
                            return;
                        }
                        ff.max_steps = s.opts.max_steps.saturating_sub(s.stats.steps);
                        let rep = Self::eval_null_cell(s.doc, psid, &ff, sc, s.cancel);
                        s.tier = s.tier.max(rep.max_tier_used);
                        s.stats.steps = s.stats.steps.saturating_add(rep.stats.steps.max(1));
                        match classify_cell_rep(rep) {
                            CellEval::Cancelled => {
                                s.diag.cancelled = true;
                                s.diag.truncated = true;
                            }
                            CellEval::Limit(rep) => {
                                s.diag.merge(rep, Some((r, Some(cn))));
                                s.diag.truncated = true;
                            }
                            CellEval::Ok => {
                                null_cache = Some(None);
                            }
                            CellEval::Fail(rule) => {
                                null_cache = Some(Some(rule));
                                s.diag.err_row(r, Some(cn), rule, sid);
                            }
                        }
                        return;
                    }
                }
            }
            if !s.has_step_budget(r, Some(cn)) {
                return;
            }
            let so = s.diag.sub_opts(s.opts, Some(s.stats.steps));
            let rep = Self::eval_cell(s.doc, psid, col, r, &so, sc, &mut b, s.cancel);
            s.tier = s.tier.max(rep.max_tier_used);
            s.stats.steps = s.stats.steps.saturating_add(rep.stats.steps.max(1));
            if !rep.valid {
                s.diag.merge(rep, Some((r, Some(cn))));
            }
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
    let Some(&rnode) = (!batch.is_empty()).then(|| doc.node(root_id)).flatten() else {
        return ok_report(ExecTier::Tier2TapeVec, stats);
    };
    let eff_obj = match rnode.kind {
        NodeKind::Object if rnode.types.contains(SchemaType::OBJECT) => {
            Some((root_id, rnode.payload_a))
        }
        NodeKind::AllOf => match doc.node_list(rnode) {
            [f, rest @ ..]
                if doc.node(*f).is_some_and(|n| {
                    n.kind == NodeKind::Object && n.types.contains(SchemaType::OBJECT)
                }) && rest
                    .iter()
                    .all(|&c| doc.node(c).is_some_and(|n| n.kind == NodeKind::OpaqueCheck)) =>
            {
                Some((*f, doc.nodes[f.0 as usize].payload_a))
            }
            _ => None,
        },
        _ => None,
    };
    let eff_obj = eff_obj.filter(|&(osid, _)| doc.dyn_refs.is_empty() || osid == doc.root);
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

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "__columnar")]
    use crate::ops::schema::load_ddl_schema;
    use crate::ops::schema::{EmptyResolver, MapResolver, SchemaLoadOptions, load_json_schema};

    #[test]
    fn tier1_streaming_validates_skips_and_fails_fast() {
        let doc = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":1,"maximum":1000},"name":{"type":"string","minLength":2,"maxLength":10,"pattern":"^[a-z]+$"},"meta":{"type":"object"}}}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        ).unwrap();
        let mut s = ValidateScratch::new();
        let rep = validate_json_bytes(
            &doc,
            br#"{"id":42,"name":"alice","meta":{"deep":[1,2,3]},"extra":{"a":1}}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(
            rep.valid
                && rep.max_tier_used == ExecTier::Tier1Stream
                && rep.result.findings.is_empty()
                && rep.stats.skipped_subtrees >= 2
        );
        let rep_all = validate_json_bytes(
            &doc,
            br#"{"id":0,"name":"A"}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(!rep_all.valid && rep_all.result.error_count >= 3);
        let rep_ff = validate_json_bytes(
            &doc,
            br#"{"id":0,"name":"A"}"#,
            &ValidateOptions::fail_fast(),
            &mut s,
        );
        assert!(!rep_ff.valid && rep_ff.result.error_count == 1 && rep_ff.truncated);
    }

    #[test]
    fn draft04_lex_int_vs_draft07_math_int_and_decimal128_multiple_of() {
        let d04 = load_json_schema(
            br#"{"$schema":"http://json-schema.org/draft-04/schema#","type":"integer"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let d07 = load_json_schema(
            br#"{"$schema":"http://json-schema.org/draft-07/schema#","type":"integer"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut s = ValidateScratch::new();
        assert!(validate_json_bytes(&d04, b"1", &ValidateOptions::default(), &mut s).valid);
        assert!(!validate_json_bytes(&d04, b"1.0", &ValidateOptions::default(), &mut s).valid);
        assert!(validate_json_bytes(&d07, b"1.0", &ValidateOptions::default(), &mut s).valid);
        assert!(!validate_json_bytes(&d07, b"1.5", &ValidateOptions::default(), &mut s).valid);
        let mult = load_json_schema(
            br#"{"type":"number","multipleOf":0.1}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(validate_json_bytes(&mult, b"0.3", &ValidateOptions::default(), &mut s).valid);
        assert!(!validate_json_bytes(&mult, b"0.35", &ValidateOptions::default(), &mut s).valid);
    }

    #[test]
    fn unicode_char_length_and_formats() {
        let schema = load_json_schema(
            br#"{"type":"string","minLength":2,"maxLength":2}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut s = ValidateScratch::new();
        assert!(
            validate_json_bytes(
                &schema,
                "\"🦀🔥\"".as_bytes(),
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &schema,
                "\"🦀\"".as_bytes(),
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        for (fmt, good, bad) in [
            ("date-time", "2026-02-28T23:59:59Z", "2026-02-29T00:00:00Z"),
            ("date", "2024-02-29", "2025-02-29"),
            ("time", "23:59:60Z", "23:58:60Z"),
            ("duration", "P1Y2M3DT4H5M6S", "P"),
            ("email", "alice@example.com", "not-an-email"),
            ("hostname", "sub.example.com", "-bad.example.com"),
            ("ipv4", "192.168.0.1", "256.0.0.1"),
            ("ipv6", "2001:db8::1", "2001:::1"),
            (
                "uuid",
                "550e8400-e29b-41d4-a716-446655440000",
                "550e8400-e29b-41d4-a716-44665544000Z",
            ),
            ("uri", "https://example.com/a%20b", "no-scheme"),
            ("json-pointer", "/a/b~1c/0", "/bad~2esc"),
            ("regex", "^[a-z]+$", "[unclosed"),
        ] {
            let sc = load_json_schema(
                format!(r#"{{"type":"string","format":"{fmt}"}}"#).as_bytes(),
                &SchemaLoadOptions {
                    assert_format: Some(true),
                    ..SchemaLoadOptions::default()
                },
                &EmptyResolver,
            )
            .unwrap();
            assert!(
                validate_json_bytes(
                    &sc,
                    format!("\"{good}\"").as_bytes(),
                    &ValidateOptions::default(),
                    &mut s
                )
                .valid,
                "{fmt}:{good}"
            );
            assert!(
                !validate_json_bytes(
                    &sc,
                    format!("\"{bad}\"").as_bytes(),
                    &ValidateOptions::default(),
                    &mut s
                )
                .valid,
                "{fmt}:{bad}"
            );
        }
    }

    #[test]
    fn tier2_combinators_unique_items_contains_and_dependencies() {
        let doc = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"kind":{"enum":["a","b"]},"vals":{"type":"array","uniqueItems":true,"contains":{"type":"integer","minimum":10},"minContains":1,"maxContains":2},"x":{"oneOf":[{"type":"integer","multipleOf":2},{"type":"integer","multipleOf":3}]}},"dependentRequired":{"card":["cvv"]},"if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["x"]},"else":{"not":{"required":["x"]}}}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        ).unwrap();
        let mut s = ValidateScratch::new();
        assert!(
            validate_json_bytes(
                &doc,
                br#"{"kind":"a","x":4,"vals":[1,10,12]}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &doc,
                br#"{"kind":"a","x":6}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &doc,
                br#"{"kind":"b","vals":[1,1.0,10]}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &doc,
                br#"{"kind":"b","vals":[10,11,12]}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &doc,
                br#"{"kind":"b","card":"4111"}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
    }

    #[test]
    fn tier1_streams_dep_required_property_names_and_contains_edge_cases() {
        let mut s = ValidateScratch::new();
        let d6 = load_json_schema(
            br##"{"$schema":"http://json-schema.org/draft-06/schema#","type":"object","required":["id"],"propertyNames":{"minLength":2,"maxLength":8},"properties":{"id":{"type":"integer"},"tags":{"type":"array","minItems":1,"contains":{"type":"string","minLength":3},"items":{"type":"string"}}},"dependencies":{"status":["ok"]}}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let ok = validate_json_bytes(
            &d6,
            br#"{"id":1,"status":200,"ok":true,"tags":["abc","z"]}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(ok.valid && ok.stats.spooled_subtrees == 0);
        let bad_pn = validate_json_bytes(
            &d6,
            br#"{"id":1,"x":2}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(!bad_pn.valid && bad_pn.details[0].instance_path == "/x");
        assert!(
            validate_json_bytes(
                &d6,
                br#"{"id":1,"a\u00e9":2}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &d6,
                br#"{"id":1,"status":200}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(
                &d6,
                br#"{"id":1,"tags":["a","bb"]}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );

        let obj_c = load_json_schema(
            br##"{"type":"array","contains":{"type":"object"},"minContains":1,"maxContains":1}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(
            validate_json_bytes(
                &obj_c,
                br#"[1,{},"x"]"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(&obj_c, br#"[{},{}]"#, &ValidateOptions::default(), &mut s).valid
        );
        let zero_c = load_json_schema(
            br##"{"type":"array","contains":{"type":"integer"},"minContains":0,"maxContains":0}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(
            validate_json_bytes(
                &zero_c,
                br#"["a",true]"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_json_bytes(&zero_c, br#"["a",1]"#, &ValidateOptions::default(), &mut s).valid
        );

        let reqs: Vec<String> = (0..66).map(|i| format!("\"k{i}\"")).collect();
        let big_dep_schema = format!(
            r#"{{"type":"object","required":[{}],"dependentRequired":{{"trig":["k65","extra"]}}}}"#,
            reqs.join(",")
        );
        let big = load_json_schema(
            big_dep_schema.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut ok_fields: Vec<String> = (0..66).map(|i| format!("\"k{i}\":1")).collect();
        ok_fields.push("\"trig\":1".into());
        let bad_big = format!("{{{}}}", ok_fields.join(","));
        assert!(
            !validate_json_bytes(
                &big,
                bad_big.as_bytes(),
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        ok_fields.push("\"extra\":1".into());
        let ok_big = format!("{{{}}}", ok_fields.join(","));
        let r = validate_json_bytes(&big, ok_big.as_bytes(), &ValidateOptions::default(), &mut s);
        assert!(r.valid && r.stats.spooled_subtrees == 0);
    }

    #[test]
    fn tier3_dynamic_ref_bookending_and_unevaluated_cousin_isolation() {
        let mut resolver = MapResolver::new();
        resolver.insert("https://example.com/tree", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/tree","$dynamicAnchor":"node","type":"object","properties":{"data":true,"children":{"type":"array","items":{"$dynamicRef":"#node"}}}}"##.to_vec());
        let doc = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/strict-tree","$dynamicAnchor":"node","$ref":"https://example.com/tree","unevaluatedProperties":false}"##, &SchemaLoadOptions::default(), &resolver).unwrap();
        let mut s = ValidateScratch::new();
        let r1 = validate_json_bytes(
            &doc,
            br#"{"data":1,"children":[{"data":2,"children":[]}]}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(r1.valid && r1.max_tier_used == ExecTier::Tier3Dynamic);
        assert!(
            !validate_json_bytes(
                &doc,
                br#"{"data":1,"children":[{"data":2,"typo":true}]}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );

        let cousin = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":{"type":"integer"}}},{"unevaluatedProperties":false}]}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        assert!(
            !validate_json_bytes(&cousin, br#"{"a":1}"#, &ValidateOptions::default(), &mut s).valid
        );

        let c2020 = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","prefixItems":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        assert!(
            validate_json_bytes(&c2020, br#"["a",42]"#, &ValidateOptions::default(), &mut s).valid
        );
        assert!(
            !validate_json_bytes(
                &c2020,
                br#"["a",42,true]"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );

        let c2019 = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2019-09/schema","items":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        assert!(
            !validate_json_bytes(&c2019, br#"["a",42]"#, &ValidateOptions::default(), &mut s).valid
        );
    }

    #[test]
    fn tier1_localized_subtree_spooling_and_schema_false_annotation_discard() {
        let schema = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","payload"],"properties":{"id":{"type":"integer"},"payload":{"oneOf":[{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}},{"type":"object","required":["b"],"properties":{"b":{"type":"string"}}}]}}}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        ).unwrap();
        let mut s = ValidateScratch::new();
        let ok = validate_json_bytes(
            &schema,
            br#"{"id":1,"payload":{"a":7}}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(ok.valid && ok.stats.spooled_subtrees == 1);
        let bad = validate_json_bytes(
            &schema,
            br#"{"id":1,"payload":{"a":7,"b":"x"}}"#,
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(
            !bad.valid
                && bad.details[0].instance_path == "/payload"
                && bad.details[0].rule_id == "oneOf"
        );

        let discard = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","anyOf":[{"properties":{"foo":{"type":"string"}},"required":["missing_req"]},{"properties":{"bar":{"type":"integer"}}}],"unevaluatedProperties":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        assert!(
            !validate_json_bytes(
                &discard,
                br#"{"foo":"hi","bar":1}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            validate_json_bytes(
                &discard,
                br#"{"bar":1}"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );

        let mut res = MapResolver::new();
        res.insert("https://example.com/inner", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/inner","$defs":{"t":{"$anchor":"x","type":"string"}},"$dynamicRef":"#x"}"##.to_vec());
        let outer = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/outer","$defs":{"override":{"$dynamicAnchor":"x","type":"integer"}},"$ref":"https://example.com/inner"}"##, &SchemaLoadOptions::default(), &res).unwrap();
        assert!(validate_json_bytes(&outer, br#""ok""#, &ValidateOptions::default(), &mut s).valid);
        assert!(!validate_json_bytes(&outer, b"123", &ValidateOptions::default(), &mut s).valid);

        let low = ValidateOptions {
            max_steps: 1,
            ..ValidateOptions::default()
        };
        let trunc = validate_json_bytes(&schema, br#"{"id":1,"payload":{"a":7}}"#, &low, &mut s);
        assert!(!trunc.valid && trunc.truncated);
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xsd10_validates_namespaces_counting_automaton_facets_and_xsi_nil() {
        use crate::ops::schema::load_xsd_schema;
        let xsd = br#"<?xml version="1.0"?><xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:ord" xmlns:t="urn:ord" elementFormDefault="qualified"><xs:simpleType name="Code"><xs:restriction base="xs:token"><xs:pattern value="[A-Z]{2}-[0-9]{2}"/></xs:restriction></xs:simpleType><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="item" type="t:Code" minOccurs="2" maxOccurs="3"/><xs:element name="note" type="xs:string" minOccurs="0" nillable="true"/></xs:sequence><xs:attribute name="id" type="xs:positiveInteger" use="required"/></xs:complexType></xs:element></xs:schema>"#;
        let doc = load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let mut s = ValidateScratch::new();
        assert!(validate_xml_bytes(&doc, br#"<o:order xmlns:o="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="7"><o:item> AB-12 </o:item><o:item>CD-34</o:item><o:note xsi:nil="true"/></o:order>"#, &ValidateOptions::default(), &mut s).valid);
        assert!(
            !validate_xml_bytes(
                &doc,
                br#"<order xmlns="urn:ord" id="7"><item>AB-12</item></order>"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(
            !validate_xml_bytes(
                &doc,
                br#"<order xmlns="urn:ord" id="0"><item>AB-12</item><item>CD-34</item></order>"#,
                &ValidateOptions::default(),
                &mut s
            )
            .valid
        );
        assert!(!validate_xml_bytes(&doc, br#"<order xmlns="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="1"><item>AB-12</item><item>CD-34</item><note xsi:nil="true">nope</note></order>"#, &ValidateOptions::default(), &mut s).valid);
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn vector_batch_pushdown_matches_tape_with_dict_bounds_and_dep_required() {
        use crate::model::columnar::{
            BufferBackingList, ColumnData, ColumnVector, LogicalType, StringView, ValidityBitmap,
            VectorBatch,
        };
        let doc = load_ddl_schema("CREATE TABLE t (id BIGINT NOT NULL CHECK (id >= 1 AND id <= 100), status VARCHAR(16) NOT NULL CHECK (status IN ('open','closed')))").unwrap();
        let dv = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"open").unwrap(),
                    StringView::try_new_inline(b"closed").unwrap(),
                    StringView::try_new_inline(b"bad").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
        );
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 50, 10, 200]),
                ),
                ColumnVector::wrap_dictionary(vec![0, 1, 2, 0], &dv),
            ],
            4,
            0,
        );
        let mut s = ValidateScratch::new();
        let rep = validate_batch_named(
            &doc,
            &batch,
            &["id", "status"],
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(!rep.valid && rep.stats.rows_validated == 4 && rep.result.error_count == 2);

        let dep_doc = load_json_schema(
            br#"{"type":"object","dependentRequired":{"card":["cvv"]}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut card = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
        let mut cvv =
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![111, 222, 333]));
        let mut abs = ValidityBitmap::all_null(3);
        abs.set_valid(1);
        cvv.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs)));
        card.set_absent(2);
        let dep_rep = validate_batch_named(
            &dep_doc,
            &VectorBatch::dense(vec![card, cvv], 3, 0),
            &["card", "cvv"],
            &ValidateOptions::default(),
            &mut s,
        );
        assert!(
            !dep_rep.valid
                && dep_rep.result.error_count == 1
                && dep_rep.details[0].rule_id == "dependentRequired"
                && dep_rep.details[0].instance_path == "/1"
        );
    }

    #[test]
    fn base64_numeric_cousin_isolation_spool_and_format_edges() {
        let mut s = ValidateScratch::new();
        let def = ValidateOptions::default();

        // base64 underflow on "=" / "=="
        assert_eq!(decoded_b64_len(b"="), None);
        assert_eq!(decoded_b64_len(b"=="), None);
        assert_eq!(decoded_b64_len(b"==="), None);
        assert_eq!(decoded_b64_len(b"YQ=="), Some(1));

        // Tier 1 rejects 1e100 against Numeric, Const, and Enum (matching Tier 2)
        for sch in [
            r#"{"type":"number","maximum":10}"#,
            r#"{"const":1}"#,
            r#"{"enum":[1,2]}"#,
        ] {
            let doc = load_json_schema(
                sch.as_bytes(),
                &SchemaLoadOptions::default(),
                &EmptyResolver,
            )
            .unwrap();
            let r1 = validate_json_bytes(&doc, b"1e100", &def, &mut s);
            let tape = json::build(b"1e100").unwrap();
            let r2 = validate_tape(&doc, &tape, &def, &mut s);
            assert!(!r1.valid && !r2.valid, "sch={sch}");
        }

        // cousin isolation with $ref / anyOf + dual unevaluatedProperties/unevaluatedItems
        let ref_cousin = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$defs":{"has_a":{"properties":{"a":true}}},"allOf":[{"$ref":"#/$defs/has_a"},{"unevaluatedProperties":false}]}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(!validate_json_bytes(&ref_cousin, br#"{"a":1}"#, &def, &mut s).valid);

        let any_cousin = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"unevaluatedProperties":false},{"anyOf":[{"properties":{"a":true}}]}]}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(!validate_json_bytes(&any_cousin, br#"{"a":1}"#, &def, &mut s).valid);

        let dual_uneval = load_json_schema(
            br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":true}}],"unevaluatedProperties":false,"unevaluatedItems":false}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(validate_json_bytes(&dual_uneval, br#"{"a":1}"#, &def, &mut s).valid);
        assert!(!validate_json_bytes(&dual_uneval, br#"{"a":1,"b":2}"#, &def, &mut s).valid);
        assert!(!validate_json_bytes(&dual_uneval, br#"[1]"#, &def, &mut s).valid);

        // lazy Tier 1 paths preserve RFC 6901 escaping and array indices
        let p_doc = load_json_schema(
            br#"{"type":"object","properties":{"a~b/c":{"type":"array","items":{"type":"integer"}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep = validate_json_bytes(&p_doc, br#"{"a~b/c":[1,"bad"]}"#, &def, &mut s);
        assert!(!rep.valid && rep.details[0].instance_path == "/a~0b~1c/1");

        // T1Sink::spool fails closed on out-of-bounds slice and invalid JSON syntax
        let sp_doc = load_json_schema(
            br#"{"oneOf":[{"type":"integer"},{"type":"string"}]}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let shallow = ValidateOptions {
            max_depth: 2,
            ..ValidateOptions::default()
        };
        {
            let mut sink = T1Sink {
                doc: &sp_doc,
                root: sp_doc.root,
                src: b"{bad",
                opts: &def,
                scratch: &mut s,
                cancel: None,
                diag: Diag::new(&def, "json"),
                frames: Vec::new(),
                stats: ValidationStats::default(),
                nodes: 0,
                tier: ExecTier::Tier1Stream,
                root_pending: false,
            };
            sink.spool(10, 20, sp_doc.root);
            let r_oob = sink.diag.finish(sink.tier, sink.stats);
            assert!(!r_oob.valid && r_oob.truncated);
        }
        {
            let mut sink = T1Sink {
                doc: &sp_doc,
                root: sp_doc.root,
                src: b"{bad",
                opts: &def,
                scratch: &mut s,
                cancel: None,
                diag: Diag::new(&def, "json"),
                frames: Vec::new(),
                stats: ValidationStats::default(),
                nodes: 0,
                tier: ExecTier::Tier1Stream,
                root_pending: false,
            };
            sink.spool(0, 4, sp_doc.root);
            let r_syn = sink.diag.finish(sink.tier, sink.stats);
            assert!(!r_syn.valid && r_syn.truncated);
        }

        // depth cap in tape_eq_lit / tape_eq on deep tape
        let deep_tape = json::build(b"[[[[1]]]]").unwrap();
        let deep_c = load_json_schema(
            br#"{"const":[[[[1]]]]}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let dc_rep = validate_tape(&deep_c, &deep_tape, &shallow, &mut s);
        assert!(!dc_rep.valid && dc_rep.truncated);

        // RFC / XSD format edge cases
        assert!(!validate_format(StringFormat::Time, "12:00:00z", true));
        assert!(!validate_format(StringFormat::Time, "12:00:00+14:01", true));
        assert!(validate_format(StringFormat::Time, "12:00:00+14:00", true));
        assert!(!validate_format(StringFormat::Time, "23:59:60Z", true));
        assert!(!validate_format(StringFormat::Date, "0000-01-01", true));
        assert!(validate_format(StringFormat::Date, "10000-01-01", true));
        assert!(!validate_format(StringFormat::Date, "00001-01-01", true));
        assert!(!validate_format(
            StringFormat::Uri,
            "https://a.com#a#b",
            false
        ));
        assert!(!validate_format(
            StringFormat::Uri,
            "https://a.com/[bad]",
            false
        ));
        assert!(validate_format(
            StringFormat::Uri,
            "https://[::1]:8080/ok",
            false
        ));
        assert!(!validate_format(
            StringFormat::Iri,
            "https://a.com/\u{0085}",
            false
        ));
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xsd10_list_facets_int_float_lex_global_any_and_steps() {
        use crate::ops::schema::load_xsd_schema;
        let mut s = ValidateScratch::new();
        let def = ValidateOptions::default();

        // NMTOKENS rejects empty string; list restriction maxLength enforced
        let x_list = load_xsd_schema(
            br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:simpleType><xs:restriction base="xs:NMTOKENS"><xs:maxLength value="2"/></xs:restriction></xs:simpleType></xs:element></xs:schema>"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(!validate_xml_bytes(&x_list, b"<r></r>", &def, &mut s).valid);
        assert!(validate_xml_bytes(&x_list, b"<r>a b</r>", &def, &mut s).valid);
        assert!(!validate_xml_bytes(&x_list, b"<r>a b c</r>", &def, &mut s).valid);

        // xs:integer rejects "1.0" and "1e2"
        let x_int = load_xsd_schema(
            br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:integer"/></xs:schema>"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(validate_xml_bytes(&x_int, b"<r>-42</r>", &def, &mut s).valid);
        assert!(!validate_xml_bytes(&x_int, b"<r>1.0</r>", &def, &mut s).valid);
        assert!(!validate_xml_bytes(&x_int, b"<r>1e2</r>", &def, &mut s).valid);

        // xs:double lexical space
        let x_dbl = load_xsd_schema(
            br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:double"/></xs:schema>"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        for ok in ["INF", "-INF", "NaN", "1.5e-2"] {
            assert!(
                validate_xml_bytes(&x_dbl, format!("<r>{ok}</r>").as_bytes(), &def, &mut s).valid,
                "{ok}"
            );
        }
        for bad in ["inf", "infinity", "nan", "+INF", "-NaN"] {
            assert!(
                !validate_xml_bytes(&x_dbl, format!("<r>{bad}</r>").as_bytes(), &def, &mut s).valid,
                "{bad}"
            );
        }

        // xs:any strict resolves ONLY global declarations, never local elements
        let x_any = load_xsd_schema(
            br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:any processContents="strict"/></xs:sequence></xs:complexType></xs:element><xs:element name="other"><xs:complexType><xs:sequence><xs:element name="localOnly" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(
            !validate_xml_bytes(&x_any, b"<r><localOnly>hi</localOnly></r>", &def, &mut s).valid
        );
        assert!(
            validate_xml_bytes(
                &x_any,
                b"<r><other><localOnly>hi</localOnly></other></r>",
                &def,
                &mut s
            )
            .valid
        );

        // max_steps respected inside xs:list loop
        let low = ValidateOptions {
            max_steps: 4,
            ..ValidateOptions::default()
        };
        let rep = validate_xml_bytes(&x_list, b"<r>a b c d e f</r>", &low, &mut s);
        assert!(!rep.valid && rep.truncated);
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn columnar_absent_f64_trailing_extra_sel_and_pushdowns() {
        use crate::model::columnar::{
            BufferBackingList, ColumnData, ColumnVector, LogicalType, StringView, ValidityBitmap,
            VectorBatch,
        };
        let mut s = ValidateScratch::new();
        let def = ValidateOptions::default();

        // absent optional cell with placeholder 0 must NOT be rejected by minimum: 10
        let opt_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut x = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![15, 0, 20]));
        let mut abs = ValidityBitmap::all_null(3);
        abs.set_valid(1);
        x.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs)));
        assert!(
            validate_batch_named(
                &opt_doc,
                &VectorBatch::dense(vec![x], 3, 0),
                &["x"],
                &def,
                &mut s
            )
            .valid
        );

        // exact cmp_decimal_vs_f64 rejects 9007199254740992.0 against minimum: 9007199254740993
        let f64_doc = load_json_schema(
            br#"{"type":"object","properties":{"v":{"type":"number","minimum":9007199254740993}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let fcol = ColumnVector::new(
            LogicalType::Float64,
            ColumnData::FlatF64(vec![9007199254740992.0, 9007199254740994.0]),
        );
        let frep = validate_batch_named(
            &f64_doc,
            &VectorBatch::dense(vec![fcol], 2, 0),
            &["v"],
            &def,
            &mut s,
        );
        assert!(
            !frep.valid && frep.result.error_count == 1 && frep.details[0].instance_path == "/0/v"
        );

        // trailing validity bitmap words past raw_len do not skip value checks
        let mut tcol = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 5]));
        let mut big_vbm = ValidityBitmap::all_valid(128);
        big_vbm.set_null(70); // bit past raw_len=2
        tcol.set_validity_and_absent(Some(big_vbm), None);
        let trep = validate_batch_named(
            &opt_doc,
            &VectorBatch::dense(vec![tcol], 2, 0),
            &["x"],
            &def,
            &mut s,
        );
        assert!(!trep.valid && trep.result.error_count == 2);

        // extra unnamed columns past obj.props.len() rejected when additionalProperties: false
        let closed = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"}},"additionalProperties":false}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let b_extra = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![2])),
            ],
            1,
            0,
        );
        assert!(!validate_batch(&closed, &b_extra, &def, &mut s).valid);

        // StringView, FlatU64, FlatI128, multipleOf, and batch.sel pushdowns
        let p_doc = load_json_schema(
            br#"{"type":"object","properties":{"u":{"type":"integer","minimum":10,"multipleOf":5},"d":{"type":"number","minimum":1.5},"s":{"type":"string","minLength":3}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![10, 12, 15])),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 10,
                        scale: 1,
                    },
                    ColumnData::FlatI128(vec![15, 10, 20]),
                ),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![
                            StringView::try_new_inline(b"abc").unwrap(),
                            StringView::try_new_inline(b"x").unwrap(),
                            StringView::try_new_inline(b"xyz").unwrap(),
                        ],
                        buffers: BufferBackingList::Empty,
                    },
                ),
            ],
            3,
            0,
        );
        // Select only rows 0 and 2 (both valid; row 1 has violations in all 3 cols!)
        batch.sel = Some(vec![0, 2]);
        assert!(validate_batch_named(&p_doc, &batch, &["u", "d", "s"], &def, &mut s).valid);
        batch.sel = Some(vec![1]);
        let bad_sel = validate_batch_named(&p_doc, &batch, &["u", "d", "s"], &def, &mut s);
        assert!(!bad_sel.valid && bad_sel.result.error_count == 3);

        // large dictionary (> MAX_DICT_PUSH) with null in values & col.validity() == None
        #[cfg(not(miri))]
        {
            let n = MAX_DICT_PUSH + 2;
            let mut dv = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1; n]));
            let mut dv_bm = ValidityBitmap::all_valid(n);
            dv_bm.set_null(n - 1);
            dv.set_validity_and_absent(Some(dv_bm), None);
            let dcol = ColumnVector::wrap_dictionary(vec![0, (n - 1) as u32], &dv);
            let int_doc = load_json_schema(
                br#"{"type":"object","properties":{"k":{"type":"integer"}}}"#,
                &SchemaLoadOptions::default(),
                &EmptyResolver,
            )
            .unwrap();
            let drep = validate_batch_named(
                &int_doc,
                &VectorBatch::dense(vec![dcol], 2, 0),
                &["k"],
                &def,
                &mut s,
            );
            assert!(
                !drep.valid
                    && drep.result.error_count == 1
                    && drep.details[0].instance_path == "/1/k"
            );
        }
    }

    #[test]
    fn scalar_combinator_step_overflow_allof_rollback_and_unique_items_depth() {
        let mut s = ValidateScratch::default();

        // `not` and `if`/`then`/`else` must never return `valid: true` when `max_steps`
        // overflows while `diag.silent == true`.
        let not_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        for limit in [1usize, 2, 3] {
            let opts = ValidateOptions {
                max_steps: limit,
                ..ValidateOptions::default()
            };
            let rep = validate_json_bytes(&not_doc, br#"{"x":"hello"}"#, &opts, &mut s);
            assert!(
                !rep.valid && rep.result.error_count >= 1,
                "not with max_steps={limit} must never return valid:true, got {rep:?}"
            );
        }

        let ite_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"if":{"type":"string"},"then":{"minLength":99}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        for limit in [1usize, 2, 3] {
            let opts = ValidateOptions {
                max_steps: limit,
                ..ValidateOptions::default()
            };
            let rep = validate_json_bytes(&ite_doc, br#"{"x":"hello"}"#, &opts, &mut s);
            assert!(
                !rep.valid && rep.result.error_count >= 1,
                "if-then-else with max_steps={limit} must never return valid:true, got {rep:?}"
            );
        }

        // `allOf` where branch 0 fails and branch 1 falls back to `spool()` via max_depth
        // must NOT duplicate branch 0's error.
        let allof_doc = load_json_schema(
            br##"{
                "$defs": {
                    "r1": {"$ref": "#/$defs/r2"},
                    "r2": {"$ref": "#/$defs/r3"},
                    "r3": {"$ref": "#/$defs/r4"},
                    "r4": {"type": "integer"}
                },
                "type": "object",
                "properties": {
                    "x": {
                        "allOf": [
                            {"type": "integer", "minimum": 10},
                            {"$ref": "#/$defs/r1"}
                        ]
                    }
                }
            }"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let allof_opts = ValidateOptions {
            max_depth: 3,
            max_errors: 16,
            ..ValidateOptions::default()
        };
        let allof_rep = validate_json_bytes(&allof_doc, br#"{"x":5}"#, &allof_opts, &mut s);
        let min_errs = allof_rep
            .details
            .iter()
            .filter(|d| d.rule_id == "minimum")
            .count();
        assert!(
            !allof_rep.valid && min_errs == 1,
            "expected exactly 1 minimum error (no duplicate from spool fallback), got {allof_rep:?}"
        );

        // `finish_unique_large_or_container` must record an error and set `truncated = true`
        // when `json::build_with_options(sub, po)` fails (never silently pass `uniqueItems: true`).
        let uq_doc = load_json_schema(
            br#"{"type":"array","uniqueItems":true}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let uq_src = br#"[[[1]],[[1]]]"#;
        let uq_opts = ValidateOptions {
            max_depth: 2,
            ..ValidateOptions::default()
        };
        let mut sink = T1Sink {
            doc: &uq_doc,
            root: uq_doc.root,
            src: uq_src,
            opts: &uq_opts,
            scratch: &mut s,
            cancel: None,
            diag: Diag::new(&uq_opts, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier2TapeVec,
            root_pending: false,
        };
        sink.finish_unique_large_or_container(
            uq_doc.root,
            UniqueArrState {
                base: 0,
                arr_start: 0,
                has_container: true,
                dup_found: false,
            },
            uq_src.len() - 1,
        );
        let uq_rep = sink.diag.finish(sink.tier, sink.stats);
        assert!(
            !uq_rep.valid && uq_rep.truncated && uq_rep.result.error_count == 1,
            "finish_unique_large_or_container parse error must fail closed, got {uq_rep:?}"
        );
    }

    #[test]
    fn cancel_token_aborts_tier1_and_tier2_without_inverting_silent_probes() {
        struct AlwaysCancel;
        impl CancelToken for AlwaysCancel {
            fn is_cancelled(&self) -> bool {
                true
            }
        }
        let opts = ValidateOptions::default();
        let mut sc = ValidateScratch::new();

        // Tier 1 JSON with `not` (must not invert cancel to valid=true).
        let t1_doc = load_json_schema(
            br#"{"not":{"type":"string"}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep1 = validate_json_bytes_with_cancel(
            &t1_doc,
            br#""hello""#,
            &opts,
            &mut sc,
            Some(&AlwaysCancel),
        );
        assert!(rep1.cancelled && rep1.truncated && !rep1.valid, "{rep1:?}");

        // Tier 2 JSON cancels before parsing invalid JSON syntax.
        let t2_json_doc = load_json_schema(
            br#"{"type":"object","unevaluatedProperties":false}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep1_t2 = validate_json_bytes_with_cancel(
            &t2_json_doc,
            br#"{not valid json"#,
            &opts,
            &mut sc,
            Some(&AlwaysCancel),
        );
        assert!(
            rep1_t2.cancelled && rep1_t2.truncated && !rep1_t2.valid,
            "{rep1_t2:?}"
        );

        // Tier 2 Tape with `not`, `if/then/else`, `anyOf`, `oneOf`, `contains`.
        let t2_doc = load_json_schema(
            br#"{"allOf":[{"not":{"type":"integer"}},{"if":{"type":"array"},"then":{"contains":{"type":"integer"}},"else":{"type":"null"}},{"anyOf":[{"type":"array"},{"type":"string"}]},{"oneOf":[{"type":"array"},{"type":"object"}]}]}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let tape = json::build(br#"[1,2]"#).unwrap();
        let rep2 = validate_tape_with_cancel(&t2_doc, &tape, &opts, &mut sc, Some(&AlwaysCancel));
        assert!(rep2.cancelled && rep2.truncated && !rep2.valid, "{rep2:?}");

        // Diag::merge propagates cancelled.
        let mut parent = Diag::new(&opts, "json");
        parent.merge(rep2, None);
        let merged = parent.finish(ExecTier::Tier2TapeVec, ValidationStats::default());
        assert!(
            merged.cancelled && merged.truncated && !merged.valid,
            "{merged:?}"
        );

        // XSD union cancellation (when fmt-xml enabled).
        #[cfg(feature = "fmt-xml")]
        {
            let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
              <xs:element name="v">
                <xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType>
              </xs:element>
            </xs:schema>"#;
            let xdoc = crate::ops::schema::load_xsd_schema(
                xsd,
                &SchemaLoadOptions::default(),
                &EmptyResolver,
            )
            .unwrap();
            let xrep = validate_xml_bytes_with_cancel(
                &xdoc,
                br#"<v>42</v>"#,
                &opts,
                &mut sc,
                Some(&AlwaysCancel),
            );
            assert!(xrep.cancelled && xrep.truncated && !xrep.valid, "{xrep:?}");

            // XML cancels before parsing malformed XML.
            let xrep_bad = validate_xml_bytes_with_cancel(
                &xdoc,
                br#"<unclosed"#,
                &opts,
                &mut sc,
                Some(&AlwaysCancel),
            );
            assert!(
                xrep_bad.cancelled && xrep_bad.truncated && !xrep_bad.valid,
                "{xrep_bad:?}"
            );
        }
    }

    #[test]
    fn max_nodes_enforced_on_json_and_tape() {
        let doc = load_json_schema(
            br#"{"type":"array"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let tight = ValidateOptions::default().with_max_nodes(Some(3));
        let mut sc = ValidateScratch::new();

        // Streamable JSON schema enforces max_nodes in Tier 1 streaming.
        let rep_json = validate_json_bytes(&doc, br#"[1,2,3,4]"#, &tight, &mut sc);
        assert!(!rep_json.valid, "expected max_nodes failure on JSON");
        assert!(rep_json.truncated, "expected truncated=true on max_nodes");
        assert_eq!(rep_json.max_tier_used, ExecTier::Tier1Stream);
        assert_eq!(
            rep_json.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        // Large 50,000-element JSON array fails fast under max_nodes = Some(50).
        let mut big = Vec::with_capacity(100_002);
        big.push(b'[');
        for i in 0..50_000 {
            if i > 0 {
                big.push(b',');
            }
            big.push(b'0');
        }
        big.push(b']');
        let cap50 = ValidateOptions::default().with_max_nodes(Some(50));
        let rep_big = validate_json_bytes(&doc, &big, &cap50, &mut sc);
        assert!(!rep_big.valid, "expected max_nodes failure on large array");
        assert!(rep_big.truncated, "expected truncated=true on large array");
        assert_eq!(rep_big.max_tier_used, ExecTier::Tier1Stream);
        assert_eq!(
            rep_big.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        // Non-streamable JSON schema (with `not`) enforces max_nodes during TapeSink build.
        let doc_t2 = load_json_schema(
            br#"{"allOf":[{"type":"array"},{"not":{"type":"string"}}]}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep_json_t2 = validate_json_bytes(&doc_t2, br#"[1,2,3,4]"#, &tight, &mut sc);
        assert!(!rep_json_t2.valid, "expected max_nodes failure on T2 JSON");
        assert!(rep_json_t2.truncated, "expected truncated=true on T2 JSON");
        assert_eq!(rep_json_t2.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep_json_t2.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        let rep_big_t2 = validate_json_bytes(&doc_t2, &big, &cap50, &mut sc);
        assert!(!rep_big_t2.valid, "expected max_nodes failure on large T2");
        assert!(rep_big_t2.truncated, "expected truncated=true on large T2");
        assert_eq!(rep_big_t2.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep_big_t2.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        // Unconstrained object schema with skipped array property still enforces max_nodes.
        let doc_obj = load_json_schema(
            br#"{"type":"object","properties":{"a":true}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut big_obj = Vec::with_capacity(big.len() + 6);
        big_obj.extend_from_slice(br#"{"a":"#);
        big_obj.extend_from_slice(&big);
        big_obj.push(b'}');
        let rep_obj = validate_json_bytes(&doc_obj, &big_obj, &cap50, &mut sc);
        assert!(!rep_obj.valid, "expected max_nodes failure on skipped prop");
        assert!(rep_obj.truncated, "expected truncated=true on skipped prop");
        assert_eq!(
            rep_obj.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        // Direct tape validation enforces max_nodes.
        let tape = json::build(br#"[1,2,3,4]"#).unwrap();
        let rep_tape = validate_tape(&doc, &tape, &tight, &mut sc);
        assert!(!rep_tape.valid, "expected max_nodes failure on tape");
        assert!(rep_tape.truncated, "expected truncated=true on tape");
        assert_eq!(rep_tape.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep_tape.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        // Small doc within max_nodes passes.
        let rep_ok = validate_json_bytes(&doc, br#"[1]"#, &tight, &mut sc);
        assert!(rep_ok.valid, "expected small JSON doc to pass: {rep_ok:?}");
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xml_depth_and_node_limits_distinguished() {
        let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:element name="a">
            <xs:complexType><xs:sequence>
              <xs:element name="b">
                <xs:complexType><xs:sequence>
                  <xs:element name="c" type="xs:string"/>
                </xs:sequence></xs:complexType>
              </xs:element>
            </xs:sequence></xs:complexType>
          </xs:element>
        </xs:schema>"#;
        let xdoc =
            crate::ops::schema::load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver)
                .unwrap();
        let xml = b"<a><b><c/></b></a>";
        let mut sc = ValidateScratch::new();

        for max_nodes in [Some(100), None] {
            let mut opts = ValidateOptions::default().with_max_nodes(max_nodes);
            opts.max_depth = 2;
            let rep = validate_xml_bytes(&xdoc, xml, &opts, &mut sc);
            assert!(
                !rep.valid,
                "expected depth failure (max_nodes={max_nodes:?}): {rep:?}"
            );
            assert!(
                rep.truncated,
                "expected truncated=true (max_nodes={max_nodes:?})"
            );
            assert_eq!(rep.max_tier_used, ExecTier::Tier2TapeVec);
            assert_eq!(rep.details.first().map(|d| d.rule_id), Some("max-depth"));
            assert_eq!(
                rep.result.findings[0].loc.as_ref().map(|l| l.offset),
                Some(6),
                "expected exact byte offset of <c/>"
            );
        }

        let opts_nodes = ValidateOptions::default().with_max_nodes(Some(2));
        let rep_nodes = validate_xml_bytes(&xdoc, xml, &opts_nodes, &mut sc);
        assert!(
            !rep_nodes.valid,
            "expected node limit failure: {rep_nodes:?}"
        );
        assert!(rep_nodes.truncated, "expected truncated=true on max-nodes");
        assert_eq!(rep_nodes.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep_nodes.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );
        assert_eq!(
            rep_nodes.result.findings[0].loc.as_ref().map(|l| l.offset),
            Some(0),
            "expected exact failing byte offset of <a> for XML max_nodes=2"
        );

        let opts_nodes_3 = ValidateOptions::default().with_max_nodes(Some(3));
        let rep_nodes_3 = validate_xml_bytes(&xdoc, xml, &opts_nodes_3, &mut sc);
        assert!(
            !rep_nodes_3.valid,
            "expected node limit failure: {rep_nodes_3:?}"
        );
        assert!(
            rep_nodes_3.truncated,
            "expected truncated=true on max-nodes=3"
        );
        assert_eq!(rep_nodes_3.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep_nodes_3.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );
        assert_eq!(
            rep_nodes_3.result.findings[0]
                .loc
                .as_ref()
                .map(|l| l.offset),
            Some(3),
            "expected exact failing byte offset of <b> for XML max_nodes=3"
        );

        let rep_self_close = validate_xml_bytes(&xdoc, b"<a/>", &opts_nodes, &mut sc);
        assert!(
            !rep_self_close.valid,
            "expected node limit failure on <a/>: {rep_self_close:?}"
        );
        assert!(rep_self_close.truncated);
        assert_eq!(
            rep_self_close.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );
        assert_eq!(
            rep_self_close.result.findings[0]
                .loc
                .as_ref()
                .map(|l| l.offset),
            Some(0),
            "expected exact failing byte offset of <a/> for XML max_nodes=2"
        );
    }

    #[test]
    fn t1_sink_stops_immediately_after_spool_truncation() {
        // Default ValidateOptions: fail_fast = false, max_errors = 64.
        let schema = br#"{"type":"object","properties":{"a":{"not":{"type":"null"}},"b":{"type":"integer"}}}"#;
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let src = br#"{"a":{"x":[1,2,3]},"b":"wrong"}"#;
        let mut sc = ValidateScratch::new();

        // 1. max_nodes truncation inside spool() must stop before checking "b".
        let opts_nodes = ValidateOptions::default().with_max_nodes(Some(3));
        assert!(!opts_nodes.fail_fast);
        assert_eq!(opts_nodes.max_errors, 64);
        let rep_nodes = validate_json_bytes(&doc, src, &opts_nodes, &mut sc);
        assert!(rep_nodes.truncated);
        assert_eq!(rep_nodes.details.len(), 1, "got: {rep_nodes:?}");
        assert_eq!(rep_nodes.details[0].rule_id, "max-nodes");

        // 2. max_depth truncation inside spool() must stop before checking "b".
        let opts_depth = ValidateOptions {
            max_depth: 2,
            ..ValidateOptions::default()
        };
        let rep_depth = validate_json_bytes(&doc, src, &opts_depth, &mut sc);
        assert!(rep_depth.truncated);
        assert_eq!(rep_depth.details.len(), 1, "got: {rep_depth:?}");
        assert_eq!(rep_depth.details[0].rule_id, "max-depth");

        // 3. max_steps truncation inside spool() must stop before checking "b".
        let s_allof =
            br#"{"type":"object","properties":{"a":{"allOf":[{"type":"object"}]},"b":{"type":"integer"}}}"#;
        let doc_allof =
            load_json_schema(s_allof, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let opts_steps = ValidateOptions {
            max_steps: 4,
            ..ValidateOptions::default()
        };
        let rep_steps = validate_json_bytes(&doc_allof, src, &opts_steps, &mut sc);
        assert!(rep_steps.truncated);
        assert_eq!(rep_steps.details.len(), 1, "got: {rep_steps:?}");
        assert_eq!(rep_steps.details[0].rule_id, "max-steps");

        // 4. skipped_subtrees matches with and without max_nodes for both scalar and container skips.
        let s2 = br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#;
        let doc2 = load_json_schema(s2, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let src2 = br#"{"keep":1,"skip_scalar":"x","skip_obj":{"k":2}}"#;
        let rep_unbounded = validate_json_bytes(&doc2, src2, &ValidateOptions::default(), &mut sc);
        let rep_bounded = validate_json_bytes(
            &doc2,
            src2,
            &ValidateOptions::default().with_max_nodes(Some(100)),
            &mut sc,
        );
        assert!(rep_unbounded.valid && rep_bounded.valid);
        assert_eq!(rep_unbounded.stats.skipped_subtrees, 2);
        assert_eq!(
            rep_bounded.stats.skipped_subtrees,
            rep_unbounded.stats.skipped_subtrees
        );
    }

    #[test]
    fn tape_val_eval_silent_propagates_max_steps_and_max_depth() {
        let cases: &[(&str, &[u8], &[u8])] = &[
            ("not-depth", br#"{"not":{"type":"object"}}"#, br#"{"x":1}"#),
            (
                "if-depth",
                br#"{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"object"}}"#,
                br#"{"x":1}"#,
            ),
            (
                "oneOf-depth",
                br#"{"oneOf":[{"type":"object"},{"type":"integer"}]}"#,
                br#"{"x":1}"#,
            ),
        ];
        let mut sc = ValidateScratch::new();

        for &(name, schema, src) in cases {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
            let tape =
                crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

            // Direct Tier 2 hitting max_depth inside eval_silent.
            let opts_d = ValidateOptions {
                max_depth: 0,
                ..ValidateOptions::default()
            };
            let rep_d = validate_tape_node(&doc, doc.root, &tape, 0, &opts_d, &mut sc, 0, "", None);
            assert!(
                !rep_d.valid && rep_d.truncated && !rep_d.details.is_empty(),
                "{name} tier2 max_depth: {rep_d:?}"
            );
            assert_eq!(rep_d.details[0].rule_id, "max-depth", "{name}: {rep_d:?}");

            // Direct Tier 2 hitting max_steps inside eval_silent.
            let opts_s = ValidateOptions {
                max_steps: 1,
                ..ValidateOptions::default()
            };
            let rep_s = validate_tape_node(&doc, doc.root, &tape, 0, &opts_s, &mut sc, 0, "", None);
            assert!(
                !rep_s.valid && rep_s.truncated && !rep_s.details.is_empty(),
                "{name} tier2 max_steps: {rep_s:?}"
            );
            assert_eq!(rep_s.details[0].rule_id, "max-steps", "{name}: {rep_s:?}");
        }

        // Tier 1 spool() with trailing invalid sibling "b":"wrong".
        let spool_cases: &[(&str, &[u8], &str, usize, usize)] = &[
            (
                "not-spool-depth",
                br#"{"type":"object","properties":{"a":{"not":{"type":"object","properties":{"x":{"not":{"type":"string"}}}}},"b":{"type":"integer"}}}"#,
                "max-depth",
                2,
                ValidateOptions::default().max_steps,
            ),
            (
                "not-spool-steps",
                br#"{"type":"object","properties":{"a":{"not":{"type":"object"}},"b":{"type":"integer"}}}"#,
                "max-steps",
                ValidateOptions::default().max_depth,
                2,
            ),
            (
                "if-spool-depth",
                br#"{"type":"object","properties":{"a":{"if":{"type":"object","properties":{"x":{"not":{"type":"string"}}}},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#,
                "max-depth",
                2,
                ValidateOptions::default().max_steps,
            ),
            (
                "if-spool-steps",
                br#"{"type":"object","properties":{"a":{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#,
                "max-steps",
                ValidateOptions::default().max_depth,
                2,
            ),
            (
                "oneOf-spool-depth",
                br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object","properties":{"x":{"not":{"type":"string"}}}},{"type":"integer"}]},"b":{"type":"integer"}}}"#,
                "max-depth",
                2,
                ValidateOptions::default().max_steps,
            ),
            (
                "oneOf-spool-steps",
                br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object"},{"type":"integer"}]},"b":{"type":"integer"}}}"#,
                "max-steps",
                ValidateOptions::default().max_depth,
                2,
            ),
        ];
        let src = br#"{"a":{"x":1},"b":"wrong"}"#;
        for &(name, schema, expected_rule, max_depth, max_steps) in spool_cases {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
            let opts = ValidateOptions {
                max_depth,
                max_steps,
                ..ValidateOptions::default()
            };
            let rep = validate_json_bytes(&doc, src, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated && !rep.details.is_empty(),
                "{name}: {rep:?}"
            );
            assert_eq!(rep.details[0].rule_id, expected_rule, "{name}: {rep:?}");
            assert_eq!(
                rep.details.len(),
                1,
                "{name} should stop before trailing invalid sibling b: {rep:?}"
            );
        }
    }

    #[test]
    fn tape_val_eval_silent_fails_fast_when_already_truncated() {
        let mut sc = ValidateScratch::new();
        let tail_cases: &[(&str, &[u8], &[u8])] = &[
            (
                "allOf-if",
                br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"null"}}]}"#,
                br#"{"x":{}}"#,
            ),
            (
                "allOf-anyOf",
                br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"anyOf":[{"type":"string"},{"type":"integer"}]}]}"#,
                br#"{"x":{}}"#,
            ),
            (
                "allOf-oneOf",
                br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"oneOf":[{"type":"string"},{"type":"integer"}]}]}"#,
                br#"{"x":{}}"#,
            ),
            (
                "allOf-not",
                br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"not":{"type":"object"}}]}"#,
                br#"{"x":{}}"#,
            ),
            (
                "items-contains",
                br#"{"type":"array","items":{"type":"object","properties":{"x":{"type":"object"}}},"contains":{"type":"string"},"unevaluatedItems":false}"#,
                br#"[{"x":{}}]"#,
            ),
            (
                "contains-unique-uneval",
                br#"{"type":"array","contains":{"type":"object","properties":{"x":{"type":"object"}}},"uniqueItems":true,"unevaluatedItems":false}"#,
                br#"[{"x":{}},{"x":{}}]"#,
            ),
        ];

        for &(name, schema, src) in tail_cases {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
            let tape =
                crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

            for (mode, opts) in [
                (
                    "max-depth",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_depth: 1,
                        ..ValidateOptions::default()
                    },
                ),
                (
                    "max-steps",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_steps: 2,
                        ..ValidateOptions::default()
                    },
                ),
            ] {
                let rep = validate_tape_node(&doc, doc.root, &tape, 0, &opts, &mut sc, 0, "", None);
                assert!(
                    !rep.valid && rep.truncated,
                    "{name}/{mode} should be invalid+truncated: {rep:?}"
                );
                assert_eq!(
                    rep.details.len(),
                    1,
                    "{name}/{mode} should not emit extra errors after truncation: {rep:?}"
                );
                assert_eq!(rep.details[0].rule_id, mode, "{name}/{mode}: {rep:?}");
            }
        }

        // uniqueItems hitting max-depth when steps == max_steps must not fall into unevaluatedItems.
        let uq_schema = br#"{"type":"array","uniqueItems":true,"unevaluatedItems":false}"#;
        let uq_doc =
            load_json_schema(uq_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let uq_tape =
            crate::formats::json::build_with_options(br#"[[1],[2]]"#, ParseOptions::default())
                .unwrap();
        let uq_opts = ValidateOptions {
            fail_fast: false,
            max_errors: 64,
            max_depth: 1,
            max_steps: 1,
            ..ValidateOptions::default()
        };
        let uq_rep = validate_tape_node(
            &uq_doc,
            uq_doc.root,
            &uq_tape,
            0,
            &uq_opts,
            &mut sc,
            0,
            "",
            None,
        );
        assert!(
            !uq_rep.valid && uq_rep.truncated,
            "uniqueItems should truncate: {uq_rep:?}"
        );
        assert_eq!(
            uq_rep.details.len(),
            1,
            "uniqueItems must not fall into eval_uneval: {uq_rep:?}"
        );
        assert_eq!(uq_rep.details[0].rule_id, "max-depth", "{uq_rep:?}");

        // Direct TapeVal::eval_silent check with pt == true (both silent = false and silent = true).
        let simple_doc = load_json_schema(
            br#"{"type":"object"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let simple_tape =
            crate::formats::json::build_with_options(br#"{}"#, ParseOptions::default()).unwrap();
        let opts = ValidateOptions {
            fail_fast: false,
            max_errors: 64,
            ..ValidateOptions::default()
        };
        for silent_mode in [false, true] {
            let mut diag = Diag::new(&opts, "json");
            diag.truncated = true;
            diag.silent = silent_mode;
            let mut tv = TapeVal {
                doc: &simple_doc,
                tape: &simple_tape,
                opts: &opts,
                sc: &mut sc,
                cancel: None,
                diag,
                dyn_sc: DynScope::new(&simple_doc),
                stats: ValidationStats::default(),
                tier: ExecTier::Tier2TapeVec,
            };
            let res = tv.eval_silent(simple_doc.root, 0, 0, &mut Ann::default());
            assert_eq!(res, Err(()));
            assert_eq!(tv.stats.steps, 0);
            assert_eq!(tv.diag.silent_failed, silent_mode);
            assert!(tv.diag.details.is_empty());
        }
    }

    #[test]
    fn nested_eval_silent_propagates_depth_steps_and_cancel() {
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                let cur = self.left.load(Ordering::Relaxed);
                if cur == 0 {
                    true
                } else {
                    self.left.fetch_sub(1, Ordering::Relaxed);
                    false
                }
            }
        }

        struct NestedCase {
            name: &'static str,
            schema: &'static [u8],
            src: &'static [u8],
            max_depth: usize,
            max_steps: usize,
        }
        let cases = [
            NestedCase {
                name: "not-in-not",
                schema: br#"{"not":{"not":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#,
                src: br#"{"x":1}"#,
                max_depth: 2,
                max_steps: 3,
            },
            NestedCase {
                name: "oneOf-in-anyOf",
                schema: br#"{"anyOf":[{"oneOf":[{"type":"object","properties":{"x":{"type":"integer"}}},{"type":"string"}]},{"type":"null"}]}"#,
                src: br#"{"x":1}"#,
                max_depth: 2,
                max_steps: 3,
            },
            NestedCase {
                name: "contains-in-not",
                schema: br#"{"not":{"type":"array","contains":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#,
                src: br#"[{"x":1}]"#,
                max_depth: 2,
                max_steps: 3,
            },
        ];

        let mut sc = ValidateScratch::new();
        for NestedCase {
            name,
            schema,
            src,
            max_depth,
            max_steps,
        } in cases
        {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
            let tape =
                crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

            let opts_d = ValidateOptions {
                max_depth,
                fail_fast: false,
                max_errors: 64,
                ..ValidateOptions::default()
            };
            let rep_d = validate_tape_node(&doc, doc.root, &tape, 0, &opts_d, &mut sc, 0, "", None);
            assert!(
                !rep_d.valid && rep_d.truncated && rep_d.details.len() == 1,
                "{name} max_depth: {rep_d:?}"
            );
            assert_eq!(rep_d.details[0].rule_id, "max-depth", "{name}: {rep_d:?}");

            let opts_s = ValidateOptions {
                max_steps,
                fail_fast: false,
                max_errors: 64,
                ..ValidateOptions::default()
            };
            let rep_s = validate_tape_node(&doc, doc.root, &tape, 0, &opts_s, &mut sc, 0, "", None);
            assert!(
                !rep_s.valid && rep_s.truncated && rep_s.details.len() == 1,
                "{name} max_steps: {rep_s:?}"
            );
            assert_eq!(rep_s.details[0].rule_id, "max-steps", "{name}: {rep_s:?}");

            let tok = CancelAfter {
                left: AtomicUsize::new(2),
            };
            let opts_c = ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                ..ValidateOptions::default()
            };
            let rep_c = validate_tape_node(
                &doc,
                doc.root,
                &tape,
                0,
                &opts_c,
                &mut sc,
                0,
                "",
                Some(&tok),
            );
            assert!(
                !rep_c.valid && rep_c.truncated && rep_c.cancelled,
                "{name} cancel: {rep_c:?}"
            );
        }
    }

    #[test]
    fn t1_sink_count_only_depth_cancel_and_skipped_parity() {
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                let cur = self.left.load(Ordering::Relaxed);
                if cur == 0 {
                    true
                } else {
                    self.left.fetch_sub(1, Ordering::Relaxed);
                    false
                }
            }
        }

        let schema = br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#;
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let mut sc = ValidateScratch::new();

        // 1. CountOnly frame hitting max_depth inside a skipped container under max_nodes = Some.
        let deep_src = br#"{"a":[[[1]]]}"#;
        let opts_depth = ValidateOptions {
            max_depth: 2,
            ..ValidateOptions::default()
        }
        .with_max_nodes(Some(100));
        let rep_depth = validate_json_bytes(&doc, deep_src, &opts_depth, &mut sc);
        assert!(!rep_depth.valid && rep_depth.truncated, "{rep_depth:?}");
        assert_eq!(rep_depth.details.len(), 1, "{rep_depth:?}");
        assert_eq!(rep_depth.details[0].rule_id, "max-depth", "{rep_depth:?}");

        // 2. CancelToken firing inside a skipped container under max_nodes = Some.
        let tok = CancelAfter {
            left: AtomicUsize::new(2),
        };
        let opts_nodes = ValidateOptions::default().with_max_nodes(Some(100));
        let rep_cancel =
            validate_json_bytes_with_cancel(&doc, deep_src, &opts_nodes, &mut sc, Some(&tok));
        assert!(
            !rep_cancel.valid && rep_cancel.truncated && rep_cancel.cancelled,
            "{rep_cancel:?}"
        );

        // 3. skipped_subtrees and step-count parity for {"a":[1,2]} and {"a":1} under
        //    max_nodes = Some(100) vs None.
        for parity_src in [br#"{"a":[1,2]}"#.as_slice(), br#"{"a":1}"#.as_slice()] {
            let rep_unbounded =
                validate_json_bytes(&doc, parity_src, &ValidateOptions::default(), &mut sc);
            let rep_bounded = validate_json_bytes(&doc, parity_src, &opts_nodes, &mut sc);
            assert!(rep_unbounded.valid && rep_bounded.valid);
            assert_eq!(rep_unbounded.stats.skipped_subtrees, 1);
            assert_eq!(
                rep_bounded.stats.skipped_subtrees,
                rep_unbounded.stats.skipped_subtrees
            );
            assert_eq!(
                rep_bounded.stats.steps,
                rep_unbounded.stats.steps,
                "skipped property under max_nodes must not consume extra steps for {}",
                core::str::from_utf8(parity_src).unwrap()
            );
        }
    }

    #[test]
    fn tape_val_eval_obj_post_truncation_guards() {
        struct ObjGuardCase {
            name: &'static str,
            schema: &'static [u8],
            src: &'static [u8],
            max_depth: usize,
            max_steps: usize,
        }
        let cases = [
            ObjGuardCase {
                name: "properties-then-dependentSchemas",
                schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#,
                src: br#"{"a":{"b":{}}}"#,
                max_depth: 1,
                max_steps: 2,
            },
            ObjGuardCase {
                name: "additionalProperties-then-dependentSchemas",
                schema: br#"{"type":"object","additionalProperties":{"type":"object","properties":{"b":{"type":"object"}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#,
                src: br#"{"a":{"b":{}}}"#,
                max_depth: 1,
                max_steps: 2,
            },
            ObjGuardCase {
                name: "properties-then-unevaluatedProperties",
                schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"unevaluatedProperties":false}"#,
                src: br#"{"u":1,"a":{"b":{}}}"#,
                max_depth: 1,
                max_steps: 2,
            },
            ObjGuardCase {
                name: "dependentSchemas-then-unevaluatedProperties",
                schema: br#"{"type":"object","properties":{"a":{"type":"integer"}},"dependentSchemas":{"a":{"type":"object","properties":{"x":{"type":"object"}}}},"unevaluatedProperties":false}"#,
                src: br#"{"u":1,"a":1,"x":{}}"#,
                max_depth: 1,
                max_steps: 3,
            },
            ObjGuardCase {
                name: "propertyNames-then-properties",
                schema: br#"{"type":"object","propertyNames":{"not":{"type":"number"}},"properties":{"a":{"type":"integer"}}}"#,
                src: br#"{"a":"wrong"}"#,
                max_depth: 1,
                max_steps: 2,
            },
            ObjGuardCase {
                name: "properties-then-patternProperties",
                schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"patternProperties":{"^a":{"type":"integer"}}}"#,
                src: br#"{"a":{"b":{}}}"#,
                max_depth: 1,
                max_steps: 2,
            },
            ObjGuardCase {
                name: "patternProperties-then-patternProperties",
                schema: br#"{"type":"object","patternProperties":{"^a":{"type":"object","properties":{"b":{"type":"object"}}},"a$":{"type":"integer"}}}"#,
                src: br#"{"a":{"b":{}}}"#,
                max_depth: 1,
                max_steps: 2,
            },
        ];

        let mut sc = ValidateScratch::new();
        for ObjGuardCase {
            name,
            schema,
            src,
            max_depth,
            max_steps,
        } in cases
        {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
            let tape =
                crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

            for (expected_rule, opts) in [
                (
                    "max-depth",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_depth,
                        ..ValidateOptions::default()
                    },
                ),
                (
                    "max-steps",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_steps,
                        ..ValidateOptions::default()
                    },
                ),
            ] {
                let rep = validate_tape_node(&doc, doc.root, &tape, 0, &opts, &mut sc, 0, "", None);
                assert!(
                    !rep.valid && rep.truncated,
                    "{name}/{expected_rule} should truncate: {rep:?}"
                );
                assert_eq!(
                    rep.details.len(),
                    1,
                    "{name}/{expected_rule} must not emit extra errors after truncation: {rep:?}"
                );
                assert_eq!(
                    rep.details[0].rule_id, expected_rule,
                    "{name}/{expected_rule}: {rep:?}"
                );
            }
        }
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn xsd_union_truncation_propagates_max_depth_and_max_steps() {
        let mut sc = ValidateScratch::new();
        let xml = br#"<v>42</v>"#;

        // 1. Direct <xs:union> hitting max_depth and max_steps.
        let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:element name="v">
            <xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let doc =
            crate::ops::schema::load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver)
                .unwrap();
        assert!(validate_xml_bytes(&doc, xml, &ValidateOptions::default(), &mut sc).valid);

        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 3,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&doc, xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "direct union/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "direct union/{expected_rule}: {rep:?}"
            );
        }

        // 2. Nested <xs:union> inside <xs:union> hitting max_depth and max_steps (exercises `ps == true`).
        let nested_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:simpleType name="Inner">
            <xs:union memberTypes="xs:integer xs:boolean"/>
          </xs:simpleType>
          <xs:element name="v">
            <xs:simpleType><xs:union memberTypes="Inner xs:date"/></xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let nested_doc = crate::ops::schema::load_xsd_schema(
            nested_xsd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        assert!(validate_xml_bytes(&nested_doc, xml, &ValidateOptions::default(), &mut sc).valid);
        let nested_bad = validate_xml_bytes(
            &nested_doc,
            br#"<v>nope</v>"#,
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(
            !nested_bad.valid && !nested_bad.truncated,
            "nested union mismatch: {nested_bad:?}"
        );
        assert_eq!(
            nested_bad
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["xsd-union"],
            "nested union mismatch: {nested_bad:?}"
        );

        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 2,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 4,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&nested_doc, xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "nested union/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "nested union/{expected_rule}: {rep:?}"
            );
        }

        // 3. CancelToken firing inside direct and nested <xs:union>.
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                let cur = self.left.load(Ordering::Relaxed);
                if cur == 0 {
                    true
                } else {
                    self.left.fetch_sub(1, Ordering::Relaxed);
                    false
                }
            }
        }
        let cancel_opts = ValidateOptions {
            fail_fast: false,
            max_errors: 64,
            ..ValidateOptions::default()
        };
        for (name, target_doc, checks_before_cancel, min_steps) in [
            ("direct-union", &doc, 4usize, 3usize),
            ("nested-union", &nested_doc, 5usize, 4usize),
        ] {
            let tok = CancelAfter {
                left: AtomicUsize::new(checks_before_cancel),
            };
            let rep =
                validate_xml_bytes_with_cancel(target_doc, xml, &cancel_opts, &mut sc, Some(&tok));
            assert!(
                !rep.valid && rep.truncated && rep.cancelled,
                "{name} cancel should mark cancelled+truncated: {rep:?}"
            );
            assert!(
                rep.details.is_empty(),
                "{name} cancel must not emit xsd-union or spurious errors: {rep:?}"
            );
            assert!(
                rep.stats.steps >= min_steps,
                "{name} cancel must fire inside union evaluation: {rep:?}"
            );
        }

        // 4. <xs:restriction base="U"><xs:pattern .../></xs:restriction> where U hits max-depth /
        //    max-steps must NOT continue to emit a spurious "pattern" error.
        let rest_union_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:simpleType name="U">
            <xs:union memberTypes="xs:integer xs:boolean"/>
          </xs:simpleType>
          <xs:element name="v">
            <xs:simpleType>
              <xs:restriction base="U">
                <xs:pattern value="[a-z]+"/>
              </xs:restriction>
            </xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let rest_union_doc = crate::ops::schema::load_xsd_schema(
            rest_union_xsd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rest_union_baseline =
            validate_xml_bytes(&rest_union_doc, xml, &ValidateOptions::default(), &mut sc);
        assert_eq!(
            rest_union_baseline
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["pattern"],
            "baseline restriction over union should fail pattern: {rest_union_baseline:?}"
        );
        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 2,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 4,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&rest_union_doc, xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "restriction-over-union/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "restriction-over-union/{expected_rule} must not emit pattern: {rep:?}"
            );
        }

        // 5. <xs:list itemType="xs:integer"/> on `<v>1 2 3</v>` hitting max-depth emits only 1
        //    "max-depth" finding (not 3), and restriction-over-list skips facets after truncation.
        let list_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:element name="v">
            <xs:simpleType><xs:list itemType="xs:integer"/></xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let list_doc = crate::ops::schema::load_xsd_schema(
            list_xsd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let list_xml = br#"<v>1 2 3</v>"#;
        assert!(
            validate_xml_bytes(&list_doc, list_xml, &ValidateOptions::default(), &mut sc).valid
        );
        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 4,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&list_doc, list_xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "list/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "list/{expected_rule} must stop after first truncated item: {rep:?}"
            );
        }

        let rest_list_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:simpleType name="IntList">
            <xs:list itemType="xs:integer"/>
          </xs:simpleType>
          <xs:element name="v">
            <xs:simpleType>
              <xs:restriction base="IntList">
                <xs:minLength value="10"/>
              </xs:restriction>
            </xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let rest_list_doc = crate::ops::schema::load_xsd_schema(
            rest_list_xsd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rest_list_base = validate_xml_bytes(
            &rest_list_doc,
            list_xml,
            &ValidateOptions::default(),
            &mut sc,
        );
        assert_eq!(
            rest_list_base
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["minLength"],
            "baseline restricted list should fail minLength: {rest_list_base:?}"
        );
        let rest_list_depth = validate_xml_bytes(
            &rest_list_doc,
            list_xml,
            &ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 2,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rest_list_depth.valid && rest_list_depth.truncated,
            "restricted list should truncate: {rest_list_depth:?}"
        );
        assert_eq!(
            rest_list_depth
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "restricted list must not emit minLength after max-depth: {rest_list_depth:?}"
        );

        // 6. Multi-attribute and multi-child (<xs:sequence> and <xs:all>) XSD truncation stops
        //    early on `at_limit()` without emitting trailing attr/required/content errors.
        let attrs_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:element name="item">
            <xs:complexType>
              <xs:simpleContent>
                <xs:extension base="xs:integer">
                  <xs:attribute name="a" type="xs:integer"/>
                  <xs:attribute name="b" type="xs:integer"/>
                  <xs:attribute name="c" type="xs:string" use="required"/>
                </xs:extension>
              </xs:simpleContent>
            </xs:complexType>
          </xs:element>
        </xs:schema>"#;
        let attrs_doc = crate::ops::schema::load_xsd_schema(
            attrs_xsd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let attrs_xml = br#"<item a="1" b="bad">notint</item>"#;
        let attrs_base =
            validate_xml_bytes(&attrs_doc, attrs_xml, &ValidateOptions::default(), &mut sc);
        assert!(
            attrs_base.details.len() >= 3,
            "baseline multi-attr XML should emit attr + required + content errors: {attrs_base:?}"
        );
        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 2,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&attrs_doc, attrs_xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "multi-attr/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "multi-attr/{expected_rule} must bail before sibling/required attrs and content: {rep:?}"
            );
        }

        for (kind, group_open, group_close) in [
            ("sequence", "<xs:sequence>", "</xs:sequence>"),
            ("all", "<xs:all>", "</xs:all>"),
        ] {
            let children_xsd = format!(
                r#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
                  <xs:simpleType name="U">
                    <xs:union memberTypes="xs:integer xs:boolean"/>
                  </xs:simpleType>
                  <xs:element name="root">
                    <xs:complexType>
                      {group_open}
                        <xs:element name="a" type="U"/>
                        <xs:element name="b" type="xs:integer"/>
                        <xs:element name="c" type="xs:string"/>
                      {group_close}
                    </xs:complexType>
                  </xs:element>
                </xs:schema>"#
            );
            let children_doc = crate::ops::schema::load_xsd_schema(
                children_xsd.as_bytes(),
                &SchemaLoadOptions::default(),
                &EmptyResolver,
            )
            .unwrap();
            let children_xml = br#"<root><a>42</a><b>oops</b></root>"#;
            let children_base = validate_xml_bytes(
                &children_doc,
                children_xml,
                &ValidateOptions::default(),
                &mut sc,
            );
            assert!(
                children_base.details.len() >= 2,
                "baseline {kind} should fail child b and missing child c: {children_base:?}"
            );
            for (expected_rule, opts) in [
                (
                    "max-depth",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_depth: 3,
                        ..ValidateOptions::default()
                    },
                ),
                (
                    "max-steps",
                    ValidateOptions {
                        fail_fast: false,
                        max_errors: 64,
                        max_steps: 5,
                        ..ValidateOptions::default()
                    },
                ),
            ] {
                let rep = validate_xml_bytes(&children_doc, children_xml, &opts, &mut sc);
                assert!(
                    !rep.valid && rep.truncated,
                    "multi-child {kind}/{expected_rule} should truncate: {rep:?}"
                );
                assert_eq!(
                    rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                    vec![expected_rule],
                    "multi-child {kind}/{expected_rule} must bail before child b and missing c: {rep:?}"
                );
            }
        }
    }

    #[test]
    fn t1_sink_spool_cancel_aborts_immediately() {
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
            calls: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.calls.fetch_add(1, Ordering::Relaxed);
                let cur = self.left.load(Ordering::Relaxed);
                if cur == 0 {
                    true
                } else {
                    self.left.fetch_sub(1, Ordering::Relaxed);
                    false
                }
            }
        }

        let schema = br#"{"type":"object","properties":{"a":{"anyOf":[{"type":"array","items":{"type":"integer"}},{"type":"string"}]},"b":{"type":"integer"}}}"#;
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let mut sc = ValidateScratch::new();
        let opts = ValidateOptions::default();

        // 1. Cancel fires on a scalar inside a spooled Tier 2 array property.
        let scalar_arr = br#"{"a":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16],"b":1}"#;
        let tok_scalar = CancelAfter {
            left: AtomicUsize::new(4),
            calls: AtomicUsize::new(0),
        };
        let rep_scalar =
            validate_json_bytes_with_cancel(&doc, scalar_arr, &opts, &mut sc, Some(&tok_scalar));
        assert!(
            !rep_scalar.valid && rep_scalar.truncated && rep_scalar.cancelled,
            "scalar inside spooled array must cancel: {rep_scalar:?}"
        );
        assert!(rep_scalar.details.is_empty(), "{rep_scalar:?}");
        assert_eq!(
            rep_scalar.stats.spooled_subtrees, 0,
            "abort inside StreamFrame::Spool must happen before spool(): {rep_scalar:?}"
        );
        assert_eq!(
            tok_scalar.calls.load(Ordering::Relaxed),
            5,
            "must abort immediately on first element inside spooled array"
        );

        // 2. Cancel fires on a nested container open inside a spooled Tier 2 array property.
        let nested_arr = br#"{"a":[[[[[[[[1]]]]]]]],"b":1}"#;
        let tok_open = CancelAfter {
            left: AtomicUsize::new(4),
            calls: AtomicUsize::new(0),
        };
        let rep_open =
            validate_json_bytes_with_cancel(&doc, nested_arr, &opts, &mut sc, Some(&tok_open));
        assert!(
            !rep_open.valid && rep_open.truncated && rep_open.cancelled,
            "nested open inside spooled array must cancel: {rep_open:?}"
        );
        assert!(rep_open.details.is_empty(), "{rep_open:?}");
        assert_eq!(
            rep_open.stats.spooled_subtrees, 0,
            "abort inside StreamFrame::Spool on_open must happen before spool(): {rep_open:?}"
        );
        assert_eq!(
            tok_open.calls.load(Ordering::Relaxed),
            5,
            "must abort immediately on nested container open inside spooled array"
        );
    }

    #[test]
    fn t1_sink_unique_items_skipped_at_limit_and_truncates_scratch() {
        let mut sc = ValidateScratch::new();

        // 1. Large scalar array (>16 elements) violating both maxItems and uniqueItems.
        let scalar_schema = br#"{"type":"array","maxItems":17,"uniqueItems":true}"#;
        let scalar_doc =
            load_json_schema(scalar_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let scalar_src = br#"[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]"#;
        let base_scalar = validate_json_bytes(
            &scalar_doc,
            scalar_src,
            &ValidateOptions::default(),
            &mut sc,
        );
        assert_eq!(
            base_scalar
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["maxItems", "uniqueItems"],
            "baseline large array should report both maxItems and uniqueItems: {base_scalar:?}"
        );
        let ff_scalar = validate_json_bytes(
            &scalar_doc,
            scalar_src,
            &ValidateOptions::fail_fast(),
            &mut sc,
        );
        assert!(!ff_scalar.valid && ff_scalar.truncated, "{ff_scalar:?}");
        assert_eq!(
            ff_scalar
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["maxItems"],
            "fail_fast must skip uniqueItems after maxItems: {ff_scalar:?}"
        );
        assert!(
            sc.unique_elems.is_empty(),
            "scratch.unique_elems must stay clean after fail_fast"
        );

        // 2. Container-element array violating both maxItems and uniqueItems.
        let cont_schema = br#"{"type":"array","maxItems":2,"uniqueItems":true}"#;
        let cont_doc =
            load_json_schema(cont_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let cont_src = br#"[{"a":1},{"a":1},{"a":2}]"#;
        let base_cont =
            validate_json_bytes(&cont_doc, cont_src, &ValidateOptions::default(), &mut sc);
        assert_eq!(
            base_cont
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["maxItems", "uniqueItems"],
            "baseline container array should report both maxItems and uniqueItems: {base_cont:?}"
        );
        let ff_cont =
            validate_json_bytes(&cont_doc, cont_src, &ValidateOptions::fail_fast(), &mut sc);
        assert!(!ff_cont.valid && ff_cont.truncated, "{ff_cont:?}");
        assert_eq!(
            ff_cont
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["maxItems"],
            "fail_fast must skip container uniqueItems after maxItems: {ff_cont:?}"
        );
        assert!(
            sc.unique_elems.is_empty(),
            "scratch.unique_elems must stay clean after container fail_fast"
        );

        // 3. Direct T1Sink check verifying on_close itself truncates scratch.unique_elems back to
        //    uq.base when skipping finish_unique_large_or_container at_limit().
        let nested_schema = br#"{"type":"array","uniqueItems":true,"prefixItems":[{"type":"integer"},{"type":"integer"},{"type":"array","maxItems":17,"uniqueItems":true}]}"#;
        let nested_doc =
            load_json_schema(nested_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let nested_src = br#"[100,200,[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]]"#;
        let ff = ValidateOptions::fail_fast();
        sc.unique_elems.clear();
        let mut sink = T1Sink {
            doc: &nested_doc,
            root: nested_doc.root,
            src: nested_src,
            opts: &ff,
            scratch: &mut sc,
            cancel: None,
            diag: Diag::new(&ff, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: true,
        };
        let err = json::parse_with_options(nested_src, &mut sink, ParseOptions::default())
            .expect_err("inner maxItems under fail_fast must abort sink");
        assert_eq!(err.kind, ParseErrorKind::SinkAborted);
        assert_eq!(
            sink.scratch.unique_elems.len(),
            2,
            "inner on_close must truncate unique_elems back to outer uq.base (2)"
        );
        assert_eq!(
            sink.diag
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["maxItems"]
        );
    }

    #[test]
    fn t1_sink_spool_subtracts_frame_depth() {
        let src = br#"{"x":1}"#;
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();
        let mut sc = ValidateScratch::new();

        // Scalar at nesting depth 1 with 3 combinator layers exceeds max_depth = 3 (1 + 3 = 4 > 3).
        for (name, schema) in [
            (
                "3x-not",
                br#"{"type":"object","properties":{"x":{"not":{"not":{"not":{"type":"string"}}}}}}"#
                    .as_slice(),
            ),
            (
                "3x-anyOf",
                br#"{"type":"object","properties":{"x":{"anyOf":[{"anyOf":[{"anyOf":[{"type":"integer"},{"type":"boolean"}]},{"type":"string"}]},{"type":"array"}]}}}"#
                    .as_slice(),
            ),
        ] {
            let doc =
                load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();

            let opts_3 = ValidateOptions {
                max_depth: 3,
                ..ValidateOptions::default()
            };
            let rep_json_3 = validate_json_bytes(&doc, src, &opts_3, &mut sc);
            assert!(
                !rep_json_3.valid && rep_json_3.truncated,
                "{name}: spooled scalar at depth 1 + 3 combinators must hit max_depth=3: {rep_json_3:?}"
            );
            assert_eq!(
                rep_json_3.stats.spooled_subtrees, 1,
                "{name}: eval_scalar_node depth bailout should fall back to T1Sink::spool: {rep_json_3:?}"
            );
            assert_eq!(
                rep_json_3
                    .details
                    .iter()
                    .map(|d| d.rule_id)
                    .collect::<Vec<_>>(),
                vec!["max-depth"],
                "{name}: {rep_json_3:?}"
            );

            let rep_tape_3 = validate_tape(&doc, &tape, &opts_3, &mut sc);
            assert!(
                !rep_tape_3.valid && rep_tape_3.truncated,
                "{name}: validate_tape parity at max_depth=3: {rep_tape_3:?}"
            );
            assert_eq!(
                rep_tape_3
                    .details
                    .iter()
                    .map(|d| d.rule_id)
                    .collect::<Vec<_>>(),
                vec!["max-depth"],
                "{name}: {rep_tape_3:?}"
            );

            // At max_depth = 4 both Tier 1 and Tier 2 accept the scalar.
            let opts_4 = ValidateOptions {
                max_depth: 4,
                ..ValidateOptions::default()
            };
            let rep_json_4 = validate_json_bytes(&doc, src, &opts_4, &mut sc);
            assert!(
                rep_json_4.valid && !rep_json_4.truncated,
                "{name}: {rep_json_4:?}"
            );
            let rep_tape_4 = validate_tape(&doc, &tape, &opts_4, &mut sc);
            assert!(
                rep_tape_4.valid && !rep_tape_4.truncated,
                "{name}: {rep_tape_4:?}"
            );
        }
    }

    #[test]
    fn t1_sink_try_eval_scalar_combinator_restores_steps_on_spool_fallback() {
        let schema = br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"not":{"not":{"type":"integer"}}}]}}}"#;
        let src = br#"{"x":1}"#;
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();
        let opts = ValidateOptions {
            max_depth: 2,
            max_steps: 7,
            ..ValidateOptions::default()
        };
        let mut sc = ValidateScratch::new();

        let rep_json = validate_json_bytes(&doc, src, &opts, &mut sc);
        assert!(
            !rep_json.valid && rep_json.truncated,
            "expected max-depth failure: {rep_json:?}"
        );
        assert_eq!(
            rep_json.stats.spooled_subtrees, 1,
            "expected fallback to spool: {rep_json:?}"
        );
        assert_eq!(
            rep_json
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "steps consumed before fallback must not trigger max-steps: {rep_json:?}"
        );

        let rep_tape = validate_tape(&doc, &tape, &opts, &mut sc);
        assert!(
            !rep_tape.valid && rep_tape.truncated,
            "expected validate_tape parity: {rep_tape:?}"
        );
        assert_eq!(
            rep_tape
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "validate_tape parity: {rep_tape:?}"
        );
    }

    #[test]
    fn t1_sink_spool_exits_early_when_cancelled() {
        struct AlwaysCancel;
        impl CancelToken for AlwaysCancel {
            fn is_cancelled(&self) -> bool {
                true
            }
        }

        let schema = br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"type":"integer"}]}}}"#;
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let src = br#"{"x":1}"#;
        let opts = ValidateOptions::default();
        let mut sc = ValidateScratch::new();
        let tok = AlwaysCancel;
        let mut sink = T1Sink {
            doc: &doc,
            root: doc.root,
            src,
            opts: &opts,
            scratch: &mut sc,
            cancel: Some(&tok),
            diag: Diag::new(&opts, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: true,
        };
        sink.spool(5, 6, doc.root);
        assert!(sink.diag.cancelled);
        assert!(sink.diag.truncated);
        assert_eq!(sink.stats.spooled_subtrees, 0);
        assert!(sink.diag.details.is_empty());
    }

    #[test]
    fn t1_sink_cancel_precedes_count_only_max_depth_and_node_limit() {
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
            calls: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.calls.fetch_add(1, Ordering::Relaxed);
                #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
                self.left
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                    .is_err()
            }
        }

        let mut sc = ValidateScratch::new();

        // 1. StreamFrame::CountOnly at exact max_depth boundary: cancellation wins over max-depth.
        // Drive T1Sink directly with ParseOptions::default() so the parser does not short-circuit
        // before T1Sink::on_open reaches its StreamFrame::CountOnly depth guard.
        let obj_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let deep_skip = br#"{"skip":[[1]]}"#;
        let depth_opts = ValidateOptions {
            max_depth: 2,
            max_nodes: Some(100),
            ..ValidateOptions::default()
        };
        {
            let mut base_sink = T1Sink {
                doc: &obj_doc,
                root: obj_doc.root,
                src: deep_skip,
                opts: &depth_opts,
                scratch: &mut sc,
                cancel: None,
                diag: Diag::new(&depth_opts, "json"),
                frames: Vec::new(),
                stats: ValidationStats::default(),
                nodes: 0,
                tier: ExecTier::Tier1Stream,
                root_pending: true,
            };
            let err = json::parse_with_options(deep_skip, &mut base_sink, ParseOptions::default())
                .expect_err("baseline CountOnly depth overflow must abort sink");
            assert_eq!(err.kind, ParseErrorKind::SinkAborted);
            assert!(!base_sink.diag.cancelled && base_sink.diag.truncated);
            assert_eq!(
                base_sink.diag.details.first().map(|d| d.rule_id),
                Some("max-depth")
            );
        }
        // Calls: root `{` step (1), outer `[` step -> pushes CountOnly(1) (2),
        // inner `[` CountOnly cancel check (3) -> cancels before max-depth fires!
        let tok_depth = CancelAfter {
            left: AtomicUsize::new(2),
            calls: AtomicUsize::new(0),
        };
        {
            let mut cancel_sink = T1Sink {
                doc: &obj_doc,
                root: obj_doc.root,
                src: deep_skip,
                opts: &depth_opts,
                scratch: &mut sc,
                cancel: Some(&tok_depth),
                diag: Diag::new(&depth_opts, "json"),
                frames: Vec::new(),
                stats: ValidationStats::default(),
                nodes: 0,
                tier: ExecTier::Tier1Stream,
                root_pending: true,
            };
            let err =
                json::parse_with_options(deep_skip, &mut cancel_sink, ParseOptions::default())
                    .expect_err("CountOnly cancel must abort sink");
            assert_eq!(err.kind, ParseErrorKind::SinkAborted);
            assert!(
                cancel_sink.diag.cancelled && cancel_sink.diag.truncated,
                "cancel must take precedence over CountOnly max-depth"
            );
            assert!(cancel_sink.diag.details.is_empty());
            assert_eq!(tok_depth.calls.load(Ordering::Relaxed), 3);
        }

        // 2. node_limit_overflow on exact max-nodes boundary: cancellation wins over max-nodes.
        let arr_doc = load_json_schema(
            br#"{"type":"array"}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let nodes_opts = ValidateOptions {
            max_nodes: Some(2),
            ..ValidateOptions::default()
        };
        let baseline_nodes = validate_json_bytes(&arr_doc, br#"[1,2]"#, &nodes_opts, &mut sc);
        assert_eq!(
            baseline_nodes.details.first().map(|d| d.rule_id),
            Some("max-nodes"),
            "baseline node overflow should emit max-nodes: {baseline_nodes:?}"
        );
        // Calls: entry (1), root `[` step (2), scalar `1` CountOnly (3), scalar `2` node_limit_overflow (4).
        let tok_nodes = CancelAfter {
            left: AtomicUsize::new(3),
            calls: AtomicUsize::new(0),
        };
        let rep_nodes = validate_json_bytes_with_cancel(
            &arr_doc,
            br#"[1,2]"#,
            &nodes_opts,
            &mut sc,
            Some(&tok_nodes),
        );
        assert!(
            !rep_nodes.valid && rep_nodes.truncated && rep_nodes.cancelled,
            "cancel must take precedence over max-nodes on boundary node: {rep_nodes:?}"
        );
        assert!(rep_nodes.details.is_empty(), "{rep_nodes:?}");
        assert_eq!(tok_nodes.calls.load(Ordering::Relaxed), 4);
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_batch_named_with_cancel_stops_mid_batch() {
        use crate::model::columnar::{BufferBackingList, StringView};
        use core::sync::atomic::{AtomicUsize, Ordering};
        struct CancelAfter {
            left: AtomicUsize,
            calls: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.calls.fetch_add(1, Ordering::Relaxed);
                #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
                self.left
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                    .is_err()
            }
        }

        let batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2, 3, 4, 5, 6]),
            )],
            6,
            0,
        );
        let opts = ValidateOptions::default();
        let mut sc = ValidateScratch::new();

        // 1. Pre-cancelled token aborts immediately.
        let fast_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer","minimum":1}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let tok_pre = CancelAfter {
            left: AtomicUsize::new(0),
            calls: AtomicUsize::new(0),
        };
        let rep_pre = validate_batch_named_with_cancel(
            &fast_doc,
            &batch,
            &["a"],
            &opts,
            &mut sc,
            Some(&tok_pre),
        );
        assert!(
            !rep_pre.valid && rep_pre.truncated && rep_pre.cancelled && rep_pre.details.is_empty(),
            "pre-cancelled batch must return cancelled report: {rep_pre:?}"
        );

        // 2. Mid-batch cancellation on `for_rows` + `eval_row` path (patternProperties bypasses fast_obj).
        let row_doc = load_json_schema(
            br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        // Allow entry (1) + row 0 checks, then trip before later rows finish.
        let tok_row = CancelAfter {
            left: AtomicUsize::new(4),
            calls: AtomicUsize::new(0),
        };
        let rep_row = validate_batch_named_with_cancel(
            &row_doc,
            &batch,
            &["a"],
            &opts,
            &mut sc,
            Some(&tok_row),
        );
        assert!(
            !rep_row.valid && rep_row.truncated && rep_row.cancelled,
            "mid-batch row cancellation must propagate: {rep_row:?}"
        );
        assert!(
            rep_row.details.len() < 6,
            "must stop before validating all 6 failing rows: {rep_row:?}"
        );
        assert!(
            rep_row.stats.rows_validated < 6,
            "cancelled batch must not report all rows validated: {rep_row:?}"
        );

        // 3. Mid-batch cancellation inside `fast_obj` per-row StringView validation.
        let str_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":"string","minLength":5}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let str_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![
                        StringView::try_new_inline(b"a").unwrap(),
                        StringView::try_new_inline(b"b").unwrap(),
                        StringView::try_new_inline(b"c").unwrap(),
                        StringView::try_new_inline(b"d").unwrap(),
                    ],
                    buffers: BufferBackingList::Empty,
                },
            )],
            4,
            0,
        );
        // Entry (1) + fast_obj col check (2) + row 0 (3) + row 1 (4) -> cancel on row 2 (5).
        let tok_fast = CancelAfter {
            left: AtomicUsize::new(4),
            calls: AtomicUsize::new(0),
        };
        let rep_fast = validate_batch_named_with_cancel(
            &str_doc,
            &str_batch,
            &["s"],
            &opts,
            &mut sc,
            Some(&tok_fast),
        );
        assert!(
            !rep_fast.valid && rep_fast.truncated && rep_fast.cancelled,
            "mid-batch fast_obj cancellation must propagate: {rep_fast:?}"
        );
        assert_eq!(
            rep_fast.details.len(),
            2,
            "expected exactly 2 rows validated before row 2 cancel: {rep_fast:?}"
        );
        assert_eq!(
            rep_fast.stats.rows_validated, 0,
            "cancelled fast_obj must not report full batch.len() as rows_validated: {rep_fast:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_batch_outlier_fail_fast_stops_before_regular_rows_on_pattern_props() {
        use crate::model::columnar::BufferBacking;

        let doc = load_json_schema(
            br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let raw0 = br#"{"a":"bad"}"#;
        let mut sc = ValidateScratch::new();
        let ff = ValidateOptions::fail_fast();

        // Single-row outlier baseline to confirm exact step count without row 1.
        let mut single = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0]),
            )],
            1,
            0,
        );
        single.mark_outlier(0);
        single.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));
        let single_rep = validate_batch_named(&doc, &single, &["a"], &ff, &mut sc);
        assert!(
            !single_rep.valid && single_rep.truncated && single_rep.details.len() == 1,
            "{single_rep:?}"
        );

        // Two-row batch: row 0 is failing outlier, row 1 is failing regular row.
        let mut batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0, 1]),
            )],
            2,
            0,
        );
        batch.mark_outlier(0);
        batch.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));

        let rep = validate_batch_named(&doc, &batch, &["a"], &ff, &mut sc);
        assert!(!rep.valid && rep.truncated && !rep.cancelled, "{rep:?}");
        assert_eq!(rep.details.len(), 1, "{rep:?}");
        assert_eq!(rep.details[0].instance_path, "/0/a", "{rep:?}");
        assert_eq!(
            rep.stats.rows_validated, 1,
            "fail_fast after outlier row 0 must not validate regular row 1: {rep:?}"
        );
        assert_eq!(
            rep.stats.steps, single_rep.stats.steps,
            "row 1 must consume zero validation steps after outlier fail_fast: {rep:?}"
        );

        // Direct guard check on BatchCtx::for_rows when diag.at_limit() is already true.
        let mut diag = Diag::new(&ff, "columnar");
        diag.err_row(0, Some("a"), "type", Id::NONE);
        assert!(diag.at_limit());
        let mut ctx = BatchCtx {
            doc: &doc,
            opts: &ff,
            cancel: None,
            raw_len: 2,
            sel: None,
            sel_mask: None,
            outliers: None,
            diag,
            stats: ValidationStats::default(),
            tier: ExecTier::Tier2TapeVec,
        };
        let mut visited = 0usize;
        ctx.for_rows(|_, _| visited += 1);
        assert_eq!(
            visited, 0,
            "for_rows must break before invoking closure at_limit()"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_const_and_dict_preserve_opts_and_propagate_limit_truncation() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();

        // 1. assert_format override preserved on Constant and Dictionary columns.
        let fmt_doc = load_json_schema(
            br#"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"email":{"type":"string","format":"email"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let const_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(String::from("not-an-email")),
                    len: 3,
                },
            )],
            3,
            0,
        );
        let dv = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"a@b.co").unwrap(),
                    StringView::try_new_inline(b"not-email").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
        );
        let dict_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 1, 0], &dv)],
            3,
            0,
        );

        let no_fmt = ValidateOptions {
            assert_format: Some(false),
            ..ValidateOptions::default()
        };
        let with_fmt = ValidateOptions {
            assert_format: Some(true),
            ..ValidateOptions::default()
        };
        assert!(validate_batch_named(&fmt_doc, &const_batch, &["email"], &no_fmt, &mut sc).valid);
        let rep_const_fmt =
            validate_batch_named(&fmt_doc, &const_batch, &["email"], &with_fmt, &mut sc);
        assert!(
            !rep_const_fmt.valid && !rep_const_fmt.truncated && rep_const_fmt.details.len() == 3,
            "assert_format=true must reject Constant column without truncating: {rep_const_fmt:?}"
        );
        assert!(validate_batch_named(&fmt_doc, &dict_batch, &["email"], &no_fmt, &mut sc).valid);
        let rep_dict_fmt =
            validate_batch_named(&fmt_doc, &dict_batch, &["email"], &with_fmt, &mut sc);
        assert!(
            !rep_dict_fmt.valid && !rep_dict_fmt.truncated && rep_dict_fmt.details.len() == 1,
            "assert_format=true must reject Dictionary entry without truncating: {rep_dict_fmt:?}"
        );

        // 2. max_steps / max_depth / max_nodes limits propagate truncated=true (not "constraint").
        let deep_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let deep_const = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
                ColumnData::Constant {
                    value: ScalarValue::List(vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Int64(2),
                        ScalarValue::Int64(3),
                    ]),
                    len: 2,
                },
            )],
            2,
            0,
        );
        for (expected_rule, opts) in [
            (
                "max-steps",
                ValidateOptions {
                    max_steps: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-depth",
                ValidateOptions {
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-nodes",
                ValidateOptions {
                    max_nodes: Some(2),
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_batch_named(&deep_doc, &deep_const, &["x"], &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated && !rep.cancelled,
                "{expected_rule} on Constant column must truncate cleanly: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "{expected_rule} must not misreport constraint: {rep:?}"
            );
        }

        let dict_deep_opts = ValidateOptions {
            max_depth: 1,
            ..ValidateOptions::default()
        };
        let dict_deep_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"not":{"not":{"type":"string"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep_dict_depth = validate_batch_named(
            &dict_deep_doc,
            &dict_batch,
            &["s"],
            &dict_deep_opts,
            &mut sc,
        );
        assert!(
            !rep_dict_depth.valid && rep_dict_depth.truncated && !rep_dict_depth.cancelled,
            "max-depth on Dictionary column must truncate cleanly: {rep_dict_depth:?}"
        );
        assert_eq!(
            rep_dict_depth
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "max-depth on Dictionary column must not misreport constraint: {rep_dict_depth:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_dictionary_skips_unreferenced_entries_reports_provenance_and_null_type() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();

        // Value table of nested lists: code 0 = `[]` (safe), code 1 = `[[1, 2, 3]]` (hits limits).
        let inner_ints = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
        let inner_lists = ColumnVector::new(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 3],
                values: alloc::boxed::Box::new(inner_ints),
            },
        );
        let dict_vals = ColumnVector::new(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::List(
                alloc::boxed::Box::new(LogicalType::Int64),
            ))),
            ColumnData::List {
                offsets: vec![0, 0, 1],
                values: alloc::boxed::Box::new(inner_lists),
            },
        );
        let list_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"array","items":{"type":"array","items":{"type":"integer"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();

        let limit_cases = [
            (
                "max-depth",
                ValidateOptions {
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-nodes",
                ValidateOptions {
                    max_nodes: Some(2),
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    max_steps: 2,
                    ..ValidateOptions::default()
                },
            ),
        ];

        // 1a. Unreferenced code 1 (`keys = [0, 0]`) must never trigger any limit.
        let unref_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 0], &dict_vals)],
            2,
            0,
        );
        for (label, opts) in &limit_cases {
            let rep = validate_batch_named(&list_doc, &unref_batch, &["x"], opts, &mut sc);
            assert!(
                rep.valid && !rep.truncated && rep.details.is_empty(),
                "unreferenced dict code must not trigger {label}: {rep:?}"
            );
        }

        // 1b. Code 1 present in row 1, but excluded by `batch.sel = Some(vec![0])`.
        let mut sel_skip_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals)],
            2,
            0,
        );
        sel_skip_batch.sel = Some(vec![0]);
        for (label, opts) in &limit_cases {
            let rep = validate_batch_named(&list_doc, &sel_skip_batch, &["x"], opts, &mut sc);
            assert!(
                rep.valid && !rep.truncated && rep.details.is_empty(),
                "unselected dict code must not trigger {label}: {rep:?}"
            );
        }

        // 2. Referenced code 1 at row 1 emits exact `"/1/x"` provenance and accumulates steps.
        let ref_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals)],
            2,
            0,
        );
        for (expected_rule, opts) in &limit_cases {
            let rep = validate_batch_named(&list_doc, &ref_batch, &["x"], opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated && !rep.cancelled,
                "referenced dict code must truncate on {expected_rule}: {rep:?}"
            );
            assert_eq!(rep.details.len(), 1, "{rep:?}");
            assert_eq!(rep.details[0].rule_id, *expected_rule, "{rep:?}");
            assert!(
                rep.details[0].instance_path.starts_with("/1/x"),
                "expected /1/x provenance for {expected_rule}, got {:?}",
                rep.details[0].instance_path
            );
            if *expected_rule == "max-steps" {
                assert!(
                    rep.stats.steps > opts.max_steps,
                    "Dictionary CellEval::Limit must accumulate rep.stats.steps: {rep:?}"
                );
            }
        }

        // 2b. Selection `[2]` referencing code 1 reports `"/2/x"` provenance.
        let mut sel_ref_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 0, 1], &dict_vals)],
            3,
            0,
        );
        sel_ref_batch.sel = Some(vec![2]);
        let rep_sel2 = validate_batch_named(
            &list_doc,
            &sel_ref_batch,
            &["x"],
            &limit_cases[1].1,
            &mut sc,
        );
        assert!(
            !rep_sel2.valid
                && rep_sel2.truncated
                && rep_sel2.details.len() == 1
                && rep_sel2.details[0].rule_id == "max-nodes"
                && rep_sel2.details[0].instance_path == "/2/x",
            "expected /2/x provenance for selected dict code: {rep_sel2:?}"
        );

        // 3. Small-Dictionary value-table null emits "type" (not "constraint") when !null_ok,
        //    passes when null_ok, and does not error when unreferenced.
        let mut str_vals = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"ok").unwrap(),
                    StringView::try_new_inline(b"").unwrap(),
                    StringView::try_new_inline(b"x").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
        );
        let mut vbm = ValidityBitmap::all_valid(3);
        vbm.set_null(1);
        str_vals.set_validity_and_absent(Some(vbm), None);

        let str_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":"string","minLength":2}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut dcol_null = ColumnVector::wrap_dictionary(vec![0, 1, 2], &str_vals);
        // Clear lifted outer validity so null lives strictly in `values` (un-lifted Arrow dict).
        *dcol_null.data_and_arrow_validity_mut().1 = None;
        assert!(dcol_null.validity().is_none());
        let rep_null = validate_batch_named(
            &str_doc,
            &VectorBatch::dense(vec![dcol_null], 3, 0),
            &["s"],
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(!rep_null.valid && !rep_null.truncated, "{rep_null:?}");
        let pairs: Vec<(&str, &str)> = rep_null
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect();
        assert_eq!(
            pairs,
            vec![("/1/s", "type"), ("/2/s", "constraint")],
            "small-Dictionary null must emit type and failing non-null must emit constraint"
        );

        let nullable_str_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":["string","null"],"minLength":2}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut dcol_null_ok = ColumnVector::wrap_dictionary(vec![0, 1], &str_vals);
        *dcol_null_ok.data_and_arrow_validity_mut().1 = None;
        let rep_null_ok = validate_batch_named(
            &nullable_str_doc,
            &VectorBatch::dense(vec![dcol_null_ok], 2, 0),
            &["s"],
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(
            rep_null_ok.valid,
            "nullable dict value must pass: {rep_null_ok:?}"
        );

        let mut dcol_unref_null = ColumnVector::wrap_dictionary(vec![0, 0], &str_vals);
        *dcol_unref_null.data_and_arrow_validity_mut().1 = None;
        let rep_unref_null = validate_batch_named(
            &str_doc,
            &VectorBatch::dense(vec![dcol_unref_null], 2, 0),
            &["s"],
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(
            rep_unref_null.valid,
            "unreferenced null dict code must not fail: {rep_unref_null:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_constant_respects_absent_validity_sel_outliers_and_null_type() {
        use crate::model::columnar::BufferBacking;
        let mut sc = ValidateScratch::new();
        let def = ValidateOptions::default();

        let int_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();

        // 1a. Row 0 absent, row 1 invalid Constant(0) -> error ONLY on /1/a.
        let mut abs0 = ValidityBitmap::all_null(2);
        abs0.set_valid(0);
        let col_abs0 = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(0),
                len: 2,
            },
            None,
            Some(alloc::boxed::Box::new(abs0)),
        );
        let rep_abs0 = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![col_abs0], 2, 0),
            &["a"],
            &def,
            &mut sc,
        );
        assert!(!rep_abs0.valid && !rep_abs0.truncated, "{rep_abs0:?}");
        assert_eq!(
            rep_abs0
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/1/a", "constraint")]
        );
        assert!(
            rep_abs0.stats.steps >= 1,
            "Constant must accumulate steps: {rep_abs0:?}"
        );

        // 1b. Row 0 invalid Constant(0), row 1 absent -> error ONLY on /0/a.
        let mut abs1 = ValidityBitmap::all_null(2);
        abs1.set_valid(1);
        let col_abs1 = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(0),
                len: 2,
            },
            None,
            Some(alloc::boxed::Box::new(abs1)),
        );
        let rep_abs1 = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![col_abs1], 2, 0),
            &["a"],
            &def,
            &mut sc,
        );
        assert_eq!(
            rep_abs1
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/a", "constraint")]
        );

        // 1c. Row 0 invalid Constant(0), row 1 null (validity=false) -> /0/a constraint, /1/a type (no duplicate).
        let mut val1_null = ValidityBitmap::all_valid(2);
        val1_null.set_null(1);
        let col_val1_null = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(0),
                len: 2,
            },
            Some(val1_null),
            None,
        );
        let rep_val1_null = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![col_val1_null], 2, 0),
            &["a"],
            &def,
            &mut sc,
        );
        let mut got: Vec<(&str, &str)> = rep_val1_null
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect();
        got.sort_unstable();
        assert_eq!(
            got,
            vec![("/0/a", "constraint"), ("/1/a", "type")],
            "null row in Constant must emit type once and never duplicate constraint: {rep_val1_null:?}"
        );

        // 2. Empty `sel`, sel-only-absent, and all-outlier batch must NOT call eval_cell_ok (no max-nodes).
        let list_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"array"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let big_const_col = || {
            ColumnVector::new(
                LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
                ColumnData::Constant {
                    value: ScalarValue::List(vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Int64(2),
                        ScalarValue::Int64(3),
                    ]),
                    len: 2,
                },
            )
        };
        let nodes_opts = ValidateOptions {
            max_nodes: Some(2),
            ..ValidateOptions::default()
        };

        // 2a. Empty selection.
        let mut empty_sel_batch = VectorBatch::dense(vec![big_const_col()], 2, 0);
        empty_sel_batch.sel = Some(Vec::new());
        let rep_empty_sel =
            validate_batch_named(&list_doc, &empty_sel_batch, &["x"], &nodes_opts, &mut sc);
        assert!(
            rep_empty_sel.valid && !rep_empty_sel.truncated,
            "empty sel must not trigger Constant max-nodes: {rep_empty_sel:?}"
        );

        // 2b. Selection containing only an absent row + direct BatchCtx::validate_col empty sel check.
        let mut abs_row0 = ValidityBitmap::all_null(2);
        abs_row0.set_valid(0);
        let col_abs_row0 = ColumnVector::with_validity_and_absent(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            ColumnData::Constant {
                value: ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(3),
                ]),
                len: 2,
            },
            None,
            Some(alloc::boxed::Box::new(abs_row0)),
        );
        let mut sel_abs_batch = VectorBatch::dense(vec![col_abs_row0.clone()], 2, 0);
        sel_abs_batch.sel = Some(vec![0]);
        let rep_sel_abs =
            validate_batch_named(&list_doc, &sel_abs_batch, &["x"], &nodes_opts, &mut sc);
        assert!(
            rep_sel_abs.valid && !rep_sel_abs.truncated,
            "sel pointing only at absent Constant row must not trigger max-nodes: {rep_sel_abs:?}"
        );

        // 2c. Selecting row 1 (non-absent) triggers max-nodes with exact `"/1/x"` provenance.
        let mut sel_active1 = VectorBatch::dense(vec![col_abs_row0], 2, 0);
        sel_active1.sel = Some(vec![1]);
        let rep_lim1 = validate_batch_named(&list_doc, &sel_active1, &["x"], &nodes_opts, &mut sc);
        assert!(
            !rep_lim1.valid
                && rep_lim1.truncated
                && rep_lim1.details.len() == 1
                && rep_lim1.details[0].rule_id == "max-nodes"
                && rep_lim1.details[0].instance_path == "/1/x",
            "Constant CellEval::Limit must report /1/x provenance: {rep_lim1:?}"
        );

        // 2d. All-outlier batch: outliers pass with tiny JSON; Constant column must be skipped.
        let raw_ok = br#"{"x":[]}"#;
        let mut all_out_batch = VectorBatch::dense(vec![big_const_col()], 2, 0);
        for r in 0..2 {
            all_out_batch.mark_outlier(r);
            all_out_batch.record_outlier_bytes(r as u32, raw_ok, BufferBacking::Borrowed(raw_ok));
        }
        let rep_all_out = validate_batch_named(
            &list_doc,
            &all_out_batch,
            &["x"],
            &ValidateOptions {
                max_nodes: Some(3),
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_all_out.valid && !rep_all_out.truncated,
            "all-outlier batch must skip Constant eval_cell_ok: {rep_all_out:?}"
        );

        // 3. Constant(Null) emits "type" (not "constraint"), respects absent/sel, avoids double-report with validity.
        let mut abs_null0 = ValidityBitmap::all_null(3);
        abs_null0.set_valid(0);
        let mut extra_vbm = ValidityBitmap::all_valid(3);
        extra_vbm.set_null(1);
        let col_const_null = ColumnVector::with_validity_and_absent(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 3,
            },
            Some(extra_vbm),
            Some(alloc::boxed::Box::new(abs_null0)),
        );
        let mut null_batch = VectorBatch::dense(vec![col_const_null.clone()], 3, 0);
        null_batch.sel = Some(vec![0, 1, 2]);
        let rep_cnull = validate_batch_named(&int_doc, &null_batch, &["a"], &def, &mut sc);
        assert_eq!(
            rep_cnull
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/1/a", "type"), ("/2/a", "type")],
            "Constant(Null) must emit type once per non-absent active row: {rep_cnull:?}"
        );

        let nullable_int_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":["integer","null"]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let rep_cnull_ok = validate_batch_named(
            &nullable_int_doc,
            &VectorBatch::dense(vec![col_const_null], 3, 0),
            &["a"],
            &def,
            &mut sc,
        );
        assert!(
            rep_cnull_ok.valid,
            "Constant(Null) with nullable schema must pass: {rep_cnull_ok:?}"
        );

        // Also test un-normalized Constant(Null) with validity == None -> still emits "type".
        let mut col_cnull_novbm = ColumnVector::new(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 2,
            },
        );
        *col_cnull_novbm.data_and_arrow_validity_mut().1 = None;
        assert!(col_cnull_novbm.validity().is_none());
        let rep_cnull_novbm = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![col_cnull_novbm], 2, 0),
            &["a"],
            &def,
            &mut sc,
        );
        assert_eq!(
            rep_cnull_novbm
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/a", "type"), ("/1/a", "type")],
            "Constant(Null) with validity=None must still emit type: {rep_cnull_novbm:?}"
        );

        // 4. Per-row fallback in validate_col accumulates rep.stats.steps.
        let fallback_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"not":{"not":{"type":"integer"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let flat_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2]),
            )],
            2,
            0,
        );
        let rep_fb = validate_batch_named(&fallback_doc, &flat_batch, &["a"], &def, &mut sc);
        assert!(rep_fb.valid, "{rep_fb:?}");
        // Each row runs >= 3 inner tape steps (not -> not -> integer).
        assert!(
            rep_fb.stats.steps >= 6,
            "per-row fallback must accumulate rep.stats.steps (got {}): {rep_fb:?}",
            rep_fb.stats.steps
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_batch_fast_obj_rows_validated_respects_truncation() {
        let mut sc = ValidateScratch::new();
        let int_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let failing_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2, 3, 4]),
            )],
            4,
            0,
        );

        // 1. fail_fast truncation must not overwrite rows_validated with batch.len().
        let rep_ff = validate_batch_named(
            &int_doc,
            &failing_batch,
            &["a"],
            &ValidateOptions::fail_fast(),
            &mut sc,
        );
        assert!(
            !rep_ff.valid && rep_ff.truncated && !rep_ff.cancelled && rep_ff.details.len() == 1,
            "{rep_ff:?}"
        );
        assert!(
            rep_ff.stats.rows_validated < failing_batch.len(),
            "fail_fast truncated fast_obj must not report full batch.len(): {rep_ff:?}"
        );

        // 2. max_nodes truncation in fast_obj must not overwrite rows_validated with batch.len().
        let list_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"array"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let const_list_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
                ColumnData::Constant {
                    value: ScalarValue::List(vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Int64(2),
                        ScalarValue::Int64(3),
                    ]),
                    len: 3,
                },
            )],
            3,
            0,
        );
        let rep_nodes = validate_batch_named(
            &list_doc,
            &const_list_batch,
            &["x"],
            &ValidateOptions {
                max_nodes: Some(2),
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_nodes.valid
                && rep_nodes.truncated
                && rep_nodes.details.len() == 1
                && rep_nodes.details[0].rule_id == "max-nodes",
            "{rep_nodes:?}"
        );
        assert!(
            rep_nodes.stats.rows_validated < const_list_batch.len(),
            "max-nodes truncated fast_obj must not report full batch.len(): {rep_nodes:?}"
        );

        // 3. Non-truncated fast_obj completion still reports full batch.len().
        let rep_full = validate_batch_named(
            &int_doc,
            &failing_batch,
            &["a"],
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(!rep_full.valid && !rep_full.truncated, "{rep_full:?}");
        assert_eq!(rep_full.stats.rows_validated, failing_batch.len());
    }

    #[test]
    fn t1_sink_finish_unique_checks_cancel_and_truncates_scratch() {
        struct AlwaysCancel;
        impl CancelToken for AlwaysCancel {
            fn is_cancelled(&self) -> bool {
                true
            }
        }
        let doc = load_json_schema(
            br#"{"type":"array","uniqueItems":true}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let src = br#"[{"a":1},{"a":1}]"#;
        let opts = ValidateOptions::default();
        let mut sc = ValidateScratch::new();
        sc.unique_elems.push(UniqueElem {
            hash: 1,
            lo: 0,
            len: 1,
            kind: TapeKind::Number,
            flags: 0,
        });
        sc.unique_elems.push(UniqueElem {
            hash: 2,
            lo: 1,
            len: 1,
            kind: TapeKind::Number,
            flags: 0,
        });
        let tok = AlwaysCancel;
        let mut sink = T1Sink {
            doc: &doc,
            root: doc.root,
            src,
            opts: &opts,
            scratch: &mut sc,
            cancel: Some(&tok),
            diag: Diag::new(&opts, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: false,
        };
        sink.finish_unique_large_or_container(
            doc.root,
            UniqueArrState {
                base: 1,
                arr_start: 0,
                has_container: true,
                dup_found: false,
            },
            src.len() - 1,
        );
        assert!(sink.diag.cancelled && sink.diag.truncated);
        assert!(sink.diag.details.is_empty());
        assert_eq!(
            sink.scratch.unique_elems.len(),
            1,
            "finish_unique_large_or_container must truncate unique_elems back to uq.base on cancel"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_combinator_and_dynamic_nulls_across_column_encodings() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();
        let def = ValidateOptions::default();

        let not_null_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"type":"null"}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let any_of_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"integer"},{"type":"string"}]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let all_of_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"}]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let unfused_all_of_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"},{"not":{"const":99}}]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let deep_not_null_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"null"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let allow_null_anyof_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"null"},{"type":"integer"},{"type":"string"}]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let dyn_ref_doc = load_json_schema(
            br##"{"$defs":{"n":{"$dynamicAnchor":"n","type":"integer"}},"type":"object","properties":{"x":{"$dynamicRef":"#n"}}}"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();

        // Build 5 column encodings where row 0 is absent, row 1 is explicit null, and row 2 is valid (1 or "ok")
        // or (for Constant(Null)) row 1 & 2 are explicit null.
        let mut abs0 = ValidityBitmap::all_null(2);
        abs0.set_valid(0);
        let const_null_col = ColumnVector::with_validity_and_absent(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 2,
            },
            None,
            Some(alloc::boxed::Box::new(abs0.clone())),
        );

        let mut flat_vbm = ValidityBitmap::all_valid(2);
        flat_vbm.set_null(1);
        let flat_i64_col = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![7, 0]),
            Some(flat_vbm.clone()),
            Some(alloc::boxed::Box::new(abs0.clone())),
        );

        let sv_col = ColumnVector::with_validity_and_absent(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"ok").unwrap(),
                    StringView::try_new_inline(b"").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
            Some(flat_vbm.clone()),
            Some(alloc::boxed::Box::new(abs0.clone())),
        );

        let dict_nonnull_vals =
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 9]));
        let mut dict_lifted_null = ColumnVector::wrap_dictionary(vec![0, 1], &dict_nonnull_vals);
        dict_lifted_null.set_validity_and_absent(
            Some(flat_vbm.clone()),
            Some(alloc::boxed::Box::new(abs0.clone())),
        );

        let mut dict_val_table =
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 0]));
        dict_val_table.set_validity_and_absent(Some(flat_vbm), None);
        let mut dict_val_null = ColumnVector::wrap_dictionary(vec![0, 1], &dict_val_table);
        *dict_val_null.data_and_arrow_validity_mut().1 = None;
        dict_val_null.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs0)));

        let cols: [(&str, ColumnVector<'_>, bool); 5] = [
            ("Constant(Null)", const_null_col, true),
            ("Dictionary(lifted-null)", dict_lifted_null, true),
            ("Dictionary(value-null)", dict_val_null, true),
            ("FlatI64", flat_i64_col, true),
            ("StringView", sv_col, false),
        ];

        for (label, col, int_ok) in &cols {
            let batch = VectorBatch::dense(vec![col.clone()], 2, 0);

            for (sname, doc, expected_rule) in [
                ("not-null", &not_null_doc, "not"),
                ("anyOf-int-str", &any_of_doc, "anyOf"),
                ("allOf-int", &all_of_doc, "type"),
                ("unfused-allOf-int", &unfused_all_of_doc, "type"),
                ("dynRef-int", &dyn_ref_doc, "type"),
            ] {
                if !int_ok && matches!(sname, "allOf-int" | "unfused-allOf-int" | "dynRef-int") {
                    continue;
                }
                let rep = validate_batch_named(doc, &batch, &["x"], &def, &mut sc);
                assert!(
                    !rep.valid && !rep.truncated,
                    "{label} / {sname} must reject explicit null without truncating: {rep:?}"
                );
                assert_eq!(
                    rep.details
                        .iter()
                        .map(|d| (d.instance_path.as_str(), d.rule_id))
                        .collect::<Vec<_>>(),
                    vec![("/1/x", expected_rule)],
                    "{label} / {sname} unexpected details: {rep:?}"
                );
            }

            // Combinator accepting null must pass and account steps.
            if *int_ok {
                let rep_ok =
                    validate_batch_named(&allow_null_anyof_doc, &batch, &["x"], &def, &mut sc);
                assert!(
                    rep_ok.valid && rep_ok.stats.steps >= 2,
                    "{label} / anyOf-null-int must pass and account steps: {rep_ok:?}"
                );
            }

            // `{"not":{"not":{"type":"null"}}}` with `max_depth: 1` must hit max-depth at `/1/x`.
            let depth_opts = ValidateOptions {
                max_depth: 1,
                ..ValidateOptions::default()
            };
            let rep_depth =
                validate_batch_named(&deep_not_null_doc, &batch, &["x"], &depth_opts, &mut sc);
            assert!(
                !rep_depth.valid
                    && rep_depth.truncated
                    && !rep_depth.cancelled
                    && rep_depth.details.len() == 1
                    && rep_depth.details[0].rule_id == "max-depth"
                    && rep_depth.details[0].instance_path == "/1/x",
                "{label} / deep not-not-null with max_depth=1 must truncate at /1/x: {rep_depth:?}"
            );
        }

        // Row-order & fail_fast: row 0 failing non-null precedes row 1 null hitting max-depth.
        let cond_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"if":{"type":"null"},"then":{"not":{"not":{"type":"null"}}},"else":{"type":"string"}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut v1_null = ValidityBitmap::all_valid(2);
        v1_null.set_null(1);
        let flat_mixed = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![42, 0]),
            Some(v1_null.clone()),
            None,
        );
        let const_mixed = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(42),
                len: 2,
            },
            Some(v1_null),
            None,
        );
        for (label, col) in [("FlatI64", flat_mixed), ("Constant", const_mixed)] {
            let b = VectorBatch::dense(vec![col], 2, 0);
            let ff_depth = ValidateOptions {
                fail_fast: true,
                max_errors: 1,
                max_depth: 1,
                ..ValidateOptions::default()
            };
            let rep_ff = validate_batch_named(&cond_doc, &b, &["x"], &ff_depth, &mut sc);
            assert!(
                !rep_ff.valid
                    && rep_ff.truncated
                    && rep_ff.details.len() == 1
                    && rep_ff.details[0].instance_path == "/0/x"
                    && rep_ff.details[0].rule_id != "max-depth",
                "{label} fail_fast must report row 0 failure before row 1 null max-depth: {rep_ff:?}"
            );

            let full_depth = ValidateOptions {
                max_depth: 1,
                ..ValidateOptions::default()
            };
            let rep_all = validate_batch_named(&cond_doc, &b, &["x"], &full_depth, &mut sc);
            assert!(
                !rep_all.valid && rep_all.truncated && rep_all.details.len() == 2,
                "{label} !fail_fast must report /0/x then /1/x max-depth: {rep_all:?}"
            );
            assert_eq!(rep_all.details[0].instance_path, "/0/x");
            assert_eq!(rep_all.details[1].instance_path, "/1/x");
            assert_eq!(rep_all.details[1].rule_id, "max-depth");
        }
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_batch_enforces_cumulative_max_steps_across_all_column_paths() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();
        let step_opts = ValidateOptions {
            max_steps: 3,
            ..ValidateOptions::default()
        };

        // 1. 10-row Dictionary column with 10 distinct strings under max_steps = 3.
        let str_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let views: Vec<StringView> = (0..10)
            .map(|i| {
                let s = format!("str{i}");
                StringView::try_new_inline(s.as_bytes()).unwrap()
            })
            .collect();
        let dict_vals = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: views.clone(),
                buffers: BufferBackingList::Empty,
            },
        );
        let dict_col = ColumnVector::wrap_dictionary((0..10u32).collect(), &dict_vals);
        let rep_dict = validate_batch_named(
            &str_doc,
            &VectorBatch::dense(vec![dict_col], 10, 0),
            &["s"],
            &step_opts,
            &mut sc,
        );
        assert!(
            !rep_dict.valid
                && rep_dict.truncated
                && !rep_dict.cancelled
                && rep_dict.details.iter().any(|d| d.rule_id == "max-steps"),
            "10-distinct Dictionary under max_steps=3 must fail with max-steps: {rep_dict:?}"
        );

        // 2. String fast-path (`StringView` + `NodeKind::String`) under max_steps = 3.
        let sv_col = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views,
                buffers: BufferBackingList::Empty,
            },
        );
        let rep_sv = validate_batch_named(
            &str_doc,
            &VectorBatch::dense(vec![sv_col], 10, 0),
            &["s"],
            &step_opts,
            &mut sc,
        );
        assert!(
            !rep_sv.valid
                && rep_sv.truncated
                && !rep_sv.cancelled
                && rep_sv.details.len() == 1
                && rep_sv.details[0].rule_id == "max-steps"
                && rep_sv.details[0].instance_path == "/3/s",
            "String fast-path under max_steps=3 must fail with max-steps at /3/s: {rep_sv:?}"
        );

        // 3. Constant column cumulative max_steps across four columns (1 step per column > 3).
        let four_const_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mk_const = |v: i64| {
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::Constant {
                    value: ScalarValue::Int64(v),
                    len: 4,
                },
            )
        };
        let rep_const = validate_batch_named(
            &four_const_doc,
            &VectorBatch::dense(
                vec![mk_const(1), mk_const(2), mk_const(3), mk_const(4)],
                4,
                0,
            ),
            &["a", "b", "c", "d"],
            &step_opts,
            &mut sc,
        );
        assert!(
            !rep_const.valid
                && rep_const.truncated
                && !rep_const.cancelled
                && rep_const.details.len() == 1
                && rep_const.details[0].rule_id == "max-steps"
                && rep_const.details[0].instance_path == "/0/d",
            "Constant columns exceeding cumulative max_steps=3 must fail with max-steps at /0/d: {rep_const:?}"
        );

        // 4. General `for_rows` fallback (combinator on FlatI64) under max_steps = 3.
        let comb_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let flat_col =
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..10).collect()));
        let rep_rows = validate_batch_named(
            &comb_doc,
            &VectorBatch::dense(vec![flat_col], 10, 0),
            &["x"],
            &step_opts,
            &mut sc,
        );
        assert!(
            !rep_rows.valid
                && rep_rows.truncated
                && !rep_rows.cancelled
                && rep_rows.details.iter().any(|d| d.rule_id == "max-steps"),
            "for_rows fallback under max_steps=3 must fail with max-steps: {rep_rows:?}"
        );

        // 5. Row-wise `eval_row` fallback (`patternProperties`) under cumulative max_steps = 3.
        let pat_doc = load_json_schema(
            br#"{"type":"object","patternProperties":{"^x$":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let pat_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..10).collect()));
        let rep_pat = validate_batch_named(
            &pat_doc,
            &VectorBatch::dense(vec![pat_col], 10, 0),
            &["x"],
            &step_opts,
            &mut sc,
        );
        assert!(
            !rep_pat.valid
                && rep_pat.truncated
                && !rep_pat.cancelled
                && rep_pat.details.iter().any(|d| d.rule_id == "max-steps"),
            "eval_row fallback under cumulative max_steps=3 must fail with max-steps: {rep_pat:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_dict_pushdown_fail_fast_and_row_order_before_limit() {
        let mut sc = ValidateScratch::new();
        let doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let dict_vals = ColumnVector::try_from_scalars(
            LogicalType::Variant,
            &[
                ScalarValue::Int64(1),
                ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(3),
                ]),
            ],
        )
        .unwrap();
        let dict_col = ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals);
        let batch = VectorBatch::dense(vec![dict_col], 2, 0);

        // 1. fail_fast = true, max_errors = 1, max_nodes = Some(2):
        //    must stop after row 0 fails at `/0/x` without hitting max-nodes on code 1.
        let ff_opts = ValidateOptions {
            fail_fast: true,
            max_errors: 1,
            max_nodes: Some(2),
            ..ValidateOptions::default()
        };
        let rep_ff = validate_batch_named(&doc, &batch, &["x"], &ff_opts, &mut sc);
        assert!(
            !rep_ff.valid && rep_ff.truncated && !rep_ff.cancelled,
            "{rep_ff:?}"
        );
        assert_eq!(
            rep_ff
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/x", "constraint")],
            "fail_fast must report /0/x instead of later code's max-nodes: {rep_ff:?}"
        );

        // 2. fail_fast = false, max_nodes = Some(2):
        //    `/0/x` failure must be emitted before `/1/x` max-nodes.
        let all_opts = ValidateOptions {
            max_nodes: Some(2),
            ..ValidateOptions::default()
        };
        let rep_all = validate_batch_named(&doc, &batch, &["x"], &all_opts, &mut sc);
        assert!(
            !rep_all.valid && rep_all.truncated && !rep_all.cancelled,
            "{rep_all:?}"
        );
        assert_eq!(
            rep_all
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/x", "constraint"), ("/1/x", "max-nodes")],
            "!fail_fast must emit /0/x before /1/x max-nodes: {rep_all:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_batch_type_guards_string_fast_path_and_root_object_bypass() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();
        let def = ValidateOptions::default();

        // 1. NodeKind::String fast path must respect `!node.types.contains(SchemaType::STRING)`.
        let str_on_int_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":"integer","minLength":1}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let sv_col = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"abc").unwrap(),
                    StringView::try_new_inline(b"xyz").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
        );
        let rep_sv = validate_batch_named(
            &str_on_int_doc,
            &VectorBatch::dense(vec![sv_col], 2, 0),
            &["s"],
            &def,
            &mut sc,
        );
        assert!(!rep_sv.valid && !rep_sv.truncated, "{rep_sv:?}");
        assert_eq!(
            rep_sv
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/s", "type"), ("/1/s", "type")],
            "StringView against {{type:integer,minLength:1}} must fail with type: {rep_sv:?}"
        );

        // 2. Root NodeKind::Object with `!rnode.types.contains(SchemaType::OBJECT)` must not
        //    enter fast_obj and bypass the root `"type": "string"` check.
        let root_str_doc = load_json_schema(
            br#"{"type":"string","properties":{"id":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let id_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2]));
        let rep_root = validate_batch_named(
            &root_str_doc,
            &VectorBatch::dense(vec![id_col.clone()], 2, 0),
            &["id"],
            &def,
            &mut sc,
        );
        assert!(!rep_root.valid && !rep_root.truncated, "{rep_root:?}");
        assert_eq!(
            rep_root
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0", "type"), ("/1", "type")],
            "Root {{type:string,properties:...}} on named object rows must fail with type: {rep_root:?}"
        );

        // 2b. Root NodeKind::AllOf([Object(!OBJECT), OpaqueCheck]) must also not bypass root type.
        let mut allof_doc = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
        let obj_id = allof_doc
            .push_obj(SchemaType::STRING, ObjectSpec::default())
            .unwrap();
        let sql_sym = allof_doc.intern("id > 0");
        let opaque_id = allof_doc
            .push_node(SchemaNode::new(
                NodeKind::OpaqueCheck,
                SchemaType::ANY_JSON,
                sql_sym.0,
                0,
            ))
            .unwrap();
        allof_doc.root = allof_doc
            .push_list_node(NodeKind::AllOf, SchemaType::ANY_JSON, &[obj_id, opaque_id])
            .unwrap();
        allof_doc.compile().unwrap();
        let rep_allof = validate_batch_named(
            &allof_doc,
            &VectorBatch::dense(vec![id_col], 2, 0),
            &["id"],
            &def,
            &mut sc,
        );
        assert!(!rep_allof.valid && !rep_allof.truncated, "{rep_allof:?}");
        assert_eq!(
            rep_allof
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0", "type"), ("/1", "type")],
            "Root AllOf([Object(!OBJECT), OpaqueCheck]) must fail with type: {rep_allof:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_step_budget_exact_boundaries_and_passing_fast_paths() {
        use crate::model::columnar::{BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();
        let one_step = ValidateOptions {
            max_steps: 1,
            ..ValidateOptions::default()
        };

        // 1. Exact `max_steps == 1` boundary succeeds for 1-row Constant, Dictionary, and for_rows.
        let int_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let const_1 = ColumnVector::new(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(42),
                len: 1,
            },
        );
        let rep_c1 = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![const_1], 1, 0),
            &["x"],
            &one_step,
            &mut sc,
        );
        assert!(
            rep_c1.valid && !rep_c1.truncated && rep_c1.stats.steps == 1,
            "1-row Constant with max_steps=1 must pass in 1 step: {rep_c1:?}"
        );

        let str_doc = load_json_schema(
            br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let dict_vals = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"ok").unwrap()],
                buffers: BufferBackingList::Empty,
            },
        );
        let dict_1 = ColumnVector::wrap_dictionary(vec![0u32], &dict_vals);
        let rep_d1 = validate_batch_named(
            &str_doc,
            &VectorBatch::dense(vec![dict_1], 1, 0),
            &["s"],
            &one_step,
            &mut sc,
        );
        assert!(
            rep_d1.valid && !rep_d1.truncated && rep_d1.stats.steps == 1,
            "1-row Dictionary with max_steps=1 must pass in 1 step: {rep_d1:?}"
        );

        let const_leaf_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"const":42}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let flat_1 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42]));
        let rep_f1 = validate_batch_named(
            &const_leaf_doc,
            &VectorBatch::dense(vec![flat_1], 1, 0),
            &["x"],
            &one_step,
            &mut sc,
        );
        assert!(
            rep_f1.valid && !rep_f1.truncated && rep_f1.stats.steps == 1,
            "1-row for_rows with max_steps=1 must pass in 1 step: {rep_f1:?}"
        );

        let flat_2 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42, 42]));
        let rep_f2 = validate_batch_named(
            &const_leaf_doc,
            &VectorBatch::dense(vec![flat_2], 2, 0),
            &["x"],
            &one_step,
            &mut sc,
        );
        assert!(
            !rep_f2.valid
                && rep_f2.truncated
                && rep_f2.details.len() == 1
                && rep_f2.details[0].rule_id == "max-steps"
                && rep_f2.details[0].instance_path == "/1/x",
            "2-row for_rows with max_steps=1 must truncate at /1/x: {rep_f2:?}"
        );

        // 2. pushdown_num passing FlatI64 batch charges 1 step per non-empty 64-row word.
        let num_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"integer","minimum":0}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let batch_256 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..256).collect()),
            )],
            256,
            0,
        );
        let rep_num_0 = validate_batch_named(
            &num_doc,
            &batch_256,
            &["x"],
            &ValidateOptions {
                max_steps: 0,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_num_0.valid
                && rep_num_0.truncated
                && rep_num_0.details.len() == 1
                && rep_num_0.details[0].rule_id == "max-steps"
                && rep_num_0.details[0].instance_path == "/0/x",
            "pushdown_num with max_steps=0 must fail with max-steps at /0/x: {rep_num_0:?}"
        );
        let rep_num_3 = validate_batch_named(
            &num_doc,
            &batch_256,
            &["x"],
            &ValidateOptions {
                max_steps: 3,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_num_3.valid
                && rep_num_3.truncated
                && rep_num_3.details.len() == 1
                && rep_num_3.details[0].rule_id == "max-steps"
                && rep_num_3.details[0].instance_path == "/192/x",
            "256-row pushdown_num with max_steps=3 must fail at word 3 (/192/x): {rep_num_3:?}"
        );
        let rep_num_4 = validate_batch_named(
            &num_doc,
            &batch_256,
            &["x"],
            &ValidateOptions {
                max_steps: 4,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_num_4.valid && !rep_num_4.truncated && rep_num_4.stats.steps == 4,
            "256-row pushdown_num with max_steps=4 must pass in 4 steps: {rep_num_4:?}"
        );

        // 3. TypeGuard fast path charges 1 step per column.
        let four_tg_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mk_flat = || ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
        let tg_batch = VectorBatch::dense(vec![mk_flat(), mk_flat(), mk_flat(), mk_flat()], 3, 0);
        let rep_tg_0 = validate_batch_named(
            &four_tg_doc,
            &tg_batch,
            &["a", "b", "c", "d"],
            &ValidateOptions {
                max_steps: 0,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_tg_0.valid
                && rep_tg_0.truncated
                && rep_tg_0.details.len() == 1
                && rep_tg_0.details[0].rule_id == "max-steps"
                && rep_tg_0.details[0].instance_path == "/0/a",
            "TypeGuard with max_steps=0 must fail at /0/a: {rep_tg_0:?}"
        );
        let rep_tg_3 = validate_batch_named(
            &four_tg_doc,
            &tg_batch,
            &["a", "b", "c", "d"],
            &ValidateOptions {
                max_steps: 3,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_tg_3.valid
                && rep_tg_3.truncated
                && rep_tg_3.details.len() == 1
                && rep_tg_3.details[0].rule_id == "max-steps"
                && rep_tg_3.details[0].instance_path == "/0/d",
            "4 TypeGuard columns with max_steps=3 must fail at /0/d: {rep_tg_3:?}"
        );
        let rep_tg_4 = validate_batch_named(
            &four_tg_doc,
            &tg_batch,
            &["a", "b", "c", "d"],
            &ValidateOptions {
                max_steps: 4,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_tg_4.valid && !rep_tg_4.truncated && rep_tg_4.stats.steps == 4,
            "4 TypeGuard columns with max_steps=4 must pass in 4 steps: {rep_tg_4:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn validate_col_const_enum_null_rule_and_cross_resource_static_ref_dyn_scope() {
        let mut sc = ValidateScratch::new();
        let def = ValidateOptions::default();

        // 1. Explicit null against `{"const": 42}` and `{"enum": [1, 2]}` reports "const" / "enum"
        //    (and `{"type": "integer", "const": 42}` reports "type") across Constant, Dict, Flat.
        let const_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"const":42}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let enum_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"enum":[1,2]}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let typed_const_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"integer","const":42}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();

        let mut v_null1 = ValidityBitmap::all_valid(2);
        v_null1.set_null(1);
        let flat_col = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 0]),
            Some(v_null1.clone()),
            None,
        );
        let const_null = ColumnVector::new(
            LogicalType::Null,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: 1,
            },
        );
        let dict_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42]));
        let mut dict_col = ColumnVector::wrap_dictionary(vec![0, 0], &dict_vals);
        dict_col.set_validity_and_absent(Some(v_null1), None);

        for (label, doc, expected_rule) in [
            ("const", &const_doc, "const"),
            ("enum", &enum_doc, "enum"),
            ("typed-const", &typed_const_doc, "type"),
        ] {
            let rep_c = validate_batch_named(
                doc,
                &VectorBatch::dense(vec![const_null.clone()], 1, 0),
                &["x"],
                &def,
                &mut sc,
            );
            assert_eq!(
                rep_c
                    .details
                    .iter()
                    .map(|d| (d.instance_path.as_str(), d.rule_id))
                    .collect::<Vec<_>>(),
                vec![("/0/x", expected_rule)],
                "Constant(Null) / {label}: {rep_c:?}"
            );

            let rep_d = validate_batch_named(
                doc,
                &VectorBatch::dense(vec![dict_col.clone()], 2, 0),
                &["x"],
                &def,
                &mut sc,
            );
            assert!(
                rep_d
                    .details
                    .iter()
                    .any(|d| d.instance_path == "/1/x" && d.rule_id == expected_rule),
                "Dictionary null / {label}: {rep_d:?}"
            );

            let rep_f = validate_batch_named(
                doc,
                &VectorBatch::dense(vec![flat_col.clone()], 2, 0),
                &["x"],
                &def,
                &mut sc,
            );
            assert!(
                rep_f
                    .details
                    .iter()
                    .any(|d| d.instance_path == "/1/x" && d.rule_id == expected_rule),
                "FlatI64 null / {label}: {rep_f:?}"
            );
        }

        // 2. Cross-resource `$ref` into `$dynamicRef` preserves dynamic scope in validate_col
        //    (both `eval_cell` on non-null and `eval_null_cell` on explicit null).
        let mut resolver = MapResolver::new();
        resolver.insert(
            "https://example.com/leaf",
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/leaf",
                "$defs": { "base": { "$dynamicAnchor": "meta", "type": "string" } },
                "$dynamicRef": "#meta"
            }"##
            .to_vec(),
        );
        resolver.insert(
            "https://example.com/mid",
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/mid",
                "$defs": { "override": { "$dynamicAnchor": "meta", "type": ["integer", "null"] } },
                "$ref": "https://example.com/leaf"
            }"##
            .to_vec(),
        );
        let dyn_doc = load_json_schema(
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/root",
                "type": "object",
                "properties": { "x": { "$ref": "https://example.com/mid" } }
            }"##,
            &SchemaLoadOptions::default(),
            &resolver,
        )
        .unwrap();

        let mut v_null = ValidityBitmap::all_valid(2);
        v_null.set_null(1);
        let dyn_flat = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![7, 0]),
            Some(v_null.clone()),
            None,
        );
        let dyn_const = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(7),
                len: 2,
            },
            Some(v_null.clone()),
            None,
        );
        let dyn_dict_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7]));
        let mut dyn_dict = ColumnVector::wrap_dictionary(vec![0, 0], &dyn_dict_vals);
        dyn_dict.set_validity_and_absent(Some(v_null), None);

        for (label, col) in [
            ("FlatI64", dyn_flat),
            ("Constant", dyn_const),
            ("Dictionary", dyn_dict),
        ] {
            let rep = validate_batch_named(
                &dyn_doc,
                &VectorBatch::dense(vec![col], 2, 0),
                &["x"],
                &def,
                &mut sc,
            );
            assert!(
                rep.valid && !rep.truncated,
                "{label} must inherit mid resource's $dynamicAnchor override [integer, null]: {rep:?}"
            );
        }

        // Strings must be rejected because `mid` overrode `#meta` from `string` to `[integer, null]`.
        let bad_str = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8("nope".into()),
                len: 1,
            },
        );
        let rep_bad = validate_batch_named(
            &dyn_doc,
            &VectorBatch::dense(vec![bad_str], 1, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert!(
            !rep_bad.valid && !rep_bad.truncated,
            "string must be rejected under mid resource's $dynamicAnchor override: {rep_bad:?}"
        );

        // 3. NodeKind::OpaqueCheck returns early without touching row JSON, and NodeKind::False
        //    skips unlifted Dictionary absent/OOB entries while rejecting explicit nulls.
        let mut opaque_doc = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
        let x_sym = opaque_doc.intern("x");
        let sql_sym = opaque_doc.intern("x > 0");
        let opaque_id = opaque_doc
            .push_node(SchemaNode::new(
                NodeKind::OpaqueCheck,
                SchemaType::ANY_JSON,
                sql_sym.0,
                0,
            ))
            .unwrap();
        let mut obj_spec = ObjectSpec::default();
        obj_spec.props.push(super::super::ir::PropEntry {
            name: x_sym,
            schema: opaque_id,
        });
        opaque_doc.root = opaque_doc.push_obj(SchemaType::OBJECT, obj_spec).unwrap();
        opaque_doc.compile().unwrap();
        let rep_opaque = validate_batch_named(
            &opaque_doc,
            &VectorBatch::dense(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1, 2]),
                )],
                2,
                0,
            ),
            &["x"],
            &ValidateOptions {
                max_steps: 0,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_opaque.valid && rep_opaque.stats.steps == 0,
            "OpaqueCheck must return early like True: {rep_opaque:?}"
        );

        let false_doc = load_json_schema(
            br#"{"type":"object","properties":{"x":false}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let clean_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2]));
        let mut unlifted_dict = ColumnVector::wrap_dictionary(vec![0, 99, 1, 0], &clean_vals);
        let mut outer_vbm = ValidityBitmap::all_valid(4);
        outer_vbm.set_null(3);
        let (data_mut, val_mut) = unlifted_dict.data_and_arrow_validity_mut();
        *val_mut = Some(outer_vbm);
        if let ColumnData::Dictionary { values, .. } = data_mut {
            alloc::sync::Arc::make_mut(values).set_absent(0);
        }
        let rep_false = validate_batch_named(
            &false_doc,
            &VectorBatch::dense(vec![unlifted_dict], 4, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert_eq!(
            rep_false
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/2/x", "false"), ("/3/x", "false")],
            "NodeKind::False must skip absent/OOB unlifted dict entries and fail active/null rows: {rep_false:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn columnar_dynamic_scope_typeguard_absent_and_error_budget() {
        use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
        let mut sc = ValidateScratch::new();
        let def = ValidateOptions::default();

        // 1. Draft 2020-12 cross-resource root `$ref` overriding `$dynamicAnchor: "meta"`
        //    must bypass fast-object dispatch so the root dynamic scope reaches `leaf`.
        let mut resolver = MapResolver::new();
        resolver.insert(
            "https://example.com/leaf",
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/leaf",
                "$defs": { "base": { "$dynamicAnchor": "meta", "type": "string" } },
                "$dynamicRef": "#meta"
            }"##
            .to_vec(),
        );
        resolver.insert(
            "https://example.com/mid",
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/mid",
                "$defs": { "override": { "$dynamicAnchor": "meta", "type": "integer" } },
                "type": "object",
                "properties": { "x": { "$ref": "https://example.com/leaf" } }
            }"##
            .to_vec(),
        );
        let root_ref_doc = load_json_schema(
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/root",
                "$ref": "https://example.com/mid"
            }"##,
            &SchemaLoadOptions::default(),
            &resolver,
        )
        .unwrap();

        let bad_col = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8("oops".into()),
                len: 1,
            },
        );
        let bad_batch = VectorBatch::dense(vec![bad_col], 1, 0);
        let rep_bad_b = validate_batch_named(&root_ref_doc, &bad_batch, &["x"], &def, &mut sc);
        let rep_bad_j = validate_json_bytes(&root_ref_doc, br#"{"x":"oops"}"#, &def, &mut sc);
        assert!(
            !rep_bad_b.valid && !rep_bad_b.truncated && rep_bad_b.valid == rep_bad_j.valid,
            "root $ref dynamic scope must reject string: batch={rep_bad_b:?}, json={rep_bad_j:?}"
        );

        let ok_col = ColumnVector::new(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(42),
                len: 1,
            },
        );
        let ok_batch = VectorBatch::dense(vec![ok_col], 1, 0);
        let rep_ok_b = validate_batch_named(&root_ref_doc, &ok_batch, &["x"], &def, &mut sc);
        let rep_ok_j = validate_json_bytes(&root_ref_doc, br#"{"x":42}"#, &def, &mut sc);
        assert!(
            rep_ok_b.valid && !rep_ok_b.truncated && rep_ok_b.valid == rep_ok_j.valid,
            "root $ref dynamic scope must accept integer: batch={rep_ok_b:?}, json={rep_ok_j:?}"
        );

        // 2. TypeGuard active-row check:
        //    (a) 1-row valid outlier with max_steps = 2 stays valid and untruncated.
        let int_obj_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let raw_valid = br#"{"a":1}"#;
        let outlier_steps = validate_json_bytes(&int_obj_doc, raw_valid, &def, &mut sc)
            .stats
            .steps;
        let mut out1 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0]),
            )],
            1,
            0,
        );
        out1.mark_outlier(0);
        out1.record_outlier_bytes(0, raw_valid, BufferBacking::Borrowed(raw_valid));
        let rep_out1 = validate_batch_named(
            &int_obj_doc,
            &out1,
            &["a"],
            &ValidateOptions {
                max_steps: outlier_steps,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_out1.valid && !rep_out1.truncated && rep_out1.stats.steps == outlier_steps,
            "1-row valid outlier must not charge TypeGuard step: {rep_out1:?}"
        );

        //    (b) 2-row batch where row 0 is an outlier/absent and row 1 is active attributes
        //        max-steps to "/1/a", not "/0/a".
        let mut out2 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0, 5]),
            )],
            2,
            0,
        );
        out2.mark_outlier(0);
        out2.record_outlier_bytes(0, raw_valid, BufferBacking::Borrowed(raw_valid));
        let rep_out2 = validate_batch_named(
            &int_obj_doc,
            &out2,
            &["a"],
            &ValidateOptions {
                max_steps: outlier_steps,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_out2.valid && rep_out2.truncated,
            "2-row outlier+active batch at exact outlier step budget must truncate on row 1: {rep_out2:?}"
        );
        assert_eq!(
            rep_out2
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/1/a", "max-steps")],
            "TypeGuard max-steps must attribute error to /1/a, not /0/a: {rep_out2:?}"
        );

        let mut abs0_bm = ValidityBitmap::all_null(2);
        abs0_bm.set_valid(0);
        let mut vbm0_null = ValidityBitmap::all_valid(2);
        vbm0_null.set_null(0);
        let abs0_col = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0, 5]),
            Some(vbm0_null),
            Some(alloc::boxed::Box::new(abs0_bm)),
        );
        let rep_abs0 = validate_batch_named(
            &int_obj_doc,
            &VectorBatch::dense(vec![abs0_col], 2, 0),
            &["a"],
            &ValidateOptions {
                max_steps: 0,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert_eq!(
            rep_abs0
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/1/a", "max-steps")],
            "TypeGuard max-steps must skip absent row 0 and attribute to /1/a: {rep_abs0:?}"
        );

        // 3. All-absent Flat/StringView column must skip null bitmap pass and charge no steps.
        let ab_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"string"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let all_abs_bm = ValidityBitmap::all_valid(1);
        let all_null_bm = ValidityBitmap::all_null(1);
        let col_a = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1]));
        let col_b = ColumnVector::with_validity_and_absent(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"").unwrap()],
                buffers: BufferBackingList::Empty,
            },
            Some(all_null_bm),
            Some(alloc::boxed::Box::new(all_abs_bm)),
        );
        let rep_abs_sv = validate_batch_named(
            &ab_doc,
            &VectorBatch::dense(vec![col_a, col_b], 1, 0),
            &["a", "b"],
            &ValidateOptions {
                max_steps: 1,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            rep_abs_sv.valid && !rep_abs_sv.truncated,
            "all-absent StringView column must not invoke emit_words or charge steps: {rep_abs_sv:?}"
        );

        // 4. Dictionary pushdown with fail_fast: false, max_errors: 1, max_steps: 2 stops after
        //    first bad distinct code without truncating on remaining bad codes.
        let dict_doc = load_json_schema(
            br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let bad_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
        let bad_dict = ColumnVector::wrap_dictionary(vec![0, 1, 2], &bad_vals);
        let rep_dict = validate_batch_named(
            &dict_doc,
            &VectorBatch::dense(vec![bad_dict], 3, 0),
            &["a"],
            &ValidateOptions {
                fail_fast: false,
                max_errors: 1,
                max_steps: 2,
                ..ValidateOptions::default()
            },
            &mut sc,
        );
        assert!(
            !rep_dict.valid && !rep_dict.truncated,
            "dict pushdown must stop after first error when remaining max_errors <= 1: {rep_dict:?}"
        );

        // 5. `fast_obj` propagates `max_tier_used` from delegated `eval_cell`/`eval_null_cell`.
        let tier_doc = load_json_schema(
            br##"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "$id": "https://example.com/tier",
                "$defs": { "n": { "$dynamicAnchor": "n", "type": "integer" } },
                "type": "object",
                "properties": { "x": { "$dynamicRef": "#n" } }
            }"##,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let tier_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7]));
        let rep_tier = validate_batch_named(
            &tier_doc,
            &VectorBatch::dense(vec![tier_col], 1, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert!(
            rep_tier.valid && rep_tier.max_tier_used == ExecTier::Tier3Dynamic,
            "fast_obj must propagate Tier3Dynamic from eval_cell: {rep_tier:?}"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn type_guard_explicit_null_with_max_steps_1_does_not_double_charge() {
        let doc = load_json_schema(
            br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let mut sc = ValidateScratch::default();
        let opts = ValidateOptions {
            max_steps: 1,
            ..ValidateOptions::default()
        };

        // 1-row explicit null (flat column): charged once in null pass, not again in TypeGuard.
        let mut bm = ValidityBitmap::all_valid(1);
        bm.set_null(0);
        let null_col =
            ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vec![0]), Some(bm));
        let rep = validate_batch_named(
            &doc,
            &VectorBatch::dense(vec![null_col], 1, 0),
            &["x"],
            &opts,
            &mut sc,
        );
        assert!(!rep.valid, "explicit null must fail integer TypeGuard");
        assert!(
            !rep.truncated && !rep.details.iter().any(|d| d.rule_id == "max-steps"),
            "1-row explicit null with max_steps=1 must not emit trailing max-steps: {rep:?}"
        );

        // 1-row explicit null via Dictionary column: same single charge.
        let mut dbm = ValidityBitmap::all_valid(1);
        dbm.set_null(0);
        let dvals = ColumnVector::with_validity(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0]),
            Some(dbm),
        );
        let dcol = ColumnVector::wrap_dictionary(vec![0], &dvals);
        let drep = validate_batch_named(
            &doc,
            &VectorBatch::dense(vec![dcol], 1, 0),
            &["x"],
            &opts,
            &mut sc,
        );
        assert!(!drep.valid, "dictionary null must fail integer TypeGuard");
        assert!(
            !drep.truncated && !drep.details.iter().any(|d| d.rule_id == "max-steps"),
            "1-row dict null with max_steps=1 must not emit trailing max-steps: {drep:?}"
        );

        // Large dictionary (> MAX_DICT_PUSH) with null at index 0: exercises TypeGuard dict branch.
        let n = MAX_DICT_PUSH + 1;
        let mut ldbm = ValidityBitmap::all_valid(n);
        ldbm.set_null(0);
        let ldvals = ColumnVector::with_validity(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0; n]),
            Some(ldbm),
        );
        let ldcol = ColumnVector::wrap_dictionary(vec![0], &ldvals);
        let ldrep = validate_batch_named(
            &doc,
            &VectorBatch::dense(vec![ldcol], 1, 0),
            &["x"],
            &opts,
            &mut sc,
        );
        assert!(
            !ldrep.valid,
            "large dictionary null must fail integer TypeGuard"
        );
        assert!(
            !ldrep.truncated && !ldrep.details.iter().any(|d| d.rule_id == "max-steps"),
            "1-row large dict null with max_steps=1 must not emit trailing max-steps: {ldrep:?}"
        );
    }
}
