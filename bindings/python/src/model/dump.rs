//! Model serializer (`model_dump`, `model_dump_json`, `model_dump_bytes`).
//!
//! **Exact `Decimal` & arbitrary-precision `int` invariant:**
//! - Direct JSON/NDJSON emission writes straight into `Vec<u8>`, checking `Decimal.is_finite()`
//!   first and emitting `str(obj)` — **NEVER** unbounded `__format__("f")` (which allocates
//!   100 MB on `Decimal("1e100000000")`)! Both `> 38`-digit `Decimal` and `> 128`-bit `int`
//!   preserve full precision verbatim.
//! - Non-JSON tree formats route through `stury::formats::dispatch::make_tree_writer` +
//!   `write_scalar`; tabular formats route through `make_batch_writer` over a `VectorBatch`.
//!   When a `Decimal` exceeds 38 digits or an `int` exceeds 128 bits on non-JSON/tabular writers,
//!   explicitly returns `SturyTypeError`.

use std::collections::HashSet;

use pyo3::prelude::*;
use pyo3::sync::PyOnceLock;
use pyo3::types::{
    PyBool, PyBytes, PyDict, PyFloat, PyFrozenSet, PyInt, PyList, PySet, PyString, PyTuple,
};
use stury::CapFlags;
use stury::FormatId;
use stury::formats::dispatch::{make_batch_writer, make_tree_writer};
use stury::model::columnar::{ColumnVector, LogicalType, ScalarValue, VectorBatch};
use stury::model::write::WriteOptions;

use super::hooks::{_CompiledModel, _ModelBase};
use super::plan::StructPlan;
use super::spec::{SerializerKind, WhenUsed};
use super::validators::cached_import;
use crate::convert::parse_format;
use crate::error::{SturyError, SturyTypeError, SturyUnsupportedError};

/// Options controlling `model_dump` / `model_dump_bytes` / `model_dump_json`.
#[derive(Debug, Clone, Default)]
pub struct DumpOptions {
    pub by_alias: bool,
    pub exclude_unset: bool,
    pub exclude_none: bool,
    pub exclude_defaults: bool,
    pub json_mode: bool,
    pub skip_wrap: bool,
    pub compact: bool,
    pub allow_inf_nan: bool,
    pub include: Option<HashSet<String>>,
    pub exclude: Option<HashSet<String>>,
}

impl DumpOptions {
    #[inline]
    fn nested(&self) -> Self {
        Self {
            by_alias: self.by_alias,
            exclude_unset: self.exclude_unset,
            exclude_none: self.exclude_none,
            exclude_defaults: self.exclude_defaults,
            json_mode: self.json_mode,
            skip_wrap: false,
            compact: self.compact,
            allow_inf_nan: self.allow_inf_nan,
            include: None,
            exclude: None,
        }
    }
}

static DATETIME_MOD: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static DECIMAL_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static UUID_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static PURE_PATH_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static ENUM_CLS: PyOnceLock<Py<PyAny>> = PyOnceLock::new();
static IDENTITY_FN: PyOnceLock<Py<PyAny>> = PyOnceLock::new();

fn identity_fn(py: Python<'_>) -> PyResult<Bound<'_, PyAny>> {
    let obj = IDENTITY_FN.get_or_try_init(py, || -> PyResult<Py<PyAny>> {
        let ns = PyDict::new(py);
        Ok(py.eval(c"lambda v: v", Some(&ns), None)?.unbind())
    })?;
    Ok(obj.bind(py).clone())
}

fn format_timedelta_iso(secs: f64) -> String {
    if secs == 0.0 {
        String::from("PT0S")
    } else if secs < 0.0 {
        format!("-PT{}S", -secs)
    } else {
        format!("PT{secs}S")
    }
}

fn when_used_matches(when: WhenUsed, json_mode: bool, is_none: bool) -> bool {
    match when {
        WhenUsed::Always => true,
        WhenUsed::Json => json_mode,
        WhenUsed::UnlessNone => !is_none,
        WhenUsed::JsonUnlessNone => json_mode && !is_none,
    }
}

fn apply_field_serializer<'py>(
    py: Python<'py>,
    compiled: &Bound<'py, _CompiledModel>,
    model_obj: &Bound<'py, PyAny>,
    hook: Option<super::spec::SerializerHook>,
    value: Bound<'py, PyAny>,
    json_mode: bool,
) -> PyResult<Bound<'py, PyAny>> {
    let Some(h) = hook else {
        return Ok(value);
    };
    if !when_used_matches(h.when_used, json_mode, value.is_none()) {
        return Ok(value);
    }
    let Some(func) = compiled.get().serializer(py, h.hook_id) else {
        return Ok(value);
    };
    match h.kind {
        SerializerKind::Plain => {
            if h.takes_self {
                func.bind(py).call1((model_obj, value))
            } else {
                func.bind(py).call1((value,))
            }
        }
        SerializerKind::Wrap => {
            // Wrap serializers receive `(self, value, handler)` or `(value, handler)`.
            let identity = identity_fn(py)?;
            if h.takes_self {
                func.bind(py).call1((model_obj, value, identity))
            } else {
                func.bind(py).call1((value, identity))
            }
        }
    }
}

fn should_skip_field(name: &str, alias: &str, is_set: bool, opts: &DumpOptions) -> bool {
    if opts.exclude_unset && !is_set {
        return true;
    }
    if let Some(ref inc) = opts.include
        && !inc.contains(name)
        && !inc.contains(alias)
    {
        return true;
    }
    if let Some(ref exc) = opts.exclude
        && (exc.contains(name) || exc.contains(alias))
    {
        return true;
    }
    false
}

