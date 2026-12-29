//! Shared scalar parsers, constraint checkers, captured value AST (`CapturedVal`), and unified
//! validation engine over sealed `ValInput<'py>` (`Bound<'py, PyAny>` and `CapturedVal`).

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use pyo3::prelude::*;
use pyo3::pyclass::{PyTraverseError, PyVisit};
use pyo3::sync::PyOnceLock;
use pyo3::types::{PyDict, PyFrozenSet, PyInt, PyList, PySet, PyString, PyTuple};
use stury::engine::auto::RegexScratch;
use stury::model::columnar::TimezoneTable;
use stury::model::format_validate::valid_format_name;

use super::errors::{ErrorCollector, LocSegment, py_preview, validation_error_cls};
use super::hooks::{_CompiledModel, _ModelBase};
use super::input::{AliasLookup, EitherStr, Exactness, InputKind, SeqTarget, ValInput};
use super::plan::{
    CompiledStrConstraints, FieldPlan, ModelPlan, PlanNode, PlanNodeId, StructPlan, StructPlanId,
};
use super::spec::{
    AliasStep, DefaultKind, DuplicateMode, ExtraMode, NumConstraints, PlanConfig, SeqConstraints,
    ValidatorHook, ValidatorKind,
};
use crate::convert::{
    DATETIME_MOD, DECIMAL_CLS, UUID_CLS, cached_import, date32_to_py, ts64_to_py,
};

/// Owned, format-agnostic captured value used by `DemandSink` `CaptureMode`, `TreeTape`,
/// `VectorBatch` complex columns, `AliasPath`, `SmartUnion`, and `DiscriminatedUnion`.
#[derive(Debug)]
pub enum CapturedVal {
    Null,
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(f64),
    /// Exact RFC 8259 decimal/integer text preserving arbitrary precision (e.g. `> 128`-bit int or `> 38`-digit Decimal).
    NumText(String),
    Str(String),
    Bytes(Vec<u8>),
    Date32(i32),
    Timestamp64 {
        ticks: i64,
        tz_id: u16,
        unit: u8,
    },
    Array(Vec<CapturedVal>),
    /// Preserves insertion order AND duplicate entries so `last`/`first`/`refuse` work identically.
    Object(Vec<(String, CapturedVal)>),
}

impl Clone for CapturedVal {
    fn clone(&self) -> Self {
        fn clone_leaf(v: &CapturedVal) -> Option<CapturedVal> {
            Some(match v {
                CapturedVal::Null => CapturedVal::Null,
                CapturedVal::Bool(b) => CapturedVal::Bool(*b),
                CapturedVal::Int(n) => CapturedVal::Int(*n),
                CapturedVal::Uint(n) => CapturedVal::Uint(*n),
                CapturedVal::Float(f) => CapturedVal::Float(*f),
                CapturedVal::NumText(s) => CapturedVal::NumText(s.clone()),
                CapturedVal::Str(s) => CapturedVal::Str(s.clone()),
                CapturedVal::Bytes(b) => CapturedVal::Bytes(b.clone()),
                CapturedVal::Date32(d) => CapturedVal::Date32(*d),
                CapturedVal::Timestamp64 { ticks, tz_id, unit } => CapturedVal::Timestamp64 {
                    ticks: *ticks,
                    tz_id: *tz_id,
                    unit: *unit,
                },
                CapturedVal::Array(items) if items.is_empty() => CapturedVal::Array(Vec::new()),
                CapturedVal::Object(entries) if entries.is_empty() => {
                    CapturedVal::Object(Vec::new())
                }
                CapturedVal::Array(_) | CapturedVal::Object(_) => return None,
            })
        }

        if let Some(leaf) = clone_leaf(self) {
            return leaf;
        }

        enum CloneFrame<'a> {
            Array {
                src: &'a [CapturedVal],
                idx: usize,
                out: Vec<CapturedVal>,
            },
            Object {
                src: &'a [(String, CapturedVal)],
                idx: usize,
                out: Vec<(String, CapturedVal)>,
            },
        }

        fn make_frame(v: &CapturedVal) -> CloneFrame<'_> {
            match v {
                CapturedVal::Array(items) => CloneFrame::Array {
                    src: items.as_slice(),
                    idx: 0,
                    out: Vec::with_capacity(items.len()),
                },
                CapturedVal::Object(entries) => CloneFrame::Object {
                    src: entries.as_slice(),
                    idx: 0,
                    out: Vec::with_capacity(entries.len()),
                },
                _ => unreachable!("make_frame only called for non-empty containers"),
            }
        }

        let mut stack = vec![make_frame(self)];
        loop {
            let next_child: Option<&CapturedVal> = match stack.last_mut().unwrap() {
                CloneFrame::Array { src, idx, out } => {
                    let mut child = None;
                    while *idx < src.len() {
                        let item = &src[*idx];
                        *idx += 1;
                        if let Some(leaf) = clone_leaf(item) {
                            out.push(leaf);
                        } else {
                            child = Some(item);
                            break;
                        }
                    }
                    child
                }
                CloneFrame::Object { src, idx, out } => {
                    let mut child = None;
                    while *idx < src.len() {
                        let (k, v) = &src[*idx];
                        *idx += 1;
                        if let Some(leaf) = clone_leaf(v) {
                            out.push((k.clone(), leaf));
                        } else {
                            child = Some(v);
                            break;
                        }
                    }
                    child
                }
            };

            if let Some(child) = next_child {
                stack.push(make_frame(child));
            } else {
                let finished = match stack.pop().unwrap() {
                    CloneFrame::Array { out, .. } => Self::Array(out),
                    CloneFrame::Object { out, .. } => Self::Object(out),
                };
                if let Some(parent) = stack.last_mut() {
                    match parent {
                        CloneFrame::Array { out, .. } => out.push(finished),
                        CloneFrame::Object { src, idx, out } => {
                            out.push((src[*idx - 1].0.clone(), finished));
                        }
                    }
                } else {
                    return finished;
                }
            }
        }
    }
}

impl Drop for CapturedVal {
    fn drop(&mut self) {
        let mut stack = match self {
            Self::Array(items) if !items.is_empty() => core::mem::take(items),
            Self::Object(entries) if !entries.is_empty() => core::mem::take(entries)
                .into_iter()
                .map(|(_, v)| v)
                .collect(),
            _ => return,
        };
        while let Some(mut val) = stack.pop() {
            match &mut val {
                Self::Array(items) if !items.is_empty() => {
                    stack.extend(core::mem::take(items));
                }
                Self::Object(entries) if !entries.is_empty() => {
                    for (_, v) in core::mem::take(entries) {
                        stack.push(v);
                    }
                }
                _ => {}
            }
        }
    }
}

impl CapturedVal {
    pub fn preview(&self) -> String {
        match self {
            Self::Null => String::from("None"),
            Self::Bool(b) => String::from(if *b { "true" } else { "false" }),
            Self::Int(n) => n.to_string(),
            Self::Uint(n) => n.to_string(),
            Self::Float(f) => f.to_string(),
            Self::NumText(s) => s.clone(),
            Self::Str(s) => format!("{s:?}"),
            Self::Bytes(b) => format!("b\"<{} bytes>\"", b.len()),
            Self::Date32(d) => format!("date32({d})"),
            Self::Timestamp64 { ticks, .. } => format!("ts({ticks})"),
            Self::Array(a) => format!("[<{} items>]", a.len()),
            Self::Object(o) => format!("{{<{} keys>}}", o.len()),
        }
    }

    /// Follows an `AliasPath` suffix (`rest`) inside this captured subtree.
    pub fn follow_alias_path(
        &self,
        rest: &[AliasStep],
        dup_mode: DuplicateMode,
    ) -> Result<Option<&CapturedVal>, String> {
        let mut cur = self;
        for step in rest {
            match (cur, step) {
                (Self::Object(entries), AliasStep::Key(k)) => {
                    let found = match dup_mode {
                        DuplicateMode::Last => {
                            entries.iter().rev().find(|(ek, _)| ek == k).map(|(_, v)| v)
                        }
                        DuplicateMode::First => {
                            entries.iter().find(|(ek, _)| ek == k).map(|(_, v)| v)
                        }
                        DuplicateMode::Refuse => {
                            let mut hit: Option<&CapturedVal> = None;
                            for (ek, ev) in entries.iter() {
                                if ek == k {
                                    if hit.is_some() {
                                        return Err(k.clone());
                                    }
                                    hit = Some(ev);
                                }
                            }
                            hit
                        }
                    };
                    let Some(next) = found else {
                        return Ok(None);
                    };
                    cur = next;
                }
                (Self::Array(items), AliasStep::Index(i)) => {
                    let Some(next) = items.get(*i) else {
                        return Ok(None);
                    };
                    cur = next;
                }
                _ => return Ok(None),
            }
        }
        Ok(Some(cur))
    }

    /// Enforces [`MAX_MODEL_DEPTH`] across this subtree without building Python objects.
    fn check_depth(&self, depth: usize) -> PyResult<()> {
        if depth > MAX_MODEL_DEPTH {
            return Err(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
        }
        match self {
            Self::Array(items) => {
                for it in items {
                    it.check_depth(depth + 1)?;
                }
            }
            Self::Object(entries) => {
                for (_, v) in entries {
                    v.check_depth(depth + 1)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Converts a [`CapturedVal`] into a native Python object starting at container nesting
    /// `depth`, enforcing [`MAX_MODEL_DEPTH`] and resolving named/offset timezones via `tz_table`.
    pub(super) fn to_py_depth<'py>(
        &self,
        py: Python<'py>,
        depth: usize,
        tz_table: Option<&TimezoneTable>,
    ) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth_inner(py, depth, tz_table, DuplicateMode::Last, None)
    }

    /// Converts a [`CapturedVal`] into a native Python object while honoring `dup_mode`
    /// (`Last`/`First`/`Refuse`) on nested objects and collecting `duplicate_key` errors in `ec`.
    pub(super) fn to_py_depth_with_dup<'py>(
        &self,
        py: Python<'py>,
        depth: usize,
        tz_table: Option<&TimezoneTable>,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>> {
        let err_col = (dup_mode == DuplicateMode::Refuse).then_some(ec);
        self.to_py_depth_inner(py, depth, tz_table, dup_mode, err_col)
    }

    fn to_py_depth_inner<'py>(
        &self,
        py: Python<'py>,
        depth: usize,
        tz_table: Option<&TimezoneTable>,
        dup_mode: DuplicateMode,
        mut ec: Option<&mut ErrorCollector>,
    ) -> PyResult<Bound<'py, PyAny>> {
        if depth > MAX_MODEL_DEPTH {
            return Err(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
        }
        match self {
            Self::Null => Ok(py.None().into_bound(py)),
            Self::Bool(b) => Ok(pyo3::types::PyBool::new(py, *b).to_owned().into_any()),
            Self::Int(n) => Ok(n.into_pyobject(py)?.into_any()),
            Self::Uint(n) => Ok(n.into_pyobject(py)?.into_any()),
            Self::Float(f) => Ok(f.into_pyobject(py)?.into_any()),
            Self::NumText(s) => {
                if !s.contains(['.', 'e', 'E']) {
                    py.get_type::<PyInt>().call1((s.as_str(),))
                } else {
                    let f: f64 = s.parse().unwrap_or(f64::NAN);
                    Ok(f.into_pyobject(py)?.into_any())
                }
            }
            Self::Str(s) => Ok(PyString::new(py, s).into_any()),
            Self::Bytes(b) => Ok(pyo3::types::PyBytes::new(py, b).into_any()),
            Self::Date32(days) => date32_to_py(py, *days),
            Self::Timestamp64 { ticks, tz_id, unit } => {
                let tz_name = tz_table.and_then(|t| t.resolve(*tz_id));
                ts64_to_py(py, *ticks, *tz_id, *unit, tz_name)
            }
            Self::Array(items) => {
                let list = PyList::empty(py);
                for (idx, it) in items.iter().enumerate() {
                    let py_it = if let Some(ec) = ec.as_deref_mut() {
                        ec.push_index(idx);
                        let res = it.to_py_depth_inner(py, depth + 1, tz_table, dup_mode, Some(ec));
                        ec.pop();
                        res?
                    } else {
                        it.to_py_depth_inner(py, depth + 1, tz_table, dup_mode, None)?
                    };
                    list.append(py_it)?;
                }
                Ok(list.into_any())
            }
            Self::Object(entries) => {
                let dict = PyDict::new(py);
                for (k, v) in entries {
                    let ks = k.as_str();
                    match dup_mode {
                        DuplicateMode::Last => {
                            let py_v = v.to_py_depth_inner(
                                py,
                                depth + 1,
                                tz_table,
                                dup_mode,
                                ec.as_deref_mut(),
                            )?;
                            dict.set_item(ks, py_v)?;
                        }
                        DuplicateMode::First => {
                            if dict.contains(ks)? {
                                v.check_depth(depth + 1)?;
                                continue;
                            }
                            let py_v = v.to_py_depth_inner(
                                py,
                                depth + 1,
                                tz_table,
                                dup_mode,
                                ec.as_deref_mut(),
                            )?;
                            dict.set_item(ks, py_v)?;
                        }
                        DuplicateMode::Refuse => {
                            if dict.contains(ks)? {
                                if let Some(ec) = ec.as_deref_mut() {
                                    ec.push_field(ks);
                                    ec.push("duplicate_key", format!("Duplicate key '{ks}'"), ks);
                                    ec.pop();
                                }
                                v.check_depth(depth + 1)?;
                                continue;
                            }
                            let py_v = if let Some(ec) = ec.as_deref_mut() {
                                ec.push_field(ks);
                                let res = v.to_py_depth_inner(
                                    py,
                                    depth + 1,
                                    tz_table,
                                    dup_mode,
                                    Some(ec),
                                );
                                ec.pop();
                                res?
                            } else {
                                v.to_py_depth_inner(py, depth + 1, tz_table, dup_mode, None)?
                            };
                            dict.set_item(ks, py_v)?;
                        }
                    }
                }
                Ok(dict.into_any())
            }
        }
    }
}

/// Shared priority comparison for `DuplicateMode` (`Last` / `First` / `Refuse`).
/// Returns `(accept, is_refuse_dup)`.
#[inline(always)]
pub(super) fn accept_priority(eff_dup: DuplicateMode, prio: u8, best: u8) -> (bool, bool) {
    match eff_dup {
        DuplicateMode::Last => (best == u8::MAX || prio <= best, false),
        DuplicateMode::First => (best == u8::MAX || prio < best, false),
        DuplicateMode::Refuse => {
            if best != u8::MAX && prio == best {
                (false, true)
            } else {
                (best == u8::MAX || prio <= best, false)
            }
        }
    }
}

/// Handles a Python error raised by a validator hook: propagates fatal errors (`KeyboardInterrupt`,
/// `SystemExit`), absorbs `SturyValidationError` preserving structured locations, or pushes a
/// `value_error` into `ec`.
fn handle_hook_err(
    py: Python<'_>,
    err: PyErr,
    preview: &str,
    ec: &mut ErrorCollector,
) -> PyResult<()> {
    if is_fatal_py_err(py, &err) {
        return Err(err);
    }
    if !absorb_validation_err(py, &err, ec) {
        let msg = err
            .value(py)
            .str()
            .map(|s| s.to_string())
            .unwrap_or_default();
        ec.push("value_error", msg, preview);
    }
    Ok(())
}

/// Constructs `decimal.Decimal(text)` strictly from decimal text (never via `f64`).
pub fn decimal_from_text<'py>(py: Python<'py>, text: &str) -> PyResult<Bound<'py, PyAny>> {
    let cls = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))?;
    cls.call1((text,))
}

