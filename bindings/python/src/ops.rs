//! Core top-level functions: `version`, `FORMATS`, `format_caps`, `sniff`, `validate`, `convert`,
//! `format`, `diff`, `patch`, `merge`, `outline`, `inspect`, `compress`, `decompress`,
//! `PartialJsonParser`, `query`, `query_arrow`, `sql`, and `write`.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyDict, PyList, PySequence, PyString, PyTuple};
use stury::formats::dispatch::ReadOptions;
use stury::formats::json::partial::{PartialError, PartialJsonParser as CorePartialJsonParser};
use stury::io::compress::{
    CompressError, DEFAULT_MAX_DECOMPRESSED_BYTES, OutputCodec, compress_bytes, decompress_auto,
    decompress_stream,
};
use stury::lang::sql::{ColumnDef, TableSchema};
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue, TimezoneTable,
};
use stury::ops::diff::{
    ConflictStrategy, MergeFavor, MergeOptions, MergeResult, PatchOptions,
    apply_patch_to_session_with_options, parse_json_patch,
};
use stury::ops::outline::{OutlineOptions, PathStyle, outline_bytes, outline_table_source};
use stury::ops::query::{BatchTableSource, QueryEngine, TableSource};
use stury::{CapFlags, DiffOptions, EditOptions, FormatId};
use stury_c::ops::{
    parse_lang_name, query_scalars_cancel, query_stream_with_cancel, scalar_to_json_bytes,
    serialize_batches_to_format,
};

use crate::arrow::{
    ArrowStreamTableSource, RecordBatch, RecordBatchStream, Table, extract_arrow_stream,
    try_extract_table_parts,
};
use crate::convert::{
    ThreadPool, as_executor, extract_bytes, extract_input_bytes, make_write_options, opt_executor,
    parse_format, parse_read_options, resolve_format, run_cancellable, run_detach_or_cancellable,
    scalar_to_py,
};
use crate::error::{
    SturyDiffError, SturyError, SturyInvalidOptionError, SturyIoError, SturyLimitError,
    SturyQueryError, SturySyntaxError, SturyUnsupportedError, ffi_err, stury_err,
};

/// Format sniffing metadata returned by [`sniff`].
#[pyclass(frozen, module = "stury")]
pub struct SniffResult {
    #[pyo3(get)]
    pub format: Option<String>,
    #[pyo3(get)]
    pub compression: String,
    #[pyo3(get)]
    pub encoding: String,
    #[pyo3(get)]
    pub confidence: String,
    #[pyo3(get)]
    pub score: i32,
}

#[pymethods]
impl SniffResult {
    fn to_dict(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let d = PyDict::new(py);
        d.set_item("format", self.format.as_deref())?;
        d.set_item("compression", self.compression.as_str())?;
        d.set_item("encoding", self.encoding.as_str())?;
        d.set_item("confidence", self.confidence.as_str())?;
        d.set_item("score", self.score)?;
        Ok(d.into_any().unbind())
    }
    fn __repr__(&self) -> String {
        format!(
            "SniffResult(format={:?}, compression={:?}, encoding={:?}, confidence={:?}, score={})",
            self.format, self.compression, self.encoding, self.confidence, self.score
        )
    }
    fn __str__(&self) -> String {
        self.format
            .clone()
            .unwrap_or_else(|| String::from("unknown"))
    }
}

/// Static capability metadata for a format returned by [`format_caps`].
#[pyclass(frozen, module = "stury")]
pub struct FormatCaps {
    #[pyo3(get)]
    pub format: String,
    #[pyo3(get)]
    pub flags: u32,
    #[pyo3(get)]
    pub stream_read: bool,
    #[pyo3(get)]
    pub random_access_parallel: bool,
    #[pyo3(get)]
    pub tabular_native: bool,
    #[pyo3(get)]
    pub multi_doc: bool,
    #[pyo3(get)]
    pub markup_tree: bool,
    #[pyo3(get)]
    pub has_cst: bool,
    #[pyo3(get)]
    pub read_tree: bool,
    #[pyo3(get)]
    pub read_table: bool,
    #[pyo3(get)]
    pub write_tree: bool,
    #[pyo3(get)]
    pub write_batch: bool,
    #[pyo3(get)]
    pub comments: bool,
    #[pyo3(get)]
    pub non_string_keys: bool,
    #[pyo3(get)]
    pub non_finite_floats: bool,
    #[pyo3(get)]
    pub native_bytes: bool,
    #[pyo3(get)]
    pub native_temporal: bool,
}

#[pymethods]
impl FormatCaps {
    fn __repr__(&self) -> String {
        format!(
            "FormatCaps(format={:?}, flags={:#x})",
            self.format, self.flags
        )
    }
}

/// Returns the tuple of all 30 canonical format names from [`FormatId::ALL`].
pub fn formats_tuple(py: Python<'_>) -> PyResult<Py<PyTuple>> {
    let names: Vec<&'static str> = FormatId::ALL.iter().map(|f| f.name()).collect();
    Ok(PyTuple::new(py, names)?.unbind())
}

/// Returns static capability metadata for `format`.
#[pyfunction]
pub fn format_caps(format: &str) -> PyResult<FormatCaps> {
    let fmt = parse_format(format)?;
    let flags = fmt.caps().flags;
    Ok(FormatCaps {
        format: String::from(fmt.name()),
        flags: flags.bits(),
        stream_read: flags.contains(CapFlags::STREAM_READ),
        random_access_parallel: flags.contains(CapFlags::RANDOM_ACCESS_PARALLEL),
        tabular_native: flags.contains(CapFlags::TABULAR_NATIVE),
        multi_doc: flags.contains(CapFlags::MULTI_DOC),
        markup_tree: flags.contains(CapFlags::MARKUP_TREE),
        has_cst: flags.contains(CapFlags::HAS_CST),
        read_tree: flags.contains(CapFlags::READ_TREE),
        read_table: flags.contains(CapFlags::READ_TABLE),
        write_tree: flags.contains(CapFlags::WRITE_TREE),
        write_batch: flags.contains(CapFlags::WRITE_BATCH),
        comments: flags.contains(CapFlags::COMMENTS),
        non_string_keys: flags.contains(CapFlags::NON_STRING_KEYS),
        non_finite_floats: flags.contains(CapFlags::NON_FINITE_FLOATS),
        native_bytes: flags.contains(CapFlags::NATIVE_BYTES),
        native_temporal: flags.contains(CapFlags::NATIVE_TEMPORAL),
    })
}

/// Result of 3-way semantic/CST [`merge`].
#[pyclass(frozen, name = "MergeResult", module = "stury")]
pub struct MergeResultPy {
    #[pyo3(get)]
    pub clean: bool,
    output: Vec<u8>,
    conflicts: Vec<(String, String, String)>,
}

