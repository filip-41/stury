//! Pure-Rust model configuration, constraint, and hook-table types extracted from Python
//! type annotations, `Field(...)`, `ConfigDict(...)`, and validator/serializer/computed-field
//! decorators.
//!
//! All Python callables, enum classes, default values, model classes, and interned field keys
//! are collected into flat [`HookTables`] owned by the immutable `_CompiledModel` generation
//! bundle, keeping `ModelPlan` 100% pure Rust (`Send + Sync + 'static`).

use pyo3::prelude::*;
use pyo3::types::{PyBool, PyDict, PyList, PyString};

use super::input::CompiledField;
use crate::error::SturyInvalidOptionError;

/// Duplicate object-key handling policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DuplicateMode {
    #[default]
    Last,
    First,
    Refuse,
}

/// Extra (unknown) object-key handling policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ExtraMode {
    #[default]
    Ignore,
    Forbid,
    Allow,
}

/// Model-wide configuration flags (`ConfigDict`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanConfig {
    pub name: String,
    pub frozen: bool,
    pub extra: ExtraMode,
    pub strict: bool,
    pub populate_by_name: bool,
    pub str_strip_whitespace: bool,
    pub coerce_numbers_to_str: bool,
    pub duplicate_keys: DuplicateMode,
    pub allow_inf_nan: bool,
    pub title: Option<String>,
    pub description: Option<String>,
}

impl Default for PlanConfig {
    fn default() -> Self {
        Self {
            name: String::from("Model"),
            frozen: false,
            extra: ExtraMode::Ignore,
            strict: false,
            populate_by_name: false,
            str_strip_whitespace: false,
            coerce_numbers_to_str: false,
            duplicate_keys: DuplicateMode::Last,
            allow_inf_nan: true,
            title: None,
            description: None,
        }
    }
}

/// String validation constraints (`Field(min_length=..., max_length=..., pattern=..., format=...)`).
#[derive(Debug, Clone, Default)]
pub struct StrConstraints {
    pub min_len: Option<usize>,
    pub max_len: Option<usize>,
    pub pattern: Option<String>,
    pub format: Option<String>,
    pub strip_whitespace: Option<bool>,
}

/// Numeric validation constraints (`Field(gt=..., ge=..., lt=..., le=..., multiple_of=...)`).
#[derive(Debug, Clone, Default)]
pub struct NumConstraints {
    pub gt: Option<f64>,
    pub ge: Option<f64>,
    pub lt: Option<f64>,
    pub le: Option<f64>,
    pub multiple_of: Option<f64>,
}

/// Collection length constraints (`Field(min_length=..., max_length=...)` on list/set/tuple/dict/bytes).
#[derive(Debug, Clone, Default)]
pub struct SeqConstraints {
    pub min_len: Option<usize>,
    pub max_len: Option<usize>,
}

/// One step inside an `AliasPath(...)`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AliasStep {
    Key(String),
    Index(usize),
}

/// A validation alias entry (single key or multi-step `AliasPath`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AliasSpec {
    pub path: Vec<AliasStep>,
}

/// Validator hook kind and index into `_CompiledModel::validators`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ValidatorKind {
    Before,
    After,
    Wrap,
    Plain,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ValidatorHook {
    pub kind: ValidatorKind,
    pub hook_id: u32,
    pub takes_cls: bool,
}

/// Serializer hook kind and index into `_CompiledModel::serializers`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SerializerKind {
    Plain,
    Wrap,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SerializerHook {
    pub kind: SerializerKind,
    pub hook_id: u32,
    pub when_used: WhenUsed,
    pub takes_self: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WhenUsed {
    #[default]
    Always,
    Json,
    UnlessNone,
    JsonUnlessNone,
}

/// Default value source for an optional/defaulted field.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DefaultKind {
    Required,
    /// Optional `TypedDict` key omitted from the output dict when absent on input.
    Omit,
    /// Index into `_CompiledModel::default_values`.
    Value(u32),
    /// Index into `_CompiledModel::default_factories`.
    Factory(u32),
}

