//! CLI integration for `stury check --schema` and `stury schema <infer|impact|migrate|codegen>`.

#![forbid(unsafe_code)]

use std::borrow::Cow;
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt::Write as _;
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};

use stury::engine::EngineError;
use stury::formats::dispatch::{ReadOptions, for_each_doc_tape, with_doc_tape};
use stury::formats::json::{
    ParseOptions as JsonParseOptions, jcs::canonicalize_json,
    parse_with_options as parse_json_sink_opts,
};
use stury::host::ByteWrite;
use stury::model::columnar::{ColumnVector, OwnedBatch, ScalarValue as SV, VariantRef};
use stury::model::diag::{SqCheckResult, SqFinding, SqLoc, SqSeverity};
use stury::model::format::FormatId as F;
use stury::model::pointer::encode_seg;
use stury::model::{
    DemandSink, NodeKind, NodeRole, ParseErrorKind, SinkAction, SourceError, SourceErrorKind,
    node_flags as tape_flags, unescape_json_string_append,
};
use stury::ops::schema::codegen::{self, CodegenOptions, CodegenTarget, PythonStyle};
use stury::ops::schema::{
    CompatMode, CompatVerdict, Decimal128, ExecTier, InferOptions, SchemaDialect, SchemaDoc,
    SchemaError, SchemaInferrer, SchemaLoadOptions, SchemaResolver, SubsumptionOptions,
    SubsumptionVerdict, ValidateOptions, ValidateScratch, ValidationDetail, ValidationReport,
    ValidationStats, analyze_impact, analyze_json_schema_impact, load_schema, sniff_schema_dialect,
    validate_batch_named, validate_batch_named_with_cancel, validate_json_bytes,
    validate_json_bytes_with_cancel, validate_tape, validate_tape_with_cancel,
    validate_xml_bytes_with_cancel, validate_xml_internal_dtd_with_options_and_cancel,
};

use super::RunExit;
use super::args::{CliDupsPolicy, CliOptions, OutputFormat, SchemaSubcmd};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, EXIT_RUNTIME};
use super::input::{
    Obj, Res, StrErr, batch_phys, batch_row_struct, finish_qg, for_each_line, handle_empty_walk,
    input_files, into_br, is_fatal_batch_err, map_write_err, read_opts_from_cli,
    table_source_from_input_ex, validate_one_file,
};
use super::io::{InputSource, LazyExecutor, has_uri_scheme, open_input_cli, read_file_bounded};
use super::jail::{JailPolicy, JailedWorkspace};
use super::out::{OutWriter, compact_json_scalar};
use super::quarantine::{QuarantineGuard, QuarantineProblem, is_circuit_breaker_error};
use super::report_ci::CiFinding;
use super::transform::{REDACTED, any_pointer_matches, validate_dups_bytes};
use super::xinclude::maybe_expand_xinclude;

const MAX_RESOLVED_BYTES: u64 = 16 * 1024 * 1024;
const DEFAULT_DDL_KEY_MEM_BYTES: usize = 64 * 1024 * 1024;
const FS_BASE_URI: &str = "stury-fs://local/root/";

#[derive(Clone, PartialEq, Eq, Hash, Debug)]
enum KeyAtom {
    Bool(bool),
    Num(Decimal128),
    BigNum(String),
    FloatBits(u64),
    Str(String),
    Bytes(Vec<u8>),
    Json(String),
}

fn canonicalize_json_str(raw: &[u8]) -> String {
    canonicalize_json(raw)
        .ok()
        .and_then(|b| String::from_utf8(b).ok())
        .unwrap_or_else(|| String::from_utf8_lossy(raw).into_owned())
}

fn strip_sign(b: &[u8]) -> (bool, &[u8]) {
    match b.first() {
        Some(b'-') => (true, &b[1..]),
        Some(b'+') => (false, &b[1..]),
        _ => (false, b),
    }
}

fn canonicalize_big_num(raw: &str) -> Option<String> {
    let s = raw.trim();
    let (mant, exp_str) = s
        .find(['e', 'E'])
        .map_or((s, None), |p| (&s[..p], Some(&s[p + 1..])));
    let (neg, body) = strip_sign(mant.as_bytes());
    let (mut sig, mut dot, mut exp_adj) = (Vec::new(), false, 0i128);
    for &b in body {
        match b {
            b'0'..=b'9' if sig.is_empty() => {
                if dot {
                    exp_adj = exp_adj.checked_sub(1)?;
                }
                if b != b'0' {
                    sig.push(b);
                }
            }
            b'0'..=b'9' => {
                if !dot {
                    exp_adj = exp_adj.checked_add(1)?;
                }
                sig.push(b);
            }
            b'.' if !dot => dot = true,
            _ => return None,
        }
    }
    while sig.last() == Some(&b'0') {
        sig.pop();
    }
    let sig_str = (!sig.is_empty()).then(|| core::str::from_utf8(&sig).ok())??;
    let sign = if neg { "-" } else { "" };
    let Some(es) = exp_str else {
        return Some(format!("{sign}{sig_str}e{exp_adj}"));
    };
    let (eneg, edigs) = strip_sign(es.as_bytes());
    if edigs.is_empty() || !edigs.iter().all(u8::is_ascii_digit) {
        return None;
    }
    if let Some(total) = es.parse::<i128>().ok().and_then(|e| e.checked_add(exp_adj)) {
        return Some(format!("{sign}{sig_str}e{total}"));
    }
    let trimmed = core::str::from_utf8(edigs).ok()?.trim_start_matches('0');
    let (esign, ebody) = if trimmed.is_empty() {
        ("", "0")
    } else {
        (if eneg { "-" } else { "" }, trimmed)
    };
    Some(format!("{sign}{sig_str}E{esign}{ebody}+{exp_adj}"))
}

impl KeyAtom {
    #[inline]
    fn num(n: i128) -> Self {
        Self::Num(Decimal128::from_i128(n))
    }

    fn heap_bytes(&self) -> usize {
        match self {
            Self::Str(s) | Self::Json(s) | Self::BigNum(s) => s.capacity(),
            Self::Bytes(b) => b.capacity(),
            Self::Bool(_) | Self::Num(_) | Self::FloatBits(_) => 0,
        }
    }

    fn from_f64(f: f64) -> Self {
        let f = if f == 0.0 { 0.0 } else { f };
        if f.is_nan() {
            Self::FloatBits(f64::NAN.to_bits())
        } else if f.is_finite() {
            Self::from_json_num(&format!("{f}"))
        } else {
            Self::FloatBits(f.to_bits())
        }
    }

    fn from_json_num(raw: &str) -> Self {
        Decimal128::from_str_exact(raw)
            .map(Self::Num)
            .or_else(|| canonicalize_big_num(raw).map(Self::BigNum))
            .unwrap_or_else(|| Self::Str(raw.to_owned()))
    }

    fn from_decimal(value: i128, scale: i8) -> Self {
        if let Ok(sc) = u8::try_from(scale)
            && let Some(d) = Decimal128::new(value, sc)
        {
            return Self::Num(d);
        }
        if scale < 0
            && let Ok(exp) = u32::try_from(-i32::from(scale))
            && let Some(m) = 10i128.checked_pow(exp).and_then(|p| value.checked_mul(p))
        {
            return Self::num(m);
        }
        Self::from_json_num(&format!("{value}e{}", -i32::from(scale)))
    }

    fn from_scalar(sv: SV) -> Option<Self> {
        Some(match sv {
            SV::Null | SV::Absent => return None,
            SV::Bool(b) => Self::Bool(b),
            SV::Int32(n) => Self::num(i128::from(n)),
            SV::Int64(n) => Self::num(i128::from(n)),
            SV::UInt64(n) => Self::num(i128::from(n)),
            SV::Int128(n) => Self::num(n),
            SV::Decimal128 { value, scale, .. } => Self::from_decimal(value, scale),
            SV::Float64(f) => Self::from_f64(f),
            sv @ (SV::Date32(_) | SV::Timestamp64 { .. }) => {
                Self::Str(compact_json_scalar(&sv).trim_matches('"').to_owned())
            }
            SV::Utf8(s) => Self::Str(s),
            SV::Binary(b) => Self::Bytes(b),
            SV::Variant(_) => {
                if let Some((meta, val)) = sv.variant_parts()
                    && let Some(vr) = VariantRef::decode(meta, val)
                {
                    return Some(match vr {
                        VariantRef::Null => return None,
                        VariantRef::Bool(b) => Self::Bool(b),
                        VariantRef::Int8(n) => Self::num(i128::from(n)),
                        VariantRef::Int16(n) => Self::num(i128::from(n)),
                        VariantRef::Int32(n) => Self::num(i128::from(n)),
                        VariantRef::Int64(n) => Self::num(i128::from(n)),
                        VariantRef::Float64(f) => Self::from_f64(f),
                        VariantRef::Decimal4 { value, scale } => {
                            Self::from_decimal(i128::from(value), scale)
                        }
                        VariantRef::Decimal8 { value, scale } => {
                            Self::from_decimal(i128::from(value), scale)
                        }
                        VariantRef::Decimal16 { value, scale } => Self::from_decimal(value, scale),
                        VariantRef::Date32(d) => return Self::from_scalar(SV::Date32(d)),
                        VariantRef::Timestamp64 { ticks, tz_id, unit } => {
                            return Self::from_scalar(SV::Timestamp64 { ticks, tz_id, unit });
                        }
                        VariantRef::Str(s) => Self::Str(String::from_utf8_lossy(s).into_owned()),
                        VariantRef::Binary(b) => Self::Bytes(b.to_vec()),
                        VariantRef::Array(_) | VariantRef::Object(_) => {
                            Self::Json(canonicalize_json_str(compact_json_scalar(&sv).as_bytes()))
                        }
                    });
                }
                let SV::Variant(b) = sv else { unreachable!() };
                Self::Bytes(b)
            }
            other => Self::Json(canonicalize_json_str(
                compact_json_scalar(&other).as_bytes(),
            )),
        })
    }
}

type DdlKeyViolation = (ValidationDetail, String);

#[derive(PartialEq, Eq, Hash)]
enum KeyTuple {
    One(KeyAtom),
    Many(Box<[KeyAtom]>),
}