#[pymethods]
impl MergeResultPy {
    #[getter]
    fn output<'py>(&self, py: Python<'py>) -> Bound<'py, PyBytes> {
        PyBytes::new(py, &self.output)
    }

    #[getter]
    fn conflicts(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let out = PyList::empty(py);
        for (path, kind, msg) in &self.conflicts {
            let d = PyDict::new(py);
            d.set_item("path", path.as_str())?;
            d.set_item("kind", kind.as_str())?;
            d.set_item("message", msg.as_str())?;
            out.append(d)?;
        }
        Ok(out.into_any().unbind())
    }

    fn __bool__(&self) -> bool {
        self.clean
    }

    fn __repr__(&self) -> String {
        format!(
            "MergeResult(clean={}, bytes={})",
            self.clean,
            self.output.len()
        )
    }
}

/// Incremental strict RFC 8259 partial JSON parser.
#[pyclass(frozen, module = "stury")]
pub struct PartialJsonParser {
    inner: Mutex<CorePartialJsonParser>,
}

fn map_partial_err(e: PartialError) -> PyErr {
    match e {
        PartialError::MaxBytesExceeded(_)
        | PartialError::DepthExceeded(_)
        | PartialError::OutOfMemory(_) => SturyLimitError::new_err(e.to_string()),
        _ => SturySyntaxError::new_err(e.to_string()),
    }
}

#[pymethods]
impl PartialJsonParser {
    #[new]
    #[pyo3(signature = (max_bytes=0))]
    fn new(max_bytes: usize) -> Self {
        let p = if max_bytes == 0 {
            CorePartialJsonParser::new()
        } else {
            CorePartialJsonParser::with_max_bytes(max_bytes)
        };
        Self {
            inner: Mutex::new(p),
        }
    }

    fn feed(&self, py: Python<'_>, chunk: &Bound<'_, PyAny>) -> PyResult<()> {
        let input = extract_input_bytes(chunk)?;
        let slice = input.as_slice();
        py.detach(|| {
            let mut p = self
                .inner
                .lock()
                .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?;
            p.feed(slice).map_err(map_partial_err)
        })
    }

    fn finish(&self) -> PyResult<()> {
        let mut p = self
            .inner
            .lock()
            .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?;
        p.finish().map_err(map_partial_err)
    }

    fn snapshot(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let json_bytes = py.detach(|| {
            let p = self
                .inner
                .lock()
                .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?;
            p.snapshot_json().map_err(map_partial_err)
        })?;
        let s = std::str::from_utf8(&json_bytes).map_err(|e| SturyError::new_err(e.to_string()))?;
        Ok(py.import("json")?.getattr("loads")?.call1((s,))?.unbind())
    }

    fn snapshot_bytes<'py>(&self, py: Python<'py>) -> PyResult<Bound<'py, PyBytes>> {
        let json_bytes = py.detach(|| {
            let p = self
                .inner
                .lock()
                .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?;
            p.snapshot_json().map_err(map_partial_err)
        })?;
        Ok(PyBytes::new(py, &json_bytes))
    }

    #[getter]
    fn consumed_bytes(&self) -> PyResult<usize> {
        Ok(self
            .inner
            .lock()
            .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?
            .consumed_bytes())
    }

    #[getter]
    fn is_complete(&self) -> PyResult<bool> {
        Ok(self
            .inner
            .lock()
            .map_err(|_| SturyError::new_err("PartialJsonParser lock poisoned"))?
            .is_complete())
    }
}

/// Returns the `stury` engine version string.
#[pyfunction]
pub fn version() -> &'static str {
    stury::VERSION
}

/// Non-destructively sniffs format, outer compression, text encoding, confidence, and score.
#[pyfunction]
pub fn sniff(py: Python<'_>, data: &Bound<'_, PyAny>) -> PyResult<SniffResult> {
    let input = extract_input_bytes(data)?;
    let slice = input.as_slice();
    let res = py.detach(|| stury::sniff(slice));
    Ok(SniffResult {
        format: res.format.map(|f| f.to_string()),
        compression: format!("{:?}", res.compression).to_ascii_lowercase(),
        encoding: format!("{:?}", res.encoding).to_ascii_lowercase(),
        confidence: format!("{:?}", res.confidence).to_ascii_lowercase(),
        score: i32::from(res.score),
    })
}

/// Strictly validates `data` in `format` (auto-detected via `sniff` when `None`).
#[pyfunction]
#[pyo3(signature = (data, format=None, *, options=None, executor=None))]
pub fn validate(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
    options: Option<&Bound<'_, PyDict>>,
    executor: Option<&ThreadPool>,
) -> PyResult<()> {
    let input = extract_input_bytes(data)?;
    let ro = parse_read_options(options)?;
    let fmt_opt = format.map(str::to_owned);
    let exec = opt_executor(executor);
    run_detach_or_cancellable(py, input.len(), move |cancel| {
        let bytes = input.as_slice();
        let fmt = resolve_format(bytes, fmt_opt.as_deref())?;
        Ok(stury::validate_with_exec_and_cancel(
            bytes,
            fmt,
            &ro,
            as_executor(exec.as_ref()),
            &*cancel,
        ))
    })?
    .map_err(|e| stury_err(py, e))
}

/// Converts `data` from `from_format` (auto-detected when `None`) into target format `to`.
#[pyfunction]
#[pyo3(signature = (data, to, from_format=None, *, compact=false, sort_keys=false, ascii=false, tab=false, refuse_facts=false, options=None, executor=None))]
#[allow(clippy::too_many_arguments)]
pub fn convert<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    to: &str,
    from_format: Option<&str>,
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    tab: bool,
    refuse_facts: bool,
    options: Option<&Bound<'_, PyDict>>,
    executor: Option<&ThreadPool>,
) -> PyResult<Bound<'py, PyBytes>> {
    let input = extract_input_bytes(data)?;
    let to_fmt = parse_format(to)?;
    let from_opt = from_format.map(str::to_owned);
    let mut ro = parse_read_options(options)?;
    let opts = make_write_options(compact, sort_keys, ascii, tab, refuse_facts);
    let exec = opt_executor(executor);
    let out = run_detach_or_cancellable(py, input.len(), move |cancel| {
        let bytes = input.as_slice();
        let from_fmt = resolve_format(bytes, from_opt.as_deref())?;
        ro.preserve_facts = !from_fmt.caps().native_facts.is_empty()
            && (opts.facts_policy == stury::FactsPolicy::Refuse
                || !to_fmt.caps().native_facts.is_empty());
        Ok(stury::convert_with_exec_and_cancel(
            bytes,
            from_fmt,
            to_fmt,
            &ro,
            &opts,
            as_executor(exec.as_ref()),
            &*cancel,
        ))
    })?
    .map_err(|e| stury_err(py, e))?;
    Ok(PyBytes::new(py, &out))
}