/// Dumps a `_ModelBase` instance into a Python `dict` (or custom object if `@model_serializer`
/// returns a non-dict).
pub fn dump_model_to_py<'py>(
    py: Python<'py>,
    obj: &Bound<'py, PyAny>,
    opts: &DumpOptions,
) -> PyResult<Bound<'py, PyAny>> {
    let mut active = HashSet::new();
    dump_model_to_py_inner(py, obj, opts, 0, &mut active)
}

fn dump_model_to_py_inner<'py>(
    py: Python<'py>,
    obj: &Bound<'py, PyAny>,
    opts: &DumpOptions,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<Bound<'py, PyAny>> {
    if depth > MAX_DUMP_DEPTH {
        return Err(SturyError::new_err("max serialization depth exceeded"));
    }
    let ptr_id = obj.as_ptr() as usize;
    if !active.insert(ptr_id) {
        return Err(SturyError::new_err(
            "circular reference detected during model serialization",
        ));
    }
    let res = dump_model_to_py_body(py, obj, opts, depth, active);
    active.remove(&ptr_id);
    res
}

fn dump_model_to_py_body<'py>(
    py: Python<'py>,
    obj: &Bound<'py, PyAny>,
    opts: &DumpOptions,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<Bound<'py, PyAny>> {
    let base = obj.cast::<_ModelBase>()?;
    let Some(compiled_py) = base.get().compiled_clone(py) else {
        return Ok(PyDict::new(py).into_any());
    };
    let compiled = compiled_py.bind(py);
    let plan = compiled.get().plan();
    let Some(sp) = plan.root_struct() else {
        return Ok(PyDict::new(py).into_any());
    };

    if !opts.skip_wrap {
        for ms in sp.model_serializers.iter().rev() {
            if !when_used_matches(ms.when_used, opts.json_mode, false) {
                continue;
            }
            let Some(func) = compiled.get().serializer(py, ms.hook_id) else {
                continue;
            };
            match ms.kind {
                SerializerKind::Plain => return func.bind(py).call1((obj,)),
                SerializerKind::Wrap => {
                    let locals = PyDict::new(py);
                    locals.set_item("_stury_obj", obj)?;
                    locals.set_item("_stury_by_alias", opts.by_alias)?;
                    locals.set_item("_stury_exclude_unset", opts.exclude_unset)?;
                    locals.set_item("_stury_exclude_none", opts.exclude_none)?;
                    locals.set_item("_stury_exclude_defaults", opts.exclude_defaults)?;
                    locals.set_item("_stury_json_mode", opts.json_mode)?;
                    locals.set_item("_stury_allow_inf_nan", opts.allow_inf_nan)?;
                    locals.set_item(
                        "_stury_include",
                        opts.include
                            .as_ref()
                            .map(|s| s.iter().cloned().collect::<Vec<_>>()),
                    )?;
                    locals.set_item(
                        "_stury_exclude",
                        opts.exclude
                            .as_ref()
                            .map(|s| s.iter().cloned().collect::<Vec<_>>()),
                    )?;
                    let handler = py.eval(
                        c"lambda: _stury_obj._stury_default_dump(by_alias=_stury_by_alias, exclude_unset=_stury_exclude_unset, exclude_none=_stury_exclude_none, exclude_defaults=_stury_exclude_defaults, json_mode=_stury_json_mode, allow_inf_nan=_stury_allow_inf_nan, include=_stury_include, exclude=_stury_exclude)",
                        Some(&locals),
                        None,
                    )?;
                    // Propagate wrap-serializer exceptions cleanly (never swallow `Err`).
                    return func.bind(py).call1((obj, handler));
                }
            }
        }
    }

    let dict = dump_struct_fields_to_dict(py, obj, base, compiled, sp, opts, depth, active)?;
    Ok(dict.into_any())
}

fn matches_default<'py>(
    py: Python<'py>,
    compiled: &Bound<'py, _CompiledModel>,
    default: super::spec::DefaultKind,
    val: &Bound<'py, PyAny>,
) -> bool {
    match default {
        super::spec::DefaultKind::Value(dv_id) => compiled
            .get()
            .default_value(py, dv_id)
            .is_some_and(|dv| val.eq(dv.bind(py)).unwrap_or(false)),
        super::spec::DefaultKind::Factory(df_id) => compiled
            .get()
            .default_factory(py, df_id)
            .and_then(|df| df.bind(py).call0().ok())
            .is_some_and(|dv| val.eq(&dv).unwrap_or(false)),
        super::spec::DefaultKind::Required | super::spec::DefaultKind::Omit => false,
    }
}