/// Constructs `datetime.date` from ISO-8601 `YYYY-MM-DD`.
pub fn parse_date_py<'py>(py: Python<'py>, s: &str) -> Result<Bound<'py, PyAny>, &'static str> {
    let dt =
        cached_import(py, &DATETIME_MOD, "datetime", None).map_err(|_| "datetime import failed")?;
    dt.getattr("date")
        .and_then(|cls| cls.call_method1("fromisoformat", (s,)))
        .map_err(|_| "Input should be a valid date in the format YYYY-MM-DD")
}

/// Constructs `datetime.datetime` from ISO-8601 (normalizing trailing `Z` for Python 3.9/3.10 `abi3-py39`).
pub fn parse_datetime_py<'py>(py: Python<'py>, s: &str) -> Result<Bound<'py, PyAny>, &'static str> {
    let dt =
        cached_import(py, &DATETIME_MOD, "datetime", None).map_err(|_| "datetime import failed")?;
    let normalized = if let Some(prefix) = s.strip_suffix(['Z', 'z']) {
        format!("{prefix}+00:00")
    } else {
        s.to_owned()
    };
    dt.getattr("datetime")
        .and_then(|cls| cls.call_method1("fromisoformat", (normalized.as_str(),)))
        .map_err(|_| "Input should be a valid datetime")
}

/// Constructs `datetime.time` from ISO-8601 (normalizing trailing `Z` for Python 3.9/3.10 `abi3-py39`).
pub fn parse_time_py<'py>(py: Python<'py>, s: &str) -> Result<Bound<'py, PyAny>, &'static str> {
    let dt =
        cached_import(py, &DATETIME_MOD, "datetime", None).map_err(|_| "datetime import failed")?;
    let normalized = if let Some(prefix) = s.strip_suffix(['Z', 'z']) {
        format!("{prefix}+00:00")
    } else {
        s.to_owned()
    };
    dt.getattr("time")
        .and_then(|cls| cls.call_method1("fromisoformat", (normalized.as_str(),)))
        .map_err(|_| "Input should be a valid time")
}

/// Parses an ISO-8601 duration (`P[nD]T[nH][nM][nS]`) or numeric seconds into `datetime.timedelta`.
pub fn parse_timedelta_str<'py>(
    py: Python<'py>,
    s: &str,
) -> Result<Bound<'py, PyAny>, &'static str> {
    let dt =
        cached_import(py, &DATETIME_MOD, "datetime", None).map_err(|_| "datetime import failed")?;
    let td_cls = dt
        .getattr("timedelta")
        .map_err(|_| "timedelta unavailable")?;
    if let Ok(secs) = s.parse::<f64>() {
        return td_cls
            .call1((0, secs))
            .map_err(|_| "Input should be a valid duration");
    }
    let (neg, rest) = match s.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, s.strip_prefix('+').unwrap_or(s)),
    };
    let rest = rest
        .strip_prefix('P')
        .ok_or("Input should be a valid ISO 8601 duration")?;
    let (date_part, time_part) = match rest.split_once('T') {
        Some((d, t)) => {
            if t.is_empty() {
                return Err("Input should be a valid duration");
            }
            (d, t)
        }
        None => (rest, ""),
    };
    let mut days = 0f64;
    let mut secs = 0f64;
    let mut saw_component = false;
    let mut num = String::new();
    for ch in date_part.chars() {
        if ch.is_ascii_digit() || ch == '.' {
            num.push(ch);
        } else {
            let v: f64 = num
                .parse()
                .map_err(|_| "Input should be a valid duration")?;
            num.clear();
            match ch {
                'Y' => days += v * 365.0,
                'W' => days += v * 7.0,
                'D' => days += v,
                _ => return Err("Input should be a valid duration"),
            }
            saw_component = true;
        }
    }
    if !num.is_empty() {
        return Err("Input should be a valid duration");
    }
    for ch in time_part.chars() {
        if ch.is_ascii_digit() || ch == '.' {
            num.push(ch);
        } else {
            let v: f64 = num
                .parse()
                .map_err(|_| "Input should be a valid duration")?;
            num.clear();
            match ch {
                'H' => secs += v * 3600.0,
                'M' => secs += v * 60.0,
                'S' => secs += v,
                _ => return Err("Input should be a valid duration"),
            }
            saw_component = true;
        }
    }
    if !num.is_empty() || !saw_component {
        return Err("Input should be a valid duration");
    }
    let sign = if neg { -1.0 } else { 1.0 };
    td_cls
        .call1((sign * days, sign * secs))
        .map_err(|_| "Input should be a valid duration")
}

/// Constructs `uuid.UUID(s)`.
pub fn parse_uuid_py<'py>(py: Python<'py>, s: &str) -> Result<Bound<'py, PyAny>, &'static str> {
    let cls =
        cached_import(py, &UUID_CLS, "uuid", Some("UUID")).map_err(|_| "uuid import failed")?;
    cls.call1((s,)).map_err(|_| "Input should be a valid UUID")
}

/// Constructs `pathlib.Path(s)`.
pub fn parse_path_py<'py>(py: Python<'py>, s: &str) -> Result<Bound<'py, PyAny>, &'static str> {
    let cls = cached_import(py, &PATH_CLS, "pathlib", Some("Path"))
        .map_err(|_| "pathlib import failed")?;
    cls.call1((s,)).map_err(|_| "Input should be a valid path")
}

static PATH_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();

/// Validates string constraints (`strip_whitespace`, `min_len`, `max_len`, `pattern`, `format`).
pub fn check_str_constraints<'a>(
    plan: &ModelPlan,
    c: &CompiledStrConstraints,
    raw: &'a str,
    default_strip: bool,
    scratch: &mut RegexScratch,
    ec: &mut ErrorCollector,
) -> &'a str {
    let do_strip = c.strip_whitespace.unwrap_or(default_strip);
    let s = if do_strip { raw.trim() } else { raw };
    let char_len = if c.min_len.is_some() || c.max_len.is_some() {
        s.chars().count()
    } else {
        0
    };
    if let Some(min) = c.min_len
        && char_len < min
    {
        ec.push(
            "string_too_short",
            format!("String should have at least {min} characters"),
            s,
        );
    }
    if let Some(max) = c.max_len
        && char_len > max
    {
        ec.push(
            "string_too_long",
            format!("String should have at most {max} characters"),
            s,
        );
    }
    if let Some(rid) = c.pattern_id
        && !plan.regex(rid).is_match(s.as_bytes(), scratch)
    {
        let pat = c.pattern_src.as_deref().unwrap_or("");
        ec.push(
            "string_pattern_mismatch",
            format!("String should match pattern '{pat}'"),
            s,
        );
    }
    if let Some(ref fmt_name) = c.format
        && !valid_format_name(s, fmt_name)
    {
        ec.push(
            "string_format",
            format!("String should match format '{fmt_name}'"),
            s,
        );
    }
    s
}

/// Validates numeric constraints (`gt`, `ge`, `lt`, `le`, `multiple_of`) against an `f64` value.
pub fn check_num_constraints(c: &NumConstraints, val: f64, preview: &str, ec: &mut ErrorCollector) {
    if let Some(gt) = c.gt
        && !matches!(val.partial_cmp(&gt), Some(std::cmp::Ordering::Greater))
    {
        ec.push(
            "greater_than",
            format!("Input should be greater than {gt}"),
            preview,
        );
    }
    if let Some(ge) = c.ge
        && !matches!(
            val.partial_cmp(&ge),
            Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
        )
    {
        ec.push(
            "greater_than_equal",
            format!("Input should be greater than or equal to {ge}"),
            preview,
        );
    }
    if let Some(lt) = c.lt
        && !matches!(val.partial_cmp(&lt), Some(std::cmp::Ordering::Less))
    {
        ec.push(
            "less_than",
            format!("Input should be less than {lt}"),
            preview,
        );
    }
    if let Some(le) = c.le
        && !matches!(
            val.partial_cmp(&le),
            Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
        )
    {
        ec.push(
            "less_than_equal",
            format!("Input should be less than or equal to {le}"),
            preview,
        );
    }
    if let Some(m) = c.multiple_of
        && m != 0.0
    {
        let rem = (val / m).round() * m - val;
        if !rem.is_finite() || rem.abs() > 1e-9 * m.abs().max(1.0) {
            ec.push(
                "multiple_of",
                format!("Input should be a multiple of {m}"),
                preview,
            );
        }
    }
}

/// Validates collection length constraints.
pub fn check_seq_constraints(
    c: &SeqConstraints,
    len: usize,
    preview: &str,
    ec: &mut ErrorCollector,
) {
    if let Some(min) = c.min_len
        && len < min
    {
        ec.push(
            "too_short",
            format!("Length should be at least {min}, got {len}"),
            preview,
        );
    }
    if let Some(max) = c.max_len
        && len > max
    {
        ec.push(
            "too_long",
            format!("Length should be at most {max}, got {len}"),
            preview,
        );
    }
}

/// Canonicalized non-negative decimal `digits * 10^exp` with no leading or trailing `'0'`s.
struct NormDecimal<'a> {
    int: &'a [u8],
    frac: &'a [u8],
    exp: i128,
}

impl<'a> NormDecimal<'a> {
    fn parse(raw: &'a str) -> Option<Self> {
        let rest = raw.strip_prefix(['-', '+']).unwrap_or(raw);
        let (mant, mut exp) = match rest.find(['e', 'E']) {
            Some(i) => (&rest[..i], rest[i + 1..].parse::<i128>().ok()?),
            None => (rest, 0i128),
        };
        let (mut int, mut frac) = match mant.split_once('.') {
            Some((ip, fp)) => (ip.as_bytes(), fp.as_bytes()),
            None => (mant.as_bytes(), &[][..]),
        };
        if (int.is_empty() && frac.is_empty())
            || !int.iter().all(u8::is_ascii_digit)
            || !frac.iter().all(u8::is_ascii_digit)
        {
            return None;
        }
        exp = exp.checked_sub(i128::try_from(frac.len()).ok()?)?;
        while let Some((&b'0', tail)) = int.split_first() {
            int = tail;
        }
        if int.is_empty() {
            while let Some((&b'0', tail)) = frac.split_first() {
                frac = tail;
            }
        }
        if int.is_empty() && frac.is_empty() {
            return Some(Self {
                int: &[],
                frac: &[],
                exp: 0,
            });
        }
        while let Some((&b'0', head)) = frac.split_last() {
            frac = head;
            exp = exp.checked_add(1)?;
        }
        if frac.is_empty() {
            while let Some((&b'0', head)) = int.split_last() {
                int = head;
                exp = exp.checked_add(1)?;
            }
        }
        Some(Self { int, frac, exp })
    }