/// Canonically reformats `data` within a single format.
#[pyfunction]
#[pyo3(signature = (data, format=None, *, compact=false, sort_keys=false, ascii=false, tab=false, refuse_facts=false, options=None, executor=None))]
#[allow(clippy::too_many_arguments)]
pub fn format<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    format: Option<&str>,
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    tab: bool,
    refuse_facts: bool,
    options: Option<&Bound<'_, PyDict>>,
    executor: Option<&ThreadPool>,
) -> PyResult<Bound<'py, PyBytes>> {
    let input = extract_input_bytes(data)?;
    let fmt_opt = format.map(str::to_owned);
    let mut ro = parse_read_options(options)?;
    let opts = make_write_options(compact, sort_keys, ascii, tab, refuse_facts);
    let exec = opt_executor(executor);
    let out = run_detach_or_cancellable(py, input.len(), move |cancel| {
        let bytes = input.as_slice();
        let fmt = resolve_format(bytes, fmt_opt.as_deref())?;
        ro.preserve_facts = !fmt.caps().native_facts.is_empty();
        Ok(stury::convert_with_exec_and_cancel(
            bytes,
            fmt,
            fmt,
            &ro,
            &opts,
            as_executor(exec.as_ref()),
            &*cancel,
        ))
    })?
    .map_err(|e| stury_err(py, e))?;
    Ok(PyBytes::new(py, &out))
}

/// Computes a semantic structural diff between `old` and `new`.
#[pyfunction]
#[pyo3(signature = (old, new, format=None, emit_patch=false, *, new_format=None, ignore_paths=None))]
pub fn diff(
    py: Python<'_>,
    old: &Bound<'_, PyAny>,
    new: &Bound<'_, PyAny>,
    format: Option<&str>,
    emit_patch: bool,
    new_format: Option<&str>,
    ignore_paths: Option<Vec<String>>,
) -> PyResult<Py<PyAny>> {
    let (old_in, new_in) = (extract_input_bytes(old)?, extract_input_bytes(new)?);
    let (fmt_opt, new_fmt_opt) = (format.map(str::to_owned), new_format.map(str::to_owned));
    let ignores = ignore_paths.unwrap_or_default();
    let total_len = old_in.len().saturating_add(new_in.len());

    let patch_str = run_detach_or_cancellable(py, total_len, move |_cancel| {
        let old_bytes = old_in.as_slice();
        let new_bytes = new_in.as_slice();
        let ofmt = resolve_format(old_bytes, fmt_opt.as_deref())?;
        let nfmt = match new_fmt_opt.as_deref() {
            Some(nf) => parse_format(nf)?,
            None if fmt_opt.is_some() => ofmt,
            None => resolve_format(new_bytes, None)?,
        };
        let opts = DiffOptions {
            ignore_paths: ignores,
            ..DiffOptions::default()
        };
        Ok(stury::diff_formats(old_bytes, ofmt, new_bytes, nfmt, &opts)
            .and_then(|res| res.to_json_patch()))
    })?
    .map_err(|e| stury_err(py, e))?;

    if emit_patch {
        return Ok(patch_str.into_pyobject(py)?.into_any().unbind());
    }
    Ok(py
        .import("json")?
        .getattr("loads")?
        .call1((patch_str,))?
        .unbind())
}

/// Applies RFC 6902 patch operations (JSON bytes/str or `list[dict]`) losslessly onto `data`.
#[pyfunction]
#[pyo3(signature = (data, ops, format=None, *, max_nodes=None, max_depth=None, verify=false))]
pub fn patch<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    ops: &Bound<'py, PyAny>,
    format: Option<&str>,
    max_nodes: Option<usize>,
    max_depth: Option<usize>,
    verify: bool,
) -> PyResult<Bound<'py, PyBytes>> {
    let input = extract_input_bytes(data)?;
    let ops_bytes = if ops.is_instance_of::<PyBytes>()
        || ops.is_instance_of::<PyString>()
        || ops.is_instance_of::<pyo3::types::PyByteArray>()
        || ops.is_instance_of::<pyo3::types::PyMemoryView>()
    {
        extract_bytes(ops)?
    } else if let Ok(seq) = ops.cast::<PySequence>() {
        let lst = PyList::new(
            py,
            (0..seq.len()?)
                .map(|i| seq.get_item(i))
                .collect::<PyResult<Vec<_>>>()?,
        )?;
        let dumped: String = py
            .import("json")?
            .getattr("dumps")?
            .call1((lst,))?
            .extract()?;
        dumped.into_bytes()
    } else {
        extract_bytes(ops)?
    };
    let fmt_opt = format.map(str::to_owned);
    let out = run_detach_or_cancellable(
        py,
        input.len().saturating_add(ops_bytes.len()),
        move |_cancel| {
            let bytes = input.as_slice();
            let fmt = resolve_format(bytes, fmt_opt.as_deref())?;
            let parsed =
                parse_json_patch(&ops_bytes).map_err(|e| SturyDiffError::new_err(e.to_string()))?;
            let opts = EditOptions {
                verify,
                ..EditOptions::default()
            };
            if max_nodes.is_some() || max_depth.is_some() {
                let mut popts = PatchOptions::default();
                if let Some(n) = max_nodes {
                    popts.max_nodes = n;
                }
                if let Some(d) = max_depth {
                    popts.max_depth = d;
                }
                let mut sess = match stury::edit(bytes, fmt) {
                    Ok(s) => s,
                    Err(e) => return Ok(Err(e)),
                };
                apply_patch_to_session_with_options(&mut sess, &parsed, &popts)
                    .map_err(|e| SturyDiffError::new_err(e.to_string()))?;
                Ok(sess
                    .commit(opts)
                    .map(|r| r.bytes)
                    .map_err(stury::Error::from))
            } else {
                Ok(stury::patch(bytes, fmt, &parsed, opts).map(|r| r.bytes))
            }
        },
    )?
    .map_err(|e| stury_err(py, e))?;
    Ok(PyBytes::new(py, &out))
}