impl KeyTuple {
    fn entry_bytes(&self) -> usize {
        let atoms = match self {
            Self::One(a) => core::slice::from_ref(a),
            Self::Many(xs) => xs.as_ref(),
        };
        64usize
            .saturating_add(atoms.len().saturating_mul(core::mem::size_of::<KeyAtom>()))
            .saturating_add(atoms.iter().map(KeyAtom::heap_bytes).sum::<usize>())
    }
}

struct TrackedConstraint {
    is_pk: bool,
    col_names: Vec<String>,
    col_indices: Vec<usize>,
    seen: HashMap<KeyTuple, u64>,
}

impl TrackedConstraint {
    fn extract(&self, vals: &[Option<KeyAtom>]) -> Option<KeyTuple> {
        if let &[ci] = self.col_indices.as_slice() {
            return vals.get(ci)?.as_ref().cloned().map(KeyTuple::One);
        }
        let mut tuple = Vec::with_capacity(self.col_indices.len());
        for &ci in &self.col_indices {
            tuple.push(vals.get(ci)?.as_ref()?.clone());
        }
        Some(KeyTuple::Many(tuple.into_boxed_slice()))
    }

    fn violation(&self, row: u64, first_row: u64, array_idx: Option<usize>) -> DdlKeyViolation {
        let (kind, rule_id) = if self.is_pk {
            ("PRIMARY KEY", "primary-key")
        } else {
            ("UNIQUE", "unique")
        };
        let (instance_path, schema_path, target) = if let [col] = self.col_names.as_slice() {
            let esc = encode_seg(col);
            (
                array_idx.map_or_else(|| format!("/{esc}"), |i| format!("/{i}/{esc}")),
                format!("#/properties/{esc}"),
                format!("column '{col}'"),
            )
        } else {
            (
                array_idx.map_or_else(String::new, |i| format!("/{i}")),
                String::from(if self.is_pk {
                    "#/primaryKey"
                } else {
                    "#/unique"
                }),
                format!("columns ({})", self.col_names.join(", ")),
            )
        };
        (
            ValidationDetail {
                rule_id,
                instance_path,
                schema_path,
            },
            format!(
                "duplicate {kind} value for {target} at row {row} (first seen at row {first_row})"
            ),
        )
    }
}

struct DdlKeyTracker {
    tracked_cols: Vec<String>,
    constraints: Vec<TrackedConstraint>,
    used_bytes: usize,
    max_bytes: usize,
    max_errors: usize,
    errors_emitted: usize,
    max_depth: usize,
    first_wins: bool,
    vals_scratch: Vec<Option<KeyAtom>>,
    seen_col_scratch: Vec<bool>,
    decode_buf: Vec<u8>,
}

impl DdlKeyTracker {
    fn new(
        ddl_keys: &[(bool, Vec<String>)],
        max_memory: Option<usize>,
        max_errors: usize,
        max_depth: usize,
        first_wins: bool,
    ) -> Option<Self> {
        let mut tracked_cols: Vec<String> = Vec::new();
        let mut constraints = Vec::with_capacity(ddl_keys.len());
        for (is_pk, cols) in ddl_keys.iter().filter(|(_, c)| !c.is_empty()) {
            let col_indices = cols
                .iter()
                .map(|c| {
                    tracked_cols.iter().position(|x| x == c).unwrap_or_else(|| {
                        tracked_cols.push(c.clone());
                        tracked_cols.len() - 1
                    })
                })
                .collect();
            constraints.push(TrackedConstraint {
                is_pk: *is_pk,
                col_names: cols.clone(),
                col_indices,
                seen: HashMap::new(),
            });
        }
        let n_cols = (!constraints.is_empty()).then_some(tracked_cols.len())?;
        Some(Self {
            tracked_cols,
            constraints,
            used_bytes: 0,
            max_bytes: max_memory.unwrap_or(DEFAULT_DDL_KEY_MEM_BYTES),
            max_errors: max_errors.max(1),
            errors_emitted: 0,
            max_depth,
            first_wins,
            vals_scratch: vec![None; n_cols],
            seen_col_scratch: vec![false; n_cols],
            decode_buf: Vec::new(),
        })
    }

    fn col_map(&self, names: &[String]) -> Vec<Option<usize>> {
        self.tracked_cols
            .iter()
            .map(|tc| names.iter().position(|n| n == tc))
            .collect()
    }

    /// Transactional per-row key check: commits to `seen` only when zero constraints fail
    /// and the cumulative memory budget holds.
    fn check_vals_scratch(
        &mut self,
        row: u64,
        array_idx: Option<usize>,
        out: &mut Vec<DdlKeyViolation>,
    ) -> Result<(), String> {
        let mut pending = Vec::with_capacity(self.constraints.len());
        let (mut had_viol, mut add_bytes) = (false, 0usize);
        for (idx, c) in self.constraints.iter().enumerate() {
            let Some(key) = c.extract(&self.vals_scratch) else {
                continue;
            };
            if let Some(&first_row) = c.seen.get(&key) {
                had_viol = true;
                if self.errors_emitted < self.max_errors {
                    self.errors_emitted += 1;
                    out.push(c.violation(row, first_row, array_idx));
                }
            } else {
                add_bytes = add_bytes.saturating_add(key.entry_bytes());
                pending.push((idx, key));
            }
        }
        if had_viol {
            return Ok(());
        }
        let next = self.used_bytes.saturating_add(add_bytes);
        if next > self.max_bytes {
            return Err(format!(
                "PRIMARY KEY / UNIQUE key tracker exceeds memory limit ({} bytes)",
                self.max_bytes
            ));
        }
        self.used_bytes = next;
        for (idx, key) in pending {
            self.constraints[idx].seen.insert(key, row);
        }
        Ok(())
    }

    fn check_json_row(
        &mut self,
        row: u64,
        array_idx: Option<usize>,
        row_bytes: &[u8],
        out: &mut Vec<DdlKeyViolation>,
    ) -> Result<(), String> {
        self.vals_scratch.fill(None);
        if self.first_wins {
            self.seen_col_scratch.fill(false);
        }
        let mut sink = JsonRowKeySink {
            src: row_bytes,
            tracked_cols: &self.tracked_cols,
            vals: &mut self.vals_scratch,
            seen_col: &mut self.seen_col_scratch,
            first_wins: self.first_wins,
            depth: 0,
            is_object: false,
            active_col: None,
            nested_start: 0,
            decode_buf: &mut self.decode_buf,
        };
        let po = JsonParseOptions {
            max_depth: self.max_depth,
            ..JsonParseOptions::default()
        };
        if parse_json_sink_opts(row_bytes, &mut sink, po).is_err() || !sink.is_object {
            return Ok(());
        }
        self.check_vals_scratch(row, array_idx, out)
    }

    fn check_batch_row(
        &mut self,
        batch: &OwnedBatch,
        phys: usize,
        col_map: &[Option<usize>],
        row: u64,
        out: &mut Vec<DdlKeyViolation>,
    ) -> Result<(), String> {
        if batch.is_outlier(phys)
            && let Some(raw) = batch.outlier_raw_bytes(phys as u32)
        {
            return self.check_json_row(row, None, raw, out);
        }
        self.vals_scratch.clear();
        self.vals_scratch.extend(col_map.iter().map(|&ci| {
            let c = batch.columns.get(ci?)?;
            (!c.is_absent(phys) && c.is_valid(phys))
                .then(|| KeyAtom::from_scalar(c.slice_row_typed_scalar(phys)))
                .flatten()
        }));
        self.check_vals_scratch(row, None, out)
    }

    fn check_batch(
        &mut self,
        batch: &OwnedBatch,
        col_map: &[Option<usize>],
        bad_phys: Option<&HashSet<usize>>,
        row_offset: &mut u64,
        out: &mut Vec<(u64, DdlKeyViolation)>,
        cancel: Option<&dyn stury::host::CancelToken>,
    ) -> Result<bool, String> {
        let mut row_viols = Vec::new();
        for r in 0..batch.len() {
            if cancel.is_some_and(stury::host::CancelToken::is_cancelled) {
                return Ok(true);
            }
            *row_offset += 1;
            let phys = batch_phys(batch, r);
            if bad_phys.is_some_and(|s| s.contains(&phys)) {
                continue;
            }
            row_viols.clear();
            self.check_batch_row(batch, phys, col_map, *row_offset, &mut row_viols)?;
            out.extend(row_viols.drain(..).map(|v| (*row_offset, v)));
        }
        Ok(false)
    }
}

struct JsonArrayElemSink<'a> {
    depth: usize,
    elem_start: usize,
    elems: Vec<(usize, usize)>,
    nodes: usize,
    max_nodes: Option<usize>,
    hit_max_nodes: bool,
    cancelled: bool,
    cancel: Option<&'a dyn stury::host::CancelToken>,
}

impl JsonArrayElemSink<'_> {
    #[inline]
    fn tick(&mut self) -> SinkAction {
        self.nodes += 1;
        if self.max_nodes.is_some_and(|m| self.nodes > m) {
            self.hit_max_nodes = true;
            return SinkAction::Abort;
        }
        if (self.nodes & 0x3FF) == 0
            && self
                .cancel
                .is_some_and(stury::host::CancelToken::is_cancelled)
        {
            self.cancelled = true;
            return SinkAction::Abort;
        }
        SinkAction::Continue
    }
}

impl DemandSink for JsonArrayElemSink<'_> {
    const CAN_SKIP: bool = false;
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}

    fn on_scalar(
        &mut self,
        (): (),
        lo: u64,
        len: u32,
        kind: NodeKind,
        _: NodeRole,
        _: u16,
    ) -> ((), SinkAction) {
        let act = self.tick();
        if act != SinkAction::Continue {
            return ((), act);
        }
        if self.depth == 1 {
            let pad = usize::from(kind == NodeKind::String);
            self.elems.push((
                (lo as usize).saturating_sub(pad),
                lo as usize + len as usize + pad,
            ));
        }
        ((), SinkAction::Continue)
    }

    fn on_open(&mut self, (): (), lo: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
        let act = self.tick();
        if act != SinkAction::Continue {
            return ((), act);
        }
        if self.depth == 1 {
            self.elem_start = lo as usize;
        }
        self.depth += 1;
        ((), SinkAction::Continue)
    }

    fn on_close(&mut self, (): (), close_offset: u64, _: NodeKind) -> ((), SinkAction) {
        self.depth = self.depth.saturating_sub(1);
        if self.depth == 1 {
            self.elems
                .push((self.elem_start, close_offset as usize + 1));
        }
        ((), SinkAction::Continue)
    }
}

