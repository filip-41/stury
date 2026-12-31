//! Shared conversions between Python objects, raw byte buffers, formats, options, thread pools,
//! and `stury` values.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use pyo3::exceptions::{PyTypeError, PyValueError};
use pyo3::prelude::*;
use pyo3::types::{
    PyBool, PyByteArray, PyBytes, PyDict, PyFloat, PyFrozenSet, PyInt, PyList, PyMemoryView,
    PySequence, PySet, PyString, PyTuple,
};
use stury::formats::dispatch::{ProtoReadOptions, ReadOptions};
use stury::host::{AtomicCancelToken, Executor, InlineExecutor, ThreadPoolExecutor};
use stury::model::columnar::{ScalarValue, TimeUnit, TimezoneTable};
use stury::model::write::{FactsPolicy, WriteOptions};
use stury::{FormatId, ValueSpec};

use crate::error::{
    SturyError, SturyInvalidOptionError, SturySyntaxError, SturyTypeError, SturyUnsupportedError,
    stury_err_detached,
};

/// Polling interval used to check Python signals (Ctrl-C) during blocking Rust operations.
pub const SIGNAL_POLL_INTERVAL: Duration = Duration::from_millis(50);

/// Input byte threshold above which non-query operations run on a cancellable worker thread so
/// Ctrl-C interrupts large inputs within [`SIGNAL_POLL_INTERVAL`].
const CANCELLABLE_THRESHOLD_BYTES: usize = 64 * 1024;

/// Immutable pinned Python `bytes` buffer safe to read zero-copy across `py.detach` and worker
/// threads without copying.
///
/// The raw `(ptr, len)` span is captured while holding the GIL and remains valid for as long as
/// `_inner` is alive because Python `bytes` objects are strictly immutable. PyO3 0.29 routes any
/// off-thread `Py<PyBytes>::drop` through its deferred drop pool without requiring `Python::attach`.
pub struct PinnedPyBytes {
    _inner: Py<PyBytes>,
    ptr: *const u8,
    len: usize,
}

// SAFETY: `PyBytes` payload is immutable and `Py<PyBytes>` is `Send + Sync`.
unsafe impl Send for PinnedPyBytes {}
// SAFETY: Shared immutable byte reads across threads are sound.
unsafe impl Sync for PinnedPyBytes {}

impl PinnedPyBytes {
    pub fn new(bytes: &Bound<'_, PyBytes>) -> Self {
        let slice = bytes.as_bytes();
        Self {
            _inner: bytes.clone().unbind(),
            ptr: slice.as_ptr(),
            len: slice.len(),
        }
    }

    #[inline]
    pub fn as_slice(&self) -> &[u8] {
        if self.len == 0 {
            &[]
        } else {
            // SAFETY: `self._inner` keeps the immutable `PyBytes` allocation alive.
            unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
        }
    }
}

/// Zero-copy input buffer for immutable `bytes`, or upfront owned copy for `bytearray`,
/// `memoryview`, and UTF-8 `str`.
pub enum InputBytes {
    Pinned(PinnedPyBytes),
    Owned(Vec<u8>),
}

impl InputBytes {
    #[inline]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Pinned(p) => p.as_slice(),
            Self::Owned(v) => v.as_slice(),
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.as_slice().len()
    }
}

impl stury::host::ReadAt for InputBytes {
    #[inline]
    fn len(&self) -> u64 {
        self.as_slice().len() as u64
    }

    #[inline]
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), stury::host::IoError> {
        stury::host::SliceReadAt::new(self.as_slice()).read_exact_at(offset, buf)
    }

    #[inline]
    fn as_slice(&self) -> Option<&[u8]> {
        Some(self.as_slice())
    }
}

/// Caller-owned reusable scoped thread pool (`ThreadPool(max_workers=None)`).
///
/// Zero global pools are created; pass an instance explicitly via `executor=` to parallel paths.
#[pyclass(frozen, module = "stury")]
pub struct ThreadPool {
    inner: Arc<ThreadPoolExecutor>,
}