    fn is_zero(&self) -> bool {
        self.int.is_empty() && self.frac.is_empty()
    }
}

#[inline]
fn mul_mod_u128(x: u128, y: u128, m: u128) -> u128 {
    if let Some(p) = x.checked_mul(y) {
        p % m
    } else {
        let mut a = x % m;
        let mut b = y % m;
        let mut acc = 0u128;
        while b > 0 {
            if b & 1 == 1 {
                let rem = m - acc;
                acc = if a >= rem { a - rem } else { acc + a };
            }
            b >>= 1;
            if b > 0 {
                let rem = m - a;
                a = if a >= rem { a - rem } else { a + a };
            }
        }
        acc
    }
}

fn pow10_mod_u128(mut exp: u128, m: u128) -> u128 {
    let mut base = 10u128 % m;
    let mut acc = 1u128;
    while exp > 0 {
        if exp & 1 == 1 {
            acc = mul_mod_u128(acc, base, m);
            if acc == 0 {
                return 0;
            }
        }
        exp >>= 1;
        if exp > 0 {
            base = mul_mod_u128(base, base, m);
        }
    }
    acc
}

/// Checks whether finite decimal string `val_str` is an exact integer multiple of `m_str`
/// without depending on Python's ambient `decimal` context precision.
fn decimal_str_is_multiple_of(val_str: &str, m_str: &str) -> bool {
    let (Some(a), Some(b)) = (NormDecimal::parse(val_str), NormDecimal::parse(m_str)) else {
        return false;
    };
    if b.is_zero() {
        return false;
    }
    if a.is_zero() {
        return true;
    }
    let Some(shift) = a.exp.checked_sub(b.exp) else {
        return false;
    };
    if shift < 0 {
        return false;
    }
    let mut m: u128 = 0;
    for &ch in b.int.iter().chain(b.frac.iter()) {
        let Some(next) = m
            .checked_mul(10)
            .and_then(|v| v.checked_add(u128::from(ch - b'0')))
        else {
            return false;
        };
        m = next;
    }
    if m == 1 {
        return true;
    }
    let mut a_mod: u128 = 0;
    for &ch in a.int.iter().chain(a.frac.iter()) {
        let d = u128::from(ch - b'0') % m;
        let scaled = mul_mod_u128(a_mod, 10, m);
        let rem = m - scaled;
        a_mod = if d >= rem { d - rem } else { scaled + d };
    }
    if a_mod == 0 {
        return true;
    }
    let Ok(shift_u) = u128::try_from(shift) else {
        return false;
    };
    let p10 = pow10_mod_u128(shift_u, m);
    mul_mod_u128(a_mod, p10, m) == 0
}

/// Checks `Decimal` `max_digits` / `decimal_places` constraints using bounded `str(obj)`.
pub fn check_decimal_constraints<'py>(
    obj: &Bound<'py, PyAny>,
    c: &NumConstraints,
    max_digits: Option<u32>,
    decimal_places: Option<u32>,
    allow_inf_nan: bool,
    ec: &mut ErrorCollector,
) {
    let preview = py_preview(obj);
    let is_finite = obj
        .call_method0("is_finite")
        .and_then(|v| v.extract::<bool>())
        .unwrap_or(false);
    if !is_finite && !allow_inf_nan {
        ec.push(
            "finite_number",
            "Input should be a finite decimal",
            &preview,
        );
        return;
    }
    if is_finite
        && (max_digits.is_some() || decimal_places.is_some())
        && let Ok(s) = obj.str().and_then(|st| Ok(st.to_cow()?.into_owned()))
    {
        let rest = s.strip_prefix(['-', '+']).unwrap_or(&s);
        let (mant, exp_res) = match rest.find(['e', 'E']) {
            Some(i) => {
                let exp_s = &rest[i + 1..];
                (
                    &rest[..i],
                    exp_s.parse::<i64>().map_err(|_| exp_s.starts_with('-')),
                )
            }
            None => (rest, Ok(0i64)),
        };
        let (ip, fp) = mant.split_once('.').unwrap_or((mant, ""));
        let (frac_len, total) = match exp_res {
            Ok(exp) => {
                let raw_scale = (fp.len() as i128) - i128::from(exp);
                let frac_len = u32::try_from(raw_scale.max(0)).unwrap_or(u32::MAX);
                let int_zeros = u32::try_from((-raw_scale).max(0)).unwrap_or(u32::MAX);
                let ip_nz = ip.trim_start_matches('0');
                let is_zero = ip_nz.is_empty() && fp.bytes().all(|b| b == b'0');
                let sig_u32 = if is_zero {
                    0
                } else if ip_nz.is_empty() {
                    u32::try_from(fp.trim_start_matches('0').len()).unwrap_or(u32::MAX)
                } else {
                    u32::try_from(ip_nz.len() + fp.len()).unwrap_or(u32::MAX)
                };
                let total = sig_u32.saturating_add(int_zeros).max(frac_len).max(1);
                (frac_len, total)
            }
            Err(is_neg) => {
                if is_neg {
                    (u32::MAX, u32::MAX)
                } else {
                    (0, u32::MAX)
                }
            }
        };
        if let Some(md) = max_digits
            && total > md
        {
            ec.push(
                "decimal_max_digits",
                format!("Decimal input should have no more than {md} digits in total"),
                &preview,
            );
        }
        if let Some(dp) = decimal_places
            && frac_len > dp
        {
            ec.push(
                "decimal_max_places",
                format!("Decimal input should have no more than {dp} decimal places"),
                &preview,
            );
        }
    }
    if c.gt.is_some()
        || c.ge.is_some()
        || c.lt.is_some()
        || c.le.is_some()
        || c.multiple_of.is_some()
    {
        let py = obj.py();
        macro_rules! check_dec_cmp {
            ($bound:expr, $method:ident, $code:literal, $label:literal) => {
                if let Some(b) = $bound {
                    let ok = decimal_from_text(py, &b.to_string())
                        .and_then(|bound| obj.$method(bound))
                        .unwrap_or(false);
                    if !ok {
                        ec.push($code, format!("Input should be {} {b}", $label), &preview);
                    }
                }
            };
        }
        check_dec_cmp!(c.gt, gt, "greater_than", "greater than");
        check_dec_cmp!(c.ge, ge, "greater_than_equal", "greater than or equal to");
        check_dec_cmp!(c.lt, lt, "less_than", "less than");
        check_dec_cmp!(c.le, le, "less_than_equal", "less than or equal to");
        if let Some(m) = c.multiple_of
            && m != 0.0
        {
            let is_mult = is_finite
                && m.is_finite()
                && obj
                    .str()
                    .and_then(|st| Ok(decimal_str_is_multiple_of(&st.to_cow()?, &m.to_string())))
                    .unwrap_or(false);
            if !is_mult {
                ec.push(
                    "multiple_of",
                    format!("Input should be a multiple of {m}"),
                    &preview,
                );
            }
        }
    }
}

#[inline(always)]
fn exactness_to_u8(ex: Exactness) -> u8 {
    match ex {
        Exactness::Lax => 0,
        Exactness::Strict => 1,
        Exactness::Exact => 2,
    }
}

#[inline(always)]
fn u8_to_exactness(v: u8) -> Exactness {
    match v {
        0 => Exactness::Lax,
        1 => Exactness::Strict,
        _ => Exactness::Exact,
    }
}

struct WrapScore {
    fields_set_count: AtomicUsize,
    exactness: AtomicU8,
}

impl WrapScore {
    fn new() -> Self {
        Self {
            fields_set_count: AtomicUsize::new(0),
            exactness: AtomicU8::new(exactness_to_u8(Exactness::Exact)),
        }
    }
}

enum WrapTarget {
    Struct(StructPlanId),
    Node(PlanNodeId),
}

enum WrapStep {
    Base {
        compiled: Py<_CompiledModel>,
        target: WrapTarget,
        cfg_strict: bool,
        strict_override: Option<bool>,
        ro_dup_override: Option<DuplicateMode>,
        active_struct: Option<StructPlanId>,
        tz_table: Option<TimezoneTable>,
        depth: usize,
        active_py_ids: HashSet<usize>,
        model_name: String,
        score_out: Arc<WrapScore>,
    },
    Hook {
        compiled: Py<_CompiledModel>,
        hook_id: u32,
        takes_cls: bool,
        model_cls: Option<Py<PyAny>>,
        next: Py<_NodeValidatorHandler>,
    },
}

/// Real inner validation callable passed to `@field_validator(mode="wrap")` and
/// `@model_validator(mode="wrap")` wrap validators.
#[pyclass(frozen, module = "stury")]
struct _NodeValidatorHandler {
    step: Mutex<Option<Arc<WrapStep>>>,
}

#[pymethods]
impl _NodeValidatorHandler {
    fn __call__(&self, py: Python<'_>, value: &Bound<'_, PyAny>) -> PyResult<Py<PyAny>> {
        let step = self
            .step
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .ok_or_else(|| {
                crate::error::SturyError::new_err("validator handler has been cleared")
            })?;
        match &*step {
            WrapStep::Base {
                compiled,
                target,
                cfg_strict,
                strict_override,
                ro_dup_override,
                active_struct,
                tz_table,
                depth,
                active_py_ids,
                model_name,
                score_out,
            } => {
                if *depth > MAX_MODEL_DEPTH {
                    return Err(crate::error::SturyLimitError::new_err(
                        "maximum validation nesting depth exceeded",
                    ));
                }
                let comp = compiled.bind(py);
                let plan = comp.get().plan();
                let mut ctx = ValCtx::new(py, comp, plan);
                ctx.strict_override = *strict_override;
                ctx.ro_dup_override = *ro_dup_override;
                ctx.active_struct = *active_struct;
                ctx.tz_table = tz_table.as_ref();
                ctx.depth = *depth;
                ctx.active_py_ids = active_py_ids.clone();
                let mut ec = ErrorCollector::new();
                let res = match *target {
                    WrapTarget::Struct(sid) => {
                        ctx.depth += 1;
                        let sp = plan.struct_plan(sid);
                        let r = validate_struct_body(&mut ctx, sid, sp, value, &mut ec);
                        ctx.depth -= 1;
                        r?
                    }
                    WrapTarget::Node(nid) => {
                        validate_py_value(&mut ctx, nid, value, *cfg_strict, &mut ec)?
                    }
                };
                if !ec.is_empty() {
                    return Err(ec.into_py_err(py, model_name));
                }
                score_out
                    .exactness
                    .store(exactness_to_u8(ctx.exactness), Ordering::Release);
                score_out
                    .fields_set_count
                    .store(ctx.fields_set_count, Ordering::Release);
                Ok(res.map(Bound::unbind).unwrap_or_else(|| py.None()))
            }
            WrapStep::Hook {
                compiled,
                hook_id,
                takes_cls,
                model_cls,
                next,
            } => {
                let comp = compiled.bind(py);
                let Some(func) = comp.get().validator(py, *hook_id) else {
                    return next.call1(py, (value,));
                };
                call_wrap_hook(
                    py,
                    &func,
                    *takes_cls,
                    model_cls.as_ref().map(|c| c.bind(py)),
                    value,
                    next.bind(py),
                )
                .map(Bound::unbind)
            }
        }
    }

    fn __traverse__(&self, visit: PyVisit<'_>) -> Result<(), PyTraverseError> {
        if let Ok(guard) = self.step.try_lock()
            && let Some(ref step) = *guard
        {
            match &**step {
                WrapStep::Base { compiled, .. } => {
                    visit.call(compiled)?;
                }
                WrapStep::Hook {
                    compiled,
                    model_cls,
                    next,
                    ..
                } => {
                    visit.call(compiled)?;
                    if let Some(cls) = model_cls {
                        visit.call(cls)?;
                    }
                    visit.call(next)?;
                }
            }
        }
        Ok(())
    }

    fn __clear__(&self) {
        let old = self.step.lock().ok().and_then(|mut g| g.take());
        drop(old);
    }
}