fn decode_json_str<'a>(raw: &'a [u8], flags: u16, buf: &'a mut Vec<u8>) -> Option<&'a [u8]> {
    if (flags & tape_flags::NEEDS_DECODE) != 0 {
        buf.clear();
        unescape_json_string_append(raw, buf).ok()?;
        Some(buf.as_slice())
    } else {
        Some(raw)
    }
}

struct JsonRowKeySink<'a> {
    src: &'a [u8],
    tracked_cols: &'a [String],
    vals: &'a mut [Option<KeyAtom>],
    seen_col: &'a mut [bool],
    first_wins: bool,
    depth: usize,
    is_object: bool,
    active_col: Option<usize>,
    nested_start: usize,
    decode_buf: &'a mut Vec<u8>,
}

impl DemandSink for JsonRowKeySink<'_> {
    const CAN_SKIP: bool = true;
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}

    fn on_scalar(
        &mut self,
        (): (),
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> ((), SinkAction) {
        if self.depth != 1 || !self.is_object {
            return ((), SinkAction::Continue);
        }
        let raw = self
            .src
            .get(lo as usize..lo as usize + len as usize)
            .unwrap_or(&[]);
        if role == NodeRole::Key {
            self.active_col = decode_json_str(raw, flags, self.decode_buf)
                .and_then(|b| core::str::from_utf8(b).ok())
                .and_then(|k| self.tracked_cols.iter().position(|c| c == k))
                .filter(|&ci| {
                    !self.first_wins || !core::mem::replace(&mut self.seen_col[ci], true)
                });
            return (
                (),
                if self.active_col.is_some() {
                    SinkAction::Continue
                } else {
                    SinkAction::SkipSubtree
                },
            );
        }
        if let Some(ci) = self.active_col.take() {
            self.vals[ci] = match kind {
                NodeKind::True | NodeKind::False => Some(KeyAtom::Bool(kind == NodeKind::True)),
                NodeKind::Number => core::str::from_utf8(raw).ok().map(KeyAtom::from_json_num),
                NodeKind::String => decode_json_str(raw, flags, self.decode_buf)
                    .map(|b| KeyAtom::Str(String::from_utf8_lossy(b).into_owned())),
                _ => None,
            };
        }
        ((), SinkAction::Continue)
    }

    fn on_open(&mut self, (): (), lo: u64, kind: NodeKind, _: NodeRole) -> ((), SinkAction) {
        if self.depth == 0 {
            self.is_object = kind == NodeKind::Object;
            if !self.is_object {
                return ((), SinkAction::Stop);
            }
        } else if self.depth == 1 {
            if self.active_col.is_none() {
                return ((), SinkAction::SkipSubtree);
            }
            self.nested_start = lo as usize;
        }
        self.depth += 1;
        ((), SinkAction::Continue)
    }

    fn on_close(&mut self, (): (), close_offset: u64, _: NodeKind) -> ((), SinkAction) {
        self.depth = self.depth.saturating_sub(1);
        if self.depth == 1
            && let Some(ci) = self.active_col.take()
            && let Some(slice) = self.src.get(self.nested_start..=close_offset as usize)
        {
            self.vals[ci] = Some(KeyAtom::Json(canonicalize_json_str(slice)));
        }
        ((), SinkAction::Continue)
    }
}

fn is_json_array_root(bytes: &[u8]) -> bool {
    bytes
        .strip_prefix(b"\xEF\xBB\xBF")
        .unwrap_or(bytes)
        .trim_ascii_start()
        .starts_with(b"[")
}

#[inline]
fn first_ptr_index(ip: &str) -> Option<usize> {
    ip.strip_prefix('/')?.split('/').next()?.parse().ok()
}

fn push_report_err(
    rep: &mut ValidationReport,
    err_cap: usize,
    detail: ValidationDetail,
    message: String,
) -> bool {
    if rep.details.len() >= err_cap {
        rep.truncated = true;
        return false;
    }
    rep.valid = false;
    rep.result.push(SqFinding {
        severity: SqSeverity::Error,
        message,
        loc: None,
    });
    rep.details.push(detail);
    true
}

fn validate_sql_json_array_rows(
    schema: &SchemaDoc,
    bytes: &[u8],
    opts: &ValidateOptions,
    ro: &ReadOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn stury::host::CancelToken>,
    max_key_mem: Option<usize>,
) -> Result<ValidationReport, String> {
    if cancel.is_some_and(stury::host::CancelToken::is_cancelled) {
        return Ok(cancelled_validation_report());
    }
    let (eff_max_depth, eff_max_nodes) = effective_limits(opts, ro);
    let po = JsonParseOptions {
        max_depth: eff_max_depth,
        ..JsonParseOptions::default()
    };
    let mut sink = JsonArrayElemSink {
        depth: 0,
        elem_start: 0,
        elems: Vec::new(),
        nodes: 0,
        max_nodes: eff_max_nodes,
        hit_max_nodes: false,
        cancelled: false,
        cancel,
    };
    if let Err(pe) = parse_json_sink_opts(bytes, &mut sink, po) {
        if sink.cancelled || cancel.is_some_and(stury::host::CancelToken::is_cancelled) {
            return Ok(cancelled_validation_report());
        }
        let (rule_id, message, truncated) = if sink.hit_max_nodes {
            (
                "max-nodes",
                "node count exceeds max_nodes limit".into(),
                true,
            )
        } else if pe.kind == ParseErrorKind::DepthExceeded {
            ("max-depth", "max depth exceeded".into(), true)
        } else {
            ("syntax", format!("json syntax error: {pe}"), opts.fail_fast)
        };
        let loc = Some(SqLoc {
            offset: usize::try_from(pe.offset).unwrap_or(usize::MAX),
            length: 1,
            line: None,
            column: None,
            format: Some("json".into()),
            file: None,
        });
        return Ok(single_error_report(
            rule_id,
            message,
            loc,
            ExecTier::Tier1Stream,
            truncated,
        ));
    }

    let err_cap = if opts.fail_fast {
        1
    } else {
        opts.max_errors.max(1)
    };
    let row_depth = eff_max_depth.saturating_sub(1);
    let mut tracker = DdlKeyTracker::new(
        schema.ddl_key_constraints(),
        max_key_mem,
        err_cap,
        row_depth,
        ro.duplicates == Some(1),
    );
    let mut row_vo = opts.clone();
    row_vo.max_depth = row_depth;
    row_vo.max_nodes = eff_max_nodes;

    let mut out = ValidationReport {
        valid: true,
        result: SqCheckResult::default(),
        details: Vec::new(),
        max_tier_used: ExecTier::Tier1Stream,
        truncated: false,
        cancelled: false,
        stats: ValidationStats::default(),
    };
    let mut key_viols = Vec::new();

    for (idx, &(lo, hi)) in sink.elems.iter().enumerate() {
        if cancel.is_some_and(stury::host::CancelToken::is_cancelled) {
            return Ok(cancelled_validation_report());
        }
        if out.details.len() >= err_cap {
            out.truncated = true;
            break;
        }
        let Some(row_bytes) = bytes.get(lo..hi) else {
            continue;
        };
        row_vo.max_errors = err_cap.saturating_sub(out.details.len()).max(1);
        let rep = validate_json_bytes_with_cancel(schema, row_bytes, &row_vo, scratch, cancel);
        if rep.cancelled {
            return Ok(cancelled_validation_report());
        }
        out.stats.rows_validated += 1;
        out.max_tier_used = out.max_tier_used.max(rep.max_tier_used);
        out.truncated |= rep.truncated;
        if rep.valid {
            if let Some(ref mut tr) = tracker {
                key_viols.clear();
                tr.check_json_row((idx + 1) as u64, Some(idx), row_bytes, &mut key_viols)?;
                for (det, msg) in key_viols.drain(..) {
                    if !push_report_err(&mut out, err_cap, det, msg) {
                        break;
                    }
                }
            }
        } else {
            for (rule_id, ip, sp, message) in report_issues(&rep) {
                let det = ValidationDetail {
                    rule_id,
                    instance_path: if ip.is_empty() {
                        format!("/{idx}")
                    } else {
                        format!("/{idx}{ip}")
                    },
                    schema_path: sp.to_owned(),
                };
                if !push_report_err(&mut out, err_cap, det, message) {
                    break;
                }
            }
        }
    }
    Ok(out)
}

struct FailRow {
    file: String,
    record: Option<u64>,
    rule: String,
    instance_path: String,
    schema_path: String,
    message: String,
}

struct FsResolver {
    jail: Option<JailedWorkspace>,
    cap: u64,
    used: Cell<u64>,
}

impl FsResolver {
    fn new(dir: &Path, max_memory: Option<usize>, allow_files: bool) -> Self {
        Self {
            jail: allow_files.then(|| JailedWorkspace::from_root(dir)),
            cap: max_memory.map_or(MAX_RESOLVED_BYTES, |m| MAX_RESOLVED_BYTES.min(m as u64)),
            used: Cell::new(0),
        }
    }
}

impl SchemaResolver for FsResolver {
    fn resolve(&self, uri: &str) -> Option<Cow<'_, [u8]>> {
        let (jail, t) = (self.jail.as_ref()?, uri.trim());
        let rel = match t.strip_prefix(FS_BASE_URI) {
            Some(rest) => rest,
            None if has_uri_scheme(t) => return None,
            None => t,
        };
        let used = self.used.get();
        let (_, buf) = jail
            .read_file_capped(rel, self.cap.checked_sub(used)?, JailPolicy::SCHEMA_REF)
            .ok()?;
        self.used.set(used.saturating_add(buf.len() as u64));
        Some(Cow::Owned(buf))
    }
}

pub(crate) fn parse_schema_dialect_name(s: &str) -> Option<SchemaDialect> {
    SchemaDialect::from_name(s)
}

