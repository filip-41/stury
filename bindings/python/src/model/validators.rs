//! Shared scalar parsers, constraint checkers, captured value AST (`CapturedVal`), and
//! validation evaluators for Python objects (`validate_py_value`) and raw/captured inputs
//! (`validate_captured`).

use std::collections::{HashMap, HashSet};

use pyo3::prelude::*;
use pyo3::sync::PyOnceLock;
use pyo3::types::{
    PyBool, PyBytes, PyDict, PyFloat, PyFrozenSet, PyInt, PyList, PySet, PyString, PyTuple,
};
use stury::engine::auto::RegexScratch;
use stury::model::columnar::TimezoneTable;
use stury::model::format_validate::valid_format_name;

use super::errors::{ErrorCollector, LocSegment, py_preview};
use super::hooks::{_CompiledModel, _ModelBase};
use super::plan::{
    CompiledStrConstraints, ModelPlan, PlanNode, PlanNodeId, StructPlan, StructPlanId,
};
use super::spec::{
    AliasStep, DefaultKind, DuplicateMode, ExtraMode, LiteralValue, NumConstraints, PlanConfig,
    SeqConstraints, ValidatorHook, ValidatorKind,
};

static DATETIME_MOD: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static DECIMAL_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static UUID_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static PATH_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static PURE_PATH_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();

pub fn cached_import<'py>(
    py: Python<'py>,
    cell: &PyOnceLock<Py<PyAny>>,
    module: &str,
    attr: Option<&str>,
) -> PyResult<Bound<'py, PyAny>> {
    let obj = cell.get_or_try_init(py, || -> PyResult<Py<PyAny>> {
        let m = py.import(module)?;
        match attr {
            Some(a) => Ok(m.getattr(a)?.unbind()),
            None => Ok(m.unbind().into_any()),
        }
    })?;
    Ok(obj.bind(py).clone())
}

/// Owned, format-agnostic captured value used by `DemandSink` `CaptureMode`, `TreeTape`,
/// `VectorBatch` complex columns, `AliasPath`, `SmartUnion`, and `DiscriminatedUnion`.
#[derive(Debug, Clone)]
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

    /// Converts a [`CapturedVal`] into a native Python object (used before invoking `before`/`wrap`/`plain` hooks).
    pub fn to_py<'py>(&self, py: Python<'py>) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth(py, 0, None)
    }

    /// Converts a [`CapturedVal`] into a native Python object using `tz_table` for named/offset timezones.
    pub fn to_py_with_tz<'py>(
        &self,
        py: Python<'py>,
        tz_table: Option<&TimezoneTable>,
    ) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth(py, 0, tz_table)
    }

    fn to_py_depth<'py>(
        &self,
        py: Python<'py>,
        depth: usize,
        tz_table: Option<&TimezoneTable>,
    ) -> PyResult<Bound<'py, PyAny>> {
        if depth > MAX_MODEL_DEPTH {
            return Err(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
        }
        match self {
            Self::Null => Ok(py.None().into_bound(py)),
            Self::Bool(b) => Ok(PyBool::new(py, *b).to_owned().into_any()),
            Self::Int(n) => Ok(n.into_pyobject(py)?.into_any()),
            Self::Uint(n) => Ok(n.into_pyobject(py)?.into_any()),
            Self::Float(f) => Ok(f.into_pyobject(py)?.into_any()),
            Self::NumText(s) => {
                if !s.contains(['.', 'e', 'E']) {
                    let int_cls = py.get_type::<PyInt>();
                    int_cls.call1((s.as_str(),))
                } else {
                    let f: f64 = s.parse().unwrap_or(f64::NAN);
                    Ok(f.into_pyobject(py)?.into_any())
                }
            }
            Self::Str(s) => Ok(PyString::new(py, s).into_any()),
            Self::Bytes(b) => Ok(PyBytes::new(py, b).into_any()),
            Self::Date32(days) => date32_to_py(py, *days),
            Self::Timestamp64 { ticks, tz_id, unit } => {
                let tz_name = tz_table.and_then(|t| t.resolve(*tz_id));
                ts64_to_py(py, *ticks, *tz_id, *unit, tz_name)
            }
            Self::Array(items) => {
                let list = PyList::empty(py);
                for it in items {
                    list.append(it.to_py_depth(py, depth + 1, tz_table)?)?;
                }
                Ok(list.into_any())
            }
            Self::Object(entries) => {
                let dict = PyDict::new(py);
                for (k, v) in entries {
                    dict.set_item(k.as_str(), v.to_py_depth(py, depth + 1, tz_table)?)?;
                }
                Ok(dict.into_any())
            }
        }
    }
}

/// Converts a `Date32` (days since 1970-01-01) into `datetime.date`.
pub fn date32_to_py<'py>(py: Python<'py>, days: i32) -> PyResult<Bound<'py, PyAny>> {
    let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
    let epoch = dt.getattr("date")?.call1((1970, 1, 1))?;
    let delta = dt.getattr("timedelta")?.call1((days,))?;
    epoch.call_method1("__add__", (delta,))
}

/// Converts a `Timestamp64` into `datetime.datetime` (naive if `tz_id == 0`, UTC if `1`,
/// fixed-offset `datetime.timezone` or `zoneinfo.ZoneInfo` when `tz_id >= 2` and `tz_name` is supplied).
pub fn ts64_to_py<'py>(
    py: Python<'py>,
    ticks: i64,
    tz_id: u16,
    unit: u8,
    tz_name: Option<&str>,
) -> PyResult<Bound<'py, PyAny>> {
    let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
    let us: i128 = match unit {
        0 => i128::from(ticks) * 1_000_000,
        1 => i128::from(ticks) * 1_000,
        2 => i128::from(ticks),
        _ => i128::from(ticks).div_euclid(1_000),
    };
    let days = us.div_euclid(86_400_000_000);
    let rem_us = us.rem_euclid(86_400_000_000);
    let secs = rem_us / 1_000_000;
    let micros = rem_us % 1_000_000;
    let delta = dt.getattr("timedelta")?.call1((days, secs, micros))?;
    let epoch_tz = if tz_id == 0 {
        py.None().into_bound(py)
    } else {
        dt.getattr("timezone")?.getattr("utc")?
    };
    let epoch = dt
        .getattr("datetime")?
        .call1((1970, 1, 1, 0, 0, 0, 0, epoch_tz))?;
    let base = epoch.call_method1("__add__", (delta,))?;
    if tz_id >= 2
        && let Some(name) = tz_name
        && name != "UTC"
    {
        if let Some(offset_secs) = crate::convert::parse_fixed_offset_secs(name) {
            let off_td = dt.getattr("timedelta")?.call1((0, offset_secs))?;
            let tz_obj = dt.getattr("timezone")?.call1((off_td,))?;
            return base.call_method1("astimezone", (tz_obj,));
        }
        let zi = py.import("zoneinfo")?.getattr("ZoneInfo")?.call1((name,))?;
        return base.call_method1("astimezone", (zi,));
    }
    Ok(base)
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

