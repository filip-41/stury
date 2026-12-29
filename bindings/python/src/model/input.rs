//! Sealed dual-input validator abstraction (`ValInput<'py>`) for `stury.Model`.
//!
//! Monomorphizes over exactly two concrete types (`Bound<'py, PyAny>` and `CapturedVal`) so
//! Python dictionary lookups hit `PyDict::get_item` with pre-interned `Py<PyString>` keys at
//! zero dynamic-dispatch overhead while sharing every container, union, literal, enum, and
//! struct-validation path.

use std::ops::Deref;

use pyo3::prelude::*;
use pyo3::types::{
    PyBool, PyByteArray, PyBytes, PyDict, PyFloat, PyFrozenSet, PyInt, PyList, PySet, PyString,
    PyTuple,
};

use super::errors::{ErrorCollector, py_preview};
use super::hooks::_ModelBase;
use super::spec::{AliasStep, DuplicateMode, LiteralValue};
use super::validators::{
    CapturedVal, MAX_MODEL_DEPTH, ValCtx, decimal_from_text, float_to_exact_py_int, parse_date_py,
    parse_datetime_py, parse_path_py, parse_time_py, parse_timedelta_str, parse_uuid_py,
};
use crate::convert::{
    DATETIME_MOD, DECIMAL_CLS, PURE_PATH_CLS, UUID_CLS, cached_import, date32_to_py, ts64_to_py,
};

mod sealed {
    pub trait Sealed {}
    impl Sealed for pyo3::Bound<'_, pyo3::PyAny> {}
    impl Sealed for super::super::validators::CapturedVal {}
}

/// Match quality score used by SmartUnion `(fields_set_count, Exactness)` tie-breaking.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Exactness {
    Lax = 0,
    Strict = 1,
    Exact = 2,
}

/// Input representation kind (`Python` vs wire/`Captured`).
///
/// Mirrors `pydantic-core`'s `InputType::Python` vs `InputType::Json`: types without native wire
/// literals (`date`, `datetime`, `time`, `uuid`, `path`) accept ISO/string inputs in strict mode
/// when `KIND == InputKind::Captured`, while still requiring exact Python instances when
/// `KIND == InputKind::Python`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputKind {
    Python,
    Captured,
}

/// Zero-overhead carrier pairing a decoded value with its [`Exactness`] score.
#[derive(Clone, Copy, Debug)]
pub struct ValidationMatch<T> {
    pub value: T,
    pub exactness: Exactness,
}

impl<T> ValidationMatch<T> {
    #[inline(always)]
    pub const fn exact(value: T) -> Self {
        Self {
            value,
            exactness: Exactness::Exact,
        }
    }
    #[inline(always)]
    pub const fn strict(value: T) -> Self {
        Self {
            value,
            exactness: Exactness::Strict,
        }
    }
    #[inline(always)]
    pub const fn lax(value: T) -> Self {
        Self {
            value,
            exactness: Exactness::Lax,
        }
    }
}

/// Zero-copy string carrier avoiding unnecessary UTF-8 allocations across Python and Rust inputs.
pub enum EitherStr<'a, 'py> {
    Borrowed(&'a str),
    Py(Bound<'py, PyString>),
}

impl EitherStr<'_, '_> {
    #[inline]
    pub fn as_str(&self) -> PyResult<std::borrow::Cow<'_, str>> {
        match self {
            Self::Borrowed(s) => Ok(std::borrow::Cow::Borrowed(s)),
            Self::Py(ps) => ps.to_cow(),
        }
    }
}

/// Target Python sequence/set collection type for [`ValInput::as_seq_items`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SeqTarget {
    List,
    Tuple,
    Set,
    FrozenSet,
}

/// Return type shared by temporal/format-parsed `ValInput` validators (`date`, `datetime`, `time`,
/// `timedelta`, `uuid`, `path`).
pub type TemporalMatch<'py> =
    PyResult<Result<Option<ValidationMatch<Bound<'py, PyAny>>>, (&'static str, &'static str)>>;
pub type DecimalMatch<'py> =
    PyResult<Result<Option<ValidationMatch<Bound<'py, PyAny>>>, &'static str>>;

/// Pre-interned dual-key field handle for zero-overhead `PyDict` and Rust map lookups.
pub struct CompiledField {
    pub py_key: Py<PyString>,
    pub rust_key: Box<str>,
}

impl CompiledField {
    pub fn new(py: Python<'_>, name: &str) -> Self {
        Self {
            py_key: PyString::intern(py, name).unbind(),
            rust_key: name.into(),
        }
    }
}

/// Thin `Deref` wrapper so `PyDict::get_item` returns an owned `Bound` through `ValInput`.
#[derive(Clone)]
pub struct OwnedItem<T>(pub T);

impl<T> Deref for OwnedItem<T> {
    type Target = T;
    #[inline(always)]
    fn deref(&self) -> &T {
        &self.0
    }
}

/// Zero-cost `Copy` reference wrapper implementing `Deref<Target = T>` for `ValInput::Item`.
pub struct RefItem<'a, T>(pub &'a T);