pub(crate) fn detect_schema_dialect(
    path: &str,
    bytes: &[u8],
    draft_hint: Option<SchemaDialect>,
    force_dtd: bool,
) -> SchemaDialect {
    if force_dtd {
        return SchemaDialect::XmlDtd;
    }
    let sniffed = sniff_schema_dialect(bytes, Some(path));
    if let Some(hint) = draft_hint
        && (sniffed.is_json()
            || (sniffed == SchemaDialect::Avro
                && !Path::new(path)
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("avsc"))))
    {
        hint
    } else {
        sniffed
    }
}

pub(crate) use stury::ops::schema::load_schema as load_schema_bytes;

fn classify_source_error(
    fmt: F,
    e: &SourceError,
    eff_max_nodes: Option<usize>,
) -> (&'static str, String, bool) {
    let is_depth = matches!(
        e.kind,
        SourceErrorKind::Corrupt | SourceErrorKind::OutOfMemory
    ) && (e.message.contains("depth exceeded")
        || e.message.contains("depth limit")
        || e.message.contains("nesting depth")
        || e.message.contains("exceeds max_depth")
        || e.message.contains("exceeds --max-depth"));
    let is_node_limit = e.message.contains("node count")
        || e.message.contains("node limit")
        || e.message.contains("node or scalar")
        || e.message.contains("exceeds max_nodes")
        || e.message.contains("exceeds --max-nodes")
        || (matches!(fmt, F::Cbor | F::MsgPack) && e.message.contains("limit exceeded"));
    if is_depth {
        ("max-depth", format!("{} {}", fmt.name(), e.message), true)
    } else if e.kind == SourceErrorKind::OutOfMemory && eff_max_nodes.is_some() && is_node_limit {
        ("max-nodes", format!("{} {}", fmt.name(), e.message), true)
    } else {
        (
            "syntax",
            format!("{} syntax error: {}", fmt.name(), e.message),
            false,
        )
    }
}

fn cancelled_validation_report() -> ValidationReport {
    ValidationReport {
        valid: false,
        result: SqCheckResult::default(),
        details: Vec::new(),
        max_tier_used: ExecTier::Tier2TapeVec,
        truncated: true,
        cancelled: true,
        stats: ValidationStats::default(),
    }
}

fn single_error_report(
    rule_id: &'static str,
    message: String,
    loc: Option<SqLoc>,
    tier: ExecTier,
    truncated: bool,
) -> ValidationReport {
    let mut result = SqCheckResult::default();
    result.push(SqFinding {
        severity: SqSeverity::Error,
        message,
        loc,
    });
    ValidationReport {
        valid: false,
        result,
        details: vec![ValidationDetail {
            rule_id,
            instance_path: String::new(),
            schema_path: String::from("#"),
        }],
        max_tier_used: tier,
        truncated,
        cancelled: false,
        stats: ValidationStats::default(),
    }
}

fn source_error_report(
    fmt: F,
    e: &SourceError,
    eff_max_nodes: Option<usize>,
    opts: &ValidateOptions,
    cancel: Option<&dyn stury::host::CancelToken>,
) -> ValidationReport {
    if cancel::is_source_cancelled(e) || cancel.is_some_and(stury::host::CancelToken::is_cancelled)
    {
        return cancelled_validation_report();
    }
    let (rule_id, message, limit_truncated) = classify_source_error(fmt, e, eff_max_nodes);
    let loc = e
        .offset
        .and_then(|o| usize::try_from(o).ok())
        .map(|offset| SqLoc {
            offset,
            length: 1,
            line: None,
            column: None,
            format: Some(fmt.name().to_owned()),
            file: None,
        });
    single_error_report(
        rule_id,
        message,
        loc,
        ExecTier::Tier2TapeVec,
        limit_truncated || opts.fail_fast,
    )
}

fn effective_limits(vo: &ValidateOptions, ro: &ReadOptions) -> (usize, Option<usize>) {
    let eff_max_depth = ro.max_depth.map_or(vo.max_depth, |r| vo.max_depth.min(r));
    let eff_max_nodes = match (vo.max_nodes, ro.max_nodes) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    };
    (eff_max_depth, eff_max_nodes)
}