#[allow(clippy::too_many_arguments)]
fn dump_struct_fields_to_dict<'py>(
    py: Python<'py>,
    obj: &Bound<'py, PyAny>,
    base: &Bound<'py, _ModelBase>,
    compiled: &Bound<'py, _CompiledModel>,
    sp: &StructPlan,
    opts: &DumpOptions,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<Bound<'py, PyDict>> {
    let out = PyDict::new(py);
    let child_opts = opts.nested();
    let slots = base.get().snapshot_slots(py);
    for (idx, fp) in sp.fields.iter().enumerate() {
        if fp.exclude {
            continue;
        }
        // `by_alias=True` strictly prefers `serialization_alias` (or field `alias`), never `validation_alias`.
        let key = if opts.by_alias {
            fp.serialization_alias.as_deref().unwrap_or(&fp.name)
        } else {
            &fp.name
        };
        let is_set = base.get().is_field_set(idx);
        if should_skip_field(&fp.name, key, is_set, opts) {
            continue;
        }
        let Some(raw_val) = slots.get(idx) else {
            continue;
        };
        let val_bound = raw_val.bind(py).clone();
        if opts.exclude_defaults && matches_default(py, compiled, fp.default, &val_bound) {
            continue;
        }
        let ser = if fp.serializer.is_some() {
            let raw_ser = apply_field_serializer(
                py,
                compiled,
                obj,
                fp.serializer,
                val_bound,
                opts.json_mode,
            )?;
            dump_value_to_py_inner(py, raw_ser, &child_opts, depth + 1, active)?
        } else {
            dump_value_to_py_inner(py, val_bound, &child_opts, depth + 1, active)?
        };
        if opts.exclude_none && ser.is_none() {
            continue;
        }
        out.set_item(key, ser)?;
    }

    // Include `@computed_field` properties.
    for cf in sp.computed_fields.iter() {
        let key = if opts.by_alias {
            cf.alias.as_deref().unwrap_or(&cf.name)
        } else {
            &cf.name
        };
        if should_skip_field(&cf.name, key, true, opts) {
            continue;
        }
        let Some(func) = compiled.get().computed_fn(py, cf.hook_id) else {
            continue;
        };
        let raw = func.bind(py).call1((obj,))?;
        let dumped = dump_value_to_py_inner(py, raw, &child_opts, depth + 1, active)?;
        if opts.exclude_none && dumped.is_none() {
            continue;
        }
        out.set_item(key, dumped)?;
    }

    // Include `extra="allow"` dictionary items.
    if let Some(extra_py) = base.get().extra_clone(py) {
        for (k, v) in extra_py.bind(py).iter() {
            let ks: String = k.extract()?;
            if should_skip_field(&ks, &ks, true, opts) {
                continue;
            }
            let dumped = dump_value_to_py_inner(py, v, &child_opts, depth + 1, active)?;
            if opts.exclude_none && dumped.is_none() {
                continue;
            }
            out.set_item(k, dumped)?;
        }
    }

    Ok(out)
}

pub fn dump_value_to_py<'py>(
    py: Python<'py>,
    val: Bound<'py, PyAny>,
    opts: &DumpOptions,
) -> PyResult<Bound<'py, PyAny>> {
    let mut active = HashSet::new();
    dump_value_to_py_inner(py, val, opts, 0, &mut active)
}