fn call_wrap_hook<'py>(
    py: Python<'py>,
    func: &Py<PyAny>,
    takes_cls: bool,
    model_cls: Option<&Bound<'py, PyAny>>,
    val: &Bound<'py, PyAny>,
    handler: &Bound<'py, _NodeValidatorHandler>,
) -> PyResult<Bound<'py, PyAny>> {
    if takes_cls && let Some(cls) = model_cls {
        func.bind(py).call1((cls, val.clone(), handler.clone()))
    } else {
        func.bind(py).call1((val.clone(), handler.clone()))
    }
}

/// Runs `ValidatorKind::Wrap` hooks chained around a real inner validation callable.
fn run_wrap_validator_hooks<'py>(
    ctx: &ValCtx<'_, 'py>,
    hooks: &[ValidatorHook],
    input: Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
    base: WrapStep,
) -> PyResult<Bound<'py, PyAny>> {
    let py = ctx.py;
    let wrap_hooks: Vec<(u32, bool)> = hooks
        .iter()
        .filter(|h| h.kind == ValidatorKind::Wrap)
        .map(|h| (h.hook_id, h.takes_cls))
        .collect();
    if wrap_hooks.is_empty() {
        return Ok(input);
    }
    let mut next = Py::new(
        py,
        _NodeValidatorHandler {
            step: Mutex::new(Some(Arc::new(base))),
        },
    )?;
    for &(hook_id, takes_cls) in wrap_hooks[1..].iter().rev() {
        next = Py::new(
            py,
            _NodeValidatorHandler {
                step: Mutex::new(Some(Arc::new(WrapStep::Hook {
                    compiled: ctx.compiled.clone().unbind(),
                    hook_id,
                    takes_cls,
                    model_cls: model_cls.map(|c| c.clone().unbind()),
                    next,
                }))),
            },
        )?;
    }
    let (first_id, first_takes_cls) = wrap_hooks[0];
    let Some(func) = ctx.compiled.get().validator(py, first_id) else {
        return next.call1(py, (&input,)).map(|o| o.into_bound(py));
    };
    call_wrap_hook(py, &func, first_takes_cls, model_cls, &input, next.bind(py))
}

/// Extracts structured errors from a `SturyValidationError` into `ec` (inheriting `ec`'s current
/// `loc` prefix) and returns `true` if `err` was a `SturyValidationError`.
fn absorb_validation_err(py: Python<'_>, err: &PyErr, ec: &mut ErrorCollector) -> bool {
    let Ok(cls) = validation_error_cls(py) else {
        return false;
    };
    if !err.is_instance(py, cls.bind(py)) {
        return false;
    }
    let mut local = ErrorCollector::new();
    if let Ok(err_list_any) = err.value(py).call_method0("errors")
        && let Ok(err_list) = err_list_any.cast::<PyList>()
    {
        for item in err_list.iter() {
            let Ok(d) = item.cast::<PyDict>() else {
                continue;
            };
            let mut loc = Vec::new();
            if let Ok(Some(loc_any)) = d.get_item("loc")
                && let Ok(loc_tup) = loc_any.cast::<PyTuple>()
            {
                for seg in loc_tup.iter() {
                    if let Ok(s) = seg.cast::<PyString>() {
                        if let Ok(cow) = s.to_cow() {
                            loc.push(LocSegment::Field(cow.into_owned()));
                        }
                    } else if let Ok(idx) = seg.extract::<usize>() {
                        loc.push(LocSegment::Index(idx));
                    }
                }
            }
            let err_type = d
                .get_item("type")
                .ok()
                .flatten()
                .and_then(|v| v.extract::<String>().ok())
                .unwrap_or_else(|| String::from("value_error"));
            let msg = d
                .get_item("msg")
                .ok()
                .flatten()
                .and_then(|v| v.extract::<String>().ok())
                .unwrap_or_default();
            let input = d
                .get_item("input")
                .ok()
                .flatten()
                .and_then(|v| v.extract::<String>().ok())
                .unwrap_or_default();
            local.push_owned_at(loc, err_type, msg, &input);
        }
    }
    if local.is_empty() {
        let msg = err
            .value(py)
            .str()
            .map(|s| s.to_string())
            .unwrap_or_default();
        ec.push("value_error", msg, "");
    } else {
        ec.extend_prefixed(local);
    }
    true
}

/// Runs a slice of validator hooks (`before`, `after`, or `plain`) around a value.
fn run_validator_hooks<'py>(
    py: Python<'py>,
    compiled: &Bound<'py, _CompiledModel>,
    hooks: &[ValidatorHook],
    kind_filter: ValidatorKind,
    input: Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
) -> PyResult<Bound<'py, PyAny>> {
    let mut cur = input;
    for h in hooks {
        if h.kind != kind_filter {
            continue;
        }
        let Some(func) = compiled.get().validator(py, h.hook_id) else {
            continue;
        };
        cur = match kind_filter {
            ValidatorKind::Before | ValidatorKind::After | ValidatorKind::Plain => {
                if h.takes_cls
                    && let Some(cls) = model_cls
                {
                    func.bind(py).call1((cls, cur.clone()))
                } else {
                    func.bind(py).call1((cur.clone(),))
                }
            }
            ValidatorKind::Wrap => {
                return Err(pyo3::exceptions::PyRuntimeError::new_err(
                    "ValidatorKind::Wrap must be executed via run_wrap_validator_hooks",
                ));
            }
        }?;
    }
    Ok(cur)
}

/// Runs validator hooks of `kind_filter` and routes non-fatal errors into `ec`.
fn run_hooks_collecting<'py>(
    compiled: &Bound<'py, _CompiledModel>,
    hooks: &[ValidatorHook],
    kind_filter: ValidatorKind,
    input: Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
    err_preview: &str,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = compiled.py();
    match run_validator_hooks(py, compiled, hooks, kind_filter, input, model_cls) {
        Ok(v) => Ok(Some(v)),
        Err(e) => {
            handle_hook_err(py, e, err_preview, ec)?;
            Ok(None)
        }
    }
}

/// Maximum container/object recursion depth across model validation & conversion.
pub const MAX_MODEL_DEPTH: usize = 512;

/// Returns `true` for fatal interpreter or resource-limit exceptions that validators MUST propagate verbatim.
#[inline]
fn is_fatal_py_err(py: Python<'_>, err: &PyErr) -> bool {
    err.is_instance_of::<pyo3::exceptions::PyKeyboardInterrupt>(py)
        || err.is_instance_of::<pyo3::exceptions::PySystemExit>(py)
        || err.is_instance_of::<crate::error::SturyLimitError>(py)
}

/// Converts a finite integral `f64` into an exact Python `int` without saturating `1e30 -> i64::MAX`.
#[inline]
pub fn float_to_exact_py_int<'py>(py: Python<'py>, f: f64) -> Option<Bound<'py, PyAny>> {
    if !f.is_finite() || f.fract() != 0.0 {
        return None;
    }
    if f >= (i64::MIN as f64) && f < 9223372036854775808.0 {
        (f as i64).into_pyobject(py).ok().map(Bound::into_any)
    } else {
        py.get_type::<PyInt>().call1((f,)).ok().map(Bound::into_any)
    }
}

/// Shared execution context for one validation call (carries reusable `RegexScratch` and
/// SmartUnion `(fields_set_count, exactness)` tracking).
pub struct ValCtx<'a, 'py> {
    pub py: Python<'py>,
    pub compiled: &'a Bound<'py, _CompiledModel>,
    pub plan: &'a ModelPlan,
    pub scratch: RegexScratch,
    pub strict_override: Option<bool>,
    /// Caller read-option override (`options={"duplicates": ...}`); wins everywhere including nested structs.
    pub ro_dup_override: Option<DuplicateMode>,
    /// Currently active `StructPlanId` whose `PlanConfig` applies to nested scalar rules.
    pub active_struct: Option<StructPlanId>,
    pub tz_table: Option<&'a TimezoneTable>,
    pub depth: usize,
    pub active_py_ids: HashSet<usize>,
    pub fields_set_count: usize,
    pub exactness: Exactness,
}

impl<'a, 'py> ValCtx<'a, 'py> {
    pub fn new(
        py: Python<'py>,
        compiled: &'a Bound<'py, _CompiledModel>,
        plan: &'a ModelPlan,
    ) -> Self {
        Self {
            py,
            compiled,
            plan,
            scratch: RegexScratch::new(),
            strict_override: None,
            ro_dup_override: None,
            active_struct: None,
            tz_table: None,
            depth: 0,
            active_py_ids: HashSet::new(),
            fields_set_count: 0,
            exactness: Exactness::Exact,
        }
    }

    #[inline(always)]
    pub fn floor_exactness(&mut self, ex: Exactness) {
        if ex < self.exactness {
            self.exactness = ex;
        }
    }

    #[inline]
    pub fn is_strict(&self, node_strict: Option<bool>, cfg_strict: bool) -> bool {
        self.strict_override.or(node_strict).unwrap_or(cfg_strict)
    }

    #[inline]
    pub fn active_config(&self) -> &PlanConfig {
        self.active_struct
            .map_or(&self.plan.config, |sid| &self.plan.struct_plan(sid).config)
    }

    #[inline]
    pub fn effective_dup_mode(&self, sp_mode: DuplicateMode) -> DuplicateMode {
        self.ro_dup_override.unwrap_or(sp_mode)
    }

    #[inline]
    pub fn container_dup_mode(&self) -> DuplicateMode {
        self.ro_dup_override
            .unwrap_or(self.active_config().duplicate_keys)
    }
}

/// Instantiates a `_ModelBase` subclass (or `dataclass` / `TypedDict`) from validated field slots.
pub fn instantiate_struct<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    slots: Vec<Py<PyAny>>,
    fields_set_lo: u64,
    fields_set_ovf: Option<Vec<u64>>,
    extra: Option<Py<PyDict>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    if sp.is_typed_dict {
        let d = PyDict::new(py);
        for (idx, fp) in sp.fields.iter().enumerate() {
            let is_set = is_bit_set(fields_set_lo, fields_set_ovf.as_deref(), idx);
            if !is_set && matches!(fp.default, DefaultKind::Omit) {
                continue;
            }
            if let Some(v) = slots.get(idx) {
                d.set_item(fp.name.as_ref(), v)?;
            }
        }
        return Ok(Some(d.into_any()));
    }
    if sp.is_dataclass {
        let Some(cid) = sp.class_id else {
            ec.push("model_type", "missing dataclass target", &sp.name);
            return Ok(None);
        };
        let Some(cls) = ctx.compiled.get().model_class(py, cid) else {
            ec.push("model_type", "missing dataclass class ref", &sp.name);
            return Ok(None);
        };
        let kwargs = PyDict::new(py);
        for (idx, fp) in sp.fields.iter().enumerate() {
            if let Some(v) = slots.get(idx) {
                kwargs.set_item(fp.name.as_ref(), v)?;
            }
        }
        return match cls.bind(py).call((), Some(&kwargs)) {
            Ok(inst) => Ok(Some(inst)),
            Err(e) => {
                handle_hook_err(py, e, &sp.name, ec)?;
                Ok(None)
            }
        };
    }

    let Some(cid) = sp.class_id else {
        let d = PyDict::new(py);
        for (idx, fp) in sp.fields.iter().enumerate() {
            if let Some(v) = slots.get(idx) {
                d.set_item(fp.name.as_ref(), v)?;
            }
        }
        return Ok(Some(d.into_any()));
    };
    let Some(cls_py) = ctx.compiled.get().model_class(py, cid) else {
        ec.push("model_type", "missing model class ref", &sp.name);
        return Ok(None);
    };
    let cls = cls_py.bind(py);
    // Call `_ModelBase.__new__(cls, frozen)` directly so `Model.__new__` never collides with a field named `is_frozen`.
    let inst = py
        .get_type::<_ModelBase>()
        .call_method1("__new__", (cls, sp.config.frozen))?;
    if let Ok(base) = inst.cast::<_ModelBase>() {
        // Attach the model class's OWN `_CompiledModel` generation (never the parent/TypeAdapter root!).
        let own_compiled = cls
            .getattr("__stury_compiled__")
            .ok()
            .and_then(|c| c.cast::<_CompiledModel>().ok().map(|b| b.clone().unbind()))
            .unwrap_or_else(|| ctx.compiled.clone().unbind());
        base.get()
            .populate(slots, fields_set_lo, fields_set_ovf, extra, own_compiled);
    }
    if sp.has_after_model_validator {
        let preview = py_preview(&inst);
        return run_hooks_collecting(
            ctx.compiled,
            &sp.model_validators,
            ValidatorKind::After,
            inst,
            Some(cls),
            &preview,
            ec,
        );
    }
    Ok(Some(inst))
}

#[inline]
fn is_bit_set(lo: u64, ovf: Option<&[u64]>, idx: usize) -> bool {
    if idx < 64 {
        (lo & (1u64 << idx)) != 0
    } else {
        let word = (idx - 64) / 64;
        let bit = (idx - 64) % 64;
        ovf.and_then(|w| w.get(word).copied())
            .is_some_and(|v| (v & (1u64 << bit)) != 0)
    }
}