#[pymethods]
impl ThreadPool {
    #[new]
    #[pyo3(signature = (max_workers=None))]
    fn new(max_workers: Option<usize>) -> PyResult<Self> {
        let exec = match max_workers {
            Some(0) => {
                return Err(PyValueError::new_err("max_workers must be >= 1 (got 0)"));
            }
            Some(n) => ThreadPoolExecutor::new(n),
            None => ThreadPoolExecutor::available(),
        };
        Ok(Self {
            inner: Arc::new(exec),
        })
    }

    #[getter]
    fn max_workers(&self) -> usize {
        self.inner.parallelism()
    }

    fn __repr__(&self) -> String {
        format!("ThreadPool(max_workers={})", self.inner.parallelism())
    }
}

impl ThreadPool {
    pub fn executor_arc(&self) -> Arc<ThreadPoolExecutor> {
        Arc::clone(&self.inner)
    }
}

/// Resolves an optional Python [`ThreadPool`] into an owned `Option<Arc<ThreadPoolExecutor>>`.
pub fn opt_executor(pool: Option<&ThreadPool>) -> Option<Arc<ThreadPoolExecutor>> {
    pool.map(ThreadPool::executor_arc)
}

/// Runs `work` off-GIL with periodic `py.check_signals()` polling and an [`AtomicCancelToken`].
pub fn run_cancellable<T: Send + 'static>(
    py: Python<'_>,
    work: impl FnOnce(Arc<AtomicCancelToken>) -> PyResult<T> + Send + 'static,
) -> PyResult<T> {
    py.check_signals()?;
    #[cfg(target_family = "wasm")]
    {
        let res = work(Arc::new(AtomicCancelToken::new()));
        py.check_signals()?;
        res
    }
    #[cfg(not(target_family = "wasm"))]
    {
        let cancel = Arc::new(AtomicCancelToken::new());
        let cancel_bg = Arc::clone(&cancel);
        let (tx, mut rx) = std::sync::mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name(String::from("stury-py-op"))
            .spawn(move || {
                let res = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    work(cancel_bg)
                })) {
                    Ok(r) => r,
                    Err(_) => Err(SturyError::new_err("internal panic in stury operation")),
                };
                let _ = tx.send(res);
            })
            .map_err(|e| SturyError::new_err(format!("failed to spawn worker thread: {e}")))?;

        loop {
            let rx_mut = &mut rx;
            match py.detach(move || rx_mut.recv_timeout(SIGNAL_POLL_INTERVAL)) {
                Ok(res) => {
                    py.check_signals()?;
                    return res;
                }
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    if let Err(sig_err) = py.check_signals() {
                        cancel.cancel();
                        return Err(sig_err);
                    }
                }
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                    return Err(SturyError::new_err("worker thread terminated unexpectedly"));
                }
            }
        }
    }
}

/// Runs `work` directly inside `py.detach` for small inputs, or via [`run_cancellable`] above
/// [`CANCELLABLE_THRESHOLD_BYTES`].
pub fn run_detach_or_cancellable<T: Send + 'static>(
    py: Python<'_>,
    input_len: usize,
    work: impl FnOnce(Arc<AtomicCancelToken>) -> PyResult<T> + Send + 'static,
) -> PyResult<T> {
    if input_len >= CANCELLABLE_THRESHOLD_BYTES {
        return run_cancellable(py, work);
    }
    py.check_signals()?;
    let res = py.detach(|| work(Arc::new(AtomicCancelToken::new())));
    py.check_signals()?;
    res
}

/// Extracts an owned byte vector explicitly from `bytes`, `str` (UTF-8), `bytearray`, or
/// `memoryview` (copying mutable buffers upfront — never duck-typing `.tobytes()`).
pub fn extract_bytes(obj: &Bound<'_, PyAny>) -> PyResult<Vec<u8>> {
    if let Ok(b) = obj.cast::<PyBytes>() {
        return Ok(b.as_bytes().to_vec());
    }
    if let Ok(s) = obj.cast::<PyString>() {
        return Ok(s.to_cow()?.as_bytes().to_vec());
    }
    if let Ok(ba) = obj.cast::<PyByteArray>() {
        return Ok(ba.to_vec());
    }
    if obj.is_instance_of::<PyMemoryView>() {
        // Strict `PyMemoryView` check avoids duck-typing `.tobytes()` on arbitrary objects while
        // remaining compatible with `abi3-py39` (where `pyo3::buffer` is gated to `Py_3_11+`).
        let mv = obj.call_method0("tobytes")?;
        let b = mv.cast::<PyBytes>()?;
        return Ok(b.as_bytes().to_vec());
    }
    Err(PyTypeError::new_err(
        "expected bytes, bytearray, memoryview, or str",
    ))
}