/// Performs a 3-way semantic/CST merge of `(base, ours, theirs)`.
#[pyfunction]
#[pyo3(signature = (base, ours, theirs, format=None, *, strategy="fail", favor=None, diff3=false, base_label=None, ours_label=None, theirs_label=None, raise_on_conflict=false))]
#[allow(clippy::too_many_arguments)]
pub fn merge(
    py: Python<'_>,
    base: &Bound<'_, PyAny>,
    ours: &Bound<'_, PyAny>,
    theirs: &Bound<'_, PyAny>,
    format: Option<&str>,
    strategy: &str,
    favor: Option<&str>,
    diff3: bool,
    base_label: Option<&str>,
    ours_label: Option<&str>,
    theirs_label: Option<&str>,
    raise_on_conflict: bool,
) -> PyResult<MergeResultPy> {
    let (b_in, o_in, t_in) = (
        extract_input_bytes(base)?,
        extract_input_bytes(ours)?,
        extract_input_bytes(theirs)?,
    );
    let strat = match strategy.to_ascii_lowercase().as_str() {
        "fail" => ConflictStrategy::Fail,
        "ours" => ConflictStrategy::Ours,
        "theirs" => ConflictStrategy::Theirs,
        "markers" => ConflictStrategy::Markers,
        other => {
            return Err(SturyInvalidOptionError::new_err(format!(
                "invalid merge strategy `{other}` (expected 'fail', 'ours', 'theirs', or 'markers')"
            )));
        }
    };
    let fav = match favor.map(|s| s.to_ascii_lowercase()).as_deref() {
        None | Some("none") => MergeFavor::None,
        Some("ours") => MergeFavor::Ours,
        Some("theirs") => MergeFavor::Theirs,
        Some(other) => {
            return Err(SturyInvalidOptionError::new_err(format!(
                "invalid merge favor `{other}` (expected 'ours', 'theirs', or None)"
            )));
        }
    };
    let fmt_opt = format.map(str::to_owned);
    let bl = base_label.map(str::to_owned);
    let ol = ours_label.map(str::to_owned);
    let tl = theirs_label.map(str::to_owned);
    let total = b_in
        .len()
        .saturating_add(o_in.len())
        .saturating_add(t_in.len());

    let (clean, output, conflicts) = run_detach_or_cancellable(py, total, move |_cancel| {
        let fmt = resolve_format(b_in.as_slice(), fmt_opt.as_deref())?;
        let opts = MergeOptions {
            strategy: strat,
            favor: fav,
            diff3,
            base_label: bl.as_deref(),
            ours_label: ol.as_deref(),
            theirs_label: tl.as_deref(),
            ..MergeOptions::default()
        };
        let res = match stury::merge(
            b_in.as_slice(),
            o_in.as_slice(),
            t_in.as_slice(),
            fmt,
            &opts,
        ) {
            Ok(r) => r,
            Err(e) => return Ok(Err(e)),
        };
        match res {
            MergeResult::Clean(bytes) => Ok(Ok((true, bytes, Vec::new()))),
            MergeResult::Conflicts { output, conflicts } => {
                let items = conflicts
                    .into_iter()
                    .map(|c| (c.path, format!("{:?}", c.kind), c.message))
                    .collect();
                Ok(Ok((false, output, items)))
            }
        }
    })?
    .map_err(|e| stury_err(py, e))?;

    if !clean && raise_on_conflict {
        let detail = conflicts.first().map_or_else(
            || String::from("merge conflict"),
            |(path, kind, msg)| format!("{} conflict at {path}: {msg}", kind),
        );
        return Err(SturyDiffError::new_err(format!(
            "{} merge conflict(s): {detail}",
            conflicts.len()
        )));
    }
    Ok(MergeResultPy {
        clean,
        output,
        conflicts,
    })
}