/// Fills defaults/factories for unset fields and emits `missing` errors for required fields
/// (skipping fields already present in `seen_bits` so invalid-but-present fields never also emit
/// a spurious `missing` error).
pub fn fill_struct_defaults<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    slots: &mut [Option<Py<PyAny>>],
    seen_bits: Option<(u64, Option<&[u64]>)>,
    errs_before: usize,
    ec: &mut ErrorCollector,
) -> PyResult<()> {
    let py = ctx.py;
    for (idx, fp) in sp.fields.iter().enumerate() {
        if slots[idx].is_some() || seen_bits.is_some_and(|(lo, ovf)| is_bit_set(lo, ovf, idx)) {
            continue;
        }
        if matches!(fp.default, DefaultKind::Required) {
            ec.push_field(&fp.name);
            ec.push("missing", "Field required", &sp.name);
            ec.pop();
        }
    }
    if ec.error_count() > errs_before {
        return Ok(());
    }
    for (idx, fp) in sp.fields.iter().enumerate() {
        if slots[idx].is_some() || seen_bits.is_some_and(|(lo, ovf)| is_bit_set(lo, ovf, idx)) {
            continue;
        }
        match fp.default {
            DefaultKind::Required | DefaultKind::Omit => {}
            DefaultKind::Value(dv_id) => {
                if let Some(dv) = ctx.compiled.get().default_value(py, dv_id) {
                    slots[idx] = Some(dv);
                }
            }
            DefaultKind::Factory(df_id) => {
                if let Some(df) = ctx.compiled.get().default_factory(py, df_id) {
                    let v = df.bind(py).call0()?;
                    slots[idx] = Some(v.unbind());
                }
            }
        }
    }
    Ok(())
}

fn validate_field_input<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    fp: &FieldPlan,
    raw: &I,
    model_cls: Option<&Bound<'py, PyAny>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let errs_before = ec.error_count();
    if fp.has_pre_or_wrap_validator {
        let eff_dup = ctx.effective_dup_mode(sp.config.duplicate_keys);
        let py_v = raw.to_py_child_output_with_dup(ctx, eff_dup, ec)?;
        if ec.error_count() > errs_before {
            return Ok(None);
        }
        validate_field(ctx, sp, fp, &py_v, model_cls, ec)
    } else {
        match validate_value(ctx, fp.node, raw, sp.config.strict, ec)? {
            Some(v) if fp.has_validators && ec.error_count() == errs_before => {
                let preview = if I::KIND == InputKind::Python {
                    py_preview(&v)
                } else {
                    raw.preview()
                };
                run_hooks_collecting(
                    ctx.compiled,
                    &fp.validators,
                    ValidatorKind::After,
                    v,
                    model_cls,
                    &preview,
                    ec,
                )
            }
            other => Ok(other),
        }
    }
}

/// Shared deferred field validation helper used by `sink.rs` (`PendingSlot::Deferred`).
pub(super) fn validate_deferred_field<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    fp: &FieldPlan,
    cap: &CapturedVal,
    model_cls: Option<&Bound<'py, PyAny>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let prev_active = ctx.active_struct;
    ctx.active_struct = Some(sid);
    let res = validate_field_input(ctx, sp, fp, cap, model_cls, ec);
    ctx.active_struct = prev_active;
    res
}

/// Validates a native Python object against `node_id`.
#[inline]
pub fn validate_py_value<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    obj: &Bound<'py, PyAny>,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    validate_value(ctx, node_id, obj, cfg_strict, ec)
}

/// Validates a [`CapturedVal`] against `node_id` (used by `CaptureMode`, `TreeTape`, and
/// `VectorBatch` complex/outlier paths).
#[inline]
pub fn validate_captured<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    val: &CapturedVal,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    validate_value(ctx, node_id, val, cfg_strict, ec)
}

/// Validates a borrowed wire/object string key against `key_node`, avoiding a `CapturedVal::Str`
/// allocation on the common `Str` and `Any` key fast paths.
#[inline]
pub(super) fn validate_captured_str_key<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    key_node: PlanNodeId,
    key: &str,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if ctx.depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum validation nesting depth exceeded",
        ));
    }
    match ctx.plan.node(key_node) {
        PlanNode::Any => Ok(Some(PyString::new(ctx.py, key).into_any())),
        PlanNode::Str { constraints, .. } => {
            let cleaned = check_str_constraints(
                ctx.plan,
                constraints,
                key,
                ctx.active_config().str_strip_whitespace,
                &mut ctx.scratch,
                ec,
            );
            Ok(Some(PyString::new(ctx.py, cleaned).into_any()))
        }
        _ => validate_captured(
            ctx,
            key_node,
            &CapturedVal::Str(key.to_owned()),
            cfg_strict,
            ec,
        ),
    }
}

fn validate_value<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if ctx.depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum validation nesting depth exceeded",
        ));
    }
    ctx.depth += 1;
    let res = validate_value_inner(ctx, node_id, input, cfg_strict, ec);
    ctx.depth -= 1;
    res
}

fn validate_value_inner<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    match ctx.plan.node(node_id) {
        PlanNode::List { item, constraints } => {
            validate_list(ctx, *item, constraints, input, cfg_strict, ec)
        }
        PlanNode::Set { item, constraints } => {
            validate_set(ctx, *item, constraints, input, cfg_strict, ec)
        }
        PlanNode::FrozenSet { item, constraints } => {
            validate_frozenset(ctx, *item, constraints, input, cfg_strict, ec)
        }
        PlanNode::Tuple {
            items,
            variadic,
            constraints,
        } => validate_tuple(ctx, items, *variadic, constraints, input, cfg_strict, ec),
        PlanNode::Dict {
            key,
            value,
            constraints,
        } => validate_dict(ctx, *key, *value, constraints, input, cfg_strict, ec),
        PlanNode::Union(arms) => validate_union(ctx, arms, input, cfg_strict, ec),
        PlanNode::DiscriminatedUnion {
            discriminator,
            discriminator_key_id,
            variants,
        } => validate_discriminated_union(
            ctx,
            discriminator,
            *discriminator_key_id,
            variants,
            input,
            cfg_strict,
            ec,
        ),
        &PlanNode::Struct(sid) => {
            let sp = ctx.plan.struct_plan(sid);
            validate_struct(ctx, sid, sp, input, ec)
        }
        _ => validate_scalar_node(ctx, node_id, input, cfg_strict, ec),
    }
}

#[inline(never)]
fn validate_scalar_node<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let plan = ctx.plan;
    match plan.node(node_id) {
        PlanNode::Any => {
            let dup_mode = ctx.container_dup_mode();
            let errs_before = ec.error_count();
            let py_v = input.to_py_output_with_dup(ctx, dup_mode, ec)?;
            if ec.error_count() > errs_before {
                Ok(None)
            } else {
                Ok(Some(py_v))
            }
        }
        PlanNode::None => {
            if input.is_none() {
                Ok(Some(py.None().into_bound(py)))
            } else {
                ec.push("none_required", "Input should be None", &input.preview());
                Ok(None)
            }
        }
        &PlanNode::Bool { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            if let Some(m) = input.validate_bool(is_strict) {
                ctx.floor_exactness(m.exactness);
                Ok(Some(
                    pyo3::types::PyBool::new(py, m.value).to_owned().into_any(),
                ))
            } else {
                ec.push(
                    "bool_type",
                    "Input should be a valid boolean",
                    &input.preview(),
                );
                Ok(None)
            }
        }
        PlanNode::Int {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(*strict, cfg_strict);
            let Some(m) = input.validate_int(py, is_strict)? else {
                ec.push(
                    "int_type",
                    "Input should be a valid integer",
                    &input.preview(),
                );
                return Ok(None);
            };
            ctx.floor_exactness(m.exactness);
            let val_obj = m.value;
            if constraints.gt.is_some()
                || constraints.ge.is_some()
                || constraints.lt.is_some()
                || constraints.le.is_some()
                || constraints.multiple_of.is_some()
            {
                let f = val_obj.extract::<f64>().unwrap_or_else(|_| {
                    if val_obj.lt(0).unwrap_or(false) {
                        f64::NEG_INFINITY
                    } else {
                        f64::INFINITY
                    }
                });
                let preview = if I::KIND == InputKind::Python {
                    py_preview(&val_obj)
                } else {
                    input.preview()
                };
                check_num_constraints(constraints, f, &preview, ec);
            }
            Ok(Some(val_obj))
        }
        PlanNode::Float {
            constraints,
            strict,
            allow_inf_nan,
        } => {
            let is_strict = ctx.is_strict(*strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let Some(m) = input.validate_float(is_strict) else {
                ec.push(
                    "float_type",
                    "Input should be a valid number",
                    &input.preview(),
                );
                return Ok(None);
            };
            ctx.floor_exactness(m.exactness);
            let v = m.value;
            if !v.is_finite() && !allow_nonfin {
                ec.push(
                    "finite_number",
                    "Input should be a finite number",
                    &input.preview(),
                );
                return Ok(None);
            }
            check_num_constraints(constraints, v, &input.preview(), ec);
            Ok(Some(v.into_pyobject(py)?.into_any()))
        }
        PlanNode::Str {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(*strict, cfg_strict);
            let coerce_nums = ctx.active_config().coerce_numbers_to_str;
            let Some(m) = input.validate_str(is_strict, coerce_nums)? else {
                ec.push(
                    "string_type",
                    "Input should be a valid string",
                    &input.preview(),
                );
                return Ok(None);
            };
            ctx.floor_exactness(m.exactness);
            let cleaned = check_str_constraints(
                plan,
                constraints,
                &m.value,
                ctx.active_config().str_strip_whitespace,
                &mut ctx.scratch,
                ec,
            );
            Ok(Some(PyString::new(py, cleaned).into_any()))
        }
        PlanNode::Bytes {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(*strict, cfg_strict);
            let Some(m) = input.validate_bytes(py, is_strict)? else {
                ec.push(
                    "bytes_type",
                    "Input should be a valid bytes",
                    &input.preview(),
                );
                return Ok(None);
            };
            ctx.floor_exactness(m.exactness);
            check_seq_constraints(constraints, m.value.len()?, &input.preview(), ec);
            Ok(Some(m.value.into_any()))
        }
        PlanNode::Decimal {
            constraints,
            max_digits,
            decimal_places,
            allow_inf_nan,
            strict,
        } => {
            let is_strict = ctx.is_strict(*strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let dec_obj = match input.validate_decimal(py, is_strict)? {
                Ok(Some(m)) => {
                    ctx.floor_exactness(m.exactness);
                    m.value
                }
                Ok(None) => {
                    ec.push(
                        "decimal_type",
                        "Input should be a valid decimal",
                        &input.preview(),
                    );
                    return Ok(None);
                }
                Err(code) => {
                    ec.push(code, "Input should be a valid decimal", &input.preview());
                    return Ok(None);
                }
            };
            check_decimal_constraints(
                &dec_obj,
                constraints,
                *max_digits,
                *decimal_places,
                allow_nonfin,
                ec,
            );
            Ok(Some(dec_obj))
        }
        &PlanNode::Date { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            unwrap_temporal_match(
                ctx,
                input.validate_date(py, is_strict)?,
                "date_type",
                "Input should be a valid date",
                input,
                ec,
            )
        }
        &PlanNode::DateTime { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let res = input.validate_datetime(ctx, is_strict)?;
            unwrap_temporal_match(
                ctx,
                res,
                "datetime_type",
                "Input should be a valid datetime",
                input,
                ec,
            )
        }
        &PlanNode::Time { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            unwrap_temporal_match(
                ctx,
                input.validate_time(py, is_strict)?,
                "time_type",
                "Input should be a valid time",
                input,
                ec,
            )
        }
        &PlanNode::TimeDelta { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            unwrap_temporal_match(
                ctx,
                input.validate_timedelta(py, is_strict)?,
                "time_delta_type",
                "Input should be a valid timedelta",
                input,
                ec,
            )
        }
        &PlanNode::Uuid { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            unwrap_temporal_match(
                ctx,
                input.validate_uuid(py, is_strict)?,
                "uuid_type",
                "Input should be a valid UUID",
                input,
                ec,
            )
        }
        &PlanNode::Path { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            unwrap_temporal_match(
                ctx,
                input.validate_path(py, is_strict)?,
                "path_type",
                "Input should be a valid path",
                input,
                ec,
            )
        }
        PlanNode::Literal(values) => {
            for lv in values.iter() {
                if input.matches_literal(lv) {
                    return Ok(Some(input.to_py_output(ctx)?));
                }
            }
            ec.push(
                "literal_error",
                "Input does not match allowed literal values",
                &input.preview(),
            );
            Ok(None)
        }
        &PlanNode::Enum { enum_id, .. } => {
            let Some(enum_cls) = ctx.compiled.get().enum_class(py, enum_id) else {
                ec.push("enum", "Missing enum class", &input.preview());
                return Ok(None);
            };
            let ec_b = enum_cls.bind(py);
            let errs_before = ec.error_count();
            let py_v = input.to_py_output_with_dup(ctx, ctx.container_dup_mode(), ec)?;
            if ec.error_count() > errs_before {
                return Ok(None);
            }
            if I::KIND == InputKind::Python && py_v.is_instance(ec_b)? {
                return Ok(Some(py_v));
            }
            match ec_b.call1((py_v,)) {
                Ok(v) => Ok(Some(v)),
                Err(e) => {
                    if is_fatal_py_err(py, &e) {
                        return Err(e);
                    }
                    ec.push(
                        "enum",
                        "Input should be a valid enum member",
                        &input.preview(),
                    );
                    Ok(None)
                }
            }
        }
        _ => unreachable!("container and union nodes handled in validate_value_inner"),
    }
}

#[inline(never)]
fn validate_list<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    item: PlanNodeId,
    constraints: &SeqConstraints,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let Some((items, seq_ex)) = input.as_seq_items(SeqTarget::List) else {
        ec.push(
            "list_type",
            "Input should be a valid list",
            &input.preview(),
        );
        return Ok(None);
    };
    ctx.floor_exactness(seq_ex);
    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };
    let seen_len = items.len();
    let out = PyList::empty(ctx.py);
    let mut loop_err = Ok(());
    for (i, el) in items.iter().enumerate() {
        ec.push_index(i);
        let item_res = validate_value(ctx, item, &**el, cfg_strict, ec);
        ec.pop();
        match item_res {
            Ok(Some(v)) => {
                if let Err(e) = out.append(v) {
                    loop_err = Err(e);
                    break;
                }
            }
            Ok(None) => {}
            Err(e) => {
                loop_err = Err(e);
                break;
            }
        }
    }
    exit_cycle(ctx, cid);
    loop_err?;
    check_seq_constraints(constraints, seen_len, &input.preview(), ec);
    Ok(Some(out.into_any()))
}