/// Extracts a zero-copy [`InputBytes::Pinned`] for immutable `bytes`, or copies upfront for
/// `str` (UTF-8), `bytearray`, and `memoryview` (preventing data races across `py.detach` on
/// free-threaded Python `3.13t`/`3.14t`).
pub fn extract_input_bytes(obj: &Bound<'_, PyAny>) -> PyResult<InputBytes> {
    if let Ok(b) = obj.cast::<PyBytes>() {
        return Ok(InputBytes::Pinned(PinnedPyBytes::new(b)));
    }
    Ok(InputBytes::Owned(extract_bytes(obj)?))
}

/// Returns an `&dyn Executor` borrowing `exec` when present or [`InlineExecutor`] otherwise.
#[inline]
pub fn as_executor(exec: Option<&Arc<ThreadPoolExecutor>>) -> &dyn Executor {
    match exec {
        Some(e) => e.as_ref(),
        None => &InlineExecutor,
    }
}

/// Parses an explicit format name (e.g. `"json"`, `"parquet"`, `"ndjson"`, `"arrow"`).
pub fn parse_format(name: &str) -> PyResult<FormatId> {
    FormatId::from_name(name)
        .ok_or_else(|| SturyUnsupportedError::new_err(format!("unknown format `{name}`")))
}

/// Resolves an optional format name, sniffing `bytes` when `format` is `None`.
pub fn resolve_format(bytes: &[u8], format: Option<&str>) -> PyResult<FormatId> {
    match format {
        Some(name) => parse_format(name),
        None => stury::sniff(bytes)
            .format
            .ok_or_else(|| SturyUnsupportedError::new_err("could not auto-detect input format")),
    }
}

/// Parses an optional Python `options: dict[str, Any]` into [`ReadOptions`], rejecting unknown
/// keys with [`SturyInvalidOptionError`].
pub fn parse_read_options(options: Option<&Bound<'_, PyDict>>) -> PyResult<ReadOptions> {
    let mut ro = ReadOptions::default();
    let Some(dict) = options else {
        return Ok(ro);
    };
    let mut proto_schema: Option<String> = None;
    let mut proto_message: Option<String> = None;

    for (k_any, v) in dict.iter() {
        let key: String = k_any
            .extract()
            .map_err(|_| SturyInvalidOptionError::new_err("read option keys must be strings"))?;
        match key.as_str() {
            "encoding" | "encoding_lossy" => {
                return Err(SturyUnsupportedError::new_err(format!(
                    "read option `{key}` is not supported yet"
                )));
            }
            "proto_schema" | "proto_message" | "table" | "sheet" | "delimiter" | "has_header"
            | "duplicates"
                if v.is_none() => {}
            "proto_schema" => {
                proto_schema = Some(v.extract::<String>().map_err(|_| {
                    SturyInvalidOptionError::new_err("'proto_schema' must be a str")
                })?);
            }
            "proto_message" => {
                proto_message = Some(v.extract::<String>().map_err(|_| {
                    SturyInvalidOptionError::new_err("'proto_message' must be a str")
                })?);
            }
            "table" | "sheet" => {
                let s = if let Ok(st) = v.extract::<String>() {
                    st
                } else if v.is_instance_of::<PyBool>() {
                    return Err(SturyInvalidOptionError::new_err(format!(
                        "'{key}' must be a str or non-negative int (not bool)"
                    )));
                } else if let Ok(idx) = v.extract::<usize>() {
                    idx.to_string()
                } else {
                    return Err(SturyInvalidOptionError::new_err(format!(
                        "'{key}' must be a str or non-negative int"
                    )));
                };
                ro.sheet = Some(s);
            }
            "delimiter" => {
                let s: String = v.extract().map_err(|_| {
                    SturyInvalidOptionError::new_err("'delimiter' must be a 1-byte str")
                })?;
                if s.len() != 1 {
                    return Err(SturyInvalidOptionError::new_err(
                        "'delimiter' must be a single ASCII byte",
                    ));
                }
                ro.delimiter = Some(s.as_bytes()[0]);
            }
            "has_header" => {
                if !v.is_instance_of::<PyBool>() {
                    return Err(SturyInvalidOptionError::new_err(
                        "'has_header' must be a bool",
                    ));
                }
                ro.csv_header = Some(v.extract::<bool>()?);
            }
            "duplicates" => {
                let mode: String = v
                    .extract()
                    .map_err(|_| SturyInvalidOptionError::new_err("'duplicates' must be a str"))?;
                ro.duplicates = Some(match mode.to_ascii_lowercase().as_str() {
                    "last" => 0,
                    "first" => 1,
                    "refuse" => 2,
                    "all" => 3,
                    other => {
                        return Err(SturyInvalidOptionError::new_err(format!(
                            "invalid 'duplicates' value `{other}` (expected 'last', 'first', 'refuse', or 'all')"
                        )));
                    }
                });
            }
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "unknown read option `{other}`"
                )));
            }
        }
    }

    if let Some(schema) = proto_schema {
        let mut po = ProtoReadOptions::default();
        po.schema = schema;
        po.message = proto_message;
        ro.proto = Some(Box::new(po));
    } else if proto_message.is_some() {
        return Err(SturyInvalidOptionError::new_err(
            "'proto_message' requires 'proto_schema'",
        ));
    }
    Ok(ro)
}