/// Computes a budget-constrained structural outline of bytes or Arrow/table data.
#[pyfunction]
#[pyo3(signature = (data, format=None, *, budget_bytes=4096, path_style="jq", max_sample_rows=2048, as_json=false, options=None))]
#[allow(clippy::too_many_arguments)]
pub fn outline(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
    budget_bytes: usize,
    path_style: &str,
    max_sample_rows: usize,
    as_json: bool,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<String> {
    let style = PathStyle::from_name(path_style).ok_or_else(|| {
        SturyInvalidOptionError::new_err(format!(
            "invalid path_style `{path_style}` (expected 'jq', 'sq', or 'json-pointer')"
        ))
    })?;
    let opts = OutlineOptions {
        budget_bytes,
        path_style: style,
        max_sample_rows,
        json: as_json,
        ..OutlineOptions::default()
    };
    let ro = parse_read_options(options)?;
    if data.hasattr("__arrow_c_stream__")?
        && !data.is_instance_of::<Table>()
        && !data.is_instance_of::<RecordBatch>()
    {
        let stream = extract_arrow_stream(data)?;
        let src = ArrowStreamTableSource::from_stream(py, stream)?;
        return py.detach(move || {
            let rep = outline_table_source("arrow", &src, &opts)
                .map_err(|e| SturyQueryError::new_err(e.to_string()))?;
            Ok(rep.render(&opts))
        });
    }
    if let Some(parts) = try_extract_table_parts(py, data)? {
        let cols: Vec<ColumnDef> = parts
            .names
            .iter()
            .zip(parts.schema.iter())
            .map(|(n, ty)| ColumnDef::new(n.clone(), ty.clone()))
            .collect();
        let src = BatchTableSource::new(TableSchema { columns: cols }, parts.batches.to_vec());
        return py.detach(move || {
            let rep = outline_table_source("arrow", &src, &opts)
                .map_err(|e| SturyQueryError::new_err(e.to_string()))?;
            Ok(rep.render(&opts))
        });
    }

    let input = extract_input_bytes(data)?;
    let fmt_opt = format.map(str::to_owned);
    run_detach_or_cancellable(py, input.len(), move |_cancel| {
        let bytes = input.as_slice();
        let fmt = resolve_format(bytes, fmt_opt.as_deref())?;
        let rep = outline_bytes(bytes, fmt, &ro, &opts)
            .map_err(|e| SturyError::new_err(e.to_string()))?;
        Ok(rep.render(&opts))
    })
}

fn col_list_scalar<I: IntoIterator<Item = (String, LogicalType)>>(it: I) -> ScalarValue {
    let v = it.into_iter().map(|(n, t)| {
        ScalarValue::Struct(vec![
            ("name".into(), ScalarValue::Utf8(n)),
            ("type".into(), ScalarValue::Utf8(format!("{t:?}"))),
        ])
    });
    ScalarValue::List(v.collect())
}

fn push_u64_fields(fs: &mut Vec<(Box<str>, ScalarValue)>, pairs: &[(&'static str, u64)]) {
    for &(k, v) in pairs {
        fs.push((k.into(), ScalarValue::UInt64(v)));
    }
}

/// Inspects format metadata and columnar/workbook/SQLite statistics in pure safe Rust.
#[pyfunction]
#[pyo3(signature = (data, format=None))]
pub fn inspect(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
) -> PyResult<Py<PyAny>> {
    use stury::formats::arrow::{ArrowFileSource, ArrowReadOptions, ArrowStreamReader};
    use stury::formats::avro::{AvroReadOptions, AvroStreamReader};
    use stury::formats::csv::{CsvOptions, sniff_csv_read_at};
    use stury::formats::orc::OrcSource;
    use stury::formats::parquet::ParquetSource;
    use stury::formats::sheet::SheetReader;
    use stury::formats::sty::{StyReadOptions, StyReader};
    use stury::host::{IoError, ReadAt, ReadAtByteRead};

    struct InputBytesReadAt(Arc<crate::convert::InputBytes>);

    impl ReadAt for InputBytesReadAt {
        #[inline]
        fn len(&self) -> u64 {
            self.0.as_slice().len() as u64
        }

        #[inline]
        fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
            let bytes = self.0.as_slice();
            let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
            let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
            let slice = bytes.get(start..end).ok_or(IoError::UnexpectedEof)?;
            buf.copy_from_slice(slice);
            Ok(())
        }

        #[inline]
        fn as_slice(&self) -> Option<&[u8]> {
            Some(self.0.as_slice())
        }
    }

    let input = Arc::new(extract_input_bytes(data)?);
    let fmt_opt = format.map(str::to_owned);
    let summary = py.detach(|| -> PyResult<ScalarValue> {
        let bytes = input.as_slice();
        let sn = stury::sniff(bytes);
        let fmt = resolve_format(bytes, fmt_opt.as_deref())?;
        let mut fs: Vec<(Box<str>, ScalarValue)> = vec![
            ("format".into(), ScalarValue::Utf8(fmt.name().to_owned())),
            ("bytes".into(), ScalarValue::UInt64(bytes.len() as u64)),
            (
                "compression".into(),
                ScalarValue::Utf8(format!("{:?}", sn.compression).to_ascii_lowercase()),
            ),
            (
                "encoding".into(),
                ScalarValue::Utf8(format!("{:?}", sn.encoding).to_ascii_lowercase()),
            ),
            (
                "confidence".into(),
                ScalarValue::Utf8(format!("{:?}", sn.confidence).to_ascii_lowercase()),
            ),
            ("score".into(), ScalarValue::Int64(i64::from(sn.score))),
            (
                "caps".into(),
                ScalarValue::UInt64(u64::from(fmt.caps().flags.bits())),
            ),
        ];
        let ra = || Arc::new(InputBytesReadAt(Arc::clone(&input)));
        match fmt {
            FormatId::Orc => {
                if let Ok(orc) = OrcSource::new(ra(), None, Vec::new(), None) {
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("rows", orc.num_rows()),
                            ("stripes", orc.num_stripes() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list_scalar(
                            orc.file_schema()
                                .iter()
                                .map(|c| (c.name.clone(), c.logical_type.clone())),
                        ),
                    ));
                }
            }
            FormatId::Parquet => {
                if let Ok(pq) = ParquetSource::new(ra(), None, Vec::new(), None) {
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("rows", pq.num_rows()),
                            ("row_groups", pq.num_row_groups() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list_scalar(
                            pq.file_schema()
                                .iter()
                                .map(|c| (c.name.clone(), c.logical_type.clone())),
                        ),
                    ));
                }
            }
            FormatId::ArrowIpc => {
                let r = ra();
                if bytes.starts_with(b"ARROW1") {
                    if let Ok(af) = ArrowFileSource::new(r, ArrowReadOptions::default()) {
                        fs.push((
                            "batches".into(),
                            ScalarValue::UInt64(af.num_batches() as u64),
                        ));
                        fs.push((
                            "columns".into(),
                            col_list_scalar(
                                af.arrow_schema()
                                    .fields
                                    .iter()
                                    .map(|f| (f.name.clone(), f.logical_type())),
                            ),
                        ));
                    }
                } else if let Ok(sr) =
                    ArrowStreamReader::try_new(ReadAtByteRead::new(r), ArrowReadOptions::default())
                {
                    fs.push((
                        "columns".into(),
                        col_list_scalar(
                            sr.schema()
                                .fields
                                .iter()
                                .map(|f| (f.name.clone(), f.logical_type())),
                        ),
                    ));
                }
            }
            FormatId::Avro => {
                if let Ok(mut ar) =
                    AvroStreamReader::try_new(ReadAtByteRead::new(ra()), AvroReadOptions::default())
                {
                    if let Ok((blocks, rows)) = ar.count_blocks_and_rows(&stury::host::NeverCancel)
                    {
                        push_u64_fields(&mut fs, &[("blocks", blocks), ("rows", rows)]);
                    }
                    let m = ar.meta();
                    fs.push((
                        "codec".into(),
                        ScalarValue::Utf8(m.codec.as_str().to_owned()),
                    ));
                    fs.push((
                        "columns".into(),
                        col_list_scalar(
                            m.schema
                                .columns()
                                .into_iter()
                                .map(|(n, ty)| (n, ty.logical_type())),
                        ),
                    ));
                }
            }
            FormatId::Sty => {
                if let Ok(s) = StyReader::open(ra(), &StyReadOptions::default()) {
                    let m = s.meta();
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("rows", m.row_count()),
                            ("stripes", m.stripe_count() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list_scalar(m.column_names().into_iter().zip(m.logical_types())),
                    ));
                }
            }
            FormatId::Sqlite => {
                if let Ok(db) = stury::formats::sqlite::SqliteReader::open(ra()) {
                    let h = db.header();
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("page_size", u64::from(h.page_size)),
                            ("page_count", u64::from(db.page_count())),
                        ],
                    );
                    fs.push((
                        "text_encoding".into(),
                        ScalarValue::Utf8(h.text_encoding.name().to_owned()),
                    ));
                    fs.push(("wal_mode".into(), ScalarValue::Bool(h.is_wal_mode)));
                    let tbls = db
                        .tables()
                        .iter()
                        .filter(|t| !t.is_internal)
                        .map(|t| {
                            let cols = col_list_scalar(t.columns.iter().map(|c| {
                                (
                                    c.name.clone(),
                                    stury::formats::sqlite::affinity_default_type(c.affinity),
                                )
                            }));
                            ScalarValue::Struct(vec![
                                ("name".into(), ScalarValue::Utf8(t.name.clone())),
                                ("without_rowid".into(), ScalarValue::Bool(t.without_rowid)),
                                ("columns".into(), cols),
                            ])
                        })
                        .collect();
                    fs.push(("tables".into(), ScalarValue::List(tbls)));
                }
            }
            FormatId::Xlsx | FormatId::Ods => {
                if let Ok(r) = SheetReader::open(bytes) {
                    let sh = r
                        .sheets()
                        .iter()
                        .map(|s| {
                            ScalarValue::Struct(vec![
                                ("index".into(), ScalarValue::UInt64(s.index as u64)),
                                ("name".into(), ScalarValue::Utf8(s.name.clone())),
                                ("hidden".into(), ScalarValue::Bool(s.hidden)),
                            ])
                        })
                        .collect();
                    fs.push(("sheets".into(), ScalarValue::List(sh)));
                }
            }
            FormatId::Csv | FormatId::Tsv => {
                let co = CsvOptions {
                    delimiter: (fmt == FormatId::Tsv).then_some(b'\t'),
                    ..Default::default()
                };
                if let Ok(sh) = sniff_csv_read_at(ra().as_ref(), &co) {
                    fs.push(("has_header".into(), ScalarValue::Bool(sh.has_header)));
                    fs.push((
                        "columns".into(),
                        col_list_scalar(sh.columns.into_iter().map(|c| (c.name, c.logical_type))),
                    ));
                }
            }
            FormatId::Logfmt => {
                if let Ok(sum) = stury::formats::logfmt::inspect_logfmt(
                    bytes,
                    stury::formats::logfmt::LogfmtOptions::default(),
                ) {
                    let dialect = if sum.clf_records > 0 && sum.logfmt_records == 0 {
                        "clf"
                    } else if sum.logfmt_records > 0 && sum.clf_records == 0 {
                        "logfmt"
                    } else if sum.records == 0 {
                        "empty"
                    } else {
                        "mixed"
                    };
                    fs.push(("dialect".into(), ScalarValue::Utf8(dialect.to_owned())));
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("records", sum.records),
                            ("clf_records", sum.clf_records),
                            ("logfmt_records", sum.logfmt_records),
                            ("comments", sum.comments),
                        ],
                    );
                    let cols = sum
                        .columns
                        .into_iter()
                        .map(|(n, ty)| {
                            ScalarValue::Struct(vec![
                                ("name".into(), ScalarValue::Utf8(n)),
                                ("type".into(), ScalarValue::Utf8(ty.to_owned())),
                            ])
                        })
                        .collect();
                    fs.push(("columns".into(), ScalarValue::List(cols)));
                }
            }
            FormatId::Markdown => {
                if let Ok(sum) = stury::formats::markdown::inspect_markdown(bytes) {
                    if let Some(lang) = sum.frontmatter_lang {
                        fs.push(("frontmatter".into(), ScalarValue::Utf8(lang)));
                    }
                    let headings = sum
                        .headings
                        .iter()
                        .enumerate()
                        .map(|(i, &c)| {
                            (
                                format!("h{}", i + 1).into_boxed_str(),
                                ScalarValue::UInt64(c as u64),
                            )
                        })
                        .collect();
                    fs.push(("headings".into(), ScalarValue::Struct(headings)));
                    push_u64_fields(
                        &mut fs,
                        &[
                            ("tables", sum.tables as u64),
                            ("code_blocks", sum.code_blocks as u64),
                        ],
                    );
                    let langs = sum.code_langs.into_iter().map(ScalarValue::Utf8).collect();
                    fs.push(("code_languages".into(), ScalarValue::List(langs)));
                    if sum.tasks_checked > 0 || sum.tasks_unchecked > 0 {
                        fs.push((
                            "tasks".into(),
                            ScalarValue::Struct(vec![
                                (
                                    "checked".into(),
                                    ScalarValue::UInt64(sum.tasks_checked as u64),
                                ),
                                (
                                    "unchecked".into(),
                                    ScalarValue::UInt64(sum.tasks_unchecked as u64),
                                ),
                            ]),
                        ));
                    }
                }
            }
            _ => {}
        }
        Ok(ScalarValue::Struct(fs))
    })?;
    scalar_to_py(py, &summary)
}