impl<T> Clone for RefItem<'_, T> {
    #[inline(always)]
    fn clone(&self) -> Self {
        *self
    }
}

impl<T> Copy for RefItem<'_, T> {}

impl<T> Deref for RefItem<'_, T> {
    type Target = T;
    #[inline(always)]
    fn deref(&self) -> &T {
        self.0
    }
}

/// Outcome of a single `ValInput` lookup for an `AliasPath` suffix.
pub enum AliasLookup<T> {
    Found(T),
    Missing,
    DuplicateKey(String),
}

/// Sealed trait unifying `Bound<'py, PyAny>` and `CapturedVal` across all `PlanNode` arms.
pub trait ValInput<'py>: sealed::Sealed + Sized {
    const KIND: InputKind;
    type Item<'a>: Deref<Target = Self> + Clone
    where
        Self: 'a;

    fn is_none(&self) -> bool;
    fn preview(&self) -> String;
    fn cycle_id(&self) -> Option<usize>;
    fn to_py_output(&self, ctx: &ValCtx<'_, 'py>) -> PyResult<Bound<'py, PyAny>>;
    fn to_py_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>>;
    fn to_py_child_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>>;
    fn is_exact_model_instance(&self, cls: &Bound<'py, PyAny>) -> PyResult<bool>;

    fn validate_bool(&self, is_strict: bool) -> Option<ValidationMatch<bool>>;
    fn validate_int(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyAny>>>>;
    fn validate_float(&self, is_strict: bool) -> Option<ValidationMatch<f64>>;
    fn validate_str(
        &self,
        is_strict: bool,
        coerce_nums: bool,
    ) -> PyResult<Option<ValidationMatch<String>>>;
    fn validate_bytes(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyBytes>>>>;
    fn validate_decimal(&self, py: Python<'py>, is_strict: bool) -> DecimalMatch<'py>;
    fn validate_date(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py>;
    fn validate_datetime(&self, ctx: &ValCtx<'_, 'py>, is_strict: bool) -> TemporalMatch<'py>;
    fn validate_time(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py>;
    fn validate_timedelta(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py>;
    fn validate_uuid(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py>;
    fn validate_path(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py>;

    fn matches_literal(&self, lv: &LiteralValue) -> bool;

    /// Returns `true` when this input is a dict/object (checked before allocating struct scratch buffers).
    fn is_object(&self) -> bool;

    /// Returns the underlying `PyDict` reference for `InputKind::Python` inputs (`None` for `CapturedVal`).
    #[inline(always)]
    fn as_py_dict(&self) -> Option<&Bound<'py, PyDict>> {
        None
    }

    /// Zero-copy slice view when the input is a [`CapturedVal::Object`].
    #[inline]
    fn as_captured_object(&self) -> Option<&[(String, CapturedVal)]> {
        None
    }

    /// Extracts ordered elements and collection match [`Exactness`] for `target`.
    fn as_seq_items<'a>(&'a self, target: SeqTarget) -> Option<(Vec<Self::Item<'a>>, Exactness)>;

    /// Iterates `(key, value)` entries of a dict/object (no-op if not an object/dict).
    /// `f` receives `Err(preview)` if a Python dict key is not a `str`.
    fn for_each_object_entry<'a>(
        &'a self,
        f: impl FnMut(Result<EitherStr<'a, 'py>, String>, Self::Item<'a>) -> PyResult<()>,
    ) -> PyResult<()>;

    /// Looks up `discriminator` on a dict/object or `_ModelBase` instance.
    fn extract_discriminator_tag(
        &self,
        py: Python<'py>,
        field: &CompiledField,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Option<String>>;

    /// Follows an `AliasPath` suffix (`rest`) from a borrowed `Self::Item<'a>`, preserving `'a`.
    fn follow_alias_suffix_item<'a>(
        item: &Self::Item<'a>,
        rest: &[AliasStep],
        dup_mode: DuplicateMode,
    ) -> AliasLookup<Self::Item<'a>>
    where
        Self: 'a;
}

#[inline]
fn parse_bool_str(s: &str) -> Option<bool> {
    if s.len() > 5 {
        return None;
    }
    if s.eq_ignore_ascii_case("true")
        || s == "1"
        || s.eq_ignore_ascii_case("yes")
        || s.eq_ignore_ascii_case("on")
        || s.eq_ignore_ascii_case("t")
        || s.eq_ignore_ascii_case("y")
    {
        Some(true)
    } else if s.eq_ignore_ascii_case("false")
        || s == "0"
        || s.eq_ignore_ascii_case("no")
        || s.eq_ignore_ascii_case("off")
        || s.eq_ignore_ascii_case("f")
        || s.eq_ignore_ascii_case("n")
    {
        Some(false)
    } else {
        None
    }
}

impl<'py> ValInput<'py> for Bound<'py, PyAny> {
    const KIND: InputKind = InputKind::Python;
    type Item<'a>
        = OwnedItem<Bound<'py, PyAny>>
    where
        Self: 'a;

    #[inline(always)]
    fn is_none(&self) -> bool {
        PyAnyMethods::is_none(self)
    }

    fn preview(&self) -> String {
        py_preview(self)
    }

    #[inline(always)]
    fn cycle_id(&self) -> Option<usize> {
        Some(self.as_ptr() as usize)
    }

    #[inline(always)]
    fn to_py_output(&self, _ctx: &ValCtx<'_, 'py>) -> PyResult<Bound<'py, PyAny>> {
        Ok(self.clone())
    }

    #[inline(always)]
    fn to_py_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        _dup_mode: DuplicateMode,
        _ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_output(ctx)
    }

    #[inline(always)]
    fn to_py_child_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        _dup_mode: DuplicateMode,
        _ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>> {
        if ctx.depth > MAX_MODEL_DEPTH {
            return Err(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
        }
        Ok(self.clone())
    }

    #[inline]
    fn is_exact_model_instance(&self, cls: &Bound<'py, PyAny>) -> PyResult<bool> {
        self.is_instance(cls)
    }

    #[inline]
    fn validate_bool(&self, is_strict: bool) -> Option<ValidationMatch<bool>> {
        if let Ok(b) = self.cast::<PyBool>() {
            return Some(ValidationMatch::exact(b.is_true()));
        }
        if !is_strict {
            if let Ok(i) = self.cast::<PyInt>()
                && let Ok(v) = i.extract::<i64>()
                && (v == 0 || v == 1)
            {
                return Some(ValidationMatch::lax(v == 1));
            }
            if let Ok(s) = self.cast::<PyString>()
                && let Ok(cow) = s.to_cow()
                && let Some(b) = parse_bool_str(&cow)
            {
                return Some(ValidationMatch::lax(b));
            }
        }
        None
    }

    #[inline]
    fn validate_int(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyAny>>>> {
        // Check `bool` strictly BEFORE `int` because `bool` subclasses `int` in Python.
        if self.is_instance_of::<PyBool>() {
            if is_strict {
                return Ok(None);
            }
            let b = self.cast::<PyBool>()?.is_true();
            return Ok(Some(ValidationMatch::lax(
                (if b { 1i64 } else { 0i64 }).into_pyobject(py)?.into_any(),
            )));
        }
        if self.is_exact_instance_of::<PyInt>() {
            return Ok(Some(ValidationMatch::exact(self.clone())));
        }
        if self.is_instance_of::<PyInt>() {
            return Ok(Some(ValidationMatch::strict(self.clone())));
        }
        if !is_strict {
            if let Ok(f) = self.cast::<PyFloat>() {
                return Ok(float_to_exact_py_int(py, f.value()).map(ValidationMatch::lax));
            }
            if let Ok(s) = self.cast::<PyString>() {
                let t = s.to_cow()?;
                return Ok(py
                    .get_type::<PyInt>()
                    .call1((t.trim(),))
                    .ok()
                    .map(ValidationMatch::lax));
            }
        }
        Ok(None)
    }

    #[inline]
    fn validate_float(&self, is_strict: bool) -> Option<ValidationMatch<f64>> {
        if self.is_instance_of::<PyBool>() {
            return if is_strict {
                None
            } else {
                Some(ValidationMatch::lax(
                    if self.cast::<PyBool>().ok()?.is_true() {
                        1.0
                    } else {
                        0.0
                    },
                ))
            };
        }
        if self.is_exact_instance_of::<PyFloat>() {
            return self.extract::<f64>().ok().map(ValidationMatch::exact);
        }
        if self.is_instance_of::<PyFloat>() {
            return self.extract::<f64>().ok().map(ValidationMatch::strict);
        }
        if self.is_instance_of::<PyInt>() {
            return self.extract::<f64>().ok().map(ValidationMatch::strict);
        }
        if !is_strict {
            if let Ok(s) = self.cast::<PyString>() {
                return s
                    .to_cow()
                    .ok()?
                    .trim()
                    .parse::<f64>()
                    .ok()
                    .map(ValidationMatch::lax);
            }
            return self.extract::<f64>().ok().map(ValidationMatch::lax);
        }
        None
    }

    #[inline]
    fn validate_str(
        &self,
        is_strict: bool,
        coerce_nums: bool,
    ) -> PyResult<Option<ValidationMatch<String>>> {
        if let Ok(s) = self.cast::<PyString>() {
            let ex = if self.is_exact_instance_of::<PyString>() {
                Exactness::Exact
            } else {
                Exactness::Strict
            };
            return Ok(Some(ValidationMatch {
                value: s.to_cow()?.into_owned(),
                exactness: ex,
            }));
        }
        if !is_strict {
            if coerce_nums
                && (self.is_instance_of::<PyInt>() && !self.is_instance_of::<PyBool>()
                    || self.is_instance_of::<PyFloat>())
            {
                return Ok(Some(ValidationMatch::lax(
                    self.str()?.to_cow()?.into_owned(),
                )));
            }
            if let Ok(b) = self.cast::<PyBytes>() {
                return Ok(std::str::from_utf8(b.as_bytes())
                    .ok()
                    .map(|s| ValidationMatch::lax(s.to_owned())));
            }
        }
        Ok(None)
    }

    #[inline]
    fn validate_bytes(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyBytes>>>> {
        if let Ok(b) = self.cast::<PyBytes>() {
            return Ok(Some(ValidationMatch::exact(b.clone())));
        }
        if !is_strict {
            if let Ok(s) = self.cast::<PyString>() {
                return Ok(Some(ValidationMatch::lax(PyBytes::new(
                    py,
                    s.to_cow()?.as_bytes(),
                ))));
            }
            if let Ok(ba) = self.cast::<PyByteArray>() {
                return Ok(Some(ValidationMatch::lax(PyBytes::new(py, &ba.to_vec()))));
            }
        }
        Ok(None)
    }

    fn validate_decimal(&self, py: Python<'py>, is_strict: bool) -> DecimalMatch<'py> {
        let dec_cls = cached_import(py, &DECIMAL_CLS, "decimal", Some("Decimal"))?;
        if self.is_instance(&dec_cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict
            && !self.is_instance_of::<PyBool>()
            && (self.is_instance_of::<PyInt>()
                || self.is_instance_of::<PyString>()
                || self.is_instance_of::<PyFloat>())
        {
            let s = self.str()?;
            return Ok(match dec_cls.call1((s,)) {
                Ok(d) => Ok(Some(ValidationMatch::lax(d))),
                Err(_) => Err("decimal_parsing"),
            });
        }
        Ok(Ok(None))
    }

    fn validate_date(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
        let dt_cls = dt.getattr("datetime")?;
        let date_cls = dt.getattr("date")?;
        // Check `datetime` strictly BEFORE `date`!
        if self.is_instance(&dt_cls)? {
            if is_strict {
                return Ok(Ok(None));
            }
            return Ok(Ok(Some(ValidationMatch::lax(self.call_method0("date")?))));
        }
        if self.is_instance(&date_cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict && let Ok(s) = self.cast::<PyString>() {
            return Ok(match parse_date_py(py, &s.to_cow()?) {
                Ok(d) => Ok(Some(ValidationMatch::lax(d))),
                Err(m) => Err(("date_from_datetime_parsing", m)),
            });
        }
        Ok(Ok(None))
    }

    fn validate_datetime(&self, ctx: &ValCtx<'_, 'py>, is_strict: bool) -> TemporalMatch<'py> {
        let py = ctx.py;
        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
        let dt_cls = dt.getattr("datetime")?;
        if self.is_instance(&dt_cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict && let Ok(s) = self.cast::<PyString>() {
            return Ok(match parse_datetime_py(py, &s.to_cow()?) {
                Ok(d) => Ok(Some(ValidationMatch::lax(d))),
                Err(m) => Err(("datetime_from_date_parsing", m)),
            });
        }
        Ok(Ok(None))
    }

    fn validate_time(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
        let time_cls = dt.getattr("time")?;
        if self.is_instance(&time_cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict && let Ok(s) = self.cast::<PyString>() {
            return Ok(match parse_time_py(py, &s.to_cow()?) {
                Ok(t) => Ok(Some(ValidationMatch::lax(t))),
                Err(m) => Err(("time_parsing", m)),
            });
        }
        Ok(Ok(None))
    }

    fn validate_timedelta(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
        let td_cls = dt.getattr("timedelta")?;
        if self.is_instance(&td_cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict {
            if let Ok(s) = self.cast::<PyString>() {
                return Ok(match parse_timedelta_str(py, &s.to_cow()?) {
                    Ok(td) => Ok(Some(ValidationMatch::lax(td))),
                    Err(m) => Err(("time_delta_parsing", m)),
                });
            }
            if !self.is_instance_of::<PyBool>()
                && (self.is_instance_of::<PyInt>() || self.is_instance_of::<PyFloat>())
            {
                let td = self
                    .extract::<f64>()
                    .ok()
                    .filter(|secs| secs.is_finite())
                    .and_then(|secs| td_cls.call1((0, secs)).ok());
                return Ok(match td {
                    Some(td) => Ok(Some(ValidationMatch::lax(td))),
                    None => Err(("time_delta_parsing", "Input should be a valid duration")),
                });
            }
        }
        Ok(Ok(None))
    }

    fn validate_uuid(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let cls = cached_import(py, &UUID_CLS, "uuid", Some("UUID"))?;
        if self.is_instance(&cls)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict && let Ok(s) = self.cast::<PyString>() {
            return Ok(match parse_uuid_py(py, &s.to_cow()?) {
                Ok(u) => Ok(Some(ValidationMatch::lax(u))),
                Err(m) => Err(("uuid_parsing", m)),
            });
        }
        Ok(Ok(None))
    }

    fn validate_path(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let pure = cached_import(py, &PURE_PATH_CLS, "pathlib", Some("PurePath"))?;
        if self.is_instance(&pure)? {
            return Ok(Ok(Some(ValidationMatch::exact(self.clone()))));
        }
        if !is_strict && let Ok(s) = self.cast::<PyString>() {
            return Ok(match parse_path_py(py, &s.to_cow()?) {
                Ok(p) => Ok(Some(ValidationMatch::lax(p))),
                Err(m) => Err(("path_type", m)),
            });
        }
        Ok(Ok(None))
    }

    fn matches_literal(&self, lv: &LiteralValue) -> bool {
        match lv {
            LiteralValue::Null => PyAnyMethods::is_none(self),
            LiteralValue::Bool(b) => self.cast::<PyBool>().is_ok_and(|x| x.is_true() == *b),
            LiteralValue::Int(i) => {
                !self.is_instance_of::<PyBool>() && self.extract::<i64>().is_ok_and(|x| x == *i)
            }
            LiteralValue::Str(s) => self
                .cast::<PyString>()
                .ok()
                .and_then(|x| x.to_cow().ok())
                .is_some_and(|c| c.as_ref() == s.as_str()),
            LiteralValue::Bytes(b) => self
                .cast::<PyBytes>()
                .is_ok_and(|x| x.as_bytes() == b.as_slice()),
        }
    }

    #[inline(always)]
    fn is_object(&self) -> bool {
        self.is_instance_of::<PyDict>()
    }

    #[inline(always)]
    fn as_py_dict(&self) -> Option<&Bound<'py, PyDict>> {
        self.cast::<PyDict>().ok()
    }

    fn as_seq_items<'a>(&'a self, target: SeqTarget) -> Option<(Vec<Self::Item<'a>>, Exactness)> {
        if let Ok(list) = self.cast::<PyList>() {
            let ex = match target {
                SeqTarget::List => {
                    if self.is_exact_instance_of::<PyList>() {
                        Exactness::Exact
                    } else {
                        Exactness::Strict
                    }
                }
                SeqTarget::Tuple | SeqTarget::Set | SeqTarget::FrozenSet => Exactness::Lax,
            };
            return Some((list.iter().map(OwnedItem).collect(), ex));
        }
        if let Ok(tup) = self.cast::<PyTuple>() {
            let ex = match target {
                SeqTarget::Tuple => {
                    if self.is_exact_instance_of::<PyTuple>() {
                        Exactness::Exact
                    } else {
                        Exactness::Strict
                    }
                }
                SeqTarget::List | SeqTarget::Set | SeqTarget::FrozenSet => Exactness::Lax,
            };
            return Some((tup.iter().map(OwnedItem).collect(), ex));
        }
        if matches!(target, SeqTarget::Set | SeqTarget::FrozenSet) {
            if let Ok(set) = self.cast::<PySet>() {
                let ex = if target == SeqTarget::Set {
                    if self.is_exact_instance_of::<PySet>() {
                        Exactness::Exact
                    } else {
                        Exactness::Strict
                    }
                } else {
                    Exactness::Lax
                };
                return Some((set.iter().map(OwnedItem).collect(), ex));
            }
            if let Ok(fset) = self.cast::<PyFrozenSet>() {
                let ex = if target == SeqTarget::FrozenSet {
                    if self.is_exact_instance_of::<PyFrozenSet>() {
                        Exactness::Exact
                    } else {
                        Exactness::Strict
                    }
                } else {
                    Exactness::Lax
                };
                return Some((fset.iter().map(OwnedItem).collect(), ex));
            }
        }
        None
    }

    #[inline]
    fn for_each_object_entry<'a>(
        &'a self,
        mut f: impl FnMut(Result<EitherStr<'a, 'py>, String>, Self::Item<'a>) -> PyResult<()>,
    ) -> PyResult<()> {
        let Ok(dict) = self.cast::<PyDict>() else {
            return Ok(());
        };
        for (k_any, v) in dict.iter() {
            match k_any.cast_into::<PyString>() {
                Ok(ks) => f(Ok(EitherStr::Py(ks)), OwnedItem(v))?,
                Err(e) => f(Err(py_preview(&e.into_inner())), OwnedItem(v))?,
            }
        }
        Ok(())
    }

    fn extract_discriminator_tag(
        &self,
        py: Python<'py>,
        field: &CompiledField,
        _dup_mode: DuplicateMode,
        _ec: &mut ErrorCollector,
    ) -> PyResult<Option<String>> {
        let tag_obj: Option<Bound<'py, PyAny>> = if let Ok(d) = self.cast::<PyDict>() {
            d.get_item(field.py_key.bind(py))?
        } else if self.is_instance_of::<_ModelBase>() {
            self.getattr(field.py_key.bind(py)).ok()
        } else {
            None
        };
        match tag_obj {
            Some(v) => {
                if let Ok(b) = v.cast::<PyBool>() {
                    Ok(Some(if b.is_true() { "true" } else { "false" }.to_owned()))
                } else if let Ok(s) = v.cast::<PyString>() {
                    Ok(Some(s.to_cow()?.into_owned()))
                } else if v.is_instance_of::<PyInt>() {
                    Ok(Some(v.str()?.to_cow()?.into_owned()))
                } else {
                    Ok(None)
                }
            }
            None => Ok(None),
        }
    }

    fn follow_alias_suffix_item<'a>(
        item: &Self::Item<'a>,
        rest: &[AliasStep],
        _dup_mode: DuplicateMode,
    ) -> AliasLookup<Self::Item<'a>>
    where
        Self: 'a,
    {
        let mut cur = item.0.clone();
        for step in rest {
            match step {
                AliasStep::Key(k) => {
                    let Ok(d) = cur.cast::<PyDict>() else {
                        return AliasLookup::Missing;
                    };
                    let Ok(Some(next)) = d.get_item(k.as_str()) else {
                        return AliasLookup::Missing;
                    };
                    cur = next;
                }
                AliasStep::Index(i) => {
                    if let Ok(list) = cur.cast::<PyList>() {
                        let Ok(next) = list.get_item(*i) else {
                            return AliasLookup::Missing;
                        };
                        cur = next;
                    } else if let Ok(tup) = cur.cast::<PyTuple>() {
                        let Ok(next) = tup.get_item(*i) else {
                            return AliasLookup::Missing;
                        };
                        cur = next;
                    } else {
                        return AliasLookup::Missing;
                    }
                }
            }
        }
        AliasLookup::Found(OwnedItem(cur))
    }
}

impl<'py> ValInput<'py> for CapturedVal {
    const KIND: InputKind = InputKind::Captured;
    type Item<'a>
        = RefItem<'a, CapturedVal>
    where
        Self: 'a;

    #[inline(always)]
    fn is_none(&self) -> bool {
        matches!(self, Self::Null)
    }

    fn preview(&self) -> String {
        CapturedVal::preview(self)
    }

    #[inline(always)]
    fn cycle_id(&self) -> Option<usize> {
        None
    }

    #[inline]
    fn to_py_output(&self, ctx: &ValCtx<'_, 'py>) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth(ctx.py, ctx.depth.saturating_sub(1), ctx.tz_table)
    }

    #[inline]
    fn to_py_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth_with_dup(
            ctx.py,
            ctx.depth.saturating_sub(1),
            ctx.tz_table,
            dup_mode,
            ec,
        )
    }

    #[inline]
    fn to_py_child_output_with_dup(
        &self,
        ctx: &ValCtx<'_, 'py>,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Bound<'py, PyAny>> {
        self.to_py_depth_with_dup(ctx.py, ctx.depth, ctx.tz_table, dup_mode, ec)
    }

    #[inline(always)]
    fn is_exact_model_instance(&self, _cls: &Bound<'py, PyAny>) -> PyResult<bool> {
        Ok(false)
    }

    #[inline]
    fn validate_bool(&self, is_strict: bool) -> Option<ValidationMatch<bool>> {
        match self {
            Self::Bool(b) => Some(ValidationMatch::exact(*b)),
            Self::Int(n) if !is_strict && (*n == 0 || *n == 1) => {
                Some(ValidationMatch::lax(*n == 1))
            }
            Self::Uint(n) if !is_strict && (*n == 0 || *n == 1) => {
                Some(ValidationMatch::lax(*n == 1))
            }
            Self::Str(s) if !is_strict => parse_bool_str(s).map(ValidationMatch::lax),
            _ => None,
        }
    }

    #[inline]
    fn validate_int(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyAny>>>> {
        let out = match self {
            Self::Int(n) => Some(ValidationMatch::exact((*n).into_pyobject(py)?.into_any())),
            Self::Uint(n) => Some(ValidationMatch::exact((*n).into_pyobject(py)?.into_any())),
            Self::NumText(s) if !s.contains(['.', 'e', 'E']) => py
                .get_type::<PyInt>()
                .call1((s.as_str(),))
                .ok()
                .map(ValidationMatch::exact),
            Self::NumText(s) if !is_strict => s
                .parse::<f64>()
                .ok()
                .and_then(|f| float_to_exact_py_int(py, f))
                .map(ValidationMatch::lax),
            Self::Float(f) if !is_strict => float_to_exact_py_int(py, *f).map(ValidationMatch::lax),
            Self::Bool(b) if !is_strict => Some(ValidationMatch::lax(
                (if *b { 1i64 } else { 0i64 }).into_pyobject(py)?.into_any(),
            )),
            Self::Str(s) if !is_strict => py
                .get_type::<PyInt>()
                .call1((s.trim(),))
                .ok()
                .map(ValidationMatch::lax),
            _ => None,
        };
        Ok(out)
    }

    #[inline]
    fn validate_float(&self, is_strict: bool) -> Option<ValidationMatch<f64>> {
        match self {
            Self::Float(f) => Some(ValidationMatch::exact(*f)),
            Self::Int(n) => Some(ValidationMatch::strict(*n as f64)),
            Self::Uint(n) => Some(ValidationMatch::strict(*n as f64)),
            Self::NumText(s) => s.parse::<f64>().ok().map(|f| {
                if s.contains(['.', 'e', 'E']) {
                    ValidationMatch::exact(f)
                } else {
                    ValidationMatch::strict(f)
                }
            }),
            Self::Bool(b) if !is_strict => Some(ValidationMatch::lax(if *b { 1.0 } else { 0.0 })),
            Self::Str(s) if !is_strict => s.trim().parse::<f64>().ok().map(ValidationMatch::lax),
            _ => None,
        }
    }

    #[inline]
    fn validate_str(
        &self,
        is_strict: bool,
        coerce_nums: bool,
    ) -> PyResult<Option<ValidationMatch<String>>> {
        let out = match self {
            Self::Str(s) => Some(ValidationMatch::exact(s.clone())),
            Self::Int(n) if !is_strict && coerce_nums => Some(ValidationMatch::lax(n.to_string())),
            Self::Uint(n) if !is_strict && coerce_nums => Some(ValidationMatch::lax(n.to_string())),
            Self::Float(f) if !is_strict && coerce_nums => {
                Some(ValidationMatch::lax(f.to_string()))
            }
            Self::NumText(s) if !is_strict && coerce_nums => Some(ValidationMatch::lax(s.clone())),
            Self::Bytes(b) if !is_strict => std::str::from_utf8(b)
                .ok()
                .map(|s| ValidationMatch::lax(s.to_owned())),
            _ => None,
        };
        Ok(out)
    }

    #[inline]
    fn validate_bytes(
        &self,
        py: Python<'py>,
        is_strict: bool,
    ) -> PyResult<Option<ValidationMatch<Bound<'py, PyBytes>>>> {
        let out = match self {
            Self::Bytes(b) => Some(ValidationMatch::exact(PyBytes::new(py, b))),
            Self::Str(s) if !is_strict => {
                Some(ValidationMatch::lax(PyBytes::new(py, s.as_bytes())))
            }
            _ => None,
        };
        Ok(out)
    }

    fn validate_decimal(&self, py: Python<'py>, is_strict: bool) -> DecimalMatch<'py> {
        let (txt, exactness) = match self {
            Self::NumText(s) => {
                let ex = if s.contains(['.', 'e', 'E']) {
                    Exactness::Exact
                } else {
                    Exactness::Strict
                };
                (s.clone(), ex)
            }
            Self::Int(n) => (n.to_string(), Exactness::Strict),
            Self::Uint(n) => (n.to_string(), Exactness::Strict),
            Self::Float(f) if !is_strict => (f.to_string(), Exactness::Lax),
            Self::Str(s) if !is_strict => (s.trim().to_owned(), Exactness::Lax),
            _ => return Ok(Ok(None)),
        };
        Ok(match decimal_from_text(py, &txt) {
            Ok(dec) => Ok(Some(ValidationMatch {
                value: dec,
                exactness,
            })),
            Err(_) => Err("decimal_parsing"),
        })
    }

    fn validate_date(&self, py: Python<'py>, _is_strict: bool) -> TemporalMatch<'py> {
        match self {
            Self::Date32(d) => Ok(Ok(Some(ValidationMatch::exact(date32_to_py(py, *d)?)))),
            Self::Str(s) => Ok(match parse_date_py(py, s) {
                Ok(d) => Ok(Some(ValidationMatch::strict(d))),
                Err(m) => Err(("date_from_datetime_parsing", m)),
            }),
            _ => Ok(Ok(None)),
        }
    }

    fn validate_datetime(&self, ctx: &ValCtx<'_, 'py>, _is_strict: bool) -> TemporalMatch<'py> {
        let py = ctx.py;
        match self {
            Self::Timestamp64 { ticks, tz_id, unit } => {
                let tz_name = ctx.tz_table.and_then(|t| t.resolve(*tz_id));
                Ok(Ok(Some(ValidationMatch::exact(ts64_to_py(
                    py, *ticks, *tz_id, *unit, tz_name,
                )?))))
            }
            Self::Str(s) => Ok(match parse_datetime_py(py, s) {
                Ok(d) => Ok(Some(ValidationMatch::strict(d))),
                Err(m) => Err(("datetime_from_date_parsing", m)),
            }),
            _ => Ok(Ok(None)),
        }
    }

    fn validate_time(&self, py: Python<'py>, _is_strict: bool) -> TemporalMatch<'py> {
        match self {
            Self::Str(s) => Ok(match parse_time_py(py, s) {
                Ok(t) => Ok(Some(ValidationMatch::strict(t))),
                Err(m) => Err(("time_parsing", m)),
            }),
            _ => Ok(Ok(None)),
        }
    }

    fn validate_timedelta(&self, py: Python<'py>, is_strict: bool) -> TemporalMatch<'py> {
        let dt = cached_import(py, &DATETIME_MOD, "datetime", None)?;
        let res = match self {
            Self::Str(s) => {
                return Ok(match parse_timedelta_str(py, s) {
                    Ok(td) => Ok(Some(ValidationMatch::strict(td))),
                    Err(m) => Err(("time_delta_parsing", m)),
                });
            }
            Self::Int(n) if !is_strict => dt.getattr("timedelta")?.call1((0, *n)).ok(),
            Self::Uint(n) if !is_strict => dt.getattr("timedelta")?.call1((0, *n)).ok(),
            Self::Float(f) if !is_strict && f.is_finite() => {
                dt.getattr("timedelta")?.call1((0, *f)).ok()
            }
            Self::NumText(s) if !is_strict => s
                .parse::<f64>()
                .ok()
                .filter(|f| f.is_finite())
                .and_then(|f| dt.getattr("timedelta").ok()?.call1((0, f)).ok()),
            Self::Float(_) | Self::NumText(_) if !is_strict => None,
            _ => return Ok(Ok(None)),
        };
        Ok(match res {
            Some(td) => Ok(Some(ValidationMatch::lax(td))),
            None => Err(("time_delta_parsing", "Input should be a valid duration")),
        })
    }

    fn validate_uuid(&self, py: Python<'py>, _is_strict: bool) -> TemporalMatch<'py> {
        match self {
            Self::Str(s) => Ok(match parse_uuid_py(py, s) {
                Ok(u) => Ok(Some(ValidationMatch::strict(u))),
                Err(m) => Err(("uuid_parsing", m)),
            }),
            _ => Ok(Ok(None)),
        }
    }

    fn validate_path(&self, py: Python<'py>, _is_strict: bool) -> TemporalMatch<'py> {
        match self {
            Self::Str(s) => Ok(match parse_path_py(py, s) {
                Ok(p) => Ok(Some(ValidationMatch::strict(p))),
                Err(m) => Err(("path_type", m)),
            }),
            _ => Ok(Ok(None)),
        }
    }

    fn matches_literal(&self, lv: &LiteralValue) -> bool {
        match (self, lv) {
            (Self::Null, LiteralValue::Null) => true,
            (Self::Bool(a), LiteralValue::Bool(b)) => a == b,
            (Self::Int(a), LiteralValue::Int(b)) => a == b,
            (Self::Uint(a), LiteralValue::Int(b)) => *b >= 0 && *a == *b as u64,
            (Self::Str(a), LiteralValue::Str(b)) => a == b,
            (Self::Bytes(a), LiteralValue::Bytes(b)) => a == b,
            _ => false,
        }
    }

    #[inline(always)]
    fn is_object(&self) -> bool {
        matches!(self, Self::Object(_))
    }

    #[inline]
    fn as_captured_object(&self) -> Option<&[(String, CapturedVal)]> {
        match self {
            Self::Object(entries) => Some(entries.as_slice()),
            _ => None,
        }
    }

    fn as_seq_items<'a>(&'a self, target: SeqTarget) -> Option<(Vec<Self::Item<'a>>, Exactness)> {
        match self {
            Self::Array(items) => {
                let ex = match target {
                    SeqTarget::List => Exactness::Exact,
                    SeqTarget::Tuple | SeqTarget::Set | SeqTarget::FrozenSet => Exactness::Strict,
                };
                Some((items.iter().map(RefItem).collect(), ex))
            }
            _ => None,
        }
    }

    #[inline]
    fn for_each_object_entry<'a>(
        &'a self,
        mut f: impl FnMut(Result<EitherStr<'a, 'py>, String>, Self::Item<'a>) -> PyResult<()>,
    ) -> PyResult<()> {
        let Self::Object(entries) = self else {
            return Ok(());
        };
        for (k, v) in entries {
            f(Ok(EitherStr::Borrowed(k.as_str())), RefItem(v))?;
        }
        Ok(())
    }

    fn extract_discriminator_tag(
        &self,
        _py: Python<'py>,
        field: &CompiledField,
        dup_mode: DuplicateMode,
        ec: &mut ErrorCollector,
    ) -> PyResult<Option<String>> {
        let Self::Object(entries) = self else {
            return Ok(None);
        };
        let disc = field.rust_key.as_ref();
        let tag_entry = match dup_mode {
            DuplicateMode::Last => entries.iter().rev().find(|(k, _)| k == disc),
            DuplicateMode::First => entries.iter().find(|(k, _)| k == disc),
            DuplicateMode::Refuse => {
                let mut found: Option<&(String, CapturedVal)> = None;
                for e in entries {
                    if e.0 == disc {
                        if found.is_some() {
                            ec.push_field(disc);
                            ec.push("duplicate_key", format!("Duplicate key '{disc}'"), disc);
                            ec.pop();
                            return Ok(None);
                        }
                        found = Some(e);
                    }
                }
                found
            }
        };
        Ok(tag_entry.and_then(|(_, v)| match v {
            Self::Str(s) => Some(s.clone()),
            Self::Int(n) => Some(n.to_string()),
            Self::Uint(n) => Some(n.to_string()),
            Self::Bool(b) => Some(if *b { "true" } else { "false" }.to_owned()),
            _ => None,
        }))
    }

    fn follow_alias_suffix_item<'a>(
        item: &Self::Item<'a>,
        rest: &[AliasStep],
        dup_mode: DuplicateMode,
    ) -> AliasLookup<Self::Item<'a>>
    where
        Self: 'a,
    {
        match item.0.follow_alias_path(rest, dup_mode) {
            Ok(Some(v)) => AliasLookup::Found(RefItem(v)),
            Ok(None) => AliasLookup::Missing,
            Err(dup_k) => AliasLookup::DuplicateKey(dup_k),
        }
    }
}