/// Builds [`WriteOptions`] from Python keyword flags.
pub fn make_write_options(
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    tab: bool,
    refuse_facts: bool,
) -> WriteOptions {
    let mut wo = WriteOptions::default();
    wo.compact = compact;
    wo.sort_keys = sort_keys;
    wo.ascii = ascii;
    wo.tab = tab;
    wo.facts_policy = if refuse_facts {
        FactsPolicy::Refuse
    } else {
        FactsPolicy::Drop
    };
    wo
}

/// Shared cached Python stdlib imports used across `convert`, `validators`, `input`, and `dump`.
pub(crate) static DATETIME_MOD: pyo3::sync::PyOnceLock<Py<PyAny>> = pyo3::sync::PyOnceLock::new();
pub(crate) static DECIMAL_CLS: pyo3::sync::PyOnceLock<Py<PyAny>> = pyo3::sync::PyOnceLock::new();
pub(crate) static UUID_CLS: pyo3::sync::PyOnceLock<Py<PyAny>> = pyo3::sync::PyOnceLock::new();
pub(crate) static PURE_PATH_CLS: pyo3::sync::PyOnceLock<Py<PyAny>> = pyo3::sync::PyOnceLock::new();
pub(crate) static ENUM_CLS: pyo3::sync::PyOnceLock<Py<PyAny>> = pyo3::sync::PyOnceLock::new();

pub(crate) fn cached_import<'py>(
    py: Python<'py>,
    cell: &pyo3::sync::PyOnceLock<Py<PyAny>>,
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

/// Formats an unscaled `Decimal128` as a decimal string via core's `format_decimal128`.
pub(crate) fn format_decimal(value: i128, scale: i8) -> String {
    let mut out = String::new();
    stury::model::write::format_decimal128(value, scale, &mut out);
    out
}

/// Converts a `Date32` (days since 1970-01-01) into `datetime.date`.
pub(crate) fn date32_to_py<'py>(py: Python<'py>, days: i32) -> PyResult<Bound<'py, PyAny>> {
    let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
    let epoch = dt.getattr("date")?.call1((1970, 1, 1))?;
    let delta = dt.getattr("timedelta")?.call1((days,))?;
    epoch.call_method1("__add__", (delta,))
}

/// Converts a `Timestamp64` into `datetime.datetime` (naive if `tz_id == 0`, UTC if `1`,
/// fixed-offset `datetime.timezone` or `zoneinfo.ZoneInfo` when `tz_id >= 2` and `tz_name` is supplied).
pub(crate) fn ts64_to_py<'py>(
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
    let epoch_tz = if tz_id == TimezoneTable::NAIVE {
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
        if let Some(offset_secs) = parse_fixed_offset_secs(name) {
            let off_td = dt.getattr("timedelta")?.call1((0, offset_secs))?;
            let tz_obj = dt.getattr("timezone")?.call1((off_td,))?;
            return base.call_method1("astimezone", (tz_obj,));
        }
        let zi = py.import("zoneinfo")?.getattr("ZoneInfo")?.call1((name,))?;
        return base.call_method1("astimezone", (zi,));
    }
    Ok(base)
}

