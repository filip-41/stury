//! Compiled `stury.Model` and `stury.TypeAdapter` runtime.
//!
//! Strictly self-contained inside `bindings/python/src/model/` — ZERO Python concepts enter core
//! `stury` (`src/model/`, `src/formats/`, `src/ir/`, `src/engine/`).

pub mod batch;
pub mod dump;
pub mod errors;
pub mod hooks;
pub mod input;
pub mod plan;
pub mod schema;
pub mod sink;
pub mod spec;
pub mod tape;
pub mod validators;

use std::collections::HashSet;
use std::sync::Arc;

use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyDict, PyList};
use stury::FormatId;
use stury::formats::dispatch::ReadOptions;

use crate::arrow::try_extract_table_parts;
use crate::convert::{extract_input_bytes, parse_read_options, resolve_format};

pub use hooks::{_CompiledModel, _ModelBase};

/// Compiles a Python dict-encoded model/type specification into an immutable single-generation
/// [`_CompiledModel`] bundle (swapped atomically on `model_rebuild()`).
#[pyfunction]
pub fn _compile_model(spec_obj: &Bound<'_, PyAny>) -> PyResult<_CompiledModel> {
    let mut hooks = spec::HookTables::default();
    let root_cfg = spec::PlanConfig::default();
    let compiled_plan = Arc::new(plan::ModelPlan::compile_from_py(
        spec_obj, &mut hooks, root_cfg,
    )?);
    Ok(_CompiledModel::new(compiled_plan, hooks))
}

/// Validates a native Python object against a compiled model/type plan.
#[pyfunction]
#[pyo3(signature = (compiled, obj, *, strict=None))]
pub fn _validate_python(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    obj: &Bound<'_, PyAny>,
    strict: Option<bool>,
) -> PyResult<Py<PyAny>> {
    let plan = compiled.get().plan();
    let mut ctx = validators::ValCtx::new(py, compiled, plan);
    ctx.strict_override = strict;
    let mut ec = errors::ErrorCollector::new();
    let res = validators::validate_py_value(&mut ctx, plan.root, obj, plan.config.strict, &mut ec)?;
    if !ec.is_empty() {
        return Err(ec.into_py_err(py, &plan.config.name));
    }
    Ok(res.map(Bound::unbind).unwrap_or_else(|| py.None()))
}

/// Validates strict RFC 8259 JSON bytes/str directly via the `DemandSink` JSON path.
///
/// Immutable `bytes` are borrowed zero-copy; mutable `bytearray`/`memoryview` are copied upfront.
#[pyfunction]
#[pyo3(signature = (compiled, data))]
pub fn _validate_json(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    data: &Bound<'_, PyAny>,
) -> PyResult<Py<PyAny>> {
    let input = extract_input_bytes(data)?;
    sink::validate_json_bytes(py, compiled, input.as_slice(), None)
}

/// Validates `options` dict keys/values upfront (used by lazy `iter_validate` on empty streams).
#[pyfunction]
#[pyo3(signature = (options=None))]
pub fn _check_read_options(options: Option<&Bound<'_, PyDict>>) -> PyResult<()> {
    let ro = parse_read_options(options)?;
    let _ = ro_dup_override(&ro)?;
    Ok(())
}

fn ro_dup_override(ro: &ReadOptions) -> PyResult<Option<spec::DuplicateMode>> {
    match ro.duplicates {
        None => Ok(None),
        Some(0) => Ok(Some(spec::DuplicateMode::Last)),
        Some(1) => Ok(Some(spec::DuplicateMode::First)),
        Some(2) => Ok(Some(spec::DuplicateMode::Refuse)),
        Some(3) => Err(crate::error::SturyUnsupportedError::new_err(
            "read option duplicates='all' is not supported for model validation",
        )),
        Some(other) => Err(crate::error::SturyInvalidOptionError::new_err(format!(
            "invalid 'duplicates' mode {other}"
        ))),
    }
}