/// Pure-Rust literal value used for `Literal[...]` matching and JSON Schema emission.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LiteralValue {
    Null,
    Bool(bool),
    Int(i64),
    Str(String),
    Bytes(Vec<u8>),
}

/// Extracted Python callback/class tables paired 1:1 with one compiled `ModelPlan` generation.
#[derive(Default)]
pub struct HookTables {
    pub validators: Vec<Py<PyAny>>,
    pub serializers: Vec<Py<PyAny>>,
    pub computed: Vec<Py<PyAny>>,
    pub enum_classes: Vec<Py<PyAny>>,
    pub default_values: Vec<Py<PyAny>>,
    pub default_factories: Vec<Py<PyAny>>,
    pub model_classes: Vec<Py<PyAny>>,
    pub field_keys: Vec<CompiledField>,
}

impl HookTables {
    fn push(dst: &mut Vec<Py<PyAny>>, obj: Bound<'_, PyAny>) -> u32 {
        let id = dst.len() as u32;
        dst.push(obj.unbind());
        id
    }
    pub(super) fn py_tables(&self) -> [&[Py<PyAny>]; 7] {
        [
            &self.validators,
            &self.serializers,
            &self.computed,
            &self.enum_classes,
            &self.default_values,
            &self.default_factories,
            &self.model_classes,
        ]
    }
    pub(super) fn push_validator(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.validators, obj)
    }
    pub(super) fn push_serializer(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.serializers, obj)
    }
    pub(super) fn push_computed(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.computed, obj)
    }
    pub(super) fn push_enum(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.enum_classes, obj)
    }
    pub(super) fn push_default_value(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.default_values, obj)
    }
    pub(super) fn push_default_factory(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.default_factories, obj)
    }
    pub(super) fn push_model_class(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        Self::push(&mut self.model_classes, obj)
    }
    pub(super) fn push_field_key(&mut self, py: Python<'_>, name: &str) -> u32 {
        let id = self.field_keys.len() as u32;
        self.field_keys.push(CompiledField::new(py, name));
        id
    }
}

pub(super) fn opt_str(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<String>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.extract::<String>()?)),
        _ => Ok(None),
    }
}

pub(super) fn opt_bool(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<bool>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.cast::<PyBool>()?.is_true())),
        _ => Ok(None),
    }
}

fn opt_usize(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<usize>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.extract::<usize>()?)),
        _ => Ok(None),
    }
}

pub(super) fn opt_u32(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<u32>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.extract::<u32>()?)),
        _ => Ok(None),
    }
}

fn opt_f64(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<f64>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.extract::<f64>()?)),
        _ => Ok(None),
    }
}

fn parse_when_used(s: Option<&str>) -> PyResult<WhenUsed> {
    match s.unwrap_or("always") {
        "always" => Ok(WhenUsed::Always),
        "json" => Ok(WhenUsed::Json),
        "unless-none" => Ok(WhenUsed::UnlessNone),
        "json-unless-none" => Ok(WhenUsed::JsonUnlessNone),
        other => Err(SturyInvalidOptionError::new_err(format!(
            "invalid serializer when_used `{other}`"
        ))),
    }
}