/// Serializes a single [`ScalarValue`] as compact UTF-8 JSON bytes.
pub fn scalar_to_json_bytes(val: &ScalarValue) -> PyResult<Vec<u8>> {
    let mut wo = WriteOptions::default();
    wo.compact = true;
    let mut writer = stury::formats::dispatch::make_tree_writer(FormatId::Json, wo)
        .map_err(|e| stury_err_detached(stury::Error::from(e)))?;
    let mut out = Vec::new();
    writer
        .write_scalar(val, &mut out)
        .map_err(|e| stury_err_detached(stury::Error::from(e)))?;
    writer
        .finish(&mut out)
        .map_err(|e| stury_err_detached(stury::Error::from(e)))?;
    if out.ends_with(b"\n") {
        out.pop();
    }
    Ok(out)
}

/// Converts a [`ScalarValue`] into a native Python object, resolving named non-UTC timestamp
/// timezones via `tz_table` / `zoneinfo.ZoneInfo` when available.
pub fn scalar_to_py_with_tz(
    py: Python<'_>,
    val: &ScalarValue,
    tz_table: Option<&TimezoneTable>,
) -> PyResult<Py<PyAny>> {
    match val {
        ScalarValue::Null | ScalarValue::Absent => Ok(py.None()),
        ScalarValue::Bool(b) => Ok(b.into_pyobject(py)?.to_owned().into_any().unbind()),
        ScalarValue::Int32(n) => Ok(n.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::Int64(n) => Ok(n.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::UInt64(n) => Ok(n.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::Int128(n) => Ok(n.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::Float64(f) => Ok(f.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::Utf8(s) => Ok(s.into_pyobject(py)?.into_any().unbind()),
        ScalarValue::Binary(b) => Ok(PyBytes::new(py, b).into_any().unbind()),
        ScalarValue::Decimal128 { value, scale, .. } => {
            let dec_cls = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))?;
            let dec = dec_cls.call1((format_decimal(*value, *scale),))?;
            Ok(dec.unbind())
        }
        ScalarValue::Date32(days) => Ok(date32_to_py(py, *days)?.unbind()),
        ScalarValue::Timestamp64 { ticks, unit, tz_id } => {
            let tz_name = tz_table.and_then(|t| t.resolve(*tz_id));
            Ok(ts64_to_py(py, *ticks, *tz_id, *unit as u8, tz_name)?.unbind())
        }
        ScalarValue::Variant(_) => {
            let json_bytes = scalar_to_json_bytes(val)?;
            let json_str =
                std::str::from_utf8(&json_bytes).map_err(|e| SturyError::new_err(e.to_string()))?;
            let loads = py.import("json")?.getattr("loads")?;
            Ok(loads.call1((json_str,))?.unbind())
        }
        ScalarValue::Struct(fields) => {
            let dict = PyDict::new(py);
            for (k, v) in fields {
                dict.set_item(k.as_ref(), scalar_to_py_with_tz(py, v, tz_table)?)?;
            }
            Ok(dict.into_any().unbind())
        }
        ScalarValue::List(items) => {
            let list = PyList::empty(py);
            for item in items {
                list.append(scalar_to_py_with_tz(py, item, tz_table)?)?;
            }
            Ok(list.into_any().unbind())
        }
        _ => Ok(py.None()),
    }
}

/// Parses fixed-offset Arrow timezone strings (`+HH:MM`, `-HH:MM`, `+HHMM`, `-HHMM`) into seconds
/// via core's `stury::model::datetime::parse_tz_offset`.
fn parse_fixed_offset_secs(tz: &str) -> Option<i32> {
    if !matches!(tz.as_bytes().first(), Some(b'+' | b'-')) {
        return None;
    }
    let (secs, used) = stury::model::datetime::parse_tz_offset(tz, false)?;
    (used == tz.len()).then_some(secs as i32)
}

/// Converts a [`ScalarValue`] into a native Python object (using UTC for timezone-aware values).
pub fn scalar_to_py(py: Python<'_>, val: &ScalarValue) -> PyResult<Py<PyAny>> {
    scalar_to_py_with_tz(py, val, None)
}

/// Splits a decimal string into `(is_neg, int_part, frac_part, exp_str)`.
pub(crate) fn split_decimal_str(s: &str) -> (bool, &str, &str, Option<&str>) {
    let (neg, rest) = match s.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, s.strip_prefix('+').unwrap_or(s)),
    };
    let (mant, exp_str) = match rest.find(['e', 'E']) {
        Some(idx) => (&rest[..idx], Some(&rest[idx + 1..])),
        None => (rest, None),
    };
    let (ip, fp) = mant.split_once('.').unwrap_or((mant, ""));
    (neg, ip, fp, exp_str)
}

/// Parses a decimal string (possibly in scientific notation) into `ScalarValue::Decimal128`,
/// returning `SturyTypeError` if precision exceeds 38 digits or scale overflows `[-38, 38]`.
pub(crate) fn parse_decimal_to_scalar128(s: &str) -> PyResult<ScalarValue> {
    let (neg, int_part, frac_part, exp_str) = split_decimal_str(s);
    let exp = match exp_str {
        Some(es) => es
            .parse::<i64>()
            .map_err(|_| SturyTypeError::new_err("Decimal exponent out of range"))?,
        None => 0i64,
    };
    let mut digits = String::with_capacity(int_part.len() + frac_part.len());
    digits.push_str(int_part);
    digits.push_str(frac_part);
    let trimmed = digits.trim_start_matches('0');
    let sig_digits = trimmed.len();
    if sig_digits > 38 {
        return Err(SturyTypeError::new_err(
            "Decimal exceeds 38-digit precision",
        ));
    }
    let scale_i64 = (frac_part.len() as i64)
        .checked_sub(exp)
        .filter(|&sc| (-38..=38).contains(&sc))
        .ok_or_else(|| SturyTypeError::new_err("Decimal scale exceeds [-38, 38] range"))?;
    let scale = scale_i64 as i8;
    let abs_val: i128 = if trimmed.is_empty() {
        0
    } else {
        trimmed
            .parse()
            .map_err(|_| SturyTypeError::new_err("Decimal exceeds 128-bit range"))?
    };
    let value = if neg { -abs_val } else { abs_val };
    let precision = sig_digits.max(1).max(scale.max(0) as usize).min(38) as u8;
    Ok(ScalarValue::Decimal128 {
        value,
        precision,
        scale,
    })
}

fn decimal_py_to_scalar(obj: &Bound<'_, PyAny>) -> PyResult<ScalarValue> {
    if !obj.call_method0("is_finite")?.extract::<bool>()? {
        return Err(crate::error::SturyTypeError::new_err(
            "non-finite Decimal cannot be converted for non-JSON writer",
        ));
    }
    let s = obj.str()?.to_cow()?.into_owned();
    parse_decimal_to_scalar128(&s)
}

/// Policy flags controlling Python-to-[`ScalarValue`] conversion.
#[derive(Clone, Copy)]
pub struct PyScalarOpts {
    pub allow_inf_nan: bool,
    pub model_dump: bool,
    pub max_depth: usize,
}

impl Default for PyScalarOpts {
    fn default() -> Self {
        Self {
            allow_inf_nan: true,
            model_dump: false,
            max_depth: 512,
        }
    }
}

impl PyScalarOpts {
    pub const fn for_model_dump(allow_inf_nan: bool, max_depth: usize) -> Self {
        Self {
            allow_inf_nan,
            model_dump: true,
            max_depth,
        }
    }
}

/// Converts a Python object (`None`, `bool`, `int`, `float`, `str`, `bytes`, `bytearray`,
/// `datetime.datetime`, `datetime.date`, `decimal.Decimal`, `dict`, or `Sequence`) into a
/// [`ScalarValue`] with cycle and depth protection.
pub fn py_to_scalar(obj: &Bound<'_, PyAny>) -> PyResult<ScalarValue> {
    py_to_scalar_with_opts(obj, PyScalarOpts::default())
}

/// Parameterized Python-to-[`ScalarValue`] converter shared by general bindings and `model_dump`.
pub fn py_to_scalar_with_opts(obj: &Bound<'_, PyAny>, opts: PyScalarOpts) -> PyResult<ScalarValue> {
    let mut active = HashSet::new();
    py_to_scalar_inner(obj, opts, 0, &mut active)
}

fn py_to_scalar_inner(
    obj: &Bound<'_, PyAny>,
    opts: PyScalarOpts,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<ScalarValue> {
    if depth > opts.max_depth {
        return Err(SturyError::new_err("max serialization depth exceeded"));
    }
    if obj.is_none() {
        return Ok(ScalarValue::Null);
    }
    // Check `bool` BEFORE `int` because `bool` is a subclass of `int` in Python.
    if let Ok(b) = obj.cast::<PyBool>() {
        return Ok(ScalarValue::Bool(b.is_true()));
    }
    if let Ok(i) = obj.cast::<PyInt>() {
        if let Ok(v) = i.extract::<i64>() {
            return Ok(ScalarValue::Int64(v));
        }
        if let Ok(v) = i.extract::<u64>() {
            return Ok(ScalarValue::UInt64(v));
        }
        if let Ok(v) = i.extract::<i128>() {
            return Ok(ScalarValue::Int128(v));
        }
        return Err(if opts.model_dump {
            SturyTypeError::new_err(
                "integer exceeds 128-bit range for non-JSON writer; use format='json' or 'ndjson'",
            )
        } else {
            SturyError::new_err("integer out of 128-bit range")
        });
    }
    if let Ok(f) = obj.cast::<PyFloat>() {
        let v = f.value();
        if !v.is_finite() && !opts.allow_inf_nan {
            return Err(SturyTypeError::new_err(
                "non-finite float not allowed when allow_inf_nan=False",
            ));
        }
        return Ok(ScalarValue::Float64(v));
    }
    if let Ok(s) = obj.cast::<PyString>() {
        return Ok(ScalarValue::Utf8(s.to_cow()?.into_owned()));
    }
    if let Ok(b) = obj.cast::<PyBytes>() {
        return Ok(ScalarValue::Binary(b.as_bytes().to_vec()));
    }
    if let Ok(ba) = obj.cast::<PyByteArray>() {
        return Ok(ScalarValue::Binary(ba.to_vec()));
    }
    if let Ok(dict) = obj.cast::<PyDict>() {
        let pid = dict.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let mut out = Vec::with_capacity(dict.len());
        let res = (|| -> PyResult<()> {
            for (k, v) in dict.iter() {
                let key = if opts.model_dump {
                    k.str()?.to_cow()?.into_owned()
                } else {
                    k.extract::<String>()?
                };
                out.push((
                    key.into_boxed_str(),
                    py_to_scalar_inner(&v, opts, depth + 1, active)?,
                ));
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(ScalarValue::Struct(out));
    }
    if obj.is_instance_of::<PyList>()
        || obj.is_instance_of::<PyTuple>()
        || (opts.model_dump
            && (obj.is_instance_of::<PySet>() || obj.is_instance_of::<PyFrozenSet>()))
    {
        let track_cycle = obj.is_instance_of::<PyList>() || obj.is_instance_of::<PySet>();
        let pid = obj.as_ptr() as usize;
        if track_cycle && !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let mut out = Vec::with_capacity(obj.len().unwrap_or(0));
        let res = (|| -> PyResult<()> {
            for item in obj.try_iter()? {
                out.push(py_to_scalar_inner(&item?, opts, depth + 1, active)?);
            }
            Ok(())
        })();
        if track_cycle {
            active.remove(&pid);
        }
        res?;
        return Ok(ScalarValue::List(out));
    }

    let py = obj.py();
    if opts.model_dump
        && let Ok(enum_cls) = cached_import(py, &ENUM_CLS, "enum", Some("Enum"))
        && obj.is_instance(&enum_cls)?
    {
        return py_to_scalar_inner(&obj.getattr("value")?, opts, depth + 1, active);
    }
    let dec_cls = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))?;
    if obj.is_instance(&dec_cls)? {
        return decimal_py_to_scalar(obj);
    }
    let dt_mod = cached_import(py, &DATETIME_MOD, "datetime", None)?;
    let datetime_cls = dt_mod.getattr("datetime")?;
    let date_cls = dt_mod.getattr("date")?;
    if opts.model_dump {
        let time_cls = dt_mod.getattr("time")?;
        if obj.is_instance(&datetime_cls)?
            || obj.is_instance(&date_cls)?
            || obj.is_instance(&time_cls)?
        {
            return Ok(ScalarValue::Utf8(
                obj.call_method0("isoformat")?.str()?.to_cow()?.into_owned(),
            ));
        }
        let td_cls = dt_mod.getattr("timedelta")?;
        if obj.is_instance(&td_cls)? {
            let secs: f64 = obj.call_method0("total_seconds")?.extract()?;
            return Ok(ScalarValue::Utf8(crate::model::dump::format_timedelta_iso(
                secs,
            )));
        }
        return Ok(ScalarValue::Utf8(obj.str()?.to_cow()?.into_owned()));
    }
    // Check `datetime.datetime` BEFORE `datetime.date` because `datetime` subclasses `date`.
    if obj.is_instance(&datetime_cls)? {
        let tzinfo = obj.getattr("tzinfo")?;
        let (norm, tz_id, epoch_tz) = if !tzinfo.is_none() {
            let utc = dt_mod.getattr("timezone")?.getattr("utc")?;
            (obj.call_method1("astimezone", (&utc,))?, 1u16, utc)
        } else {
            (obj.clone(), 0u16, py.None().into_bound(py))
        };
        let epoch = datetime_cls.call1((1970, 1, 1, 0, 0, 0, 0, epoch_tz))?;
        let delta = norm.call_method1("__sub__", (epoch,))?;
        let days: i128 = delta.getattr("days")?.extract()?;
        let secs: i128 = delta.getattr("seconds")?.extract()?;
        let micros: i128 = delta.getattr("microseconds")?.extract()?;
        let ticks = i64::try_from(days * 86_400_000_000 + secs * 1_000_000 + micros)
            .map_err(|_| SturyError::new_err("datetime timestamp exceeds i64 microsecond range"))?;
        return Ok(ScalarValue::Timestamp64 {
            ticks,
            unit: TimeUnit::Microsecond,
            tz_id,
        });
    }
    if obj.is_instance(&date_cls)? {
        let epoch = date_cls.call1((1970, 1, 1))?;
        let delta = obj.call_method1("__sub__", (epoch,))?;
        let days: i32 = delta.getattr("days")?.extract()?;
        return Ok(ScalarValue::Date32(days));
    }
    if let Ok(seq) = obj.cast::<PySequence>() {
        let pid = seq.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let len = seq.len()?;
        let mut out = Vec::with_capacity(len);
        let res = (|| -> PyResult<()> {
            for i in 0..len {
                out.push(py_to_scalar_inner(
                    &seq.get_item(i)?,
                    opts,
                    depth + 1,
                    active,
                )?);
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(ScalarValue::List(out));
    }
    Err(PyTypeError::new_err(format!(
        "unsupported Python value type `{}` for stury scalar",
        obj.get_type().name()?
    )))
}

/// Converts a Python value (or raw JSON bytes/str when `raw_json` is true) into a [`ValueSpec`].
pub fn py_to_value_spec(obj: &Bound<'_, PyAny>, raw_json: bool) -> PyResult<ValueSpec> {
    if raw_json {
        let bytes = extract_bytes(obj)?;
        let tape = stury::formats::json::build(&bytes)
            .map_err(|e| SturySyntaxError::new_err(format!("invalid JSON value: {e}")))?;
        return Ok(ValueSpec::from_scalar(&tape.to_scalar(0)));
    }
    let scalar = py_to_scalar(obj)?;
    if let ScalarValue::Decimal128 { value, scale, .. } = scalar {
        let s = format_decimal(value, scale);
        let tape = stury::formats::json::build(s.as_bytes())
            .map_err(|e| SturySyntaxError::new_err(format!("invalid Decimal value: {e}")))?;
        return Ok(ValueSpec::from_scalar(&tape.to_scalar(0)));
    }
    Ok(ValueSpec::from_scalar(&scalar))
}