fn parse_codec(name: &str) -> PyResult<OutputCodec> {
    match name.to_ascii_lowercase().as_str() {
        "none" => Ok(OutputCodec::None),
        "gzip" | "gz" => Ok(OutputCodec::Gzip),
        "zstd" | "zst" => Ok(OutputCodec::Zstd),
        "lz4" => Ok(OutputCodec::Lz4),
        other => Err(SturyUnsupportedError::new_err(format!(
            "unsupported compression codec `{other}` (expected 'none', 'gzip', 'zstd', or 'lz4')"
        ))),
    }
}

fn map_compress_err(e: CompressError) -> PyErr {
    match e {
        CompressError::Corrupt(m) => SturySyntaxError::new_err(m),
        CompressError::Unsupported(m) => SturyUnsupportedError::new_err(m),
        CompressError::OutOfMemory => SturyLimitError::new_err(e.to_string()),
        other => SturyIoError::new_err(other.to_string()),
    }
}

/// Compresses bytes using `none`, `gzip`, `zstd`, or `lz4`.
#[pyfunction]
#[pyo3(signature = (data, codec="zstd", *, level=0))]
pub fn compress<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    codec: &str,
    level: i32,
) -> PyResult<Bound<'py, PyBytes>> {
    let input = extract_input_bytes(data)?;
    let out_codec = parse_codec(codec)?;
    let lvl = (level != 0).then_some(level);
    let out = py.detach(|| {
        let mut dst = Vec::new();
        compress_bytes(out_codec, lvl, input.as_slice(), &mut dst).map_err(map_compress_err)?;
        Ok::<_, PyErr>(dst)
    })?;
    Ok(PyBytes::new(py, &out))
}

/// Decompresses bytes using `auto` (default), `none`, `gzip`, `zstd`, or `lz4`.
#[pyfunction]
#[pyo3(signature = (data, codec="auto", *, max_bytes=0))]
pub fn decompress<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    codec: &str,
    max_bytes: usize,
) -> PyResult<Bound<'py, PyBytes>> {
    let input = extract_input_bytes(data)?;
    let is_auto = codec.eq_ignore_ascii_case("auto");
    let out_codec = if is_auto {
        OutputCodec::None
    } else {
        parse_codec(codec)?
    };
    let cap = if max_bytes == 0 {
        DEFAULT_MAX_DECOMPRESSED_BYTES
    } else {
        max_bytes
    };
    let out = py.detach(|| {
        let mut dst = Vec::new();
        if is_auto {
            decompress_auto(input.as_slice(), &mut dst, cap).map(|_| ())
        } else {
            decompress_stream(out_codec, input.as_slice(), &mut dst, cap)
        }
        .map_err(map_compress_err)?;
        Ok::<_, PyErr>(dst)
    })?;
    Ok(PyBytes::new(py, &out))
}

fn merge_tz_table(dst: &mut TimezoneTable, src: &TimezoneTable) -> PyResult<Vec<(u16, u16)>> {
    let mut map = Vec::new();
    for (i, name) in src.as_slice().iter().enumerate() {
        let old_id = (i as u16).saturating_add(2);
        let new_id = dst
            .try_intern(Some(name.as_ref()))
            .map_err(|e| SturyLimitError::new_err(e.to_string()))?;
        if new_id != old_id {
            map.push((old_id, new_id));
        }
    }
    Ok(map)
}

#[inline]
fn remap_tz_id(id: u16, map: &[(u16, u16)]) -> u16 {
    if id < 2 {
        return id;
    }
    map.iter()
        .find_map(|&(old, new)| (old == id).then_some(new))
        .unwrap_or(id)
}