pub(super) fn parse_config(d: &Bound<'_, PyDict>) -> PyResult<PlanConfig> {
    let mut cfg = PlanConfig::default();
    if let Some(name) = opt_str(d, "name")? {
        cfg.name = name;
    }
    if let Some(v) = opt_bool(d, "frozen")? {
        cfg.frozen = v;
    }
    if let Some(v) = opt_bool(d, "strict")? {
        cfg.strict = v;
    }
    if let Some(v) = opt_bool(d, "populate_by_name")? {
        cfg.populate_by_name = v;
    }
    if let Some(v) = opt_bool(d, "str_strip_whitespace")? {
        cfg.str_strip_whitespace = v;
    }
    if let Some(v) = opt_bool(d, "coerce_numbers_to_str")? {
        cfg.coerce_numbers_to_str = v;
    }
    if let Some(v) = opt_bool(d, "allow_inf_nan")? {
        cfg.allow_inf_nan = v;
    }
    if let Some(extra) = opt_str(d, "extra")? {
        cfg.extra = match extra.as_str() {
            "ignore" => ExtraMode::Ignore,
            "forbid" => ExtraMode::Forbid,
            "allow" => ExtraMode::Allow,
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "invalid extra policy `{other}` (expected 'ignore', 'forbid', or 'allow')"
                )));
            }
        };
    }
    if let Some(dups) = opt_str(d, "duplicate_keys")? {
        cfg.duplicate_keys = match dups.as_str() {
            "last" => DuplicateMode::Last,
            "first" => DuplicateMode::First,
            "refuse" => DuplicateMode::Refuse,
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "invalid duplicate_keys policy `{other}` (expected 'last', 'first', or 'refuse')"
                )));
            }
        };
    }
    cfg.title = opt_str(d, "title")?;
    cfg.description = opt_str(d, "description")?;
    Ok(cfg)
}

pub(super) fn parse_str_constraints(d: &Bound<'_, PyDict>) -> PyResult<StrConstraints> {
    Ok(StrConstraints {
        min_len: opt_usize(d, "min_length")?,
        max_len: opt_usize(d, "max_length")?,
        pattern: opt_str(d, "pattern")?,
        format: opt_str(d, "format")?,
        strip_whitespace: opt_bool(d, "strip_whitespace")?,
    })
}

pub(super) fn parse_num_constraints(d: &Bound<'_, PyDict>) -> PyResult<NumConstraints> {
    Ok(NumConstraints {
        gt: opt_f64(d, "gt")?,
        ge: opt_f64(d, "ge")?,
        lt: opt_f64(d, "lt")?,
        le: opt_f64(d, "le")?,
        multiple_of: opt_f64(d, "multiple_of")?,
    })
}

pub(super) fn parse_seq_constraints(d: &Bound<'_, PyDict>) -> PyResult<SeqConstraints> {
    Ok(SeqConstraints {
        min_len: opt_usize(d, "min_length")?,
        max_len: opt_usize(d, "max_length")?,
    })
}

pub(super) fn parse_literal(obj: &Bound<'_, PyAny>) -> PyResult<LiteralValue> {
    if obj.is_none() {
        return Ok(LiteralValue::Null);
    }
    if let Ok(b) = obj.cast::<PyBool>() {
        return Ok(LiteralValue::Bool(b.is_true()));
    }
    if let Ok(i) = obj.extract::<i64>() {
        return Ok(LiteralValue::Int(i));
    }
    if let Ok(s) = obj.cast::<PyString>() {
        return Ok(LiteralValue::Str(s.to_cow()?.into_owned()));
    }
    if let Ok(b) = obj.cast::<pyo3::types::PyBytes>() {
        return Ok(LiteralValue::Bytes(b.as_bytes().to_vec()));
    }
    Err(SturyInvalidOptionError::new_err(format!(
        "unsupported Literal value: {:?}",
        obj.repr()?
    )))
}

pub(super) fn parse_validator_hooks(
    d: &Bound<'_, PyDict>,
    key: &str,
    hooks: &mut HookTables,
) -> PyResult<Vec<ValidatorHook>> {
    let Some(list_any) = d.get_item(key)? else {
        return Ok(Vec::new());
    };
    if list_any.is_none() {
        return Ok(Vec::new());
    }
    let list = list_any.cast::<PyList>()?;
    let mut out = Vec::with_capacity(list.len());
    for item in list.iter() {
        let hd = item.cast::<PyDict>()?;
        let mode: String = hd
            .get_item("mode")?
            .ok_or_else(|| SturyInvalidOptionError::new_err("validator hook missing 'mode'"))?
            .extract()?;
        let kind = match mode.as_str() {
            "before" => ValidatorKind::Before,
            "after" => ValidatorKind::After,
            "wrap" => ValidatorKind::Wrap,
            "plain" => ValidatorKind::Plain,
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "invalid validator mode `{other}`"
                )));
            }
        };
        let fn_obj = hd
            .get_item("fn")?
            .ok_or_else(|| SturyInvalidOptionError::new_err("validator hook missing 'fn'"))?;
        let takes_cls = opt_bool(hd, "takes_cls")?.unwrap_or(false);
        let hook_id = hooks.push_validator(fn_obj);
        out.push(ValidatorHook {
            kind,
            hook_id,
            takes_cls,
        });
    }
    Ok(out)
}