#[inline(never)]
fn validate_set<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    item: PlanNodeId,
    constraints: &SeqConstraints,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let Some((items, seq_ex)) = input.as_seq_items(SeqTarget::Set) else {
        ec.push("set_type", "Input should be a valid set", &input.preview());
        return Ok(None);
    };
    ctx.floor_exactness(seq_ex);
    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };
    let errs_before = ec.error_count();
    let out = PySet::empty(ctx.py)?;
    let mut loop_err = Ok(());
    for (i, el) in items.iter().enumerate() {
        ec.push_index(i);
        let item_res = validate_value(ctx, item, &**el, cfg_strict, ec);
        ec.pop();
        match item_res {
            Ok(Some(v)) => {
                if let Err(e) = out.add(v) {
                    loop_err = Err(e);
                    break;
                }
            }
            Ok(None) => {}
            Err(e) => {
                loop_err = Err(e);
                break;
            }
        }
    }
    exit_cycle(ctx, cid);
    loop_err?;
    let check_len = if ec.error_count() == errs_before {
        out.len()
    } else {
        items.len()
    };
    check_seq_constraints(constraints, check_len, &input.preview(), ec);
    Ok(Some(out.into_any()))
}

#[inline(never)]
fn validate_frozenset<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    item: PlanNodeId,
    constraints: &SeqConstraints,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let Some((items, seq_ex)) = input.as_seq_items(SeqTarget::FrozenSet) else {
        ec.push(
            "frozen_set_type",
            "Input should be a valid frozenset",
            &input.preview(),
        );
        return Ok(None);
    };
    ctx.floor_exactness(seq_ex);
    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };
    let errs_before = ec.error_count();
    let mut elems = Vec::with_capacity(items.len());
    let mut loop_err = Ok(());
    for (i, el) in items.iter().enumerate() {
        ec.push_index(i);
        let item_res = validate_value(ctx, item, &**el, cfg_strict, ec);
        ec.pop();
        match item_res {
            Ok(Some(v)) => elems.push(v),
            Ok(None) => {}
            Err(e) => {
                loop_err = Err(e);
                break;
            }
        }
    }
    exit_cycle(ctx, cid);
    loop_err?;
    let out = PyFrozenSet::new(ctx.py, &elems)?;
    let check_len = if ec.error_count() == errs_before {
        out.len()
    } else {
        items.len()
    };
    check_seq_constraints(constraints, check_len, &input.preview(), ec);
    Ok(Some(out.into_any()))
}

#[inline(never)]
fn validate_tuple<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    items: &[PlanNodeId],
    variadic: bool,
    constraints: &SeqConstraints,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let Some((seq_elems, seq_ex)) = input.as_seq_items(SeqTarget::Tuple) else {
        ec.push(
            "tuple_type",
            "Input should be a valid tuple",
            &input.preview(),
        );
        return Ok(None);
    };
    ctx.floor_exactness(seq_ex);
    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };
    let mut out = Vec::with_capacity(seq_elems.len());
    let mut loop_err = Ok(());
    if variadic {
        let elem_node = items.first().copied().unwrap_or(0);
        for (i, el) in seq_elems.iter().enumerate() {
            ec.push_index(i);
            let item_res = validate_value(ctx, elem_node, &**el, cfg_strict, ec);
            ec.pop();
            match item_res {
                Ok(Some(v)) => out.push(v),
                Ok(None) => {}
                Err(e) => {
                    loop_err = Err(e);
                    break;
                }
            }
        }
        if loop_err.is_ok() {
            check_seq_constraints(constraints, seq_elems.len(), &input.preview(), ec);
        }
    } else {
        if seq_elems.len() != items.len() {
            ec.push(
                "tuple_length",
                format!(
                    "Tuple should have {} items, got {}",
                    items.len(),
                    seq_elems.len()
                ),
                &input.preview(),
            );
        }
        for (i, &arm) in items.iter().enumerate() {
            if let Some(el) = seq_elems.get(i) {
                ec.push_index(i);
                let item_res = validate_value(ctx, arm, &**el, cfg_strict, ec);
                ec.pop();
                match item_res {
                    Ok(Some(v)) => out.push(v),
                    Ok(None) => {}
                    Err(e) => {
                        loop_err = Err(e);
                        break;
                    }
                }
            }
        }
    }
    exit_cycle(ctx, cid);
    loop_err?;
    Ok(Some(PyTuple::new(ctx.py, &out)?.into_any()))
}

#[inline(never)]
fn validate_union<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    arms: &[PlanNodeId],
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let prev_strict = ctx.strict_override;
    let eff_strict = prev_strict.unwrap_or(cfg_strict);
    let mut best: Option<((usize, Exactness), Bound<'py, PyAny>)> = None;
    let res = (|| -> PyResult<()> {
        let short_circuited = try_union_pass(ctx, arms, input, Some(true), cfg_strict, &mut best)?;
        if !short_circuited && best.is_none() && !eff_strict {
            let _ = try_union_pass(ctx, arms, input, prev_strict, false, &mut best)?;
        }
        Ok(())
    })();
    ctx.strict_override = prev_strict;
    res?;
    if let Some((score, v)) = best {
        ctx.fields_set_count += score.0;
        ctx.floor_exactness(score.1);
        return Ok(Some(v));
    }
    ec.push(
        "union_tag_invalid",
        "Input did not match any union variant",
        &input.preview(),
    );
    Ok(None)
}

#[inline(never)]
fn validate_discriminated_union<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    discriminator: &str,
    discriminator_key_id: u32,
    variants: &[(Box<str>, PlanNodeId)],
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let Some(field) = ctx.compiled.get().compiled_field(discriminator_key_id) else {
        ec.push(
            "union_tag_not_found",
            format!("Missing compiled discriminator '{discriminator}'"),
            &input.preview(),
        );
        return Ok(None);
    };
    let dup_mode = ctx.container_dup_mode();
    let errs_before = ec.error_count();
    let tag = input.extract_discriminator_tag(ctx.py, field, dup_mode, ec)?;
    if ec.error_count() != errs_before {
        return Ok(None);
    }
    let Some(tag_s) = tag else {
        ec.push(
            "union_tag_not_found",
            format!("Unable to extract discriminator '{discriminator}'"),
            &input.preview(),
        );
        return Ok(None);
    };
    for (k, arm) in variants.iter() {
        if k.as_ref() == tag_s {
            return validate_value(ctx, *arm, input, cfg_strict, ec);
        }
    }
    ec.push(
        "union_tag_invalid",
        format!("Input tag '{tag_s}' does not match any discriminated union variant"),
        &input.preview(),
    );
    Ok(None)
}

#[inline]
fn unwrap_temporal_match<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    res: Result<
        Option<super::input::ValidationMatch<Bound<'py, PyAny>>>,
        (&'static str, &'static str),
    >,
    type_code: &'static str,
    type_msg: &'static str,
    input: &I,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    match res {
        Ok(Some(m)) => {
            ctx.floor_exactness(m.exactness);
            Ok(Some(m.value))
        }
        Ok(None) => {
            ec.push(type_code, type_msg, &input.preview());
            Ok(None)
        }
        Err((code, msg)) => {
            ec.push(code, msg, &input.preview());
            Ok(None)
        }
    }
}

#[inline]
fn enter_cycle<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    input: &I,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Option<usize>>> {
    if let Some(pid) = input.cycle_id() {
        if !ctx.active_py_ids.insert(pid) {
            ec.push(
                "recursion_loop",
                "Circular reference detected",
                &input.preview(),
            );
            return Ok(None);
        }
        Ok(Some(Some(pid)))
    } else {
        Ok(Some(None))
    }
}

#[inline]
fn exit_cycle(ctx: &mut ValCtx<'_, '_>, cid: Option<usize>) {
    if let Some(pid) = cid {
        ctx.active_py_ids.remove(&pid);
    }
}