fn remap_logical_type(ty: &LogicalType, map: &[(u16, u16)]) -> LogicalType {
    match ty {
        LogicalType::Timestamp64 { unit, tz_id } => LogicalType::Timestamp64 {
            unit: *unit,
            tz_id: remap_tz_id(*tz_id, map),
        },
        LogicalType::Dict {
            key_bits,
            value_type,
        } => LogicalType::Dict {
            key_bits: *key_bits,
            value_type: Box::new(remap_logical_type(value_type, map)),
        },
        LogicalType::Struct(fields) => LogicalType::Struct(Arc::from(
            fields
                .iter()
                .map(|(n, fty)| (n.clone(), remap_logical_type(fty, map)))
                .collect::<Vec<_>>(),
        )),
        LogicalType::List(inner) => LogicalType::List(Box::new(remap_logical_type(inner, map))),
        other => other.clone(),
    }
}

fn remap_scalar(val: &ScalarValue, map: &[(u16, u16)]) -> ScalarValue {
    match val {
        ScalarValue::Timestamp64 { ticks, unit, tz_id } => ScalarValue::Timestamp64 {
            ticks: *ticks,
            unit: *unit,
            tz_id: remap_tz_id(*tz_id, map),
        },
        ScalarValue::Struct(fields) => ScalarValue::Struct(
            fields
                .iter()
                .map(|(k, v)| (k.clone(), remap_scalar(v, map)))
                .collect(),
        ),
        ScalarValue::List(items) => {
            ScalarValue::List(items.iter().map(|v| remap_scalar(v, map)).collect())
        }
        other => other.clone(),
    }
}

fn remap_column(col: &ColumnVector<'static>, map: &[(u16, u16)]) -> ColumnVector<'static> {
    let new_ty = remap_logical_type(&col.logical_type, map);
    let new_data = match &col.data {
        ColumnData::Dictionary { keys, values } => ColumnData::Dictionary {
            keys: keys.clone(),
            values: Arc::new(remap_column(values, map)),
        },
        ColumnData::Constant { value, len } => ColumnData::Constant {
            value: remap_scalar(value, map),
            len: *len,
        },
        ColumnData::Struct { fields, len } => ColumnData::Struct {
            fields: fields
                .iter()
                .map(|(n, f)| (n.clone(), remap_column(f, map)))
                .collect(),
            len: *len,
        },
        ColumnData::List { offsets, values } => ColumnData::List {
            offsets: offsets.clone(),
            values: Box::new(remap_column(values, map)),
        },
        other => other.clone(),
    };
    ColumnVector::with_validity_and_absent(
        new_ty,
        new_data,
        col.validity().cloned(),
        col.absent().cloned().map(Box::new),
    )
}

fn batch_table_source_with_tz(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    src_tz: &TimezoneTable,
    dst_tz: &mut TimezoneTable,
) -> PyResult<Arc<dyn TableSource>> {
    let remap = merge_tz_table(dst_tz, src_tz)?;
    let (eff_schema, eff_batches) = if remap.is_empty() {
        (schema.to_vec(), batches.to_vec())
    } else {
        let s = schema
            .iter()
            .map(|ty| remap_logical_type(ty, &remap))
            .collect();
        let bs = batches
            .iter()
            .map(|b| OwnedBatch {
                columns: b.columns.iter().map(|c| remap_column(c, &remap)).collect(),
                sel: b.sel.clone(),
                raw_len: b.raw_len,
                batch_seq: b.batch_seq,
                batch_sub_seq: b.batch_sub_seq,
                outlier_mask: b.outlier_mask.clone(),
                outlier_rows: b.outlier_rows.clone(),
            })
            .collect();
        (s, bs)
    };
    let cols: Vec<ColumnDef> = names
        .iter()
        .zip(eff_schema)
        .map(|(n, ty)| ColumnDef::new(n.clone(), ty))
        .collect();
    Ok(Arc::new(BatchTableSource::new(
        TableSchema { columns: cols },
        eff_batches,
    )))
}

fn source_to_table_source(
    py: Python<'_>,
    source: &Bound<'_, PyAny>,
    format: Option<&str>,
    ro: &ReadOptions,
    dst_tz: &mut TimezoneTable,
) -> PyResult<Arc<dyn TableSource>> {
    if let Ok(tbl) = source.extract::<PyRef<'_, Table>>() {
        return batch_table_source_with_tz(
            &tbl.names,
            &tbl.schema,
            &tbl.batches,
            &tbl.tz_table,
            dst_tz,
        );
    }
    if let Ok(rb) = source.extract::<PyRef<'_, RecordBatch>>() {
        return batch_table_source_with_tz(
            &rb.names,
            &rb.schema,
            std::slice::from_ref(&rb.batch),
            &rb.tz_table,
            dst_tz,
        );
    }
    if let Ok(rbs) = source.extract::<PyRef<'_, RecordBatchStream>>() {
        let stream = rbs.take_stream()?;
        let src = Arc::new(ArrowStreamTableSource::from_stream_with_tz(
            py,
            stream,
            dst_tz.clone(),
        )?);
        *dst_tz = (*src.timezone_table()).clone();
        return Ok(src);
    }
    if source.hasattr("__arrow_c_stream__")? {
        let stream = extract_arrow_stream(source)?;
        let src = Arc::new(ArrowStreamTableSource::from_stream_with_tz(
            py,
            stream,
            dst_tz.clone(),
        )?);
        *dst_tz = (*src.timezone_table()).clone();
        return Ok(src);
    }
    if source.hasattr("__arrow_c_array__")? {
        let tbl = crate::arrow::from_arrow(py, source)?;
        return batch_table_source_with_tz(
            &tbl.names,
            &tbl.schema,
            &tbl.batches,
            &tbl.tz_table,
            dst_tz,
        );
    }
    let bytes = extract_bytes(source)?;
    let fmt = resolve_format(&bytes, format)?;
    py.detach(|| stury_c::ops::table_source_from_bytes_with_options(&bytes, fmt, ro))
        .map_err(ffi_err)
}