fn parse_one_serializer_hook(
    hd: &Bound<'_, PyDict>,
    hooks: &mut HookTables,
    force_takes_self: Option<bool>,
) -> PyResult<SerializerHook> {
    let mode = opt_str(hd, "mode")?.unwrap_or_else(|| String::from("plain"));
    let kind = match mode.as_str() {
        "plain" => SerializerKind::Plain,
        "wrap" => SerializerKind::Wrap,
        other => {
            return Err(SturyInvalidOptionError::new_err(format!(
                "invalid serializer mode `{other}`"
            )));
        }
    };
    let when_used = parse_when_used(opt_str(hd, "when_used")?.as_deref())?;
    let takes_self = match force_takes_self {
        Some(v) => v,
        None => opt_bool(hd, "takes_self")?.unwrap_or(true),
    };
    let fn_obj = hd
        .get_item("fn")?
        .ok_or_else(|| SturyInvalidOptionError::new_err("serializer hook missing 'fn'"))?;
    let hook_id = hooks.push_serializer(fn_obj);
    Ok(SerializerHook {
        kind,
        hook_id,
        when_used,
        takes_self,
    })
}

pub(super) fn parse_serializer_hook(
    d: &Bound<'_, PyDict>,
    key: &str,
    hooks: &mut HookTables,
) -> PyResult<Option<SerializerHook>> {
    let Some(obj) = d.get_item(key)? else {
        return Ok(None);
    };
    if obj.is_none() {
        return Ok(None);
    }
    Ok(Some(parse_one_serializer_hook(
        obj.cast::<PyDict>()?,
        hooks,
        None,
    )?))
}

pub(super) fn parse_serializer_hooks(
    d: &Bound<'_, PyDict>,
    key: &str,
    hooks: &mut HookTables,
) -> PyResult<Vec<SerializerHook>> {
    let Some(list_any) = d.get_item(key)? else {
        return Ok(Vec::new());
    };
    if list_any.is_none() {
        return Ok(Vec::new());
    }
    let list = list_any.cast::<PyList>()?;
    let mut out = Vec::with_capacity(list.len());
    for item in list.iter() {
        out.push(parse_one_serializer_hook(
            item.cast::<PyDict>()?,
            hooks,
            Some(true),
        )?);
    }
    Ok(out)
}

pub(super) fn parse_aliases(d: &Bound<'_, PyDict>) -> PyResult<Vec<AliasSpec>> {
    let Some(any) = d.get_item("aliases")? else {
        return Ok(Vec::new());
    };
    if any.is_none() {
        return Ok(Vec::new());
    }
    let list = any.cast::<PyList>()?;
    let mut out = Vec::with_capacity(list.len());
    for item in list.iter() {
        let path_list = item.cast::<PyList>()?;
        let mut path = Vec::with_capacity(path_list.len());
        for step in path_list.iter() {
            if let Ok(s) = step.cast::<PyString>() {
                path.push(AliasStep::Key(s.to_cow()?.into_owned()));
            } else if step.is_instance_of::<PyBool>() {
                return Err(SturyInvalidOptionError::new_err(
                    "alias path index must be int or str, not bool",
                ));
            } else if let Ok(idx) = step.extract::<usize>() {
                path.push(AliasStep::Index(idx));
            } else {
                return Err(SturyInvalidOptionError::new_err(
                    "alias path elements must be str or non-negative int",
                ));
            }
        }
        if !path.is_empty() {
            out.push(AliasSpec { path });
        }
    }
    Ok(out)
}