fn try_union_pass<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    arms: &[PlanNodeId],
    input: &I,
    strict_flag: Option<bool>,
    pass_cfg_strict: bool,
    best: &mut Option<((usize, Exactness), Bound<'py, PyAny>)>,
) -> PyResult<bool> {
    ctx.strict_override = strict_flag;
    for (i, &arm) in arms.iter().enumerate() {
        let mut arm_ec = ErrorCollector::new();
        let prev_score = (ctx.fields_set_count, ctx.exactness);
        ctx.fields_set_count = 0;
        ctx.exactness = Exactness::Exact;
        let res = validate_value(ctx, arm, input, pass_cfg_strict, &mut arm_ec);
        let score = (ctx.fields_set_count, ctx.exactness);
        ctx.fields_set_count = prev_score.0;
        ctx.exactness = prev_score.1;
        if let Some(v) = res?
            && arm_ec.is_empty()
        {
            let was_none = best.is_none();
            if best.as_ref().is_none_or(|(bs, _)| score > *bs) {
                *best = Some((score, v));
            }
            if was_none
                && score.1 == Exactness::Exact
                && !ctx.plan.can_have_fields_set(arm)
                && !arms[i + 1..]
                    .iter()
                    .any(|&later| ctx.plan.can_have_fields_set(later))
            {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

#[inline(never)]
fn validate_dict<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    key_node: PlanNodeId,
    val_node: PlanNodeId,
    constraints: &SeqConstraints,
    input: &I,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if !input.is_object() {
        ec.push(
            "dict_type",
            "Input should be a valid dictionary",
            &input.preview(),
        );
        return Ok(None);
    }
    let py = ctx.py;
    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };
    let errs_before = ec.error_count();
    let res: PyResult<(Bound<'py, PyDict>, usize)> = if let Some(dict) = input.as_py_dict() {
        let seen_len = dict.len();
        let out = PyDict::new(py);
        let mut loop_err = Ok(());
        for (k, v) in dict.iter() {
            let k_str = k.str().map(|s| s.to_string()).unwrap_or_default();
            ec.push_field(&k_str);
            let kv = validate_py_value(ctx, key_node, &k, cfg_strict, ec);
            let vv = match kv {
                Ok(ko) => validate_py_value(ctx, val_node, &v, cfg_strict, ec).map(|vo| (ko, vo)),
                Err(e) => Err(e),
            };
            ec.pop();
            match vv {
                Ok((Some(ko), Some(vo))) => {
                    if let Err(e) = out.set_item(ko, vo) {
                        loop_err = Err(e);
                        break;
                    }
                }
                Ok(_) => {}
                Err(e) => {
                    loop_err = Err(e);
                    break;
                }
            }
        }
        loop_err.map(|()| (out, seen_len))
    } else if let Some(entries) = input.as_captured_object() {
        let dup_mode = ctx.container_dup_mode();
        let mut key_index: HashMap<&str, usize> = HashMap::new();
        let mut winners: Vec<(&str, &CapturedVal)> = Vec::new();
        for (k, v) in entries {
            let k_str = k.as_str();
            if let Some(&existing_idx) = key_index.get(k_str) {
                match dup_mode {
                    DuplicateMode::First => continue,
                    DuplicateMode::Refuse => {
                        ec.push_field(k_str);
                        ec.push("duplicate_key", format!("Duplicate key '{k_str}'"), k_str);
                        ec.pop();
                        continue;
                    }
                    DuplicateMode::Last => {
                        winners[existing_idx] = (k_str, v);
                        continue;
                    }
                }
            }
            let idx = winners.len();
            key_index.insert(k_str, idx);
            winners.push((k_str, v));
        }
        let seen_len = winners.len();
        let out = PyDict::new(py);
        let mut loop_err = Ok(());
        for (k_str, v) in winners {
            ec.push_field(k_str);
            let kv = validate_captured_str_key(ctx, key_node, k_str, cfg_strict, ec);
            let vv = match kv {
                Ok(ko) => validate_captured(ctx, val_node, v, cfg_strict, ec).map(|vo| (ko, vo)),
                Err(e) => Err(e),
            };
            ec.pop();
            match vv {
                Ok((Some(ko), Some(vo))) => {
                    if let Err(e) = out.set_item(ko, vo) {
                        loop_err = Err(e);
                        break;
                    }
                }
                Ok(_) => {}
                Err(e) => {
                    loop_err = Err(e);
                    break;
                }
            }
        }
        loop_err.map(|()| (out, seen_len))
    } else {
        debug_assert!(
            false,
            "ValInput::is_object() implies as_py_dict() or as_captured_object()"
        );
        ec.push(
            "dict_type",
            "Input should be a valid dictionary",
            &input.preview(),
        );
        exit_cycle(ctx, cid);
        return Ok(None);
    };
    exit_cycle(ctx, cid);
    let (out, seen_len) = res?;
    let check_len = if ec.error_count() == errs_before {
        out.len()
    } else {
        seen_len
    };
    check_seq_constraints(constraints, check_len, &input.preview(), ec);
    Ok(Some(out.into_any()))
}

/// Reuses an already-validated Python instance of `sp`'s target class when `I::KIND == Python`,
/// updating `ctx.fields_set_count` / `ctx.exactness` and optionally running `after` validators.
/// Returns `Ok(Some(result))` when `input` was an instance of `sp`'s class, or `Ok(None)` otherwise.
fn try_reuse_model_instance<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    input: &I,
    run_after: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Option<Bound<'py, PyAny>>>> {
    if I::KIND == InputKind::Python
        && let Some(cid) = sp.class_id
        && let Some(cls_py) = ctx.compiled.get().model_class(ctx.py, cid)
    {
        let cls = cls_py.bind(ctx.py);
        if input.is_exact_model_instance(cls)? {
            let inst = input.to_py_output(ctx)?;
            if let Ok(base) = inst.cast::<_ModelBase>() {
                ctx.fields_set_count += base.get().fields_set_count();
            } else {
                ctx.fields_set_count += sp.fields.len();
            }
            if !inst.get_type().as_any().is(cls) {
                ctx.floor_exactness(Exactness::Strict);
            }
            if run_after && sp.has_after_model_validator {
                let preview = py_preview(&inst);
                return Ok(Some(run_hooks_collecting(
                    ctx.compiled,
                    &sp.model_validators,
                    ValidatorKind::After,
                    inst,
                    Some(cls),
                    &preview,
                    ec,
                )?));
            }
            return Ok(Some(Some(inst)));
        }
    }
    Ok(None)
}

#[inline(never)]
fn validate_struct<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    input: &I,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if sp.has_pre_or_wrap_model_validator {
        return validate_struct_with_hooks(ctx, sid, sp, input, ec);
    }

    // Reuse already-validated `_ModelBase` instance of the exact target class when no pre-validators.
    if let Some(res) = try_reuse_model_instance(ctx, sp, input, false, ec)? {
        return Ok(res);
    }

    validate_struct_body(ctx, sid, sp, input, ec)
}

#[inline(never)]
fn validate_struct_with_hooks<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    input: &I,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let model_cls = sp
        .class_id
        .and_then(|cid| ctx.compiled.get().model_class(py, cid));
    let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));
    let errs_before = ec.error_count();
    let eff_dup = ctx.effective_dup_mode(sp.config.duplicate_keys);
    let mut cur = input.to_py_output_with_dup(ctx, eff_dup, ec)?;
    if ec.error_count() > errs_before {
        return Ok(None);
    }
    if sp
        .model_validators
        .iter()
        .any(|h| h.kind == ValidatorKind::Plain)
    {
        return run_hooks_collecting(
            ctx.compiled,
            &sp.model_validators,
            ValidatorKind::Plain,
            cur,
            model_cls_b,
            &input.preview(),
            ec,
        );
    }
    if sp
        .model_validators
        .iter()
        .any(|h| h.kind == ValidatorKind::Before)
    {
        let Some(next) = run_hooks_collecting(
            ctx.compiled,
            &sp.model_validators,
            ValidatorKind::Before,
            cur,
            model_cls_b,
            &input.preview(),
            ec,
        )?
        else {
            return Ok(None);
        };
        cur = next;
    }
    if sp
        .model_validators
        .iter()
        .any(|h| h.kind == ValidatorKind::Wrap)
    {
        let score_out = Arc::new(WrapScore::new());
        let base = WrapStep::Base {
            compiled: ctx.compiled.clone().unbind(),
            target: WrapTarget::Struct(sid),
            cfg_strict: sp.config.strict,
            strict_override: ctx.strict_override,
            ro_dup_override: ctx.ro_dup_override,
            active_struct: Some(sid),
            tz_table: ctx.tz_table.cloned(),
            depth: ctx.depth.saturating_sub(1),
            active_py_ids: ctx.active_py_ids.clone(),
            model_name: sp.name.as_ref().to_owned(),
            score_out: Arc::clone(&score_out),
        };
        return match run_wrap_validator_hooks(ctx, &sp.model_validators, cur, model_cls_b, base) {
            Ok(v) => {
                ctx.fields_set_count += score_out.fields_set_count.load(Ordering::Acquire);
                ctx.floor_exactness(u8_to_exactness(score_out.exactness.load(Ordering::Acquire)));
                Ok(Some(v))
            }
            Err(e) => {
                handle_hook_err(py, e, &input.preview(), ec)?;
                Ok(None)
            }
        };
    }
    validate_struct_body(ctx, sid, sp, &cur, ec)
}

struct CollectedStructFields<'a, 'py, I: ValInput<'py> + 'a> {
    deferred: Vec<Option<I::Item<'a>>>,
    fields_set_lo: u64,
    fields_set_ovf: Option<Vec<u64>>,
    fields_set_count: usize,
    extra_dict: Option<Bound<'py, PyDict>>,
}

#[inline(never)]
fn collect_struct_fields<'a, 'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    input: &'a I,
    ec: &mut ErrorCollector,
) -> PyResult<CollectedStructFields<'a, 'py, I>> {
    let py = ctx.py;
    let nfields = sp.fields.len();
    let mut deferred: Vec<Option<I::Item<'a>>> = vec![None; nfields];
    let mut best_prio: Vec<u8> = vec![u8::MAX; nfields];
    let mut alias_winners: Vec<Option<I::Item<'a>>> = if sp.alias_groups.is_empty() {
        Vec::new()
    } else {
        vec![None; sp.alias_groups.len()]
    };
    let mut fields_set_lo = 0u64;
    let mut fields_set_ovf: Option<Vec<u64>> = None;
    let mut extra_dict: Option<Bound<'py, PyDict>> = None;
    let kt = ctx.plan.key_table(sp.key_table_id);
    let eff_dup = ctx.effective_dup_mode(sp.config.duplicate_keys);
    let mut all_keys_seen: Option<HashSet<&'a str>> =
        (I::KIND == InputKind::Captured && eff_dup == DuplicateMode::Refuse).then(HashSet::new);
    let mut fields_set_count = 0usize;

    input.for_each_object_entry(|k_res, v| {
        let key_cow = match k_res {
            Ok(ref es) => es.as_str()?,
            Err(preview) => {
                ec.push("string_type", "Object keys must be strings", &preview);
                return Ok(());
            }
        };
        let key_str = key_cow.as_ref();
        if let Some(all_seen) = all_keys_seen.as_mut()
            && let Ok(EitherStr::Borrowed(borrowed_k)) = k_res
            && !all_seen.insert(borrowed_k)
        {
            let loc_name = kt
                .lookup(key_str.as_bytes())
                .filter(|km| km.has_direct_field())
                .map(|km| sp.fields[km.field_idx as usize].name.as_ref())
                .unwrap_or(key_str);
            ec.push_field(loc_name);
            ec.push(
                "duplicate_key",
                format!("Duplicate key '{key_str}'"),
                key_str,
            );
            ec.pop();
            return Ok(());
        }
        if let Some(km) = kt.lookup(key_str.as_bytes()) {
            let mut v_opt = Some(v);
            if km.has_direct_field() {
                let fi = km.field_idx as usize;
                let (accept, is_dup) = accept_priority(eff_dup, km.priority, best_prio[fi]);
                if is_dup {
                    ec.push_field(&sp.fields[fi].name);
                    ec.push(
                        "duplicate_key",
                        format!("Duplicate key '{key_str}'"),
                        key_str,
                    );
                    ec.pop();
                } else if accept {
                    if best_prio[fi] == u8::MAX {
                        fields_set_count += 1;
                    }
                    set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                    best_prio[fi] = km.priority;
                    deferred[fi] = if km.is_alias_path_prefix {
                        v_opt.clone()
                    } else {
                        v_opt.take()
                    };
                }
            }
            if km.is_alias_path_prefix {
                let ag_idx = km.alias_group_idx as usize;
                if eff_dup != DuplicateMode::First || alias_winners[ag_idx].is_none() {
                    alias_winners[ag_idx] = v_opt;
                }
            }
        } else {
            match sp.config.extra {
                ExtraMode::Ignore => {}
                ExtraMode::Forbid => {
                    ec.push_field(key_str);
                    ec.push(
                        "extra_forbidden",
                        "Extra inputs are not permitted",
                        &v.preview(),
                    );
                    ec.pop();
                }
                ExtraMode::Allow => {
                    let ed = extra_dict.get_or_insert_with(|| PyDict::new(py));
                    if eff_dup != DuplicateMode::First || !ed.contains(key_str)? {
                        ec.push_field(key_str);
                        let py_v = v.to_py_child_output_with_dup(ctx, eff_dup, ec);
                        ec.pop();
                        ed.set_item(key_str, py_v?)?;
                    }
                }
            }
        }
        Ok(())
    })?;

    for (ag_idx, winner_opt) in alias_winners.into_iter().enumerate() {
        let Some(winner) = winner_opt else {
            continue;
        };
        let grp = &sp.alias_groups[ag_idx];
        for tgt in grp.targets.iter() {
            let extracted = match I::follow_alias_suffix_item(&winner, &tgt.rest, eff_dup) {
                AliasLookup::Found(ex) => ex,
                AliasLookup::Missing => continue,
                AliasLookup::DuplicateKey(dup_k) => {
                    ec.push_field(&sp.fields[tgt.field_idx as usize].name);
                    ec.push("duplicate_key", format!("Duplicate key '{dup_k}'"), &dup_k);
                    ec.pop();
                    continue;
                }
            };
            let fi = tgt.field_idx as usize;
            let (accept, is_dup) = accept_priority(eff_dup, tgt.priority, best_prio[fi]);
            if is_dup {
                ec.push_field(&sp.fields[fi].name);
                ec.push(
                    "duplicate_key",
                    format!("Duplicate key for field '{}'", sp.fields[fi].name),
                    sp.fields[fi].name.as_ref(),
                );
                ec.pop();
            } else if accept {
                if best_prio[fi] == u8::MAX {
                    fields_set_count += 1;
                }
                set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                best_prio[fi] = tgt.priority;
                deferred[fi] = Some(extracted);
            }
        }
    }

    Ok(CollectedStructFields {
        deferred,
        fields_set_lo,
        fields_set_ovf,
        fields_set_count,
        extra_dict,
    })
}