/// Validates string constraints (`strip_whitespace`, `min_len`, `max_len`, `pattern`, `format`).
pub fn check_str_constraints(
    plan: &ModelPlan,
    c: &CompiledStrConstraints,
    raw: &str,
    default_strip: bool,
    scratch: &mut RegexScratch,
    ec: &mut ErrorCollector,
) -> String {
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
    s.to_owned()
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
        if let Some(gt) = c.gt {
            let ok = decimal_from_text(py, &gt.to_string())
                .and_then(|bound| obj.gt(bound))
                .unwrap_or(false);
            if !ok {
                ec.push(
                    "greater_than",
                    format!("Input should be greater than {gt}"),
                    &preview,
                );
            }
        }
        if let Some(ge) = c.ge {
            let ok = decimal_from_text(py, &ge.to_string())
                .and_then(|bound| obj.ge(bound))
                .unwrap_or(false);
            if !ok {
                ec.push(
                    "greater_than_equal",
                    format!("Input should be greater than or equal to {ge}"),
                    &preview,
                );
            }
        }
        if let Some(lt) = c.lt {
            let ok = decimal_from_text(py, &lt.to_string())
                .and_then(|bound| obj.lt(bound))
                .unwrap_or(false);
            if !ok {
                ec.push(
                    "less_than",
                    format!("Input should be less than {lt}"),
                    &preview,
                );
            }
        }
        if let Some(le) = c.le {
            let ok = decimal_from_text(py, &le.to_string())
                .and_then(|bound| obj.le(bound))
                .unwrap_or(false);
            if !ok {
                ec.push(
                    "less_than_equal",
                    format!("Input should be less than or equal to {le}"),
                    &preview,
                );
            }
        }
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

enum WrapStep {
    Base {
        compiled: Py<_CompiledModel>,
        node_id: Option<PlanNodeId>,
        struct_plan_id: Option<StructPlanId>,
        cfg_strict: bool,
        strict_override: Option<bool>,
        ro_dup_override: Option<DuplicateMode>,
        active_struct: Option<StructPlanId>,
        tz_table: Option<TimezoneTable>,
        depth: usize,
        active_py_ids: HashSet<usize>,
        model_name: String,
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
#[pyclass(frozen)]
struct _NodeValidatorHandler {
    step: WrapStep,
}

#[pymethods]
impl _NodeValidatorHandler {
    fn __call__(&self, py: Python<'_>, value: &Bound<'_, PyAny>) -> PyResult<Py<PyAny>> {
        match &self.step {
            WrapStep::Base {
                compiled,
                node_id,
                struct_plan_id,
                cfg_strict,
                strict_override,
                ro_dup_override,
                active_struct,
                tz_table,
                depth,
                active_py_ids,
                model_name,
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
                let res = if let Some(sid) = *struct_plan_id {
                    ctx.depth += 1;
                    let sp = plan.struct_plan(sid);
                    let r = validate_struct_py_body(&mut ctx, sid, sp, value, &mut ec);
                    ctx.depth -= 1;
                    r?
                } else if let Some(nid) = *node_id {
                    validate_py_value(&mut ctx, nid, value, *cfg_strict, &mut ec)?
                } else {
                    Some(value.clone())
                };
                if !ec.is_empty() {
                    return Err(ec.into_py_err(py, model_name));
                }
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
                let cls_b = model_cls.as_ref().map(|c| c.bind(py));
                let handler = next.bind(py);
                call_wrap_hook(py, &func, *takes_cls, cls_b, value, handler).map(Bound::unbind)
            }
        }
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
    let mut next = Py::new(py, _NodeValidatorHandler { step: base })?;
    for &(hook_id, takes_cls) in wrap_hooks[1..].iter().rev() {
        next = Py::new(
            py,
            _NodeValidatorHandler {
                step: WrapStep::Hook {
                    compiled: ctx.compiled.clone().unbind(),
                    hook_id,
                    takes_cls,
                    model_cls: model_cls.map(|c| c.clone().unbind()),
                    next,
                },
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
pub(super) fn absorb_validation_err(py: Python<'_>, err: &PyErr, ec: &mut ErrorCollector) -> bool {
    static VAL_ERR_CLS: PyOnceLock<Py<pyo3::types::PyType>> = PyOnceLock::new();
    let cls_res = VAL_ERR_CLS.get_or_try_init(py, || -> PyResult<Py<pyo3::types::PyType>> {
        let mod_obj = py.import("stury._errors")?;
        let cls = mod_obj.getattr("SturyValidationError")?;
        Ok(cls.cast::<pyo3::types::PyType>()?.clone().unbind())
    });
    let Ok(cls) = cls_res else {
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
pub fn run_validator_hooks<'py>(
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
        let res = match kind_filter {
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
        cur = res;
    }
    Ok(cur)
}

/// Maximum container/object recursion depth across model validation & conversion.
pub const MAX_MODEL_DEPTH: usize = 512;

/// Returns `true` for fatal interpreter exceptions that validators MUST propagate verbatim.
#[inline]
pub fn is_fatal_py_err(py: Python<'_>, err: &PyErr) -> bool {
    err.is_instance_of::<pyo3::exceptions::PyKeyboardInterrupt>(py)
        || err.is_instance_of::<pyo3::exceptions::PySystemExit>(py)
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

/// Shared execution context for one validation call (carries reusable `RegexScratch`).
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
            let is_set = if idx < 64 {
                (fields_set_lo & (1u64 << idx)) != 0
            } else {
                let word = (idx - 64) / 64;
                let bit = (idx - 64) % 64;
                fields_set_ovf
                    .as_deref()
                    .and_then(|w| w.get(word).copied())
                    .is_some_and(|v| (v & (1u64 << bit)) != 0)
            };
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
        let inst = cls.bind(py).call((), Some(&kwargs))?;
        return Ok(Some(inst));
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
        let mut cur = inst;
        for h in sp.model_validators.iter() {
            if h.kind != ValidatorKind::After {
                continue;
            }
            if let Some(func) = ctx.compiled.get().validator(py, h.hook_id) {
                let res = if h.takes_cls {
                    func.bind(py).call1((cls, cur.clone()))
                } else {
                    func.bind(py).call1((cur.clone(),))
                };
                match res {
                    Ok(v) => cur = v,
                    Err(e) if is_fatal_py_err(py, &e) => return Err(e),
                    Err(e) if absorb_validation_err(py, &e, ec) => return Ok(None),
                    Err(e) => {
                        let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                        ec.push("value_error", msg, &py_preview(&cur));
                        return Ok(None);
                    }
                }
            }
        }
        return Ok(Some(cur));
    }
    Ok(Some(inst))
}

/// Fills defaults/factories for unset fields and emits `missing` errors for required fields
/// (skipping fields already present in `seen_bits` so invalid-but-present fields never also emit
/// a spurious `missing` error).
pub fn fill_struct_defaults<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    slots: &mut [Option<Py<PyAny>>],
    seen_bits: Option<(u64, Option<&[u64]>)>,
    ec: &mut ErrorCollector,
) -> PyResult<()> {
    let py = ctx.py;
    for (idx, fp) in sp.fields.iter().enumerate() {
        if slots[idx].is_some() {
            continue;
        }
        let was_seen = seen_bits.is_some_and(|(lo, ovf)| {
            if idx < 64 {
                (lo & (1u64 << idx)) != 0
            } else {
                let word = (idx - 64) / 64;
                let bit = (idx - 64) % 64;
                ovf.and_then(|w| w.get(word).copied())
                    .is_some_and(|v| (v & (1u64 << bit)) != 0)
            }
        });
        if was_seen {
            continue;
        }
        match fp.default {
            DefaultKind::Required => {
                ec.push_field(&fp.name);
                ec.push("missing", "Field required", &sp.name);
                ec.pop();
            }
            DefaultKind::Omit => {}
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

/// Validates a native Python object against `node_id`.
pub fn validate_py_value<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    obj: &Bound<'py, PyAny>,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if ctx.depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum validation nesting depth exceeded",
        ));
    }
    ctx.depth += 1;
    let res = validate_py_value_inner(ctx, node_id, obj, cfg_strict, ec);
    ctx.depth -= 1;
    res
}

fn validate_py_value_inner<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    obj: &Bound<'py, PyAny>,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let node = ctx.plan.node(node_id).clone();
    match node {
        PlanNode::Any => Ok(Some(obj.clone())),
        PlanNode::None => {
            if obj.is_none() {
                Ok(Some(obj.clone()))
            } else {
                ec.push("none_required", "Input should be None", &py_preview(obj));
                Ok(None)
            }
        }
        PlanNode::Bool { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            if obj.is_instance_of::<PyBool>() {
                return Ok(Some(obj.clone()));
            }
            if !is_strict {
                if let Ok(i) = obj.cast::<PyInt>()
                    && let Ok(v) = i.extract::<i64>()
                    && (v == 0 || v == 1)
                {
                    return Ok(Some(PyBool::new(py, v == 1).to_owned().into_any()));
                }
                if let Ok(s) = obj.cast::<PyString>() {
                    let cow = s.to_cow()?;
                    match cow.to_ascii_lowercase().as_str() {
                        "true" | "1" | "yes" | "on" | "t" | "y" => {
                            return Ok(Some(PyBool::new(py, true).to_owned().into_any()));
                        }
                        "false" | "0" | "no" | "off" | "f" | "n" => {
                            return Ok(Some(PyBool::new(py, false).to_owned().into_any()));
                        }
                        _ => {}
                    }
                }
            }
            ec.push(
                "bool_type",
                "Input should be a valid boolean",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Int {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            // Reject `bool` when expecting `int` in strict mode (and check `bool` BEFORE `int`!).
            let res: Option<Bound<'py, PyAny>> = if obj.is_instance_of::<PyBool>() {
                if is_strict {
                    None
                } else {
                    let b = obj.cast::<PyBool>()?.is_true();
                    Some((if b { 1i64 } else { 0i64 }).into_pyobject(py)?.into_any())
                }
            } else if obj.is_instance_of::<PyInt>() {
                Some(obj.clone())
            } else if !is_strict {
                if let Ok(f) = obj.cast::<PyFloat>() {
                    float_to_exact_py_int(py, f.value())
                } else if let Ok(s) = obj.cast::<PyString>() {
                    let t = s.to_cow()?;
                    py.get_type::<PyInt>().call1((t.trim(),)).ok()
                } else {
                    None
                }
            } else {
                None
            };
            let Some(val_obj) = res else {
                ec.push(
                    "int_type",
                    "Input should be a valid integer",
                    &py_preview(obj),
                );
                return Ok(None);
            };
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
                check_num_constraints(&constraints, f, &py_preview(&val_obj), ec);
            }
            Ok(Some(val_obj))
        }
        PlanNode::Float {
            constraints,
            strict,
            allow_inf_nan,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let val: Option<f64> = if obj.is_instance_of::<PyBool>() {
                if is_strict {
                    None
                } else {
                    Some(if obj.cast::<PyBool>()?.is_true() {
                        1.0
                    } else {
                        0.0
                    })
                }
            } else if let Ok(f) = obj.cast::<PyFloat>() {
                Some(f.value())
            } else if obj.is_instance_of::<PyInt>() {
                obj.extract::<f64>().ok()
            } else if !is_strict {
                if let Ok(s) = obj.cast::<PyString>() {
                    s.to_cow()?.trim().parse::<f64>().ok()
                } else {
                    obj.extract::<f64>().ok()
                }
            } else {
                None
            };
            let Some(v) = val else {
                ec.push(
                    "float_type",
                    "Input should be a valid number",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            if !v.is_finite() && !allow_nonfin {
                ec.push(
                    "finite_number",
                    "Input should be a finite number",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            check_num_constraints(&constraints, v, &py_preview(obj), ec);
            Ok(Some(v.into_pyobject(py)?.into_any()))
        }
        PlanNode::Str {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let raw: Option<String> = if let Ok(s) = obj.cast::<PyString>() {
                Some(s.to_cow()?.into_owned())
            } else if !is_strict
                && ctx.active_config().coerce_numbers_to_str
                && (obj.is_instance_of::<PyInt>() && !obj.is_instance_of::<PyBool>()
                    || obj.is_instance_of::<PyFloat>())
            {
                Some(obj.str()?.to_cow()?.into_owned())
            } else if !is_strict && let Ok(b) = obj.cast::<PyBytes>() {
                std::str::from_utf8(b.as_bytes()).ok().map(str::to_owned)
            } else {
                None
            };
            let Some(r) = raw else {
                ec.push(
                    "string_type",
                    "Input should be a valid string",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            let cleaned = check_str_constraints(
                ctx.plan,
                &constraints,
                &r,
                ctx.active_config().str_strip_whitespace,
                &mut ctx.scratch,
                ec,
            );
            Ok(Some(PyString::new(py, &cleaned).into_any()))
        }
        PlanNode::Bytes {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let out: Option<Bound<'py, PyBytes>> = if let Ok(b) = obj.cast::<PyBytes>() {
                Some(b.clone())
            } else if !is_strict {
                if let Ok(s) = obj.cast::<PyString>() {
                    Some(PyBytes::new(py, s.to_cow()?.as_bytes()))
                } else if let Ok(ba) = obj.cast::<pyo3::types::PyByteArray>() {
                    Some(PyBytes::new(py, &ba.to_vec()))
                } else {
                    None
                }
            } else {
                None
            };
            let Some(b) = out else {
                ec.push(
                    "bytes_type",
                    "Input should be a valid bytes",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            check_seq_constraints(&constraints, b.len()?, &py_preview(obj), ec);
            Ok(Some(b.into_any()))
        }
        PlanNode::Decimal {
            constraints,
            max_digits,
            decimal_places,
            allow_inf_nan,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let dec_cls = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))?;
            let dec_obj = if obj.is_instance(&dec_cls)? {
                obj.clone()
            } else if !is_strict && !obj.is_instance_of::<PyBool>() {
                if obj.is_instance_of::<PyInt>()
                    || obj.is_instance_of::<PyString>()
                    || obj.is_instance_of::<PyFloat>()
                {
                    let s = obj.str()?;
                    match dec_cls.call1((s,)) {
                        Ok(d) => d,
                        Err(_) => {
                            ec.push(
                                "decimal_parsing",
                                "Input should be a valid decimal",
                                &py_preview(obj),
                            );
                            return Ok(None);
                        }
                    }
                } else {
                    ec.push(
                        "decimal_type",
                        "Input should be a valid decimal",
                        &py_preview(obj),
                    );
                    return Ok(None);
                }
            } else {
                ec.push(
                    "decimal_type",
                    "Input should be a valid decimal",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            check_decimal_constraints(
                &dec_obj,
                &constraints,
                max_digits,
                decimal_places,
                allow_nonfin,
                ec,
            );
            Ok(Some(dec_obj))
        }
        PlanNode::Date { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
            let dt_cls = dt.getattr("datetime")?;
            let date_cls = dt.getattr("date")?;
            // Check `datetime` BEFORE `date`!
            if obj.is_instance(&dt_cls)? {
                if is_strict {
                    ec.push(
                        "date_type",
                        "Input should be a valid date",
                        &py_preview(obj),
                    );
                    return Ok(None);
                }
                return Ok(Some(obj.call_method0("date")?));
            }
            if obj.is_instance(&date_cls)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict && let Ok(s) = obj.cast::<PyString>() {
                match parse_date_py(py, &s.to_cow()?) {
                    Ok(d) => return Ok(Some(d)),
                    Err(m) => {
                        ec.push("date_from_datetime_parsing", m, &py_preview(obj));
                        return Ok(None);
                    }
                }
            }
            ec.push(
                "date_type",
                "Input should be a valid date",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::DateTime { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
            let dt_cls = dt.getattr("datetime")?;
            if obj.is_instance(&dt_cls)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict && let Ok(s) = obj.cast::<PyString>() {
                match parse_datetime_py(py, &s.to_cow()?) {
                    Ok(d) => return Ok(Some(d)),
                    Err(m) => {
                        ec.push("datetime_from_date_parsing", m, &py_preview(obj));
                        return Ok(None);
                    }
                }
            }
            ec.push(
                "datetime_type",
                "Input should be a valid datetime",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Time { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
            let time_cls = dt.getattr("time")?;
            if obj.is_instance(&time_cls)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict && let Ok(s) = obj.cast::<PyString>() {
                match parse_time_py(py, &s.to_cow()?) {
                    Ok(t) => return Ok(Some(t)),
                    Err(m) => {
                        ec.push("time_parsing", m, &py_preview(obj));
                        return Ok(None);
                    }
                }
            }
            ec.push(
                "time_type",
                "Input should be a valid time",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::TimeDelta { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
            let td_cls = dt.getattr("timedelta")?;
            if obj.is_instance(&td_cls)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict {
                if let Ok(s) = obj.cast::<PyString>() {
                    match parse_timedelta_str(py, &s.to_cow()?) {
                        Ok(td) => return Ok(Some(td)),
                        Err(m) => {
                            ec.push("time_delta_parsing", m, &py_preview(obj));
                            return Ok(None);
                        }
                    }
                }
                if !obj.is_instance_of::<PyBool>()
                    && (obj.is_instance_of::<PyInt>() || obj.is_instance_of::<PyFloat>())
                {
                    let td = obj
                        .extract::<f64>()
                        .ok()
                        .filter(|secs| secs.is_finite())
                        .and_then(|secs| td_cls.call1((0, secs)).ok());
                    return match td {
                        Some(td) => Ok(Some(td)),
                        None => {
                            ec.push(
                                "time_delta_parsing",
                                "Input should be a valid duration",
                                &py_preview(obj),
                            );
                            Ok(None)
                        }
                    };
                }
            }
            ec.push(
                "time_delta_type",
                "Input should be a valid timedelta",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Uuid { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let cls = cached_import(py, &UUID_CLS, "uuid", Some("UUID"))?;
            if obj.is_instance(&cls)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict && let Ok(s) = obj.cast::<PyString>() {
                match parse_uuid_py(py, &s.to_cow()?) {
                    Ok(u) => return Ok(Some(u)),
                    Err(m) => {
                        ec.push("uuid_parsing", m, &py_preview(obj));
                        return Ok(None);
                    }
                }
            }
            ec.push(
                "uuid_type",
                "Input should be a valid UUID",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Path { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let pure = cached_import(py, &PURE_PATH_CLS, "pathlib", Some("PurePath"))?;
            if obj.is_instance(&pure)? {
                return Ok(Some(obj.clone()));
            }
            if !is_strict && let Ok(s) = obj.cast::<PyString>() {
                match parse_path_py(py, &s.to_cow()?) {
                    Ok(p) => return Ok(Some(p)),
                    Err(m) => {
                        ec.push("path_type", m, &py_preview(obj));
                        return Ok(None);
                    }
                }
            }
            ec.push(
                "path_type",
                "Input should be a valid path",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Literal(values) => {
            for lv in values.iter() {
                if py_matches_literal(obj, lv) {
                    return Ok(Some(obj.clone()));
                }
            }
            ec.push(
                "literal_error",
                "Input does not match allowed literal values",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Enum { enum_id, .. } => {
            let Some(enum_cls) = ctx.compiled.get().enum_class(py, enum_id) else {
                ec.push("enum", "Missing enum class", &py_preview(obj));
                return Ok(None);
            };
            let ec_b = enum_cls.bind(py);
            if obj.is_instance(ec_b)? {
                return Ok(Some(obj.clone()));
            }
            match ec_b.call1((obj,)) {
                Ok(v) => Ok(Some(v)),
                Err(_) => {
                    ec.push(
                        "enum",
                        "Input should be a valid enum member",
                        &py_preview(obj),
                    );
                    Ok(None)
                }
            }
        }
        PlanNode::List { item, constraints } => {
            let Some(seq_iter) = try_py_seq(obj) else {
                ec.push(
                    "list_type",
                    "Input should be a valid list",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            let ptr_id = obj.as_ptr() as usize;
            if !ctx.active_py_ids.insert(ptr_id) {
                ec.push(
                    "recursion_loop",
                    "Circular reference detected",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            let seen_len = seq_iter.len();
            let out = PyList::empty(py);
            let res = (|| -> PyResult<()> {
                for (i, elem) in seq_iter.into_iter().enumerate() {
                    ec.push_index(i);
                    let item_res = validate_py_value(ctx, item, &elem, cfg_strict, ec);
                    ec.pop();
                    if let Some(v) = item_res? {
                        out.append(v)?;
                    }
                }
                Ok(())
            })();
            ctx.active_py_ids.remove(&ptr_id);
            res?;
            check_seq_constraints(&constraints, seen_len, &py_preview(obj), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Set { item, constraints } => {
            let Some(seq_iter) = try_py_seq_or_set(obj) else {
                ec.push("set_type", "Input should be a valid set", &py_preview(obj));
                return Ok(None);
            };
            let ptr_id = obj.as_ptr() as usize;
            if !ctx.active_py_ids.insert(ptr_id) {
                ec.push(
                    "recursion_loop",
                    "Circular reference detected",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            let out = PySet::empty(py)?;
            let res = (|| -> PyResult<()> {
                for (i, elem) in seq_iter.into_iter().enumerate() {
                    ec.push_index(i);
                    let item_res = validate_py_value(ctx, item, &elem, cfg_strict, ec);
                    ec.pop();
                    if let Some(v) = item_res? {
                        out.add(v)?;
                    }
                }
                Ok(())
            })();
            ctx.active_py_ids.remove(&ptr_id);
            res?;
            check_seq_constraints(&constraints, out.len(), &py_preview(obj), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::FrozenSet { item, constraints } => {
            let Some(seq_iter) = try_py_seq_or_set(obj) else {
                ec.push(
                    "frozen_set_type",
                    "Input should be a valid frozenset",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            let ptr_id = obj.as_ptr() as usize;
            if !ctx.active_py_ids.insert(ptr_id) {
                ec.push(
                    "recursion_loop",
                    "Circular reference detected",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            let mut elems = Vec::new();
            let res = (|| -> PyResult<()> {
                for (i, elem) in seq_iter.into_iter().enumerate() {
                    ec.push_index(i);
                    let item_res = validate_py_value(ctx, item, &elem, cfg_strict, ec);
                    ec.pop();
                    if let Some(v) = item_res? {
                        elems.push(v);
                    }
                }
                Ok(())
            })();
            ctx.active_py_ids.remove(&ptr_id);
            res?;
            let out = PyFrozenSet::new(py, &elems)?;
            check_seq_constraints(&constraints, out.len(), &py_preview(obj), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Tuple {
            items,
            variadic,
            constraints,
        } => {
            let Some(seq_elems) = try_py_seq(obj) else {
                ec.push(
                    "tuple_type",
                    "Input should be a valid tuple",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            let ptr_id = obj.as_ptr() as usize;
            if !ctx.active_py_ids.insert(ptr_id) {
                ec.push(
                    "recursion_loop",
                    "Circular reference detected",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            let mut out = Vec::with_capacity(seq_elems.len());
            let res = (|| -> PyResult<()> {
                if variadic {
                    let elem_node = items.first().copied().unwrap_or(0);
                    for (i, el) in seq_elems.iter().enumerate() {
                        ec.push_index(i);
                        let item_res = validate_py_value(ctx, elem_node, el, cfg_strict, ec);
                        ec.pop();
                        if let Some(v) = item_res? {
                            out.push(v);
                        }
                    }
                    check_seq_constraints(&constraints, seq_elems.len(), &py_preview(obj), ec);
                } else {
                    if seq_elems.len() != items.len() {
                        ec.push(
                            "tuple_length",
                            format!(
                                "Tuple should have {} items, got {}",
                                items.len(),
                                seq_elems.len()
                            ),
                            &py_preview(obj),
                        );
                    }
                    for (i, &arm) in items.iter().enumerate() {
                        if let Some(el) = seq_elems.get(i) {
                            ec.push_index(i);
                            let item_res = validate_py_value(ctx, arm, el, cfg_strict, ec);
                            ec.pop();
                            if let Some(v) = item_res? {
                                out.push(v);
                            }
                        }
                    }
                }
                Ok(())
            })();
            ctx.active_py_ids.remove(&ptr_id);
            res?;
            Ok(Some(PyTuple::new(py, &out)?.into_any()))
        }
        PlanNode::Dict {
            key,
            value,
            constraints,
        } => {
            let Ok(dict) = obj.cast::<PyDict>() else {
                ec.push(
                    "dict_type",
                    "Input should be a valid dictionary",
                    &py_preview(obj),
                );
                return Ok(None);
            };
            let ptr_id = dict.as_ptr() as usize;
            if !ctx.active_py_ids.insert(ptr_id) {
                ec.push(
                    "recursion_loop",
                    "Circular reference detected",
                    &py_preview(obj),
                );
                return Ok(None);
            }
            let out = PyDict::new(py);
            let res = (|| -> PyResult<()> {
                for (k, v) in dict.iter() {
                    let k_str = k.str().map(|s| s.to_string()).unwrap_or_default();
                    ec.push_field(&k_str);
                    let kv = validate_py_value(ctx, key, &k, cfg_strict, ec);
                    let vv = match kv {
                        Ok(ko) => {
                            validate_py_value(ctx, value, &v, cfg_strict, ec).map(|vo| (ko, vo))
                        }
                        Err(e) => Err(e),
                    };
                    ec.pop();
                    if let (Some(ko), Some(vo)) = vv? {
                        out.set_item(ko, vo)?;
                    }
                }
                Ok(())
            })();
            ctx.active_py_ids.remove(&ptr_id);
            res?;
            check_seq_constraints(&constraints, out.len(), &py_preview(obj), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Union(arms) => {
            // SmartUnion: run exact/strict match first; only run lax coercion when effective mode is not strict.
            let prev_strict = ctx.strict_override;
            let eff_strict = prev_strict.unwrap_or(cfg_strict);
            ctx.strict_override = Some(true);
            for &arm in arms.iter() {
                let mut arm_ec = ErrorCollector::new();
                if let Some(v) = validate_py_value(ctx, arm, obj, cfg_strict, &mut arm_ec)?
                    && arm_ec.is_empty()
                {
                    ctx.strict_override = prev_strict;
                    return Ok(Some(v));
                }
            }
            if !eff_strict {
                ctx.strict_override = prev_strict;
                for &arm in arms.iter() {
                    let mut arm_ec = ErrorCollector::new();
                    if let Some(v) = validate_py_value(ctx, arm, obj, false, &mut arm_ec)?
                        && arm_ec.is_empty()
                    {
                        ctx.strict_override = prev_strict;
                        return Ok(Some(v));
                    }
                }
            }
            ctx.strict_override = prev_strict;
            ec.push(
                "union_tag_invalid",
                "Input did not match any union variant",
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::DiscriminatedUnion {
            discriminator,
            variants,
        } => {
            let tag_obj: Option<Bound<'py, PyAny>> = if let Ok(d) = obj.cast::<PyDict>() {
                d.get_item(discriminator.as_ref())?
            } else if obj.is_instance_of::<_ModelBase>() {
                obj.getattr(discriminator.as_ref()).ok()
            } else {
                None
            };
            let tag: Option<String> = match tag_obj {
                Some(v) => {
                    if let Ok(b) = v.cast::<PyBool>() {
                        Some(if b.is_true() { "true" } else { "false" }.to_owned())
                    } else {
                        Some(v.str()?.to_string())
                    }
                }
                None => None,
            };
            let Some(tag_s) = tag else {
                ec.push(
                    "union_tag_not_found",
                    format!("Unable to extract discriminator '{discriminator}'"),
                    &py_preview(obj),
                );
                return Ok(None);
            };
            for (k, arm) in variants.iter() {
                if k.as_ref() == tag_s {
                    return validate_py_value(ctx, *arm, obj, cfg_strict, ec);
                }
            }
            ec.push(
                "union_tag_invalid",
                format!("Input tag '{tag_s}' does not match any discriminated union variant"),
                &py_preview(obj),
            );
            Ok(None)
        }
        PlanNode::Struct(sid) => {
            let sp = ctx.plan.struct_plan(sid).clone();
            validate_struct_py(ctx, sid, &sp, obj, ec)
        }
    }
}

fn validate_struct_py<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    obj: &Bound<'py, PyAny>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let model_cls = sp
        .class_id
        .and_then(|cid| ctx.compiled.get().model_class(py, cid));
    let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));

    // Reuse already-validated `_ModelBase` instance of the exact target class when no pre-validators.
    if let Some(cls_b) = model_cls_b
        && !sp.has_pre_or_wrap_model_validator
        && obj.is_instance(cls_b)?
    {
        return Ok(Some(obj.clone()));
    }

    let mut cur = obj.clone();
    if sp
        .model_validators
        .iter()
        .any(|h| h.kind == ValidatorKind::Plain)
    {
        return match run_validator_hooks(
            py,
            ctx.compiled,
            &sp.model_validators,
            ValidatorKind::Plain,
            cur,
            model_cls_b,
        ) {
            Ok(v) => Ok(Some(v)),
            Err(e) if is_fatal_py_err(py, &e) => Err(e),
            Err(e) if absorb_validation_err(py, &e, ec) => Ok(None),
            Err(e) => {
                let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                ec.push("value_error", msg, &py_preview(obj));
                Ok(None)
            }
        };
    }
    if sp.has_pre_or_wrap_model_validator {
        if sp
            .model_validators
            .iter()
            .any(|h| h.kind == ValidatorKind::Before)
        {
            cur = match run_validator_hooks(
                py,
                ctx.compiled,
                &sp.model_validators,
                ValidatorKind::Before,
                cur,
                model_cls_b,
            ) {
                Ok(v) => v,
                Err(e) if is_fatal_py_err(py, &e) => return Err(e),
                Err(e) if absorb_validation_err(py, &e, ec) => return Ok(None),
                Err(e) => {
                    let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                    ec.push("value_error", msg, &py_preview(obj));
                    return Ok(None);
                }
            };
        }
        if sp
            .model_validators
            .iter()
            .any(|h| h.kind == ValidatorKind::Wrap)
        {
            let base = WrapStep::Base {
                compiled: ctx.compiled.clone().unbind(),
                node_id: None,
                struct_plan_id: Some(sid),
                cfg_strict: sp.config.strict,
                strict_override: ctx.strict_override,
                ro_dup_override: ctx.ro_dup_override,
                active_struct: Some(sid),
                tz_table: ctx.tz_table.cloned(),
                depth: ctx.depth,
                active_py_ids: ctx.active_py_ids.clone(),
                model_name: sp.name.as_ref().to_owned(),
            };
            return match run_wrap_validator_hooks(ctx, &sp.model_validators, cur, model_cls_b, base)
            {
                Ok(v) => Ok(Some(v)),
                Err(e) if is_fatal_py_err(py, &e) => Err(e),
                Err(e) if absorb_validation_err(py, &e, ec) => Ok(None),
                Err(e) => {
                    let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                    ec.push("value_error", msg, &py_preview(obj));
                    Ok(None)
                }
            };
        }
    }

    validate_struct_py_body(ctx, sid, sp, &cur, ec)
}

fn validate_struct_py_body<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    obj: &Bound<'py, PyAny>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let model_cls = sp
        .class_id
        .and_then(|cid| ctx.compiled.get().model_class(py, cid));
    let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));
    let cur = obj;

    let Ok(dict) = cur.cast::<PyDict>() else {
        ec.push(
            "model_type",
            format!(
                "Input should be a valid dictionary or instance of {}",
                sp.name
            ),
            &py_preview(cur),
        );
        return Ok(None);
    };

    let ptr_id = dict.as_ptr() as usize;
    if !ctx.active_py_ids.insert(ptr_id) {
        ec.push(
            "recursion_loop",
            "Circular reference detected",
            &py_preview(cur),
        );
        return Ok(None);
    }

    let nfields = sp.fields.len();
    let mut slots: Vec<Option<Py<PyAny>>> = (0..nfields).map(|_| None).collect();
    let mut field_errs: Vec<Option<ErrorCollector>> = (0..nfields).map(|_| None).collect();
    let mut best_prio: Vec<u8> = vec![u8::MAX; nfields];
    let mut fields_set_lo = 0u64;
    let mut fields_set_ovf: Option<Vec<u64>> = None;
    let mut extra_dict: Option<Bound<'py, PyDict>> = None;
    let kt = ctx.plan.key_table(sp.key_table_id);
    let eff_dup = ctx.effective_dup_mode(sp.config.duplicate_keys);
    let prev_active_struct = ctx.active_struct;
    ctx.active_struct = Some(sid);

    let loop_res = (|| -> PyResult<()> {
        for (k_any, v) in dict.iter() {
            let Ok(ks) = k_any.cast::<PyString>() else {
                ec.push(
                    "string_type",
                    "Object keys must be strings",
                    &py_preview(&k_any),
                );
                continue;
            };
            let key_cow = ks.to_cow()?;
            if let Some(km) = kt.lookup(key_cow.as_bytes()) {
                if km.has_direct_field() {
                    let fi = km.field_idx as usize;
                    let should_take = match eff_dup {
                        DuplicateMode::Last => km.priority <= best_prio[fi],
                        DuplicateMode::First => {
                            best_prio[fi] == u8::MAX || km.priority < best_prio[fi]
                        }
                        DuplicateMode::Refuse => {
                            if best_prio[fi] != u8::MAX && km.priority == best_prio[fi] {
                                ec.push_field(&sp.fields[fi].name);
                                ec.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{key_cow}'"),
                                    &key_cow,
                                );
                                ec.pop();
                                false
                            } else {
                                km.priority <= best_prio[fi]
                            }
                        }
                    };
                    if should_take {
                        set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                        let fp = &sp.fields[fi];
                        let mut f_ec = ErrorCollector::new();
                        if let Some(validated) =
                            validate_field_py(ctx, sp, fp, &v, model_cls_b, &mut f_ec)?
                        {
                            slots[fi] = Some(validated.unbind());
                            best_prio[fi] = km.priority;
                            field_errs[fi] = (!f_ec.is_empty()).then_some(f_ec);
                        } else {
                            slots[fi] = None;
                            best_prio[fi] = km.priority;
                            field_errs[fi] = (!f_ec.is_empty()).then_some(f_ec);
                        }
                    }
                }
                if km.is_alias_path_prefix {
                    let grp = &sp.alias_groups[km.alias_group_idx as usize];
                    for tgt in grp.targets.iter() {
                        if let Some(extracted) = follow_py_alias_path(&v, &tgt.rest) {
                            let fi = tgt.field_idx as usize;
                            let should_take = match eff_dup {
                                DuplicateMode::Last => tgt.priority <= best_prio[fi],
                                DuplicateMode::First => {
                                    best_prio[fi] == u8::MAX || tgt.priority < best_prio[fi]
                                }
                                DuplicateMode::Refuse => {
                                    if best_prio[fi] != u8::MAX && tgt.priority == best_prio[fi] {
                                        ec.push_field(&sp.fields[fi].name);
                                        ec.push(
                                            "duplicate_key",
                                            format!("Duplicate key '{key_cow}'"),
                                            &key_cow,
                                        );
                                        ec.pop();
                                        false
                                    } else {
                                        tgt.priority <= best_prio[fi]
                                    }
                                }
                            };
                            if should_take {
                                set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                                let fp = &sp.fields[fi];
                                let mut f_ec = ErrorCollector::new();
                                if let Some(validated) = validate_field_py(
                                    ctx,
                                    sp,
                                    fp,
                                    &extracted,
                                    model_cls_b,
                                    &mut f_ec,
                                )? {
                                    slots[fi] = Some(validated.unbind());
                                    best_prio[fi] = tgt.priority;
                                    field_errs[fi] = (!f_ec.is_empty()).then_some(f_ec);
                                } else {
                                    slots[fi] = None;
                                    best_prio[fi] = tgt.priority;
                                    field_errs[fi] = (!f_ec.is_empty()).then_some(f_ec);
                                }
                            }
                        }
                    }
                }
            } else {
                match sp.config.extra {
                    ExtraMode::Ignore => {}
                    ExtraMode::Forbid => {
                        ec.push_field(&key_cow);
                        ec.push(
                            "extra_forbidden",
                            "Extra inputs are not permitted",
                            &py_preview(&v),
                        );
                        ec.pop();
                    }
                    ExtraMode::Allow => {
                        let ed = extra_dict.get_or_insert_with(|| PyDict::new(py));
                        ed.set_item(key_cow.as_ref(), v)?;
                    }
                }
            }
        }
        Ok(())
    })();
    ctx.active_struct = prev_active_struct;
    ctx.active_py_ids.remove(&ptr_id);
    loop_res?;

    for (fi, fe_opt) in field_errs.into_iter().enumerate() {
        if let Some(fe) = fe_opt {
            ec.push_field(&sp.fields[fi].name);
            ec.extend_prefixed(fe);
            ec.pop();
        }
    }

    fill_struct_defaults(
        ctx,
        sp,
        &mut slots,
        Some((fields_set_lo, fields_set_ovf.as_deref())),
        ec,
    )?;
    if !ec.is_empty() {
        return Ok(None);
    }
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

pub fn validate_field_val_py_helper<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    fp: &super::plan::FieldPlan,
    raw: &Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    validate_field_py(ctx, sp, fp, raw, model_cls, ec)
}

fn validate_field_py<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sp: &StructPlan,
    fp: &super::plan::FieldPlan,
    raw: &Bound<'py, PyAny>,
    model_cls: Option<&Bound<'py, PyAny>>,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    if fp.validators.iter().any(|h| h.kind == ValidatorKind::Plain) {
        return match run_validator_hooks(
            py,
            ctx.compiled,
            &fp.validators,
            ValidatorKind::Plain,
            raw.clone(),
            model_cls,
        ) {
            Ok(v) => Ok(Some(v)),
            Err(e) if is_fatal_py_err(py, &e) => Err(e),
            Err(e) if absorb_validation_err(py, &e, ec) => Ok(None),
            Err(e) => {
                let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                ec.push("value_error", msg, &py_preview(raw));
                Ok(None)
            }
        };
    }
    let mut cur = raw.clone();
    if fp.has_pre_or_wrap_validator
        && fp
            .validators
            .iter()
            .any(|h| h.kind == ValidatorKind::Before)
    {
        cur = match run_validator_hooks(
            py,
            ctx.compiled,
            &fp.validators,
            ValidatorKind::Before,
            cur,
            model_cls,
        ) {
            Ok(v) => v,
            Err(e) if is_fatal_py_err(py, &e) => return Err(e),
            Err(e) if absorb_validation_err(py, &e, ec) => return Ok(None),
            Err(e) => {
                let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                ec.push("value_error", msg, &py_preview(raw));
                return Ok(None);
            }
        };
    }
    let errs_before = ec.error_count();
    let mut validated = if fp.validators.iter().any(|h| h.kind == ValidatorKind::Wrap) {
        let base = WrapStep::Base {
            compiled: ctx.compiled.clone().unbind(),
            node_id: Some(fp.node),
            struct_plan_id: None,
            cfg_strict: sp.config.strict,
            strict_override: ctx.strict_override,
            ro_dup_override: ctx.ro_dup_override,
            active_struct: ctx.active_struct,
            tz_table: ctx.tz_table.cloned(),
            depth: ctx.depth,
            active_py_ids: ctx.active_py_ids.clone(),
            model_name: sp.name.as_ref().to_owned(),
        };
        match run_wrap_validator_hooks(ctx, &fp.validators, cur, model_cls, base) {
            Ok(v) => v,
            Err(e) if is_fatal_py_err(py, &e) => return Err(e),
            Err(e) if absorb_validation_err(py, &e, ec) => return Ok(None),
            Err(e) => {
                let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                ec.push("value_error", msg, &py_preview(raw));
                return Ok(None);
            }
        }
    } else {
        let Some(v) = validate_py_value(ctx, fp.node, &cur, sp.config.strict, ec)? else {
            return Ok(None);
        };
        v
    };
    if ec.error_count() == errs_before
        && fp.has_validators
        && fp.validators.iter().any(|h| h.kind == ValidatorKind::After)
    {
        let preview = py_preview(&validated);
        validated = match run_validator_hooks(
            py,
            ctx.compiled,
            &fp.validators,
            ValidatorKind::After,
            validated,
            model_cls,
        ) {
            Ok(v) => v,
            Err(e) if is_fatal_py_err(py, &e) => return Err(e),
            Err(e) if absorb_validation_err(py, &e, ec) => return Ok(None),
            Err(e) => {
                let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                ec.push("value_error", msg, &preview);
                return Ok(None);
            }
        };
    }
    Ok(Some(validated))
}

fn follow_py_alias_path<'py>(
    root: &Bound<'py, PyAny>,
    rest: &[AliasStep],
) -> Option<Bound<'py, PyAny>> {
    let mut cur = root.clone();
    for step in rest {
        match step {
            AliasStep::Key(k) => {
                let d = cur.cast::<PyDict>().ok()?;
                cur = d.get_item(k.as_str()).ok()??;
            }
            AliasStep::Index(i) => {
                if let Ok(list) = cur.cast::<PyList>() {
                    cur = list.get_item(*i).ok()?;
                } else if let Ok(tup) = cur.cast::<PyTuple>() {
                    cur = tup.get_item(*i).ok()?;
                } else {
                    return None;
                }
            }
        }
    }
    Some(cur)
}

/// Validates a [`CapturedVal`] against `node_id` (used by `CaptureMode`, `TreeTape`, and
/// `VectorBatch` complex/outlier paths).
pub fn validate_captured<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    val: &CapturedVal,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    if ctx.depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum validation nesting depth exceeded",
        ));
    }
    ctx.depth += 1;
    let res = validate_captured_inner(ctx, node_id, val, cfg_strict, ec);
    ctx.depth -= 1;
    res
}

fn validate_captured_inner<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    node_id: PlanNodeId,
    val: &CapturedVal,
    cfg_strict: bool,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let node = ctx.plan.node(node_id).clone();
    match node {
        PlanNode::Any => Ok(Some(val.to_py_with_tz(py, ctx.tz_table)?)),
        PlanNode::None => {
            if matches!(val, CapturedVal::Null) {
                Ok(Some(py.None().into_bound(py)))
            } else {
                ec.push("none_required", "Input should be None", &val.preview());
                Ok(None)
            }
        }
        PlanNode::Bool { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            match val {
                CapturedVal::Bool(b) => Ok(Some(PyBool::new(py, *b).to_owned().into_any())),
                CapturedVal::Int(n) if !is_strict && (*n == 0 || *n == 1) => {
                    Ok(Some(PyBool::new(py, *n == 1).to_owned().into_any()))
                }
                CapturedVal::Str(s) if !is_strict => match s.to_ascii_lowercase().as_str() {
                    "true" | "1" | "yes" | "on" | "t" | "y" => {
                        Ok(Some(PyBool::new(py, true).to_owned().into_any()))
                    }
                    "false" | "0" | "no" | "off" | "f" | "n" => {
                        Ok(Some(PyBool::new(py, false).to_owned().into_any()))
                    }
                    _ => {
                        ec.push(
                            "bool_type",
                            "Input should be a valid boolean",
                            &val.preview(),
                        );
                        Ok(None)
                    }
                },
                _ => {
                    ec.push(
                        "bool_type",
                        "Input should be a valid boolean",
                        &val.preview(),
                    );
                    Ok(None)
                }
            }
        }
        PlanNode::Int {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let out = match val {
                CapturedVal::Int(n) => Some((*n).into_pyobject(py)?.into_any()),
                CapturedVal::Uint(n) => Some((*n).into_pyobject(py)?.into_any()),
                CapturedVal::NumText(s) if !s.contains(['.', 'e', 'E']) => {
                    py.get_type::<PyInt>().call1((s.as_str(),)).ok()
                }
                CapturedVal::NumText(s) if !is_strict => s
                    .parse::<f64>()
                    .ok()
                    .and_then(|f| float_to_exact_py_int(py, f)),
                CapturedVal::Float(f) if !is_strict => float_to_exact_py_int(py, *f),
                CapturedVal::Bool(b) if !is_strict => {
                    Some((if *b { 1i64 } else { 0i64 }).into_pyobject(py)?.into_any())
                }
                CapturedVal::Str(s) if !is_strict => py.get_type::<PyInt>().call1((s.trim(),)).ok(),
                _ => None,
            };
            let Some(v) = out else {
                ec.push(
                    "int_type",
                    "Input should be a valid integer",
                    &val.preview(),
                );
                return Ok(None);
            };
            if constraints.gt.is_some()
                || constraints.ge.is_some()
                || constraints.lt.is_some()
                || constraints.le.is_some()
                || constraints.multiple_of.is_some()
            {
                let f = v.extract::<f64>().unwrap_or_else(|_| {
                    if v.lt(0).unwrap_or(false) {
                        f64::NEG_INFINITY
                    } else {
                        f64::INFINITY
                    }
                });
                check_num_constraints(&constraints, f, &val.preview(), ec);
            }
            Ok(Some(v))
        }
        PlanNode::Float {
            constraints,
            strict,
            allow_inf_nan,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let out = match val {
                CapturedVal::Float(f) => Some(*f),
                CapturedVal::Int(n) => Some(*n as f64),
                CapturedVal::Uint(n) => Some(*n as f64),
                CapturedVal::NumText(s) => s.parse::<f64>().ok(),
                CapturedVal::Bool(b) if !is_strict => Some(if *b { 1.0 } else { 0.0 }),
                CapturedVal::Str(s) if !is_strict => s.trim().parse::<f64>().ok(),
                _ => None,
            };
            let Some(f) = out else {
                ec.push(
                    "float_type",
                    "Input should be a valid number",
                    &val.preview(),
                );
                return Ok(None);
            };
            if !f.is_finite() && !allow_nonfin {
                ec.push(
                    "finite_number",
                    "Input should be a finite number",
                    &val.preview(),
                );
                return Ok(None);
            }
            check_num_constraints(&constraints, f, &val.preview(), ec);
            Ok(Some(f.into_pyobject(py)?.into_any()))
        }
        PlanNode::Str {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let raw = match val {
                CapturedVal::Str(s) => Some(s.clone()),
                CapturedVal::Int(n) if !is_strict && ctx.active_config().coerce_numbers_to_str => {
                    Some(n.to_string())
                }
                CapturedVal::Uint(n) if !is_strict && ctx.active_config().coerce_numbers_to_str => {
                    Some(n.to_string())
                }
                CapturedVal::Float(f)
                    if !is_strict && ctx.active_config().coerce_numbers_to_str =>
                {
                    Some(f.to_string())
                }
                CapturedVal::NumText(s)
                    if !is_strict && ctx.active_config().coerce_numbers_to_str =>
                {
                    Some(s.clone())
                }
                CapturedVal::Bytes(b) if !is_strict => {
                    std::str::from_utf8(b).ok().map(str::to_owned)
                }
                _ => None,
            };
            let Some(r) = raw else {
                ec.push(
                    "string_type",
                    "Input should be a valid string",
                    &val.preview(),
                );
                return Ok(None);
            };
            let cleaned = check_str_constraints(
                ctx.plan,
                &constraints,
                &r,
                ctx.active_config().str_strip_whitespace,
                &mut ctx.scratch,
                ec,
            );
            Ok(Some(PyString::new(py, &cleaned).into_any()))
        }
        PlanNode::Bytes {
            constraints,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let out = match val {
                CapturedVal::Bytes(b) => Some(PyBytes::new(py, b)),
                CapturedVal::Str(s) if !is_strict => Some(PyBytes::new(py, s.as_bytes())),
                _ => None,
            };
            let Some(b) = out else {
                ec.push(
                    "bytes_type",
                    "Input should be a valid bytes",
                    &val.preview(),
                );
                return Ok(None);
            };
            check_seq_constraints(&constraints, b.len()?, &val.preview(), ec);
            Ok(Some(b.into_any()))
        }
        PlanNode::Decimal {
            constraints,
            max_digits,
            decimal_places,
            allow_inf_nan,
            strict,
        } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            let allow_nonfin = allow_inf_nan.unwrap_or(ctx.active_config().allow_inf_nan);
            let txt = match val {
                CapturedVal::NumText(s) => Some(s.clone()),
                CapturedVal::Int(n) => Some(n.to_string()),
                CapturedVal::Uint(n) => Some(n.to_string()),
                CapturedVal::Float(f) if !is_strict => Some(f.to_string()),
                CapturedVal::Str(s) if !is_strict => Some(s.trim().to_owned()),
                _ => None,
            };
            let Some(t) = txt else {
                ec.push(
                    "decimal_type",
                    "Input should be a valid decimal",
                    &val.preview(),
                );
                return Ok(None);
            };
            let Ok(dec) = decimal_from_text(py, &t) else {
                ec.push(
                    "decimal_parsing",
                    "Input should be a valid decimal",
                    &val.preview(),
                );
                return Ok(None);
            };
            check_decimal_constraints(
                &dec,
                &constraints,
                max_digits,
                decimal_places,
                allow_nonfin,
                ec,
            );
            Ok(Some(dec))
        }
        PlanNode::Date { .. } => match val {
            CapturedVal::Date32(d) => Ok(Some(date32_to_py(py, *d)?)),
            CapturedVal::Str(s) => match parse_date_py(py, s) {
                Ok(d) => Ok(Some(d)),
                Err(m) => {
                    ec.push("date_from_datetime_parsing", m, &val.preview());
                    Ok(None)
                }
            },
            _ => {
                ec.push("date_type", "Input should be a valid date", &val.preview());
                Ok(None)
            }
        },
        PlanNode::DateTime { .. } => match val {
            CapturedVal::Timestamp64 { ticks, tz_id, unit } => {
                let tz_name = ctx.tz_table.and_then(|t| t.resolve(*tz_id));
                Ok(Some(ts64_to_py(py, *ticks, *tz_id, *unit, tz_name)?))
            }
            CapturedVal::Str(s) => match parse_datetime_py(py, s) {
                Ok(d) => Ok(Some(d)),
                Err(m) => {
                    ec.push("datetime_from_date_parsing", m, &val.preview());
                    Ok(None)
                }
            },
            _ => {
                ec.push(
                    "datetime_type",
                    "Input should be a valid datetime",
                    &val.preview(),
                );
                Ok(None)
            }
        },
        PlanNode::Time { .. } => match val {
            CapturedVal::Str(s) => match parse_time_py(py, s) {
                Ok(t) => Ok(Some(t)),
                Err(m) => {
                    ec.push("time_parsing", m, &val.preview());
                    Ok(None)
                }
            },
            _ => {
                ec.push("time_type", "Input should be a valid time", &val.preview());
                Ok(None)
            }
        },
        PlanNode::TimeDelta { strict } => {
            let is_strict = ctx.is_strict(strict, cfg_strict);
            match val {
                CapturedVal::Str(s) => match parse_timedelta_str(py, s) {
                    Ok(td) => Ok(Some(td)),
                    Err(m) => {
                        ec.push("time_delta_parsing", m, &val.preview());
                        Ok(None)
                    }
                },
                CapturedVal::Int(n) if !is_strict => {
                    let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
                    match dt.getattr("timedelta")?.call1((0, *n)) {
                        Ok(td) => Ok(Some(td)),
                        Err(_) => {
                            ec.push(
                                "time_delta_parsing",
                                "Input should be a valid duration",
                                &val.preview(),
                            );
                            Ok(None)
                        }
                    }
                }
                CapturedVal::Uint(n) if !is_strict => {
                    let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
                    match dt.getattr("timedelta")?.call1((0, *n)) {
                        Ok(td) => Ok(Some(td)),
                        Err(_) => {
                            ec.push(
                                "time_delta_parsing",
                                "Input should be a valid duration",
                                &val.preview(),
                            );
                            Ok(None)
                        }
                    }
                }
                CapturedVal::Float(f) if !is_strict => {
                    let td = if f.is_finite() {
                        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
                        dt.getattr("timedelta")?.call1((0, *f)).ok()
                    } else {
                        None
                    };
                    match td {
                        Some(td) => Ok(Some(td)),
                        None => {
                            ec.push(
                                "time_delta_parsing",
                                "Input should be a valid duration",
                                &val.preview(),
                            );
                            Ok(None)
                        }
                    }
                }
                CapturedVal::NumText(s) if !is_strict => {
                    let td = match s.parse::<f64>().ok().filter(|f| f.is_finite()) {
                        Some(f) => {
                            let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
                            dt.getattr("timedelta")?.call1((0, f)).ok()
                        }
                        None => None,
                    };
                    match td {
                        Some(td) => Ok(Some(td)),
                        None => {
                            ec.push(
                                "time_delta_parsing",
                                "Input should be a valid duration",
                                &val.preview(),
                            );
                            Ok(None)
                        }
                    }
                }
                _ => {
                    ec.push(
                        "time_delta_type",
                        "Input should be a valid timedelta",
                        &val.preview(),
                    );
                    Ok(None)
                }
            }
        }
        PlanNode::Uuid { .. } => match val {
            CapturedVal::Str(s) => match parse_uuid_py(py, s) {
                Ok(u) => Ok(Some(u)),
                Err(m) => {
                    ec.push("uuid_parsing", m, &val.preview());
                    Ok(None)
                }
            },
            _ => {
                ec.push("uuid_type", "Input should be a valid UUID", &val.preview());
                Ok(None)
            }
        },
        PlanNode::Path { .. } => match val {
            CapturedVal::Str(s) => match parse_path_py(py, s) {
                Ok(p) => Ok(Some(p)),
                Err(m) => {
                    ec.push("path_type", m, &val.preview());
                    Ok(None)
                }
            },
            _ => {
                ec.push("path_type", "Input should be a valid path", &val.preview());
                Ok(None)
            }
        },
        PlanNode::Literal(values) => {
            for lv in values.iter() {
                if captured_matches_literal(val, lv) {
                    return Ok(Some(val.to_py(py)?));
                }
            }
            ec.push(
                "literal_error",
                "Input does not match allowed literal values",
                &val.preview(),
            );
            Ok(None)
        }
        PlanNode::Enum { enum_id, .. } => {
            let py_v = val.to_py_with_tz(py, ctx.tz_table)?;
            let Some(enum_cls) = ctx.compiled.get().enum_class(py, enum_id) else {
                ec.push("enum", "Missing enum class", &val.preview());
                return Ok(None);
            };
            match enum_cls.bind(py).call1((py_v,)) {
                Ok(v) => Ok(Some(v)),
                Err(_) => {
                    ec.push(
                        "enum",
                        "Input should be a valid enum member",
                        &val.preview(),
                    );
                    Ok(None)
                }
            }
        }
        PlanNode::List { item, constraints } => {
            let CapturedVal::Array(items) = val else {
                ec.push("list_type", "Input should be a valid list", &val.preview());
                return Ok(None);
            };
            let out = PyList::empty(py);
            for (i, el) in items.iter().enumerate() {
                ec.push_index(i);
                if let Some(v) = validate_captured(ctx, item, el, cfg_strict, ec)? {
                    out.append(v)?;
                }
                ec.pop();
            }
            check_seq_constraints(&constraints, items.len(), &val.preview(), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Set { item, constraints } => {
            let CapturedVal::Array(items) = val else {
                ec.push("set_type", "Input should be a valid set", &val.preview());
                return Ok(None);
            };
            let out = PySet::empty(py)?;
            for (i, el) in items.iter().enumerate() {
                ec.push_index(i);
                if let Some(v) = validate_captured(ctx, item, el, cfg_strict, ec)? {
                    out.add(v)?;
                }
                ec.pop();
            }
            check_seq_constraints(&constraints, out.len(), &val.preview(), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::FrozenSet { item, constraints } => {
            let CapturedVal::Array(items) = val else {
                ec.push(
                    "frozen_set_type",
                    "Input should be a valid frozenset",
                    &val.preview(),
                );
                return Ok(None);
            };
            let mut elems = Vec::with_capacity(items.len());
            for (i, el) in items.iter().enumerate() {
                ec.push_index(i);
                if let Some(v) = validate_captured(ctx, item, el, cfg_strict, ec)? {
                    elems.push(v);
                }
                ec.pop();
            }
            let out = PyFrozenSet::new(py, &elems)?;
            check_seq_constraints(&constraints, out.len(), &val.preview(), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Tuple {
            items,
            variadic,
            constraints,
        } => {
            let CapturedVal::Array(elems) = val else {
                ec.push(
                    "tuple_type",
                    "Input should be a valid tuple",
                    &val.preview(),
                );
                return Ok(None);
            };
            let mut out = Vec::with_capacity(elems.len());
            if variadic {
                let elem_node = items.first().copied().unwrap_or(0);
                for (i, el) in elems.iter().enumerate() {
                    ec.push_index(i);
                    if let Some(v) = validate_captured(ctx, elem_node, el, cfg_strict, ec)? {
                        out.push(v);
                    }
                    ec.pop();
                }
                check_seq_constraints(&constraints, elems.len(), &val.preview(), ec);
            } else {
                if elems.len() != items.len() {
                    ec.push(
                        "tuple_length",
                        format!(
                            "Tuple should have {} items, got {}",
                            items.len(),
                            elems.len()
                        ),
                        &val.preview(),
                    );
                }
                for (i, &arm) in items.iter().enumerate() {
                    if let Some(el) = elems.get(i) {
                        ec.push_index(i);
                        if let Some(v) = validate_captured(ctx, arm, el, cfg_strict, ec)? {
                            out.push(v);
                        }
                        ec.pop();
                    }
                }
            }
            Ok(Some(PyTuple::new(py, &out)?.into_any()))
        }
        PlanNode::Dict {
            key,
            value,
            constraints,
        } => {
            let CapturedVal::Object(entries) = val else {
                ec.push(
                    "dict_type",
                    "Input should be a valid dictionary",
                    &val.preview(),
                );
                return Ok(None);
            };
            let dup_mode = ctx.container_dup_mode();
            type ResolvedDictEntry<'a, 'b> = (
                &'a str,
                Option<(Bound<'b, PyAny>, Bound<'b, PyAny>)>,
                Option<ErrorCollector>,
            );
            let mut key_index: HashMap<&str, usize> = HashMap::new();
            let mut resolved: Vec<ResolvedDictEntry<'_, 'py>> = Vec::new();
            for (k, v) in entries {
                if let Some(&existing_idx) = key_index.get(k.as_str()) {
                    match dup_mode {
                        DuplicateMode::First => continue,
                        DuplicateMode::Refuse => {
                            ec.push_field(k);
                            ec.push("duplicate_key", format!("Duplicate key '{k}'"), k);
                            ec.pop();
                            continue;
                        }
                        DuplicateMode::Last => {
                            let mut local_ec = ErrorCollector::new();
                            let kv = validate_captured(
                                ctx,
                                key,
                                &CapturedVal::Str(k.clone()),
                                cfg_strict,
                                &mut local_ec,
                            )?;
                            let vv = validate_captured(ctx, value, v, cfg_strict, &mut local_ec)?;
                            let pair = match (kv, vv) {
                                (Some(ko), Some(vo)) if local_ec.is_empty() => Some((ko, vo)),
                                _ => None,
                            };
                            resolved[existing_idx] =
                                (k.as_str(), pair, (!local_ec.is_empty()).then_some(local_ec));
                            continue;
                        }
                    }
                }
                let mut local_ec = ErrorCollector::new();
                let kv = validate_captured(
                    ctx,
                    key,
                    &CapturedVal::Str(k.clone()),
                    cfg_strict,
                    &mut local_ec,
                )?;
                let vv = validate_captured(ctx, value, v, cfg_strict, &mut local_ec)?;
                let pair = match (kv, vv) {
                    (Some(ko), Some(vo)) if local_ec.is_empty() => Some((ko, vo)),
                    _ => None,
                };
                let idx = resolved.len();
                resolved.push((k.as_str(), pair, (!local_ec.is_empty()).then_some(local_ec)));
                key_index.insert(k.as_str(), idx);
            }
            let out = PyDict::new(py);
            for (k, pair, err_opt) in resolved {
                if let Some(e) = err_opt {
                    ec.push_field(k);
                    ec.extend_prefixed(e);
                    ec.pop();
                }
                if let Some((ko, vo)) = pair {
                    out.set_item(ko, vo)?;
                }
            }
            check_seq_constraints(&constraints, out.len(), &val.preview(), ec);
            Ok(Some(out.into_any()))
        }
        PlanNode::Union(arms) => {
            let prev_strict = ctx.strict_override;
            let eff_strict = prev_strict.unwrap_or(cfg_strict);
            ctx.strict_override = Some(true);
            for &arm in arms.iter() {
                let mut arm_ec = ErrorCollector::new();
                if let Some(v) = validate_captured(ctx, arm, val, cfg_strict, &mut arm_ec)?
                    && arm_ec.is_empty()
                {
                    ctx.strict_override = prev_strict;
                    return Ok(Some(v));
                }
            }
            if !eff_strict {
                ctx.strict_override = prev_strict;
                for &arm in arms.iter() {
                    let mut arm_ec = ErrorCollector::new();
                    if let Some(v) = validate_captured(ctx, arm, val, false, &mut arm_ec)?
                        && arm_ec.is_empty()
                    {
                        ctx.strict_override = prev_strict;
                        return Ok(Some(v));
                    }
                }
            }
            ctx.strict_override = prev_strict;
            ec.push(
                "union_tag_invalid",
                "Input did not match any union variant",
                &val.preview(),
            );
            Ok(None)
        }
        PlanNode::DiscriminatedUnion {
            discriminator,
            variants,
        } => {
            let CapturedVal::Object(entries) = val else {
                ec.push(
                    "union_tag_not_found",
                    format!("Unable to extract discriminator '{discriminator}'"),
                    &val.preview(),
                );
                return Ok(None);
            };
            let dup_mode = ctx.container_dup_mode();
            let tag_entry = match dup_mode {
                DuplicateMode::Last => entries
                    .iter()
                    .rev()
                    .find(|(k, _)| k == discriminator.as_ref()),
                DuplicateMode::First => entries.iter().find(|(k, _)| k == discriminator.as_ref()),
                DuplicateMode::Refuse => {
                    let mut found: Option<&(String, CapturedVal)> = None;
                    for e in entries.iter() {
                        if e.0 == discriminator.as_ref() {
                            if found.is_some() {
                                ec.push_field(discriminator.as_ref());
                                ec.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{discriminator}'"),
                                    discriminator.as_ref(),
                                );
                                ec.pop();
                                return Ok(None);
                            }
                            found = Some(e);
                        }
                    }
                    found
                }
            };
            let tag = tag_entry.and_then(|(_, v)| match v {
                CapturedVal::Str(s) => Some(s.clone()),
                CapturedVal::Int(n) => Some(n.to_string()),
                CapturedVal::Bool(b) => Some(if *b { "true" } else { "false" }.to_owned()),
                _ => None,
            });
            let Some(tag_s) = tag else {
                ec.push(
                    "union_tag_not_found",
                    format!("Unable to extract discriminator '{discriminator}'"),
                    &val.preview(),
                );
                return Ok(None);
            };
            for (k, arm) in variants.iter() {
                if k.as_ref() == tag_s {
                    return validate_captured(ctx, *arm, val, cfg_strict, ec);
                }
            }
            ec.push(
                "union_tag_invalid",
                format!("Input tag '{tag_s}' does not match any discriminated union variant"),
                &val.preview(),
            );
            Ok(None)
        }
        PlanNode::Struct(sid) => {
            let sp = ctx.plan.struct_plan(sid).clone();
            validate_struct_captured(ctx, sid, &sp, val, ec)
        }
    }
}

/// Validates a [`CapturedVal::Object`] against a [`StructPlan`], honoring `duplicate_keys`,
/// `extra`, `AliasChoices` `best_priority`, `AliasPath`, and deferred `"last"` validation.
fn validate_struct_captured<'py>(
    ctx: &mut ValCtx<'_, 'py>,
    sid: StructPlanId,
    sp: &StructPlan,
    val: &CapturedVal,
    ec: &mut ErrorCollector,
) -> PyResult<Option<Bound<'py, PyAny>>> {
    let py = ctx.py;
    let model_cls = sp
        .class_id
        .and_then(|cid| ctx.compiled.get().model_class(py, cid));
    let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));

    if sp.has_pre_or_wrap_model_validator {
        let py_v = val.to_py_with_tz(py, ctx.tz_table)?;
        return validate_struct_py(ctx, sid, sp, &py_v, ec);
    }

    let CapturedVal::Object(entries) = val else {
        ec.push(
            "model_type",
            format!("Input should be a valid object for {}", sp.name),
            &val.preview(),
        );
        return Ok(None);
    };

    let nfields = sp.fields.len();
    let mut pending_vals: Vec<Option<&CapturedVal>> = vec![None; nfields];
    let mut best_prio: Vec<u8> = vec![u8::MAX; nfields];
    let mut fields_set_lo = 0u64;
    let mut fields_set_ovf: Option<Vec<u64>> = None;
    let eff_dup = ctx.effective_dup_mode(sp.config.duplicate_keys);
    let mut all_keys_seen: Option<HashSet<Box<str>>> =
        (eff_dup == DuplicateMode::Refuse).then(HashSet::new);
    let mut extra_dict: Option<Bound<'py, PyDict>> = None;
    let kt = ctx.plan.key_table(sp.key_table_id);
    let prev_active_struct = ctx.active_struct;
    ctx.active_struct = Some(sid);

    let mut slots: Vec<Option<Py<PyAny>>> = (0..nfields).map(|_| None).collect();
    let body_res = (|| -> PyResult<()> {
        for (k, v) in entries {
            if let Some(all_seen) = all_keys_seen.as_mut()
                && !all_seen.insert(k.as_str().into())
            {
                let loc_name = kt
                    .lookup(k.as_bytes())
                    .filter(|km| km.has_direct_field())
                    .map(|km| sp.fields[km.field_idx as usize].name.as_ref().to_owned())
                    .unwrap_or_else(|| k.clone());
                ec.push_field(&loc_name);
                ec.push("duplicate_key", format!("Duplicate key '{k}'"), k);
                ec.pop();
                continue;
            }
            if let Some(km) = kt.lookup(k.as_bytes()) {
                if km.has_direct_field() {
                    let fi = km.field_idx as usize;
                    let accept = match eff_dup {
                        DuplicateMode::Last => km.priority <= best_prio[fi],
                        DuplicateMode::First => {
                            best_prio[fi] == u8::MAX || km.priority < best_prio[fi]
                        }
                        DuplicateMode::Refuse => {
                            if best_prio[fi] != u8::MAX && km.priority == best_prio[fi] {
                                ec.push_field(&sp.fields[fi].name);
                                ec.push("duplicate_key", format!("Duplicate key '{k}'"), k);
                                ec.pop();
                                false
                            } else {
                                km.priority <= best_prio[fi]
                            }
                        }
                    };
                    if accept {
                        pending_vals[fi] = Some(v);
                        best_prio[fi] = km.priority;
                        set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                    }
                }
                if km.is_alias_path_prefix {
                    let grp = &sp.alias_groups[km.alias_group_idx as usize];
                    for tgt in grp.targets.iter() {
                        let extracted = match v.follow_alias_path(&tgt.rest, eff_dup) {
                            Ok(Some(ex)) => ex,
                            Ok(None) => continue,
                            Err(dup_k) => {
                                ec.push_field(&sp.fields[tgt.field_idx as usize].name);
                                ec.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{dup_k}'"),
                                    &dup_k,
                                );
                                ec.pop();
                                continue;
                            }
                        };
                        let fi = tgt.field_idx as usize;
                        let accept = match eff_dup {
                            DuplicateMode::Last => {
                                best_prio[fi] == u8::MAX || tgt.priority <= best_prio[fi]
                            }
                            DuplicateMode::First => {
                                best_prio[fi] == u8::MAX || tgt.priority < best_prio[fi]
                            }
                            DuplicateMode::Refuse => {
                                if best_prio[fi] != u8::MAX && tgt.priority == best_prio[fi] {
                                    ec.push_field(&sp.fields[fi].name);
                                    ec.push("duplicate_key", format!("Duplicate key '{k}'"), k);
                                    ec.pop();
                                    false
                                } else {
                                    best_prio[fi] == u8::MAX || tgt.priority <= best_prio[fi]
                                }
                            }
                        };
                        if accept {
                            pending_vals[fi] = Some(extracted);
                            best_prio[fi] = tgt.priority;
                            set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                        }
                    }
                }
            } else {
                match sp.config.extra {
                    ExtraMode::Ignore => {}
                    ExtraMode::Forbid => {
                        ec.push_field(k);
                        ec.push(
                            "extra_forbidden",
                            "Extra inputs are not permitted",
                            &v.preview(),
                        );
                        ec.pop();
                    }
                    ExtraMode::Allow => {
                        let ed = extra_dict.get_or_insert_with(|| PyDict::new(py));
                        if eff_dup != DuplicateMode::First || !ed.contains(k.as_str())? {
                            ed.set_item(k.as_str(), v.to_py_with_tz(py, ctx.tz_table)?)?;
                        }
                    }
                }
            }
        }

        // Validate winning field values ONCE at object close (deferred `"last"` validator & error semantics).
        for (fi, pv_opt) in pending_vals.into_iter().enumerate() {
            let Some(pv) = pv_opt else {
                continue;
            };
            let fp = &sp.fields[fi];
            ec.push_field(&fp.name);
            let errs_before = ec.error_count();
            let validated = if fp.has_pre_or_wrap_validator {
                let py_v = pv.to_py_with_tz(py, ctx.tz_table)?;
                validate_field_py(ctx, sp, fp, &py_v, model_cls_b, ec)?
            } else if let Some(v) = validate_captured(ctx, fp.node, pv, sp.config.strict, ec)? {
                if fp.has_validators && ec.error_count() == errs_before {
                    match run_validator_hooks(
                        py,
                        ctx.compiled,
                        &fp.validators,
                        ValidatorKind::After,
                        v,
                        model_cls_b,
                    ) {
                        Ok(after_v) => Some(after_v),
                        Err(e) if is_fatal_py_err(py, &e) => return Err(e),
                        Err(e) if absorb_validation_err(py, &e, ec) => None,
                        Err(e) => {
                            let msg = e.value(py).str().map(|s| s.to_string()).unwrap_or_default();
                            ec.push("value_error", msg, &pv.preview());
                            None
                        }
                    }
                } else {
                    Some(v)
                }
            } else {
                None
            };
            if let Some(vo) = validated {
                slots[fi] = Some(vo.unbind());
            }
            ec.pop();
        }
        Ok(())
    })();
    ctx.active_struct = prev_active_struct;
    body_res?;

    fill_struct_defaults(
        ctx,
        sp,
        &mut slots,
        Some((fields_set_lo, fields_set_ovf.as_deref())),
        ec,
    )?;
    if !ec.is_empty() {
        return Ok(None);
    }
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

fn py_matches_literal(obj: &Bound<'_, PyAny>, lv: &LiteralValue) -> bool {
    match lv {
        LiteralValue::Null => obj.is_none(),
        LiteralValue::Bool(b) => obj.cast::<PyBool>().is_ok_and(|x| x.is_true() == *b),
        LiteralValue::Int(i) => {
            !obj.is_instance_of::<PyBool>() && obj.extract::<i64>().is_ok_and(|x| x == *i)
        }
        LiteralValue::Str(s) => obj
            .cast::<PyString>()
            .ok()
            .and_then(|x| x.to_cow().ok())
            .is_some_and(|c| c.as_ref() == s.as_str()),
        LiteralValue::Bytes(b) => obj
            .cast::<PyBytes>()
            .is_ok_and(|x| x.as_bytes() == b.as_slice()),
    }
}

fn captured_matches_literal(val: &CapturedVal, lv: &LiteralValue) -> bool {
    match (val, lv) {
        (CapturedVal::Null, LiteralValue::Null) => true,
        (CapturedVal::Bool(a), LiteralValue::Bool(b)) => a == b,
        (CapturedVal::Int(a), LiteralValue::Int(b)) => a == b,
        (CapturedVal::Uint(a), LiteralValue::Int(b)) => *b >= 0 && *a == *b as u64,
        (CapturedVal::Str(a), LiteralValue::Str(b)) => a == b,
        (CapturedVal::Bytes(a), LiteralValue::Bytes(b)) => a == b,
        _ => false,
    }
}

fn try_py_seq<'py>(obj: &Bound<'py, PyAny>) -> Option<Vec<Bound<'py, PyAny>>> {
    if let Ok(list) = obj.cast::<PyList>() {
        return Some(list.iter().collect());
    }
    if let Ok(tup) = obj.cast::<PyTuple>() {
        return Some(tup.iter().collect());
    }
    None
}

fn try_py_seq_or_set<'py>(obj: &Bound<'py, PyAny>) -> Option<Vec<Bound<'py, PyAny>>> {
    if let Some(s) = try_py_seq(obj) {
        return Some(s);
    }
    if let Ok(set) = obj.cast::<PySet>() {
        return Some(set.iter().collect());
    }
    if let Ok(fset) = obj.cast::<PyFrozenSet>() {
        return Some(fset.iter().collect());
    }
    None
}