fn dump_value_to_py_inner<'py>(
    py: Python<'py>,
    val: Bound<'py, PyAny>,
    opts: &DumpOptions,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<Bound<'py, PyAny>> {
    if depth > MAX_DUMP_DEPTH {
        return Err(SturyError::new_err("max serialization depth exceeded"));
    }
    if val.is_none() {
        return Ok(val);
    }
    if val.is_instance_of::<_ModelBase>() {
        return dump_model_to_py_inner(py, &val, opts, depth + 1, active);
    }
    if opts.json_mode {
        if let Ok(enum_cls) = cached_import(py, &ENUM_CLS, "enum", Some("Enum"))
            && val.is_instance(&enum_cls)?
        {
            return dump_value_to_py_inner(py, val.getattr("value")?, opts, depth + 1, active);
        }
        if let Ok(f) = val.cast::<PyFloat>() {
            if !f.value().is_finite() && !opts.allow_inf_nan {
                return Err(SturyTypeError::new_err(
                    "non-finite float not allowed in JSON",
                ));
            }
            return Ok(val);
        }
        if let Ok(dt_mod) = cached_import(py, &DATETIME_MOD, "datetime", None) {
            // Check datetime BEFORE date (datetime is a subclass of date).
            let dt_cls = dt_mod.getattr("datetime")?;
            let date_cls = dt_mod.getattr("date")?;
            let time_cls = dt_mod.getattr("time")?;
            let td_cls = dt_mod.getattr("timedelta")?;
            if val.is_instance(&dt_cls)?
                || val.is_instance(&date_cls)?
                || val.is_instance(&time_cls)?
            {
                return val.call_method0("isoformat");
            }
            if val.is_instance(&td_cls)? {
                let secs: f64 = val.call_method0("total_seconds")?.extract()?;
                return Ok(format_timedelta_iso(secs).into_pyobject(py)?.into_any());
            }
        }
        if let Ok(dec_cls) = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))
            && val.is_instance(&dec_cls)?
        {
            if !val.call_method0("is_finite")?.extract::<bool>()? && !opts.allow_inf_nan {
                return Err(SturyTypeError::new_err("non-finite Decimal not allowed"));
            }
            // Emit `str(obj)` directly — NEVER unbounded `__format__("f")`!
            return val.str().map(|s| s.into_any());
        }
        if let Ok(uuid_cls) = cached_import(py, &UUID_CLS, "uuid", Some("UUID"))
            && val.is_instance(&uuid_cls)?
        {
            return val.str().map(|s| s.into_any());
        }
        if let Ok(path_cls) = cached_import(py, &PURE_PATH_CLS, "pathlib", Some("PurePath"))
            && val.is_instance(&path_cls)?
        {
            return val.str().map(|s| s.into_any());
        }
        if let Ok(b) = val.cast::<PyBytes>() {
            return Ok(String::from_utf8_lossy(b.as_bytes())
                .into_owned()
                .into_pyobject(py)?
                .into_any());
        }
    }
    if let Ok(list) = val.cast::<PyList>() {
        let pid = list.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let out = PyList::empty(py);
        let res = (|| -> PyResult<()> {
            for it in list.iter() {
                out.append(dump_value_to_py_inner(py, it, opts, depth + 1, active)?)?;
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(out.into_any());
    }
    if let Ok(tup) = val.cast::<PyTuple>() {
        let mut items = Vec::with_capacity(tup.len());
        for it in tup.iter() {
            items.push(dump_value_to_py_inner(py, it, opts, depth + 1, active)?);
        }
        if opts.json_mode {
            return Ok(PyList::new(py, items)?.into_any());
        }
        return Ok(PyTuple::new(py, items)?.into_any());
    }
    if let Ok(set) = val.cast::<PySet>() {
        let out = PyList::empty(py);
        for it in set.iter() {
            out.append(dump_value_to_py_inner(py, it, opts, depth + 1, active)?)?;
        }
        if opts.json_mode {
            return Ok(out.into_any());
        }
        return Ok(PySet::new(py, out.iter())?.into_any());
    }
    if let Ok(fset) = val.cast::<PyFrozenSet>() {
        let out = PyList::empty(py);
        for it in fset.iter() {
            out.append(dump_value_to_py_inner(py, it, opts, depth + 1, active)?)?;
        }
        if opts.json_mode {
            return Ok(out.into_any());
        }
        return Ok(PyFrozenSet::new(py, out.iter())?.into_any());
    }
    if let Ok(dict) = val.cast::<PyDict>() {
        let pid = dict.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let out = PyDict::new(py);
        let res = (|| -> PyResult<()> {
            for (k, v) in dict.iter() {
                let dk = if opts.json_mode {
                    if k.cast::<PyString>().is_ok() {
                        k
                    } else {
                        k.str()?.into_any()
                    }
                } else {
                    k
                };
                out.set_item(dk, dump_value_to_py_inner(py, v, opts, depth + 1, active)?)?;
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(out.into_any());
    }
    Ok(val)
}

/// Writes an escaped RFC 8259 JSON string directly into `out`.
fn write_json_str_bytes(s: &str, out: &mut Vec<u8>) {
    out.push(b'"');
    let bytes = s.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let esc: Option<&[u8]> = match b {
            b'"' => Some(b"\\\""),
            b'\\' => Some(b"\\\\"),
            0x08 => Some(b"\\b"),
            0x0C => Some(b"\\f"),
            b'\n' => Some(b"\\n"),
            b'\r' => Some(b"\\r"),
            b'\t' => Some(b"\\t"),
            0x00..=0x1F => None,
            _ => continue,
        };
        if start < i {
            out.extend_from_slice(&bytes[start..i]);
        }
        if let Some(e) = esc {
            out.extend_from_slice(e);
        } else {
            const HEX: &[u8; 16] = b"0123456789abcdef";
            out.extend_from_slice(&[
                b'\\',
                b'u',
                b'0',
                b'0',
                HEX[(b >> 4) as usize],
                HEX[(b & 0xF) as usize],
            ]);
        }
        start = i + 1;
    }
    if start < bytes.len() {
        out.extend_from_slice(&bytes[start..]);
    }
    out.push(b'"');
}

#[inline]
fn write_json_indent(out: &mut Vec<u8>, level: usize) {
    out.push(b'\n');
    for _ in 0..level {
        out.extend_from_slice(b"  ");
    }
}

/// Emits a Python object directly as RFC 8259 JSON bytes, preserving arbitrary-precision
/// `Decimal` (via `is_finite()` + `str(obj)`, NEVER `__format__("f")`) and `> 128`-bit `int`.
pub fn emit_json_bytes(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    opts: &DumpOptions,
    out: &mut Vec<u8>,
) -> PyResult<()> {
    let mut active = HashSet::new();
    let indent_depth = (!opts.compact).then_some(0);
    emit_json_depth(py, obj, opts, out, 0, indent_depth, &mut active)
}

const MAX_DUMP_DEPTH: usize = 512;

fn emit_json_depth(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    opts: &DumpOptions,
    out: &mut Vec<u8>,
    depth: usize,
    indent_depth: Option<usize>,
    active: &mut HashSet<usize>,
) -> PyResult<()> {
    if depth > MAX_DUMP_DEPTH {
        return Err(SturyError::new_err("max serialization depth exceeded"));
    }
    if obj.is_none() {
        out.extend_from_slice(b"null");
        return Ok(());
    }
    let next_indent = indent_depth.map(|d| d + 1);
    if obj.is_instance_of::<_ModelBase>() {
        let pid = obj.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let res = (|| -> PyResult<()> {
            let base = obj.cast::<_ModelBase>()?;
            if let Some(compiled_py) = base.get().compiled_clone(py) {
                let compiled = compiled_py.bind(py);
                if let Some(sp) = compiled.get().plan().root_struct() {
                    // Fast path: emit model fields directly to JSON bytes without allocating an intermediate dict
                    // when there are no model_serializers.
                    if sp.model_serializers.is_empty() {
                        let child_opts = opts.nested();
                        let slots = base.get().snapshot_slots(py);
                        out.push(b'{');
                        let mut first = true;
                        for (idx, fp) in sp.fields.iter().enumerate() {
                            if fp.exclude {
                                continue;
                            }
                            // `by_alias=True` strictly prefers `serialization_alias` (or field `alias`), never `validation_alias`.
                            let key = if opts.by_alias {
                                fp.serialization_alias.as_deref().unwrap_or(&fp.name)
                            } else {
                                &fp.name
                            };
                            let is_set = base.get().is_field_set(idx);
                            if should_skip_field(&fp.name, key, is_set, opts) {
                                continue;
                            }
                            let Some(raw_val) = slots.get(idx) else {
                                continue;
                            };
                            let val_b = raw_val.bind(py).clone();
                            if opts.exclude_defaults
                                && matches_default(py, compiled, fp.default, &val_b)
                            {
                                continue;
                            }
                            let ser = apply_field_serializer(
                                py,
                                compiled,
                                obj,
                                fp.serializer,
                                val_b,
                                true,
                            )?;
                            if opts.exclude_none && ser.is_none() {
                                continue;
                            }
                            if !first {
                                out.push(b',');
                            }
                            first = false;
                            if let Some(d) = next_indent {
                                write_json_indent(out, d);
                            }
                            write_json_str_bytes(key, out);
                            out.push(b':');
                            if indent_depth.is_some() {
                                out.push(b' ');
                            }
                            emit_json_depth(
                                py,
                                &ser,
                                &child_opts,
                                out,
                                depth + 1,
                                next_indent,
                                active,
                            )?;
                        }
                        for cf in sp.computed_fields.iter() {
                            let key = if opts.by_alias {
                                cf.alias.as_deref().unwrap_or(&cf.name)
                            } else {
                                &cf.name
                            };
                            if should_skip_field(&cf.name, key, true, opts) {
                                continue;
                            }
                            let Some(func) = compiled.get().computed_fn(py, cf.hook_id) else {
                                continue;
                            };
                            let raw = func.bind(py).call1((obj,))?;
                            if opts.exclude_none && raw.is_none() {
                                continue;
                            }
                            if !first {
                                out.push(b',');
                            }
                            first = false;
                            if let Some(d) = next_indent {
                                write_json_indent(out, d);
                            }
                            write_json_str_bytes(key, out);
                            out.push(b':');
                            if indent_depth.is_some() {
                                out.push(b' ');
                            }
                            emit_json_depth(
                                py,
                                &raw,
                                &child_opts,
                                out,
                                depth + 1,
                                next_indent,
                                active,
                            )?;
                        }
                        if let Some(extra_py) = base.get().extra_clone(py) {
                            for (k, v) in extra_py.bind(py).iter() {
                                let ks = k.str()?.to_cow()?.into_owned();
                                if should_skip_field(&ks, &ks, true, opts) {
                                    continue;
                                }
                                if opts.exclude_none && v.is_none() {
                                    continue;
                                }
                                if !first {
                                    out.push(b',');
                                }
                                first = false;
                                if let Some(d) = next_indent {
                                    write_json_indent(out, d);
                                }
                                write_json_str_bytes(&ks, out);
                                out.push(b':');
                                if indent_depth.is_some() {
                                    out.push(b' ');
                                }
                                emit_json_depth(
                                    py,
                                    &v,
                                    &child_opts,
                                    out,
                                    depth + 1,
                                    next_indent,
                                    active,
                                )?;
                            }
                        }
                        if !first && let Some(d) = indent_depth {
                            write_json_indent(out, d);
                        }
                        out.push(b'}');
                        return Ok(());
                    }
                }
            }
            let dumped = dump_model_to_py_body(py, obj, opts, depth, active)?;
            let child_opts = opts.nested();
            emit_json_depth(
                py,
                &dumped,
                &child_opts,
                out,
                depth + 1,
                indent_depth,
                active,
            )
        })();
        active.remove(&pid);
        return res;
    }

    // Check `bool` strictly BEFORE `int` (bool subclasses int in Python).
    if let Ok(b) = obj.cast::<PyBool>() {
        out.extend_from_slice(if b.is_true() { b"true" } else { b"false" });
        return Ok(());
    }
    if let Ok(i) = obj.cast::<PyInt>() {
        if let Ok(v) = i.extract::<i64>() {
            out.extend_from_slice(v.to_string().as_bytes());
        } else {
            // Preserve arbitrary-precision `> 128`-bit Python integers verbatim (incl. Python 3.9/3.10 `IntEnum`).
            let s = py.get_type::<PyInt>().call_method1("__str__", (i,))?;
            out.extend_from_slice(s.str()?.to_cow()?.as_bytes());
        }
        return Ok(());
    }
    if let Ok(f) = obj.cast::<PyFloat>() {
        let v = f.value();
        if v.is_nan() {
            if opts.allow_inf_nan {
                out.extend_from_slice(b"NaN");
                return Ok(());
            }
            return Err(SturyTypeError::new_err("NaN float not allowed in JSON"));
        }
        if v.is_infinite() {
            if opts.allow_inf_nan {
                out.extend_from_slice(if v.is_sign_negative() {
                    b"-Infinity"
                } else {
                    b"Infinity"
                });
                return Ok(());
            }
            return Err(SturyTypeError::new_err(
                "Infinity float not allowed in JSON",
            ));
        }
        out.extend_from_slice(v.to_string().as_bytes());
        return Ok(());
    }
    if let Ok(s) = obj.cast::<PyString>() {
        write_json_str_bytes(&s.to_cow()?, out);
        return Ok(());
    }
    if let Ok(b) = obj.cast::<PyBytes>() {
        write_json_str_bytes(&String::from_utf8_lossy(b.as_bytes()), out);
        return Ok(());
    }
    if let Ok(enum_cls) = cached_import(py, &ENUM_CLS, "enum", Some("Enum"))
        && obj.is_instance(&enum_cls)?
    {
        return emit_json_depth(
            py,
            &obj.getattr("value")?,
            opts,
            out,
            depth + 1,
            indent_depth,
            active,
        );
    }
    if let Ok(dec_cls) = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))
        && obj.is_instance(&dec_cls)?
    {
        if !obj.call_method0("is_finite")?.extract::<bool>()? {
            if opts.allow_inf_nan {
                let s = obj.str()?.to_cow()?.into_owned();
                write_json_str_bytes(&s, out);
                return Ok(());
            }
            return Err(SturyTypeError::new_err(
                "non-finite Decimal not allowed in JSON",
            ));
        }
        // Emit `str(obj)` verbatim — preserves `> 38`-digit precision and NEVER calls unbounded `__format__("f")`!
        let s = obj.str()?;
        out.extend_from_slice(s.to_cow()?.as_bytes());
        return Ok(());
    }
    if let Ok(dt_mod) = cached_import(py, &DATETIME_MOD, "datetime", None) {
        // Check datetime BEFORE date.
        let dt_cls = dt_mod.getattr("datetime")?;
        let date_cls = dt_mod.getattr("date")?;
        let time_cls = dt_mod.getattr("time")?;
        let td_cls = dt_mod.getattr("timedelta")?;
        if obj.is_instance(&dt_cls)? || obj.is_instance(&date_cls)? || obj.is_instance(&time_cls)? {
            let iso = obj.call_method0("isoformat")?.str()?;
            write_json_str_bytes(&iso.to_cow()?, out);
            return Ok(());
        }
        if obj.is_instance(&td_cls)? {
            let secs: f64 = obj.call_method0("total_seconds")?.extract()?;
            write_json_str_bytes(&format_timedelta_iso(secs), out);
            return Ok(());
        }
    }
    if let Ok(uuid_cls) = cached_import(py, &UUID_CLS, "uuid", Some("UUID"))
        && obj.is_instance(&uuid_cls)?
    {
        write_json_str_bytes(&obj.str()?.to_cow()?, out);
        return Ok(());
    }
    if let Ok(path_cls) = cached_import(py, &PURE_PATH_CLS, "pathlib", Some("PurePath"))
        && obj.is_instance(&path_cls)?
    {
        write_json_str_bytes(&obj.str()?.to_cow()?, out);
        return Ok(());
    }
    if let Ok(list) = obj.cast::<PyList>() {
        let pid = list.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let res = (|| -> PyResult<()> {
            out.push(b'[');
            let mut first = true;
            for item in list.iter() {
                if !first {
                    out.push(b',');
                }
                first = false;
                if let Some(d) = next_indent {
                    write_json_indent(out, d);
                }
                emit_json_depth(py, &item, opts, out, depth + 1, next_indent, active)?;
            }
            if !first && let Some(d) = indent_depth {
                write_json_indent(out, d);
            }
            out.push(b']');
            Ok(())
        })();
        active.remove(&pid);
        return res;
    }
    if let Ok(tup) = obj.cast::<PyTuple>() {
        out.push(b'[');
        let mut first = true;
        for item in tup.iter() {
            if !first {
                out.push(b',');
            }
            first = false;
            if let Some(d) = next_indent {
                write_json_indent(out, d);
            }
            emit_json_depth(py, &item, opts, out, depth + 1, next_indent, active)?;
        }
        if !first && let Some(d) = indent_depth {
            write_json_indent(out, d);
        }
        out.push(b']');
        return Ok(());
    }
    if let Ok(set) = obj.cast::<PySet>() {
        out.push(b'[');
        let mut first = true;
        for item in set.iter() {
            if !first {
                out.push(b',');
            }
            first = false;
            if let Some(d) = next_indent {
                write_json_indent(out, d);
            }
            emit_json_depth(py, &item, opts, out, depth + 1, next_indent, active)?;
        }
        if !first && let Some(d) = indent_depth {
            write_json_indent(out, d);
        }
        out.push(b']');
        return Ok(());
    }
    if let Ok(fset) = obj.cast::<PyFrozenSet>() {
        out.push(b'[');
        let mut first = true;
        for item in fset.iter() {
            if !first {
                out.push(b',');
            }
            first = false;
            if let Some(d) = next_indent {
                write_json_indent(out, d);
            }
            emit_json_depth(py, &item, opts, out, depth + 1, next_indent, active)?;
        }
        if !first && let Some(d) = indent_depth {
            write_json_indent(out, d);
        }
        out.push(b']');
        return Ok(());
    }
    if let Ok(dict) = obj.cast::<PyDict>() {
        let pid = dict.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let res = (|| -> PyResult<()> {
            out.push(b'{');
            let mut first = true;
            for (k, v) in dict.iter() {
                if !first {
                    out.push(b',');
                }
                first = false;
                if let Some(d) = next_indent {
                    write_json_indent(out, d);
                }
                let ks = k.str()?;
                write_json_str_bytes(&ks.to_cow()?, out);
                out.push(b':');
                if indent_depth.is_some() {
                    out.push(b' ');
                }
                emit_json_depth(py, &v, opts, out, depth + 1, next_indent, active)?;
            }
            if !first && let Some(d) = indent_depth {
                write_json_indent(out, d);
            }
            out.push(b'}');
            Ok(())
        })();
        active.remove(&pid);
        return res;
    }
    Err(SturyTypeError::new_err(format!(
        "value of type `{}` is not JSON serializable",
        obj.get_type().name()?
    )))
}

/// Converts a Python object to a strict [`ScalarValue`] for non-JSON tree/tabular writers.
///
/// Explicitly returns [`SturyTypeError`] if a `Decimal` exceeds 38 digits or an `int` exceeds
/// 128 bits (rather than silently truncating or invoking unbounded `__format__("f")`).
fn py_to_strict_scalar(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    allow_inf_nan: bool,
) -> PyResult<ScalarValue> {
    let mut active = HashSet::new();
    py_to_strict_scalar_inner(py, obj, allow_inf_nan, 0, &mut active)
}

fn py_to_strict_scalar_inner(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    allow_inf_nan: bool,
    depth: usize,
    active: &mut HashSet<usize>,
) -> PyResult<ScalarValue> {
    if depth > MAX_DUMP_DEPTH {
        return Err(SturyError::new_err("max serialization depth exceeded"));
    }
    if obj.is_none() {
        return Ok(ScalarValue::Null);
    }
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
        return Err(SturyTypeError::new_err(
            "integer exceeds 128-bit range for non-JSON writer; use format='json' or 'ndjson'",
        ));
    }
    if let Ok(f) = obj.cast::<PyFloat>() {
        let v = f.value();
        if !v.is_finite() && !allow_inf_nan {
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
    if let Ok(dec_cls) = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))
        && obj.is_instance(&dec_cls)?
    {
        if !obj.call_method0("is_finite")?.extract::<bool>()? {
            return Err(SturyTypeError::new_err(
                "non-finite Decimal cannot be converted for non-JSON writer",
            ));
        }
        // Parse from bounded `str(obj)` (never unbounded `__format__("f")`!).
        let s = obj.str()?.to_cow()?.into_owned();
        return parse_decimal_to_scalar128(&s);
    }
    if let Ok(dict) = obj.cast::<PyDict>() {
        let pid = dict.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let mut fields = Vec::with_capacity(dict.len());
        let res = (|| -> PyResult<()> {
            for (k, v) in dict.iter() {
                let ks = k.str()?.to_cow()?.into_owned();
                fields.push((
                    ks.into_boxed_str(),
                    py_to_strict_scalar_inner(py, &v, allow_inf_nan, depth + 1, active)?,
                ));
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(ScalarValue::Struct(fields));
    }
    if let Ok(list) = obj.cast::<PyList>() {
        let pid = list.as_ptr() as usize;
        if !active.insert(pid) {
            return Err(SturyError::new_err(
                "circular reference detected during model serialization",
            ));
        }
        let mut items = Vec::with_capacity(list.len());
        let res = (|| -> PyResult<()> {
            for it in list.iter() {
                items.push(py_to_strict_scalar_inner(
                    py,
                    &it,
                    allow_inf_nan,
                    depth + 1,
                    active,
                )?);
            }
            Ok(())
        })();
        active.remove(&pid);
        res?;
        return Ok(ScalarValue::List(items));
    }
    if let Ok(tup) = obj.cast::<PyTuple>() {
        let mut items = Vec::with_capacity(tup.len());
        for it in tup.iter() {
            items.push(py_to_strict_scalar_inner(
                py,
                &it,
                allow_inf_nan,
                depth + 1,
                active,
            )?);
        }
        return Ok(ScalarValue::List(items));
    }
    if let Ok(set) = obj.cast::<PySet>() {
        let mut items = Vec::with_capacity(set.len());
        for it in set.iter() {
            items.push(py_to_strict_scalar_inner(
                py,
                &it,
                allow_inf_nan,
                depth + 1,
                active,
            )?);
        }
        return Ok(ScalarValue::List(items));
    }
    if let Ok(fset) = obj.cast::<PyFrozenSet>() {
        let mut items = Vec::with_capacity(fset.len());
        for it in fset.iter() {
            items.push(py_to_strict_scalar_inner(
                py,
                &it,
                allow_inf_nan,
                depth + 1,
                active,
            )?);
        }
        return Ok(ScalarValue::List(items));
    }
    if let Ok(enum_cls) = cached_import(py, &ENUM_CLS, "enum", Some("Enum"))
        && obj.is_instance(&enum_cls)?
    {
        return py_to_strict_scalar_inner(
            py,
            &obj.getattr("value")?,
            allow_inf_nan,
            depth + 1,
            active,
        );
    }
    if let Ok(dt_mod) = cached_import(py, &DATETIME_MOD, "datetime", None) {
        let dt_cls = dt_mod.getattr("datetime")?;
        let date_cls = dt_mod.getattr("date")?;
        let time_cls = dt_mod.getattr("time")?;
        if obj.is_instance(&dt_cls)? || obj.is_instance(&date_cls)? || obj.is_instance(&time_cls)? {
            let iso = obj.call_method0("isoformat")?.str()?.to_cow()?.into_owned();
            return Ok(ScalarValue::Utf8(iso));
        }
        let td_cls = dt_mod.getattr("timedelta")?;
        if obj.is_instance(&td_cls)? {
            let secs: f64 = obj.call_method0("total_seconds")?.extract()?;
            return Ok(ScalarValue::Utf8(format_timedelta_iso(secs)));
        }
    }
    // Fallback for uuid/path/other objects.
    let s = obj.str()?.to_cow()?.into_owned();
    Ok(ScalarValue::Utf8(s))
}

/// Parses a decimal string (possibly in scientific notation) into `ScalarValue::Decimal128`,
/// explicitly failing with [`SturyTypeError`] if precision exceeds 38 digits or scale overflows `i8`.
fn parse_decimal_to_scalar128(s: &str) -> PyResult<ScalarValue> {
    let (neg, rest) = match s.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, s.strip_prefix('+').unwrap_or(s)),
    };
    let (mant, exp) = match rest.find(['e', 'E']) {
        Some(idx) => {
            let e: i64 = rest[idx + 1..].parse().map_err(|_| {
                SturyTypeError::new_err(
                    "Decimal exponent out of range for non-JSON writer; use format='json'",
                )
            })?;
            (&rest[..idx], e)
        }
        None => (rest, 0i64),
    };
    let (int_part, frac_part) = match mant.split_once('.') {
        Some((i, f)) => (i, f),
        None => (mant, ""),
    };
    let mut digits = String::with_capacity(int_part.len() + frac_part.len());
    digits.push_str(int_part);
    digits.push_str(frac_part);
    let trimmed = digits.trim_start_matches('0');
    let sig_len = trimmed.len();
    if sig_len > 38 {
        return Err(SturyTypeError::new_err(
            "Decimal exceeds 38-digit precision for non-JSON writer; use format='json' or 'ndjson'",
        ));
    }
    let scale_i64 = (frac_part.len() as i64)
        .checked_sub(exp)
        .filter(|&sc| (-38..=38).contains(&sc))
        .ok_or_else(|| {
            SturyTypeError::new_err(
                "Decimal scale exceeds [-38, 38] range for non-JSON writer; use format='json' or 'ndjson'",
            )
        })?;
    let scale = scale_i64 as i8;
    let abs_val: i128 = if trimmed.is_empty() {
        0
    } else {
        trimmed.parse().map_err(|_| {
            SturyTypeError::new_err(
                "Decimal exceeds 128-bit range for non-JSON writer; use format='json' or 'ndjson'",
            )
        })?
    };
    let value = if neg { -abs_val } else { abs_val };
    let precision = sig_len.max(1).max(scale.max(0) as usize).min(38) as u8;
    Ok(ScalarValue::Decimal128 {
        value,
        precision,
        scale,
    })
}

/// Serializes a model (or arbitrary dumped value) to bytes in `format`.
pub fn dump_to_bytes(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
    format: &str,
    opts: &DumpOptions,
) -> PyResult<Vec<u8>> {
    let fmt = parse_format(format)?;
    match fmt {
        FormatId::Json => {
            let mut out = Vec::with_capacity(128);
            emit_json_bytes(py, obj, opts, &mut out)?;
            Ok(out)
        }
        FormatId::Ndjson => {
            let mut out = Vec::with_capacity(128);
            let line_opts = DumpOptions {
                compact: true,
                ..opts.clone()
            };
            emit_json_bytes(py, obj, &line_opts, &mut out)?;
            out.push(b'\n');
            Ok(out)
        }
        FormatId::Rfc7464 => {
            let mut out = Vec::with_capacity(128);
            out.push(0x1E);
            let line_opts = DumpOptions {
                compact: true,
                ..opts.clone()
            };
            emit_json_bytes(py, obj, &line_opts, &mut out)?;
            out.push(b'\n');
            Ok(out)
        }
        FormatId::Sqlite => Err(SturyUnsupportedError::new_err(
            "sqlite format is read-only and does not support writing",
        )),
        other => {
            let dumped = if obj.is_instance_of::<_ModelBase>() {
                dump_model_to_py(py, obj, opts)?
            } else {
                dump_value_to_py(py, obj.clone(), opts)?
            };
            let caps = other.caps().flags;
            let write_opts = WriteOptions {
                compact: opts.compact,
                ..WriteOptions::default()
            };
            if caps.contains(CapFlags::WRITE_TREE) {
                let scalar = py_to_strict_scalar(py, &dumped, opts.allow_inf_nan)?;
                let mut writer = make_tree_writer(other, write_opts)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                let mut out = Vec::new();
                writer
                    .write_scalar(&scalar, &mut out)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                writer
                    .finish(&mut out)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                return Ok(out);
            }
            if caps.contains(CapFlags::WRITE_BATCH) {
                let dict = dumped.cast::<PyDict>().map_err(|_| {
                    SturyTypeError::new_err(format!(
                        "tabular format `{}` requires a dict/model root",
                        other.name()
                    ))
                })?;
                let mut col_names: Vec<String> = Vec::with_capacity(dict.len());
                let mut schema: Vec<LogicalType> = Vec::with_capacity(dict.len());
                let mut cols: Vec<ColumnVector<'static>> = Vec::with_capacity(dict.len());
                for (k, v) in dict.iter() {
                    let name = k.str()?.to_cow()?.into_owned();
                    let sv = py_to_strict_scalar(py, &v, opts.allow_inf_nan)?;
                    let ty = sv.logical_type();
                    let cv = ColumnVector::try_from_scalars(ty.clone(), &[sv])
                        .ok_or_else(|| SturyTypeError::new_err("failed to build column vector"))?;
                    col_names.push(name);
                    schema.push(ty);
                    cols.push(cv);
                }
                let name_refs: Vec<&str> = col_names.iter().map(String::as_str).collect();
                let batch = VectorBatch::dense(cols, 1, 0);
                let mut writer = make_batch_writer(other, write_opts)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                let mut out = Vec::new();
                writer
                    .begin(&name_refs, &schema, &mut out)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                writer
                    .write_batch(&batch, &mut out)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                writer
                    .finish(&mut out)
                    .map_err(|e| SturyError::new_err(e.to_string()))?;
                return Ok(out);
            }
            Err(SturyUnsupportedError::new_err(format!(
                "format `{}` does not support writing",
                other.name()
            )))
        }
    }
}