#[inline(never)]
fn validate_struct_body<'py, I: ValInput<'py>>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    input: &I,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if let Some(res) = try_reuse_model_instance(ctx, sp, input, true, ec)? {
        return Ok(res);
    }
    let errs_before = ec.error_count();
    if !input.is_object() {
        let msg = if I::KIND == InputKind::Python {
            format!(
                "Input should be a valid dictionary or instance of {}",
                sp.name
            )
        } else {
            format!("Input should be a valid object for {}", sp.name)
        };
        ec.push("model_type", msg, &input.preview());
        return Ok(None);
    }
    let py = ctx.py;
    let model_cls = sp
        .class_id
        .and_then(|cid| ctx.compiled.get().model_class(py, cid));
    let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));

    let Some(cid) = enter_cycle(ctx, input, ec)? else {
        return Ok(None);
    };

    let prev_active_struct = ctx.active_struct;
    ctx.active_struct = Some(sid);
    let collected = collect_struct_fields(ctx, sp, input, ec);
    let collected = match collected {
        Ok(c) => c,
        Err(e) => {
            exit_cycle(ctx, cid);
            ctx.active_struct = prev_active_struct;
            return Err(e);
        }
    };
    let CollectedStructFields {
        deferred,
        fields_set_lo,
        fields_set_ovf,
        fields_set_count,
        extra_dict,
    } = collected;

    let mut slots: Vec<Option<Py<PyAny>>> = (0..sp.fields.len()).map(|_| None).collect();
    let mut loop_err = Ok(());
    for (fi, item_opt) in deferred.into_iter().enumerate() {
        let Some(item) = item_opt else {
            continue;
        };
        let fp = &sp.fields[fi];
        ec.push_field(&fp.name);
        let field_res = validate_field_input(ctx, sp, fp, &*item, model_cls_b, ec);
        ec.pop();
        match field_res {
            Ok(Some(vo)) => slots[fi] = Some(vo.unbind()),
            Ok(None) => {}
            Err(e) => {
                loop_err = Err(e);
                break;
            }
        }
    }
    exit_cycle(ctx, cid);
    ctx.active_struct = prev_active_struct;
    loop_err?;

    fill_struct_defaults(
        ctx,
        sp,
        &mut slots,
        Some((fields_set_lo, fields_set_ovf.as_deref())),
        errs_before,
        ec,
    )?;
    if ec.error_count() > errs_before {
        return Ok(None);
    }
    ctx.fields_set_count += fields_set_count;
    let finalized_slots: Vec<Py<PyAny>> = slots
        .into_iter()
        .map(|o| o.unwrap_or_else(|| py.None()))
        .collect();
    instantiate_struct(
        ctx,
        sp,
        finalized_slots,
        fields_set_lo,
        fields_set_ovf,
        extra_dict.map(Bound::unbind),
        ec,
    )
}

#[inline(never)]
fn validate_field<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    fp: &FieldPlan,
    raw: &Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    debug_assert!(fp.has_pre_or_wrap_validator && fp.has_validators);
    let py = ctx.py;
    if fp.validators.iter().any(|h| h.kind == ValidatorKind::Plain) {
        let preview = py_preview(raw);
        return run_hooks_collecting(
            ctx.compiled,
            &fp.validators,
            ValidatorKind::Plain,
            raw.clone(),
            model_cls,
            &preview,
            ec,
        );
    }
    let mut cur_owned: Option<Bound<'py, PyAny>> = None;
    if fp
        .validators
        .iter()
        .any(|h| h.kind == ValidatorKind::Before)
    {
        let preview = py_preview(raw);
        let Some(next) = run_hooks_collecting(
            ctx.compiled,
            &fp.validators,
            ValidatorKind::Before,
            raw.clone(),
            model_cls,
            &preview,
            ec,
        )?
        else {
            return Ok(None);
        };
        cur_owned = Some(next);
    }
    let cur = cur_owned.as_ref().unwrap_or(raw);
    let errs_before = ec.error_count();
    let mut validated = if fp.validators.iter().any(|h| h.kind == ValidatorKind::Wrap) {
        let score_out = Arc::new(WrapScore::new());
        let base = WrapStep::Base {
            compiled: ctx.compiled.clone().unbind(),
            target: WrapTarget::Node(fp.node),
            cfg_strict: sp.config.strict,
            strict_override: ctx.strict_override,
            ro_dup_override: ctx.ro_dup_override,
            active_struct: ctx.active_struct,
            tz_table: ctx.tz_table.cloned(),
            depth: ctx.depth,
            active_py_ids: ctx.active_py_ids.clone(),
            model_name: sp.name.as_ref().to_owned(),
            score_out: Arc::clone(&score_out),
        };
        match run_wrap_validator_hooks(ctx, &fp.validators, cur.clone(), model_cls, base) {
            Ok(v) => {
                ctx.fields_set_count += score_out.fields_set_count.load(Ordering::Acquire);
                ctx.floor_exactness(u8_to_exactness(score_out.exactness.load(Ordering::Acquire)));
                v
            }
            Err(e) => {
                let preview = py_preview(raw);
                handle_hook_err(py, e, &preview, ec)?;
                return Ok(None);
            }
        }
    } else {
        let Some(v) = validate_py_value(ctx, fp.node, cur, sp.config.strict, ec)? else {
            return Ok(None);
        };
        v
    };
    if ec.error_count() == errs_before
        && fp.validators.iter().any(|h| h.kind == ValidatorKind::After)
    {
        let v_preview = py_preview(&validated);
        let Some(after) = run_hooks_collecting(
            ctx.compiled,
            &fp.validators,
            ValidatorKind::After,
            validated,
            model_cls,
            &v_preview,
            ec,
        )?
        else {
            return Ok(None);
        };
        validated = after;
    }
    Ok(Some(validated))
}

#[inline]
pub fn set_bit(lo: &mut u64, ovf: &mut Option<Vec<u64>>, idx: usize) {
    if idx < 64 {
        *lo |= 1u64 << idx;
    } else {
        let word = (idx - 64) / 64;
        let bit = (idx - 64) % 64;
        let v = ovf.get_or_insert_with(Vec::new);
        if v.len() <= word {
            v.resize(word + 1, 0);
        }
        v[word] |= 1u64 << bit;
    }
}

#[cfg(test)]
mod tests {
    use super::CapturedVal;

    #[test]
    fn captured_val_iterative_drop_handles_deep_nesting() {
        let mut arr = CapturedVal::Int(1);
        for _ in 0..100_000 {
            arr = CapturedVal::Array(vec![arr]);
        }
        drop(arr);

        let mut obj = CapturedVal::Str(String::from("leaf"));
        for _ in 0..100_000 {
            obj = CapturedVal::Object(vec![(String::from("k"), obj)]);
        }
        drop(obj);
    }

    fn assert_captured_eq(lhs: &CapturedVal, rhs: &CapturedVal) {
        let mut stack = vec![(lhs, rhs)];
        while let Some((a, b)) = stack.pop() {
            match (a, b) {
                (CapturedVal::Null, CapturedVal::Null) => {}
                (CapturedVal::Bool(x), CapturedVal::Bool(y)) => assert_eq!(x, y),
                (CapturedVal::Int(x), CapturedVal::Int(y)) => assert_eq!(x, y),
                (CapturedVal::Uint(x), CapturedVal::Uint(y)) => assert_eq!(x, y),
                (CapturedVal::Float(x), CapturedVal::Float(y)) => {
                    assert_eq!(x.to_bits(), y.to_bits());
                }
                (CapturedVal::NumText(x), CapturedVal::NumText(y)) => assert_eq!(x, y),
                (CapturedVal::Str(x), CapturedVal::Str(y)) => assert_eq!(x, y),
                (CapturedVal::Bytes(x), CapturedVal::Bytes(y)) => assert_eq!(x, y),
                (CapturedVal::Date32(x), CapturedVal::Date32(y)) => assert_eq!(x, y),
                (
                    CapturedVal::Timestamp64 {
                        ticks: t1,
                        tz_id: z1,
                        unit: u1,
                    },
                    CapturedVal::Timestamp64 {
                        ticks: t2,
                        tz_id: z2,
                        unit: u2,
                    },
                ) => {
                    assert_eq!((t1, z1, u1), (t2, z2, u2));
                }
                (CapturedVal::Array(xs), CapturedVal::Array(ys)) => {
                    assert_eq!(xs.len(), ys.len());
                    for (x, y) in xs.iter().zip(ys.iter()).rev() {
                        stack.push((x, y));
                    }
                }
                (CapturedVal::Object(xs), CapturedVal::Object(ys)) => {
                    assert_eq!(xs.len(), ys.len());
                    for ((kx, vx), (ky, vy)) in xs.iter().zip(ys.iter()).rev() {
                        assert_eq!(kx, ky);
                        stack.push((vx, vy));
                    }
                }
                _ => panic!("mismatched CapturedVal variants: {a:?} != {b:?}"),
            }
        }
    }

    #[test]
    fn captured_val_iterative_clone_handles_deep_nesting() {
        // Empty containers at root.
        let empty_arr = CapturedVal::Array(Vec::new());
        assert_captured_eq(&empty_arr, &empty_arr.clone());
        let empty_obj = CapturedVal::Object(Vec::new());
        assert_captured_eq(&empty_obj, &empty_obj.clone());

        // All leaf variants at root.
        let all_leaves = vec![
            CapturedVal::Null,
            CapturedVal::Bool(false),
            CapturedVal::Bool(true),
            CapturedVal::Int(-42),
            CapturedVal::Uint(u64::MAX),
            CapturedVal::Float(3.25),
            CapturedVal::Float(-0.0),
            CapturedVal::Float(f64::NAN),
            CapturedVal::NumText(String::from("123456789012345678901234567890.5")),
            CapturedVal::Str(String::from("hello")),
            CapturedVal::Bytes(vec![0, 1, 2, 255]),
            CapturedVal::Date32(19_723),
            CapturedVal::Timestamp64 {
                ticks: 1_700_000_000_123_456_789,
                tz_id: 2,
                unit: 3,
            },
        ];
        for leaf in &all_leaves {
            assert_captured_eq(leaf, &leaf.clone());
        }

        // Alternating Array/Object tree with nested empty containers, multiple sibling containers,
        // duplicate keys preserving order, and every leaf variant.
        let mixed = CapturedVal::Object(vec![
            (String::from("empty_arr"), CapturedVal::Array(Vec::new())),
            (String::from("empty_obj"), CapturedVal::Object(Vec::new())),
            (
                String::from("siblings"),
                CapturedVal::Array(vec![
                    CapturedVal::Array(Vec::new()),
                    CapturedVal::Object(vec![
                        (String::from("dup"), CapturedVal::Int(1)),
                        (String::from("dup"), CapturedVal::Uint(2)),
                        (
                            String::from("nested"),
                            CapturedVal::Array(vec![
                                CapturedVal::Object(Vec::new()),
                                CapturedVal::Object(vec![
                                    (String::from("n"), CapturedVal::Null),
                                    (String::from("b"), CapturedVal::Bool(true)),
                                    (String::from("f"), CapturedVal::Float(2.5)),
                                    (
                                        String::from("num"),
                                        CapturedVal::NumText(String::from("9e99")),
                                    ),
                                    (String::from("raw"), CapturedVal::Bytes(vec![7, 8, 9])),
                                    (String::from("d"), CapturedVal::Date32(-5)),
                                    (
                                        String::from("ts"),
                                        CapturedVal::Timestamp64 {
                                            ticks: 99,
                                            tz_id: 1,
                                            unit: 2,
                                        },
                                    ),
                                ]),
                            ]),
                        ),
                    ]),
                    CapturedVal::Array(vec![
                        CapturedVal::Str(String::from("a")),
                        CapturedVal::Object(vec![(
                            String::from("inner"),
                            CapturedVal::Array(vec![CapturedVal::Bool(false)]),
                        )]),
                    ]),
                ]),
            ),
            (String::from("leaves"), CapturedVal::Array(all_leaves)),
        ]);
        assert_captured_eq(&mixed, &mixed.clone());

        let mut arr = CapturedVal::Int(42);
        for _ in 0..100_000 {
            arr = CapturedVal::Array(vec![arr]);
        }
        let cloned_arr = arr.clone();
        let mut cur = &cloned_arr;
        for _ in 0..100_000 {
            let CapturedVal::Array(items) = cur else {
                panic!("expected nested array");
            };
            assert_eq!(items.len(), 1);
            cur = &items[0];
        }
        assert!(matches!(cur, CapturedVal::Int(42)));
        drop(cloned_arr);
        drop(arr);

        let mut obj = CapturedVal::Str(String::from("leaf"));
        for i in 0..100_000 {
            obj = CapturedVal::Object(vec![
                (String::from("a"), CapturedVal::Int(i)),
                (String::from("k"), obj),
            ]);
        }
        let cloned_obj = obj.clone();
        let mut cur = &cloned_obj;
        for i in (0..100_000).rev() {
            let CapturedVal::Object(entries) = cur else {
                panic!("expected nested object");
            };
            assert_eq!(entries.len(), 2);
            assert_eq!(entries[0].0, "a");
            assert!(matches!(entries[0].1, CapturedVal::Int(v) if v == i));
            assert_eq!(entries[1].0, "k");
            cur = &entries[1].1;
        }
        assert!(matches!(cur, CapturedVal::Str(s) if s == "leaf"));
        drop(cloned_obj);
        drop(obj);
    }
}