/// Validates encoded bytes in any supported format:
/// - `json` -> `DemandSink` JSON path
/// - `ndjson` / `rfc7464` -> `DemandSink` JSON stream decoder (`rec[lo..]`)
/// - all other formats -> `TreeTape`/`CapturedVal` path (`with_doc_tape`)
#[pyfunction]
#[pyo3(signature = (compiled, data, format=None, *, options=None))]
pub fn _validate_bytes(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<Py<PyAny>> {
    let ro: ReadOptions = parse_read_options(options)?;
    let dup_override = ro_dup_override(&ro)?;
    let input = extract_input_bytes(data)?;
    let slice = input.as_slice();
    let fmt = resolve_format(slice, format)?;
    match fmt {
        FormatId::Json => sink::validate_json_bytes(py, compiled, slice, dup_override),
        FormatId::Ndjson => {
            let items = sink::validate_json_stream(py, compiled, slice, false, dup_override)?;
            Ok(PyList::new(py, items)?.into_any().unbind())
        }
        FormatId::Rfc7464 => {
            let items = sink::validate_json_stream(py, compiled, slice, true, dup_override)?;
            Ok(PyList::new(py, items)?.into_any().unbind())
        }
        other => tape::validate_via_tape(py, compiled, slice, other, &ro, dup_override),
    }
}

/// Validates a batch of records from bytes (`ndjson`/`rfc7464`/multi-doc/JSON array) or Arrow
/// objects (`RecordBatch`, `Table`, `RecordBatchStream`) via the `DemandSink` JSON,
/// `TreeTape`/`CapturedVal`, or `VectorBatch`/Arrow path.
#[pyfunction]
#[pyo3(signature = (compiled, source, format=None, *, options=None))]
pub fn _validate_many(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    source: &Bound<'_, PyAny>,
    format: Option<&str>,
    options: Option<&Bound<'_, PyDict>>,
) -> PyResult<Py<PyAny>> {
    let ro = parse_read_options(options)?;
    let dup_override = ro_dup_override(&ro)?;
    // VectorBatch/Arrow path: `RecordBatch` / `Table` / `RecordBatchStream` / Arrow PyCapsule objects.
    if let Some(parts) = try_extract_table_parts(py, source)? {
        let mut out = Vec::new();
        for b in parts.batches.iter() {
            let mut items = batch::validate_batch(
                py,
                compiled,
                &parts.names,
                b,
                &parts.tz_table,
                dup_override,
            )?;
            out.append(&mut items);
        }
        return Ok(PyList::new(py, out)?.into_any().unbind());
    }

    let input = extract_input_bytes(source)?;
    let slice = input.as_slice();
    let fmt = resolve_format(slice, format)?;
    match fmt {
        FormatId::Ndjson => {
            let items = sink::validate_json_stream(py, compiled, slice, false, dup_override)?;
            Ok(PyList::new(py, items)?.into_any().unbind())
        }
        FormatId::Rfc7464 => {
            let items = sink::validate_json_stream(py, compiled, slice, true, dup_override)?;
            Ok(PyList::new(py, items)?.into_any().unbind())
        }
        FormatId::Json => {
            // If input is a JSON array, decode each element directly as a model item.
            let trimmed = slice
                .iter()
                .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
                .map_or(&[][..], |i| &slice[i..]);
            if trimmed.first() == Some(&b'[') {
                let items =
                    tape::validate_json_array_via_tape(py, compiled, slice, &ro, dup_override)?;
                return Ok(PyList::new(py, items)?.into_any().unbind());
            }
            let one = sink::validate_json_bytes(py, compiled, slice, dup_override)?;
            Ok(PyList::new(py, [one])?.into_any().unbind())
        }
        other => {
            let items =
                tape::validate_many_via_tape(py, compiled, slice, other, &ro, dup_override)?;
            Ok(PyList::new(py, items)?.into_any().unbind())
        }
    }
}

fn parse_str_set(obj: Option<&Bound<'_, PyAny>>) -> PyResult<Option<HashSet<String>>> {
    let Some(o) = obj else {
        return Ok(None);
    };
    if o.is_none() {
        return Ok(None);
    }
    let mut set = HashSet::new();
    for item in o.try_iter()? {
        let s: String = item?.extract()?;
        set.insert(s);
    }
    Ok(Some(set))
}

fn build_dump_opts(
    flags: [bool; 7],
    include: Option<&Bound<'_, PyAny>>,
    exclude: Option<&Bound<'_, PyAny>>,
) -> PyResult<dump::DumpOptions> {
    let [
        by_alias,
        exclude_unset,
        exclude_none,
        exclude_defaults,
        json_mode,
        compact,
        allow_inf_nan,
    ] = flags;
    let mut opts = dump::DumpOptions::default();
    (
        opts.by_alias,
        opts.exclude_unset,
        opts.exclude_none,
        opts.exclude_defaults,
    ) = (by_alias, exclude_unset, exclude_none, exclude_defaults);
    (opts.json_mode, opts.compact, opts.allow_inf_nan) = (json_mode, compact, allow_inf_nan);
    (opts.include, opts.exclude) = (parse_str_set(include)?, parse_str_set(exclude)?);
    Ok(opts)
}

/// Dumps a `_ModelBase` instance into a Python `dict` (or custom serializer result).
#[pyfunction]
#[pyo3(signature = (
    model,
    *,
    by_alias=false,
    exclude_unset=false,
    exclude_none=false,
    exclude_defaults=false,
    json_mode=false,
    allow_inf_nan=true,
    include=None,
    exclude=None
))]
#[allow(clippy::too_many_arguments)]
pub fn _dump_model_py(
    py: Python<'_>,
    model: &Bound<'_, PyAny>,
    by_alias: bool,
    exclude_unset: bool,
    exclude_none: bool,
    exclude_defaults: bool,
    json_mode: bool,
    allow_inf_nan: bool,
    include: Option<&Bound<'_, PyAny>>,
    exclude: Option<&Bound<'_, PyAny>>,
) -> PyResult<Py<PyAny>> {
    let opts = build_dump_opts(
        [
            by_alias,
            exclude_unset,
            exclude_none,
            exclude_defaults,
            json_mode,
            true,
            allow_inf_nan,
        ],
        include,
        exclude,
    )?;
    if model.is_instance_of::<_ModelBase>() {
        Ok(dump::dump_model_to_py(py, model, &opts)?.unbind())
    } else {
        Ok(dump::dump_value_to_py(py, model.clone(), &opts)?.unbind())
    }
}