pub(crate) fn validate_doc_bytes(
    schema: &SchemaDoc,
    fmt: F,
    bytes: &[u8],
    opts: &ValidateOptions,
    ro: &ReadOptions,
    scratch: &mut ValidateScratch,
    cancel: Option<&dyn stury::host::CancelToken>,
) -> ValidationReport {
    let (eff_max_depth, eff_max_nodes) = effective_limits(opts, ro);
    let mut vo_eff;
    let vo_use = if eff_max_nodes != opts.max_nodes || eff_max_depth != opts.max_depth {
        vo_eff = opts.clone();
        vo_eff.max_nodes = eff_max_nodes;
        vo_eff.max_depth = eff_max_depth;
        &vo_eff
    } else {
        opts
    };
    match fmt {
        F::Json => {
            if schema.dialect == SchemaDialect::SqlDdl && is_json_array_root(bytes) {
                validate_sql_json_array_rows(schema, bytes, vo_use, ro, scratch, cancel, None)
                    .unwrap_or_else(|msg| {
                        single_error_report("max-memory", msg, None, ExecTier::Tier1Stream, true)
                    })
            } else {
                validate_json_bytes_with_cancel(schema, bytes, vo_use, scratch, cancel)
            }
        }
        #[cfg(feature = "fmt-xml")]
        F::Xml => validate_xml_bytes_with_cancel(schema, bytes, vo_use, scratch, cancel),
        _ => {
            if cancel.is_some_and(stury::host::CancelToken::is_cancelled) {
                return cancelled_validation_report();
            }
            let mut ro_eff;
            let ro_use = if eff_max_nodes != ro.max_nodes
                || Some(eff_max_depth) != ro.max_depth
                || ro.preserve_facts
            {
                ro_eff = ro.clone();
                ro_eff.max_nodes = eff_max_nodes;
                ro_eff.max_depth = Some(eff_max_depth);
                ro_eff.preserve_facts = false;
                &ro_eff
            } else {
                ro
            };
            match with_doc_tape::<_, SourceError>(bytes, fmt, ro_use, |tape, _| {
                Ok(validate_tape_with_cancel(
                    schema, tape, vo_use, scratch, cancel,
                ))
            }) {
                Ok(rep) => rep,
                Err(e) => source_error_report(fmt, &e, eff_max_nodes, vo_use, cancel),
            }
        }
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
    #[allow(clippy::field_reassign_with_default)]
    let mut opts = {
        let mut opts = SchemaLoadOptions::default();
        opts.dialect = o.schema_draft;
        opts.base_uri = Some(String::from(FS_BASE_URI));
        opts.assert_format = o.schema_format_assert;
        opts.root_name = o.proto_message.clone();
        opts
    };
    if let Some(d) = o.max_depth {
        opts.max_depth = d;
    }
    if let Some(n) = o.max_nodes {
        opts.max_nodes = n;
    }
    let me = |e: SchemaError| E::usage(format!("stury: {path}: {e}"));
    let dialect = detect_schema_dialect(path, &raw, o.schema_draft, o.schema_dtd);
    let doc = load_schema(&raw, dialect, &opts, &resolver).map_err(me)?;
    Ok(LoadedRaw {
        doc,
        raw,
        base_dir: resolver.jail.map(|j| j.canon_root().to_path_buf()),
        opts,
    })
}

fn load_schema_doc(path: &str, o: &CliOptions) -> Result<SchemaDoc, E> {
    load_schema_raw(path, o).map(|r| r.doc)
}

fn ddl_tracker_for_cli(
    doc: &SchemaDoc,
    eff: &CliOptions,
    vo: &ValidateOptions,
    ro: &ReadOptions,
    quarantine: bool,
) -> Option<DdlKeyTracker> {
    if doc.dialect != SchemaDialect::SqlDdl {
        return None;
    }
    let max_errors = if quarantine {
        usize::MAX
    } else if vo.fail_fast {
        1
    } else {
        vo.max_errors.max(1)
    };
    DdlKeyTracker::new(
        doc.ddl_key_constraints(),
        eff.max_memory,
        max_errors,
        effective_limits(vo, ro).0,
        eff.dups == CliDupsPolicy::First,
    )
}

pub(crate) fn validate_schema_file(path: &str, o: &CliOptions) -> Result<(), E> {
    load_schema_doc(path, o).map(|_| ())
}

pub(crate) fn validate_opts(o: &CliOptions) -> ValidateOptions {
    let mut vo = ValidateOptions::default();
    vo.assert_format = o.schema_format_assert;
    if let Some(d) = o.max_depth {
        vo.max_depth = d;
    }
    if let Some(s) = o.max_steps {
        vo.max_steps = usize::try_from(s).unwrap_or(usize::MAX);
    }
    if let Some(m) = o.max_errors {
        vo.max_errors = m;
    }
    vo.max_nodes = o.max_nodes;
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
    cancel: &dyn stury::host::CancelToken,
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
    match tbl.scan(None, &[], pool.select(len), cancel) {
        Ok(_) if cancel.is_cancelled() => Err(cancel::cancelled_error()),
        Ok(bs) => Ok(ScanColOutcome::Rows(names, bs)),
        Err(e) if cancel::is_engine_cancelled(&e) || cancel.is_cancelled() => {
            Err(cancel::cancelled_error())
        }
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

fn report_issues(rep: &ValidationReport) -> Vec<(&'static str, &str, &str, String)> {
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

fn quarantine_report_with_extra(
    g: &mut QuarantineGuard,
    rec: u64,
    nm: &str,
    raw: &[u8],
    r: &ValidationReport,
    extra: &[DdlKeyViolation],
) -> Result<(), E> {
    if r.valid && extra.is_empty() {
        g.record_good();
        return Ok(());
    }
    let issues = report_issues(r);
    let mut probs: Vec<QuarantineProblem<'_>> = issues
        .iter()
        .map(|(code, ptr, _, msg)| QuarantineProblem {
            pointer: ptr,
            code,
            message: msg,
        })
        .collect();
    for (det, msg) in extra {
        probs.push(QuarantineProblem {
            pointer: &det.instance_path,
            code: det.rule_id,
            message: msg,
        });
    }
    g.record_bad(
        rec,
        &format!("{nm}:{rec}:1"),
        raw,
        "Invalid input",
        422,
        &probs,
    )
}

fn push_key_viols(file: &str, rec: Option<u64>, viols: &[DdlKeyViolation], out: &mut Vec<FailRow>) {
    for (det, msg) in viols {
        out.push(FailRow {
            file: file.into(),
            record: rec,
            rule: det.rule_id.into(),
            instance_path: det.instance_path.clone(),
            schema_path: det.schema_path.clone(),
            message: msg.clone(),
        });
    }
}

pub(crate) fn run_check_schema(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    run_check_schema_with_cancel(o, cfg, cancel::token())
}

fn run_check_schema_with_cancel(
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
    cancel: &dyn stury::host::CancelToken,
) -> Res {
    let check_cancel = || {
        if cancel.is_cancelled() {
            Err(cancel::cancelled_error())
        } else {
            Ok(())
        }
    };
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
        check_cancel()?;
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
                let mut load_opts = SchemaLoadOptions::default();
                if let Some(d) = eff.max_depth {
                    load_opts.max_depth = d;
                }
                if let Some(n) = eff.max_nodes {
                    load_opts.max_nodes = n;
                }
                let vo = validate_opts(&eff);
                match validate_xml_internal_dtd_with_options_and_cancel(
                    &raw,
                    &load_opts,
                    &vo,
                    Some(cancel),
                ) {
                    Ok(rep) => {
                        if rep.cancelled {
                            return Err(cancel::cancelled_error());
                        }
                        push_fails(&nm, None, &rep, &mut fails);
                    }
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
                } else if fmt == F::Json
                    && doc.dialect == SchemaDialect::SqlDdl
                    && is_json_array_root(&raw)
                {
                    let rep = validate_sql_json_array_rows(
                        doc,
                        &raw,
                        &vo,
                        &ro,
                        &mut sc,
                        Some(cancel),
                        eff.max_memory,
                    )
                    .map_err(|m| E::rt_at(&nm, m))?;
                    if rep.cancelled {
                        return Err(cancel::cancelled_error());
                    }
                    for (rule, ip, sp, message) in report_issues(&rep) {
                        fails.push(FailRow {
                            file: nm.clone(),
                            record: first_ptr_index(ip).map(|i| (i + 1) as u64),
                            rule: rule.into(),
                            instance_path: ip.into(),
                            schema_path: sp.into(),
                            message,
                        });
                    }
                } else {
                    let r = validate_doc_bytes(doc, fmt, &raw, &vo, &ro, &mut sc, Some(cancel));
                    if r.cancelled {
                        return Err(cancel::cancelled_error());
                    }
                    push_fails(&nm, None, &r, &mut fails);
                }
            }
            F::Ndjson => {
                let mut tracker = ddl_tracker_for_cli(doc, &eff, &vo, &ro, qg.is_some());
                let mut key_viols = Vec::new();
                for_each_line(&mut *into_br(src), &nm, true, eff.max_memory, |ln, line| {
                    check_cancel()?;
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
                    let r = validate_json_bytes_with_cancel(doc, line, &vo, &mut sc, Some(cancel));
                    if r.cancelled {
                        return Err(cancel::cancelled_error());
                    }
                    key_viols.clear();
                    if r.valid
                        && let Some(ref mut tr) = tracker
                    {
                        tr.check_json_row(ln as u64, None, line, &mut key_viols)
                            .map_err(|m| E::rt_at(&nm, m))?;
                    }
                    if let Some(ref mut g) = qg {
                        quarantine_report_with_extra(g, ln as u64, &nm, line, &r, &key_viols)?;
                    } else {
                        push_fails(&nm, Some(ln as u64), &r, &mut fails);
                        push_key_viols(&nm, Some(ln as u64), &key_viols, &mut fails);
                    }
                    Ok(None)
                })?;
            }
            f if is_col(f) => {
                let q_on = qg.is_some();
                match scan_col_checked(
                    src,
                    f,
                    &nm,
                    len,
                    &eff,
                    &pool,
                    true,
                    qg.as_mut(),
                    !q_on,
                    cancel,
                )? {
                    ScanColOutcome::Rows(names, bs) => {
                        let mut tracker = ddl_tracker_for_cli(doc, &eff, &vo, &ro, q_on);
                        let col_map = tracker
                            .as_ref()
                            .map(|tr| tr.col_map(&names))
                            .unwrap_or_default();
                        if let Some(ref mut g) = qg {
                            let mut rec_no = 0u64;
                            let mut key_viols = Vec::new();
                            for b in &bs {
                                for r in 0..b.len() {
                                    check_cancel()?;
                                    rec_no += 1;
                                    let json = compact_json_scalar(&batch_row_struct(b, r, &names));
                                    let rep = validate_json_bytes_with_cancel(
                                        doc,
                                        json.as_bytes(),
                                        &vo,
                                        &mut sc,
                                        Some(cancel),
                                    );
                                    if rep.cancelled {
                                        return Err(cancel::cancelled_error());
                                    }
                                    key_viols.clear();
                                    if rep.valid
                                        && let Some(ref mut tr) = tracker
                                    {
                                        tr.check_batch_row(
                                            b,
                                            batch_phys(b, r),
                                            &col_map,
                                            rec_no,
                                            &mut key_viols,
                                        )
                                        .map_err(|m| E::rt_at(&nm, m))?;
                                    }
                                    quarantine_report_with_extra(
                                        g,
                                        rec_no,
                                        &nm,
                                        json.as_bytes(),
                                        &rep,
                                        &key_viols,
                                    )?;
                                }
                            }
                        } else {
                            let refs: Vec<&str> = names.iter().map(String::as_str).collect();
                            let mut row_offset = 0u64;
                            let mut batch_key_viols = Vec::new();
                            for (bi, b) in bs.iter().enumerate() {
                                check_cancel()?;
                                let rep = validate_batch_named_with_cancel(
                                    doc,
                                    b,
                                    &refs,
                                    &vo,
                                    &mut sc,
                                    Some(cancel),
                                );
                                if rep.cancelled {
                                    return Err(cancel::cancelled_error());
                                }
                                push_fails(&nm, Some((bi + 1) as u64), &rep, &mut fails);
                                if let Some(ref mut tr) = tracker {
                                    let bad_phys: Option<HashSet<usize>> =
                                        (!rep.valid).then(|| {
                                            rep.details
                                                .iter()
                                                .filter_map(|d| first_ptr_index(&d.instance_path))
                                                .collect()
                                        });
                                    batch_key_viols.clear();
                                    let was_cancelled = tr
                                        .check_batch(
                                            b,
                                            &col_map,
                                            bad_phys.as_ref(),
                                            &mut row_offset,
                                            &mut batch_key_viols,
                                            Some(cancel),
                                        )
                                        .map_err(|m| E::rt_at(&nm, m))?;
                                    if was_cancelled {
                                        return Err(cancel::cancelled_error());
                                    }
                                    for (row_1based, (det, message)) in batch_key_viols.drain(..) {
                                        fails.push(FailRow {
                                            file: nm.clone(),
                                            record: Some(row_1based),
                                            rule: det.rule_id.into(),
                                            instance_path: det.instance_path,
                                            schema_path: det.schema_path,
                                            message,
                                        });
                                    }
                                }
                            }
                        }
                    }
                    ScanColOutcome::Syntax(msg) => push_syntax(&nm, msg, &mut fails),
                }
            }
            other => {
                let raw =
                    maybe_expand_xinclude(src.read_all_bounded(eff.max_memory)?, fp, other, &eff)?;
                let (eff_max_depth, eff_max_nodes) = effective_limits(&vo, &ro);
                let mut ro_eff = ro.clone();
                ro_eff.max_depth = Some(eff_max_depth);
                ro_eff.max_nodes = eff_max_nodes;
                ro_eff.preserve_facts = false;
                let mut idx = 0u64;
                if let Err(e) = for_each_doc_tape::<SourceError>(&raw, other, &ro_eff, |t, _| {
                    idx += 1;
                    let r = validate_tape_with_cancel(doc, t, &vo, &mut sc, Some(cancel));
                    if r.cancelled {
                        return Err(SourceError::new(
                            other.name(),
                            SourceErrorKind::Cancelled,
                            "validation cancelled",
                        ));
                    }
                    push_fails(&nm, (idx > 1).then_some(idx), &r, &mut fails);
                    Ok(())
                }) {
                    if cancel::is_source_cancelled(&e) || cancel.is_cancelled() {
                        return Err(cancel::cancelled_error());
                    }
                    let (rule_id, message, truncated) =
                        classify_source_error(other, &e, eff_max_nodes);
                    if truncated {
                        fails.push(FailRow {
                            file: nm,
                            record: (idx > 0).then_some(idx + 1),
                            rule: rule_id.into(),
                            instance_path: String::new(),
                            schema_path: "#".into(),
                            message,
                        });
                    } else if is_syntax_source_err(&e) {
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
        SchemaSubcmd::Convert => run_convert(o),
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
        Some("proto" | "protobuf") => CodegenTarget::Proto,
        Some("avro" | "avsc") => CodegenTarget::Avro,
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
                let ScanColOutcome::Rows(names, batches) = scan_col_checked(
                    src,
                    f,
                    &nm,
                    len,
                    o,
                    &pool,
                    false,
                    None,
                    true,
                    cancel::token(),
                )?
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
                    .s("classification", f.classification.as_str())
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
                .s("verdict", rep.verdict.as_str())
                .list("findings", fs)
                .b("requires_data_scan", rep.migration.requires_data_scan)
                .build(),
        )?
    } else {
        let mut buf = format!("mode: {ms}\nverdict: {}\n", rep.verdict.as_str());
        for f in &rep.findings {
            let p = if f.pointer.is_empty() {
                "<root>"
            } else {
                &f.pointer
            };
            let _ = writeln!(
                buf,
                "  [{}] {p} ({}): {}",
                f.classification.as_str(),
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
                .s("verdict", rep.verdict.as_str())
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
        "proto" | "protobuf" => CodegenTarget::Proto,
        "avro" | "avsc" => CodegenTarget::Avro,
        x => return Err(E::usage(format!("stury: --target: unknown '{x}'"))),
    };
    emit_cg(o, &load_schema_doc(schema_path, o)?, target)
}

fn run_convert(o: &CliOptions) -> Res {
    let [schema_path] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury schema convert <SCHEMA> --to <json-schema|sql-ddl|proto|avro>",
        ));
    };
    let target = if let Some(raw) = o.schema_convert_to.as_deref() {
        match SchemaDialect::from_name(raw) {
            Some(SchemaDialect::JsonDraft202012) => CodegenTarget::JsonSchema202012,
            Some(SchemaDialect::SqlDdl) => CodegenTarget::SqlDdl,
            Some(SchemaDialect::Proto) => CodegenTarget::Proto,
            Some(SchemaDialect::Avro) => CodegenTarget::Avro,
            _ => {
                return Err(E::usage(format!(
                    "stury: --to: unsupported schema convert target '{raw}' (expected: json-schema, sql-ddl, proto, avro)"
                )));
            }
        }
    } else if let Some(to_fmt) = o.to {
        match to_fmt {
            OutputFormat::Format(F::Json) => CodegenTarget::JsonSchema202012,
            OutputFormat::Format(F::Protobuf) => CodegenTarget::Proto,
            OutputFormat::Format(F::Avro) => CodegenTarget::Avro,
            other => {
                let name = match other {
                    OutputFormat::Format(f) => f.name(),
                    OutputFormat::Raw => "raw",
                    OutputFormat::Table => "table",
                    OutputFormat::Markdown => "markdown",
                };
                return Err(E::usage(format!(
                    "stury: --to: unsupported schema convert target '{name}' (expected: json-schema, sql-ddl, proto, avro)"
                )));
            }
        }
    } else {
        return Err(E::usage(
            "stury: schema convert requires --to <json-schema|sql-ddl|proto|avro>",
        ));
    };
    let mut doc = load_schema_doc(schema_path, o)?;
    if let Some(ref name) = o.schema_name {
        let sym = doc.symbols.intern(name);
        doc.meta.entry(doc.root).or_default().name_hint = Some(sym);
    }
    emit_cg(o, &doc, target)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::test_util::{TempDir, exit_code, parse_cli};

    fn load_inline(bytes: &[u8], dialect: SchemaDialect) -> SchemaDoc {
        load_schema_bytes(
            bytes,
            dialect,
            &SchemaLoadOptions::default(),
            &stury::ops::schema::EmptyResolver,
        )
        .unwrap()
    }

    struct CancelAfter(std::sync::atomic::AtomicUsize);
    impl CancelAfter {
        fn new(n: usize) -> Self {
            Self(std::sync::atomic::AtomicUsize::new(n))
        }
    }
    impl stury::host::CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            use std::sync::atomic::Ordering;
            #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
            self.0
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                .is_err()
        }
    }

    #[test]
    fn validate_doc_bytes_enforces_max_nodes_and_depth_on_xml_and_json() {
        let mut sc = ValidateScratch::new();
        let dtd = load_inline(
            br#"<!ELEMENT root (a,b)><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)>"#,
            SchemaDialect::XmlDtd,
        );
        let mut ro = ReadOptions::default();
        ro.max_nodes = Some(2);
        let rep = validate_doc_bytes(
            &dtd,
            F::Xml,
            br#"<root><a>1</a><b>2</b></root>"#,
            &ValidateOptions::default(),
            &ro,
            &mut sc,
            None,
        );
        assert!(!rep.valid && rep.truncated);
        assert_eq!(rep.details.first().map(|d| d.rule_id), Some("max-nodes"));

        ro.max_nodes = Some(100_000);
        let rep_dtd = validate_doc_bytes(
            &dtd,
            F::Xml,
            br#"<!DOCTYPE root [<!ELEMENT root (a,b)>]><root><a>1</a><b>2</b></root>"#,
            &ValidateOptions::default(),
            &ro,
            &mut sc,
            None,
        );
        assert!(rep_dtd.valid, "expected valid XML DTD doc: {rep_dtd:?}");

        let arr_doc = load_inline(br#"{"type":"array"}"#, SchemaDialect::JsonDraft202012);
        #[allow(clippy::type_complexity)]
        let cases: &[(&[u8], Option<usize>, Option<usize>, Option<usize>, &str)] = &[
            (br#"[1,2,3,4]"#, Some(3), None, None, "max-nodes"),
            (br#"[1,2,3]"#, Some(100), Some(2), None, "max-nodes"),
            (br#"[[[1]]]"#, Some(100), None, Some(2), "max-depth"),
        ];
        for &(bytes, vo_nodes, ro_nodes, ro_depth, want) in cases {
            let (mut vo, mut ro) = (ValidateOptions::default(), ReadOptions::default());
            vo.max_nodes = vo_nodes;
            ro.max_nodes = ro_nodes;
            ro.max_depth = ro_depth;
            let rep = validate_doc_bytes(&arr_doc, F::Json, bytes, &vo, &ro, &mut sc, None);
            assert!(
                !rep.valid && rep.details.first().map(|d| d.rule_id) == Some(want),
                "{rep:?}"
            );
            if want == "max-nodes" {
                assert!(rep.truncated, "{rep:?}");
            }
        }
        let mut vo = ValidateOptions::default();
        vo.max_nodes = Some(3);
        let rep_line = validate_json_bytes(&arr_doc, br#"[1,2,3,4]"#, &vo, &mut sc);
        assert!(
            !rep_line.valid && rep_line.details.first().map(|d| d.rule_id) == Some("max-nodes")
        );
    }

    #[test]
    fn classify_source_error_avoids_false_depth_and_node_matches() {
        #[allow(clippy::type_complexity)]
        let groups: &[(F, SourceErrorKind, Option<usize>, &str, bool, &[&str])] = &[
            (
                F::Protobuf,
                SourceErrorKind::Corrupt,
                Some(100),
                "syntax",
                false,
                &[
                    "unknown field 'depth'",
                    "unknown field 'max_depth'",
                    "message 'depth' not found",
                    "sheet 'depth' does not exist",
                    "sheet 'max_depth' does not exist",
                ],
            ),
            (
                F::Yaml,
                SourceErrorKind::OutOfMemory,
                Some(100),
                "syntax",
                false,
                &[
                    "source buffer exceeds 4 GiB CST limit",
                    "token span exceeds 2 GiB - 1 CST limit",
                    "synthetic arena exceeds 4 GiB CST limit",
                    "CST token count exceeds index limit",
                    "CST child slab exceeds index limit",
                    "CST trivia slab exceeds index limit",
                    "unbalanced CST builder node stack",
                    "formula exceeds max AST nodes",
                    "out of memory",
                ],
            ),
            (
                F::Cbor,
                SourceErrorKind::OutOfMemory,
                None,
                "max-depth",
                true,
                &[
                    "nesting depth limit exceeded",
                    "CBOR depth exceeded at 12",
                    "protobuf nesting depth exceeded at byte 5",
                    "MessagePack nesting depth exceeded at offset 9",
                    "HTML nesting depth limit exceeded",
                ],
            ),
            (
                F::Xml,
                SourceErrorKind::OutOfMemory,
                Some(100),
                "max-nodes",
                true,
                &[
                    "CST node count exceeds index limit",
                    "node count exceeds max_nodes",
                    "HTML node count limit exceeded",
                    "markdown node limit exceeded",
                    "node or scalar size limit exceeded",
                ],
            ),
        ];
        for &(fmt, kind, max_n, want_rule, want_trunc, msgs) in groups {
            for &msg in msgs {
                let e = SourceError::new(fmt.name(), kind, msg);
                let (rule, _, truncated) = classify_source_error(fmt, &e, max_n);
                assert_eq!((rule, truncated), (want_rule, want_trunc), "msg={msg}");
            }
        }
    }

    #[test]
    fn run_check_schema_classifies_limits_on_non_json_xml_formats() {
        let dir = TempDir::new("schema-limits");
        let schema_s = dir
            .write("schema.json", r#"{"type":"object"}"#)
            .to_string_lossy()
            .into_owned();
        let out_file = dir.join("report.json");
        let out_s = out_file.to_string_lossy().into_owned();
        let toml_s = dir
            .write("doc.toml", "a = 1\nb = 2\nc = 3\n")
            .to_string_lossy()
            .into_owned();
        let yaml_s = dir
            .write("doc.yaml", "a:\n  b:\n    c:\n      d: 1\n")
            .to_string_lossy()
            .into_owned();
        let yaml_multi_s = dir
            .write("multi.yaml", "---\na: 1\n---\na:\n  b:\n    c: 1\n")
            .to_string_lossy()
            .into_owned();
        let cbor_s = dir
            .write("doc.cbor", [0x81u8, 0x81, 0x81, 0x01])
            .to_string_lossy()
            .into_owned();
        let mp_s = dir
            .write("deep.msgpack", [0x91u8, 0x91, 0x91, 0x01])
            .to_string_lossy()
            .into_owned();
        let cbor_w_s = dir
            .write("wide.cbor", [0x84u8, 0x01, 0x02, 0x03, 0x04])
            .to_string_lossy()
            .into_owned();

        let cases: &[(&str, &[&str], &[&str])] = &[
            (&toml_s, &["--max-nodes", "2"], &[r#""rule":"max-nodes""#]),
            (&yaml_s, &["--max-nodes", "2"], &[r#""rule":"max-nodes""#]),
            (&yaml_s, &["--max-depth", "2"], &[r#""rule":"max-depth""#]),
            (
                &yaml_s,
                &["--max-depth", "2", "--max-nodes", "1000"],
                &[r#""rule":"max-depth""#],
            ),
            (
                &yaml_s,
                &["--facts-policy", "preserve", "--max-depth", "2"],
                &[r#""rule":"max-depth""#],
            ),
            (
                &yaml_multi_s,
                &["--max-depth", "2"],
                &[r#""rule":"max-depth""#, r#""record":2"#],
            ),
            (&cbor_s, &["--max-depth", "2"], &[r#""rule":"max-depth""#]),
            (&mp_s, &["--max-depth", "2"], &[r#""rule":"max-depth""#]),
            (&cbor_w_s, &["--max-nodes", "2"], &[r#""rule":"max-nodes""#]),
        ];
        for &(file, extra, needles) in cases {
            let mut argv = vec![
                "check", "--schema", &schema_s, "--format", "json", "-o", &out_s,
            ];
            argv.extend_from_slice(extra);
            argv.push(file);
            assert_eq!(
                exit_code(run_check_schema(&parse_cli(&argv), None).unwrap()),
                EXIT_FALSE_OR_DIRTY
            );
            let rep = std::fs::read_to_string(&out_file).unwrap();
            for n in needles {
                assert!(rep.contains(n), "missing {n} for {file} {extra:?}: {rep}");
            }
        }

        // Verify validate_doc_bytes directly with preserve_facts = true on YAML.
        let yaml_doc_schema = load_inline(br#"{"type":"object"}"#, SchemaDialect::JsonDraft202012);
        let (mut sc, mut vo, mut ro) = (
            ValidateScratch::new(),
            ValidateOptions::default(),
            ReadOptions::default(),
        );
        vo.max_depth = 2;
        ro.preserve_facts = true;
        let rep = validate_doc_bytes(
            &yaml_doc_schema,
            F::Yaml,
            b"a:\n  b:\n    c:\n      d: 1\n",
            &vo,
            &ro,
            &mut sc,
            None,
        );
        assert!(
            !rep.valid
                && rep.truncated
                && rep.details.first().map(|d| d.rule_id) == Some("max-depth"),
            "{rep:?}"
        );
    }

    #[test]
    fn validate_doc_bytes_and_run_check_schema_propagate_cancellation() {
        let doc = load_inline(
            br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
            SchemaDialect::JsonDraft202012,
        );
        let mut sc = ValidateScratch::new();

        let cancelled_src_err =
            SourceError::new("toml", SourceErrorKind::Cancelled, "parser cancelled");
        let rep_src = source_error_report(
            F::Toml,
            &cancelled_src_err,
            None,
            &ValidateOptions::default(),
            None,
        );
        assert!(
            !rep_src.valid && rep_src.truncated && rep_src.cancelled && rep_src.details.is_empty()
        );

        for (fmt, bytes) in [
            (F::Json, br#"{"a":"#.as_slice()),
            (F::Yaml, b"a: [1, 2\n".as_slice()),
        ] {
            for fail_fast in [false, true] {
                let mut vo = ValidateOptions::default();
                vo.max_errors = 0;
                vo.fail_fast = fail_fast;
                let rep = validate_doc_bytes(
                    &doc,
                    fmt,
                    bytes,
                    &vo,
                    &ReadOptions::default(),
                    &mut sc,
                    None,
                );
                assert!(
                    !rep.valid
                        && rep.truncated == fail_fast
                        && !rep.cancelled
                        && rep.details.len() == 1
                        && rep.result.findings.len() == 1
                        && rep.details[0].rule_id == "syntax",
                    "{fmt:?} fail_fast={fail_fast}: {rep:?}"
                );
            }
        }

        for (fmt, bytes) in [
            (F::Json, br#"{"a":1}"#.as_slice()),
            (F::Toml, b"a = 1\n".as_slice()),
            (F::Yaml, b"a: 1\n".as_slice()),
        ] {
            for n in [0, 1] {
                let tok = CancelAfter::new(n);
                let rep = validate_doc_bytes(
                    &doc,
                    fmt,
                    bytes,
                    &ValidateOptions::default(),
                    &ReadOptions::default(),
                    &mut sc,
                    Some(&tok),
                );
                assert!(
                    !rep.valid && rep.truncated && rep.cancelled,
                    "{fmt:?} n={n}: {rep:?}"
                );
            }
        }

        let dir = TempDir::new("schema-cancel");
        let schema_s = dir
            .write(
                "schema.json",
                r#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
            )
            .to_string_lossy()
            .into_owned();
        let pat_s = dir
            .write(
                "pat_schema.json",
                r#"{"type":"object","patternProperties":{"^a$":{"type":"integer"}}}"#,
            )
            .to_string_lossy()
            .into_owned();
        let dtd_s = dir.write("doc.xml", r#"<!DOCTYPE root [<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>]><root><item>x</item><item>y</item></root>"#).to_string_lossy().into_owned();
        let csv_s = dir
            .write("rows.csv", "a\n1\n2\n3\n")
            .to_string_lossy()
            .into_owned();
        let empty_csv_s = dir.write("empty.csv", "a\n").to_string_lossy().into_owned();
        let toml_s = dir
            .write("doc.toml", "a = 1\n")
            .to_string_lossy()
            .into_owned();
        let q_s = dir.path_str("bad.ndjson");

        let cancel_cases: &[(&[&str], usize)] = &[
            (&["check", "--dtd", &dtd_s], 1),
            (&["check", "--dtd", &dtd_s], 2),
            (
                &["check", "--schema", &schema_s, "--quarantine", &q_s, &csv_s],
                2,
            ),
            (&["check", "--schema", &schema_s, &csv_s], 1),
            (&["check", "--schema", &pat_s, &csv_s], 6),
            (&["check", "--schema", &schema_s, &empty_csv_s], 1),
            (&["check", "--schema", &schema_s, &toml_s], 1),
        ];
        for &(argv, after) in cancel_cases {
            let err =
                run_check_schema_with_cancel(&parse_cli(argv), None, &CancelAfter::new(after))
                    .expect_err("expected cancellation");
            assert_eq!(
                err.exit_code,
                super::super::diag::EXIT_SIGINT,
                "argv={argv:?} after={after}"
            );
        }
    }

    #[test]
    fn sql_ddl_check_json_array_ndjson_csv_pk_unique_and_null_semantics() {
        let dir = TempDir::new("sql-ddl-keys");
        let schema_s = dir.write(
            "items.sql",
            "CREATE TABLE items (id INTEGER PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0 AND qty <= 100), max_qty INTEGER DEFAULT 100 CHECK (max_qty >= 0), name TEXT NOT NULL UNIQUE, code TEXT UNIQUE) STRICT;\n",
        ).to_string_lossy().into_owned();
        let comp_s = dir.write(
            "composite.sql",
            "CREATE TABLE memberships (a INTEGER NOT NULL, b INTEGER NOT NULL, u1 INTEGER, u2 TEXT, PRIMARY KEY (a, b), UNIQUE (u1, u2)) STRICT;\n",
        ).to_string_lossy().into_owned();
        let real_s = dir
            .write(
                "real_pk.sql",
                "CREATE TABLE nums (id REAL PRIMARY KEY) STRICT;\n",
            )
            .to_string_lossy()
            .into_owned();
        let out_file = dir.join("report.json");
        let out_s = out_file.to_string_lossy().into_owned();

        #[allow(clippy::type_complexity)]
        let cases: &[(&str, &str, &[u8], u8, &[&str])] = &[
            (&schema_s, "single_ok.json", br#"{"id":1,"qty":5,"name":"a","code":null}"#, EXIT_OK, &[]),
            (&schema_s, "single_null_pk.json", br#"{"id":null,"qty":5,"name":"a","code":null}"#, EXIT_FALSE_OR_DIRTY, &[r#""instance_path":"/id""#]),
            (&schema_s, "empty.json", b"[]", EXIT_OK, &[]),
            (&schema_s, "arr_ok.json", br#"[{"id":1,"qty":5,"name":"a","code":null},{"id":2,"qty":10,"name":"b","code":null},{"id":3,"qty":0,"name":"c"}]"#, EXIT_OK, &[]),
            (&schema_s, "arr_pk_dup.json", br#"[{"id":1,"qty":5,"name":"a"},{"id":1,"qty":6,"name":"b"}]"#, EXIT_FALSE_OR_DIRTY, &[r#""rule":"primary-key""#, r#""instance_path":"/1/id""#, r#""record":2"#]),
            (&schema_s, "arr_uniq_dup.json", br#"[{"id":1,"qty":5,"name":"a","code":"x"},{"id":2,"qty":6,"name":"\u0061","code":"y"}]"#, EXIT_FALSE_OR_DIRTY, &[r#""rule":"unique""#, r#""instance_path":"/1/name""#, r#""record":2"#]),
            (&real_s, "real_dup.json", br#"[{"id":1},{"id":1.0}]"#, EXIT_FALSE_OR_DIRTY, &[r#""rule":"primary-key""#]),
            (&comp_s, "comp_ok.json", br#"[{"a":1,"b":1,"u1":1,"u2":null},{"a":1,"b":2,"u1":1,"u2":null},{"a":2,"b":1,"u1":null,"u2":"z"},{"a":2,"b":2,"u1":null,"u2":"z"}]"#, EXIT_OK, &[]),
            (&comp_s, "comp_pk_dup.json", br#"[{"a":1,"b":2,"u1":1,"u2":"x"},{"a":1,"b":2,"u1":2,"u2":"y"}]"#, EXIT_FALSE_OR_DIRTY, &[r#""rule":"primary-key""#, r#""instance_path":"/1""#, "columns (a, b)"]),
            (&comp_s, "comp_uniq_dup.json", br#"[{"a":1,"b":1,"u1":7,"u2":"k"},{"a":1,"b":2,"u1":7,"u2":"k"}]"#, EXIT_FALSE_OR_DIRTY, &[r#""rule":"unique""#, "columns (u1, u2)"]),
            (&schema_s, "ok.csv", b"id,qty,max_qty,name,code\n1,5,10,a,\n2,6,10,b,\n", EXIT_OK, &[]),
            (&schema_s, "pk_dup.csv", b"id,qty,max_qty,name,code\n1,5,10,a,c1\n1,6,10,b,c2\n", EXIT_FALSE_OR_DIRTY, &[r#""rule":"primary-key""#, r#""instance_path":"/id""#, r#""record":2"#]),
            (&schema_s, "uniq_dup.csv", b"id,qty,max_qty,name,code\n1,5,10,same,c1\n2,6,10,same,c2\n", EXIT_FALSE_OR_DIRTY, &[r#""rule":"unique""#, r#""instance_path":"/name""#, r#""record":2"#]),
            (&schema_s, "ok.ndjson", b"{\"id\":1,\"qty\":1,\"name\":\"a\",\"code\":null}\n{\"id\":2,\"qty\":2,\"name\":\"b\",\"code\":null}\n", EXIT_OK, &[]),
            (&schema_s, "dup.ndjson", b"{\"id\":1,\"qty\":1,\"name\":\"a\",\"code\":\"x\"}\n{\"id\":2,\"qty\":2,\"name\":\"b\",\"code\":\"x\"}\n", EXIT_FALSE_OR_DIRTY, &[r#""rule":"unique""#, r#""instance_path":"/code""#, r#""record":2"#]),
        ];
        for &(sp, name, bytes, want_code, needles) in cases {
            let f = dir.write(name, bytes).to_string_lossy().into_owned();
            let o = parse_cli(&[
                "check", "--schema", sp, "--format", "json", "-o", &out_s, &f,
            ]);
            assert_eq!(
                exit_code(run_check_schema(&o, None).unwrap()),
                want_code,
                "case={name}"
            );
            let rep = std::fs::read_to_string(&out_file).unwrap();
            for n in needles {
                assert!(rep.contains(n), "case={name} missing {n}: {rep}");
            }
        }

        // Bounded memory cap on key tracker returns a clean runtime error.
        let big_rows: String = (0..20)
            .map(|i| format!(r#"{{"id":{i},"qty":1,"name":"n{i}"}}"#))
            .collect::<Vec<_>>()
            .join("\n");
        let mem_f = dir
            .write("mem.ndjson", big_rows)
            .to_string_lossy()
            .into_owned();
        let mem_err = run_check_schema(
            &parse_cli(&[
                "check",
                "--schema",
                &schema_s,
                "--max-memory",
                "512",
                &mem_f,
            ]),
            None,
        )
        .unwrap_err();
        assert!(
            mem_err.message.contains("key tracker exceeds memory limit"),
            "{}",
            mem_err.message
        );

        // validate_doc_bytes directly handles JSON arrays + limits + composite UNIQUE.
        let doc = load_schema_doc(&schema_s, &parse_cli(&["check"])).unwrap();
        let comp_doc = load_schema_doc(&comp_s, &parse_cli(&["check"])).unwrap();
        let mut sc = ValidateScratch::new();
        let mut ro_lim = ReadOptions::default();
        ro_lim.max_nodes = Some(4);
        let rep_nodes = validate_doc_bytes(
            &doc,
            F::Json,
            br#"[{"id":1,"qty":1,"name":"a"}]"#,
            &ValidateOptions::default(),
            &ro_lim,
            &mut sc,
            None,
        );
        assert!(
            !rep_nodes.valid
                && rep_nodes.truncated
                && rep_nodes.details.first().map(|d| d.rule_id) == Some("max-nodes")
        );
        let rep_dup = validate_doc_bytes(
            &doc,
            F::Json,
            br#"[{"id":1,"qty":1,"name":"a"},{"id":1,"qty":2,"name":"b"}]"#,
            &ValidateOptions::default(),
            &ReadOptions::default(),
            &mut sc,
            None,
        );
        assert!(
            !rep_dup.valid
                && rep_dup
                    .details
                    .first()
                    .map(|d| (d.rule_id, d.instance_path.as_str()))
                    == Some(("primary-key", "/1/id"))
        );
        let rep_comp = validate_doc_bytes(
            &comp_doc,
            F::Json,
            br#"[{"a":1,"b":1,"u1":7,"u2":"k"},{"a":1,"b":2,"u1":7,"u2":"k"}]"#,
            &ValidateOptions::default(),
            &ReadOptions::default(),
            &mut sc,
            None,
        );
        assert!(
            !rep_comp.valid
                && rep_comp
                    .details
                    .first()
                    .map(|d| (d.rule_id, d.instance_path.as_str()))
                    == Some(("unique", "/1"))
        );
    }

    #[test]
    fn sql_ddl_quarantine_transactional_bignum_variant_and_dups_regressions() {
        let dir = TempDir::new("sql-ddl-regressions");
        let schema_s = dir.write(
            "users.sql",
            "CREATE TABLE users (id INTEGER PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0), email TEXT NOT NULL UNIQUE) STRICT;\n",
        ).to_string_lossy().into_owned();
        let nums_s = dir
            .write(
                "nums.sql",
                "CREATE TABLE nums (id REAL PRIMARY KEY) STRICT;\n",
            )
            .to_string_lossy()
            .into_owned();
        let out_file = dir.join("report.json");
        let out_s = out_file.to_string_lossy().into_owned();
        let run_q = |name: &str, bytes: &[u8]| -> usize {
            let f = dir.write(name, bytes).to_string_lossy().into_owned();
            let q = dir.join(format!("q_{name}.ndjson"));
            run_check_schema(
                &parse_cli(&[
                    "check",
                    "--schema",
                    &schema_s,
                    "--quarantine",
                    q.to_str().unwrap(),
                    &f,
                ]),
                None,
            )
            .unwrap();
            std::fs::read_to_string(&q)
                .unwrap()
                .lines()
                .filter(|l| !l.trim().is_empty())
                .count()
        };
        let run_rep = |name: &str, bytes: &[u8]| -> (u8, String) {
            let f = dir.write(name, bytes).to_string_lossy().into_owned();
            let c = exit_code(
                run_check_schema(
                    &parse_cli(&[
                        "check", "--schema", &schema_s, "--format", "json", "-o", &out_s, &f,
                    ]),
                    None,
                )
                .unwrap(),
            );
            (c, std::fs::read_to_string(&out_file).unwrap())
        };

        let nd_75 = (0..75)
            .map(|i| format!(r#"{{"id":1,"qty":1,"email":"u{i}@x"}}"#))
            .collect::<Vec<_>>()
            .join("\n")
            + "\n";
        assert_eq!(run_q("dup75.ndjson", nd_75.as_bytes()), 74);
        let csv_75 = format!(
            "id,qty,email\n{}\n",
            (0..75)
                .map(|i| format!("1,1,u{i}@x"))
                .collect::<Vec<_>>()
                .join("\n")
        );
        assert_eq!(run_q("dup75.csv", csv_75.as_bytes()), 74);

        let (c, rep_p) = run_rep(
            "poison_check.json",
            br#"[{"id":1,"qty":-5,"email":"a@x"},{"id":1,"qty":5,"email":"b@x"}]"#,
        );
        assert!(
            c == EXIT_FALSE_OR_DIRTY
                && !rep_p.contains("primary-key")
                && rep_p.contains(r#""error_count":1"#),
            "{rep_p}"
        );
        assert_eq!(run_q("poison_check.ndjson", b"{\"id\":1,\"qty\":-5,\"email\":\"a@x\"}\n{\"id\":1,\"qty\":5,\"email\":\"b@x\"}\n"), 1);
        assert!(
            !run_rep("poison_check.csv", b"id,qty,email\n1,-5,a@x\n1,5,b@x\n")
                .1
                .contains("primary-key")
        );

        let (_, rep_tx) = run_rep("tx.json", br#"[{"id":1,"qty":1,"email":"a@x"},{"id":2,"qty":1,"email":"a@x"},{"id":2,"qty":1,"email":"b@x"}]"#);
        assert!(
            rep_tx.contains(r#""rule":"unique""#)
                && !rep_tx.contains("primary-key")
                && rep_tx.contains(r#""error_count":1"#),
            "{rep_tx}"
        );

        let num_cases: &[(&str, &[&str], &[u8], u8)] = &[
            ("inf_dist.json", &[], br#"[{"id":1e309},{"id":2e309}]"#, EXIT_OK),
            ("inf_eq.json", &[], br#"[{"id":1e309},{"id":10e308}]"#, EXIT_FALSE_OR_DIRTY),
            ("pow39_dist.json", &[], br#"[{"id":1000000000000000000000000000000000000000},{"id":1000000000000000000000000000000000000001}]"#, EXIT_OK),
            ("tiny_zero.json", &[], br#"[{"id":1e-400},{"id":0}]"#, EXIT_OK),
            ("dups_first_ok.json", &["--dups", "first"], br#"[{"id":1,"id":2},{"id":2}]"#, EXIT_OK),
            ("dups_first_dup.json", &["--dups", "first"], br#"[{"id":1,"id":2},{"id":1}]"#, EXIT_FALSE_OR_DIRTY),
            ("dups_last_dup.json", &["--dups", "last"], br#"[{"id":1,"id":2},{"id":2}]"#, EXIT_FALSE_OR_DIRTY),
        ];
        for &(name, args, bytes, want) in num_cases {
            let f = dir.write(name, bytes).to_string_lossy().into_owned();
            let mut argv = vec!["check", "--schema", &nums_s];
            argv.extend_from_slice(args);
            argv.push(&f);
            assert_eq!(
                exit_code(run_check_schema(&parse_cli(&argv), None).unwrap()),
                want,
                "case={name}"
            );
        }

        use stury::model::columnar::{VARIANT_EMPTY_METADATA, variant_enc};
        let mk_var = |f: fn(&mut Vec<u8>)| {
            let mut v = Vec::new();
            f(&mut v);
            SV::variant(&VARIANT_EMPTY_METADATA, &v)
        };
        assert_eq!(KeyAtom::from_scalar(mk_var(variant_enc::encode_null)), None);
        assert_eq!(
            KeyAtom::from_scalar(mk_var(|b| variant_enc::encode_i64(b, 42))),
            KeyAtom::from_scalar(SV::Int64(42))
        );
        assert_eq!(
            KeyAtom::from_scalar(mk_var(|b| variant_enc::encode_decimal(b, 4200, 10, 2))),
            KeyAtom::from_scalar(SV::Int64(42))
        );
        let dec_ovf = KeyAtom::from_scalar(SV::Decimal128 {
            value: i128::MAX,
            precision: 38,
            scale: -5,
        });
        assert!(
            matches!(dec_ovf, Some(KeyAtom::BigNum(_))),
            "got {dec_ovf:?}"
        );
        assert_ne!(
            dec_ovf,
            KeyAtom::from_scalar(SV::Decimal128 {
                value: i128::MAX - 1,
                precision: 38,
                scale: -5
            })
        );
    }

    #[test]
    fn validate_opts_honors_max_errors() {
        let vo = validate_opts(&CliOptions {
            max_errors: Some(3),
            ..CliOptions::default()
        });
        assert_eq!(vo.max_errors, 3);
    }
}