/// Evaluates SQL over `BytesLike`, `Table`, `RecordBatch`, `RecordBatchStream`, any Arrow
/// PyCapsule object, or `dict[str, source]`, returning a lazy [`RecordBatchStream`].
#[pyfunction]
#[pyo3(signature = (source, query, *, params=None, format=None, options=None))]
pub fn sql(
    py: Python<'_>,
    source: &Bound<'_, PyAny>,
    query: &str,
    params: Option<&Bound<'_, PyDict>>,
    format: Option<&str>,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<RecordBatchStream> {
    let ro = parse_read_options(options)?;
    let mut eng = QueryEngine::new();
    let mut tz = TimezoneTable::new();

    if let Ok(dict) = source.cast::<PyDict>() {
        for (k, v) in dict.iter() {
            let name: String = k.extract()?;
            let src = source_to_table_source(py, &v, format, &ro, &mut tz)?;
            eng = eng.with_table(&name, src);
        }
    } else {
        let src = source_to_table_source(py, source, format, &ro, &mut tz)?;
        eng = eng.with_primary(src);
    }

    let mut bound_names = Vec::new();
    if let Some(pdict) = params {
        for (k, v) in pdict.iter() {
            let name: String = k.extract()?;
            let val = crate::convert::py_to_scalar(&v)?;
            bound_names.push(name.clone());
            eng = eng.with_param(&name, val);
        }
    }

    let sql_owned = query.to_owned();
    let plan = py.detach(|| {
        eng.compile_sql(&sql_owned)
            .map_err(|e| SturyQueryError::new_err(e.to_string()))
    })?;
    if let Some(missing) = plan
        .param_names
        .iter()
        .find(|n| !bound_names.iter().any(|b| b == *n))
    {
        return Err(SturyQueryError::new_err(format!(
            "missing query parameter binding: '${missing}'"
        )));
    }
    RecordBatchStream::from_query_plan_with_tz(eng, plan, tz)
}

/// Writes `BytesLike`, `Table`, `RecordBatch`, `RecordBatchStream`, or any Arrow PyCapsule object
/// into target format `to` (returning `bytes` when `path=None` or writing directly to `path`).
#[pyfunction]
#[pyo3(signature = (source, to, *, path=None, compact=false, sort_keys=false, ascii=false, tab=false, refuse_facts=false, format=None, options=None))]
#[allow(clippy::too_many_arguments)]
pub fn write<'py>(
    py: Python<'py>,
    source: &Bound<'py, PyAny>,
    to: &str,
    path: Option<&Bound<'_, PyAny>>,
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    tab: bool,
    refuse_facts: bool,
    format: Option<&str>,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<Option<Bound<'py, PyBytes>>> {
    let to_fmt = parse_format(to)?;
    let opts = make_write_options(compact, sort_keys, ascii, tab, refuse_facts);
    let mut ro = parse_read_options(options)?;

    let out_bytes: Vec<u8> = if let Some(parts) = try_extract_table_parts(py, source)? {
        py.detach(|| {
            serialize_batches_to_format(
                &parts.names,
                &parts.schema,
                &parts.batches,
                to_fmt,
                opts,
                Some((*parts.tz_table).clone()),
            )
            .map_err(ffi_err)
        })?
    } else {
        let input = extract_input_bytes(source)?;
        let fmt_opt = format.map(str::to_owned);
        run_detach_or_cancellable(py, input.len(), move |cancel| {
            let bytes = input.as_slice();
            let from_fmt = resolve_format(bytes, fmt_opt.as_deref())?;
            ro.preserve_facts = !from_fmt.caps().native_facts.is_empty()
                && (opts.facts_policy == stury::FactsPolicy::Refuse
                    || !to_fmt.caps().native_facts.is_empty());
            Ok(stury::convert_with_exec_and_cancel(
                bytes,
                from_fmt,
                to_fmt,
                &ro,
                &opts,
                as_executor(None),
                &*cancel,
            ))
        })?
        .map_err(|e| stury_err(py, e))?
    };

    if let Some(p) = path {
        let pb: PathBuf = p.extract()?;
        py.detach(|| {
            std::fs::write(&pb, &out_bytes).map_err(|e| SturyIoError::new_err(e.to_string()))
        })?;
        return Ok(None);
    }
    Ok(Some(PyBytes::new(py, &out_bytes)))
}

/// Evaluates query `expr` in `lang` (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`).
#[pyfunction]
#[pyo3(signature = (data, expr, lang="sq", format=None, *, as_arrow=false, as_json=false))]
pub fn query(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    expr: &str,
    lang: &str,
    format: Option<&str>,
    as_arrow: bool,
    as_json: bool,
) -> PyResult<Py<PyAny>> {
    if as_arrow && as_json {
        return Err(PyValueError::new_err(
            "as_arrow and as_json are mutually exclusive",
        ));
    }
    if as_arrow {
        return Ok(Py::new(py, query_arrow(py, data, expr, lang, format, None, None)?)?.into_any());
    }
    let bytes = extract_bytes(data)?;
    let lang_id = parse_lang_name(lang).map_err(ffi_err)?;
    let fmt_opt = format.map(parse_format).transpose()?;
    let expr_owned = expr.to_owned();

    let values = run_cancellable(py, move |cancel| {
        query_scalars_cancel(&bytes, fmt_opt, lang_id, &expr_owned, &*cancel).map_err(ffi_err)
    })?;

    if as_json {
        let json_bytes = scalar_to_json_bytes(&ScalarValue::List(values)).map_err(ffi_err)?;
        return Ok(PyBytes::new(py, &json_bytes).into_any().unbind());
    }
    let list = PyList::empty(py);
    for v in &values {
        list.append(scalar_to_py(py, v)?)?;
    }
    Ok(list.into_any().unbind())
}

/// Evaluates query `expr` in `lang` (default `"sql"`) and returns a zero-copy [`RecordBatchStream`].
///
/// Accepts `BytesLike`, `Table`, `RecordBatch`, `RecordBatchStream`, or any Arrow PyCapsule object
/// (routing Arrow streams directly through [`ArrowStreamTableSource`] for pushdown & projection).
#[pyfunction]
#[pyo3(signature = (data, expr, lang="sql", format=None, *, params=None, options=None))]
pub fn query_arrow(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    expr: &str,
    lang: &str,
    format: Option<&str>,
    params: Option<&Bound<'_, PyDict>>,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<RecordBatchStream> {
    if lang.eq_ignore_ascii_case("sql") {
        return sql(py, data, expr, params, format, options);
    }
    if params.is_some_and(|p| !p.is_empty()) {
        return Err(SturyInvalidOptionError::new_err(format!(
            "query parameters are only supported for SQL queries, got lang=`{lang}`"
        )));
    }
    if options.is_some_and(|o| !o.is_empty()) {
        return Err(SturyUnsupportedError::new_err(format!(
            "read options are only supported for SQL queries, got lang=`{lang}`"
        )));
    }
    if lang.eq_ignore_ascii_case("sq") || lang.eq_ignore_ascii_case("jq") {
        let lang_owned = lang.to_ascii_lowercase();
        let expr_owned = expr.to_owned();
        if let Some(parts) = try_extract_table_parts(py, data)? {
            return crate::arrow::query_batches_arrow(
                py,
                parts.names,
                parts.schema,
                parts.batches,
                parts.tz_table,
                &expr_owned,
                &lang_owned,
            );
        }
    }
    let bytes = extract_bytes(data)?;
    let lang_id = parse_lang_name(lang).map_err(ffi_err)?;
    let fmt_opt = format.map(parse_format).transpose()?;
    let expr_owned = expr.to_owned();

    py.detach(move || {
        let (stream, cancel) =
            query_stream_with_cancel(&bytes, fmt_opt, lang_id, &expr_owned).map_err(ffi_err)?;
        Ok(RecordBatchStream::new(stream, cancel))
    })
}