/// Serializes a `_ModelBase` instance (or value) to bytes in `format`.
#[pyfunction]
#[pyo3(signature = (
    obj,
    format="json",
    *,
    by_alias=false,
    exclude_unset=false,
    exclude_none=false,
    exclude_defaults=false,
    compact=true,
    allow_inf_nan=true,
    include=None,
    exclude=None
))]
#[allow(clippy::too_many_arguments)]
pub fn _dump_model_bytes(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    format: &str,
    by_alias: bool,
    exclude_unset: bool,
    exclude_none: bool,
    exclude_defaults: bool,
    compact: bool,
    allow_inf_nan: bool,
    include: Option<&Bound<'_, PyAny>>,
    exclude: Option<&Bound<'_, PyAny>>,
) -> PyResult<Py<PyBytes>> {
    let is_json = matches!(
        FormatId::from_name(format),
        Some(FormatId::Json | FormatId::Ndjson | FormatId::Rfc7464)
    );
    let opts = build_dump_opts(
        [
            by_alias,
            exclude_unset,
            exclude_none,
            exclude_defaults,
            is_json,
            compact,
            allow_inf_nan,
        ],
        include,
        exclude,
    )?;
    let bytes = dump::dump_to_bytes(py, obj, format, &opts)?;
    Ok(PyBytes::new(py, &bytes).unbind())
}

/// Registers compiled model classes and compiler/validator/dumper functions on `stury._stury`.
pub fn register(m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add_class::<_CompiledModel>()?;
    m.add_class::<_ModelBase>()?;
    m.add_function(wrap_pyfunction!(_compile_model, m)?)?;
    m.add_function(wrap_pyfunction!(_validate_python, m)?)?;
    m.add_function(wrap_pyfunction!(_validate_json, m)?)?;
    m.add_function(wrap_pyfunction!(_check_read_options, m)?)?;
    m.add_function(wrap_pyfunction!(_validate_bytes, m)?)?;
    m.add_function(wrap_pyfunction!(_validate_many, m)?)?;
    m.add_function(wrap_pyfunction!(_dump_model_py, m)?)?;
    m.add_function(wrap_pyfunction!(_dump_model_bytes, m)?)?;
    Ok(())
}
