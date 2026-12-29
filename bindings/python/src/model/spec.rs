//! Pure-Rust model specification extracted from Python type annotations, `Field(...)`,
//! `ConfigDict(...)`, and validator/serializer/computed-field decorators.
//!
//! Zero `Py<PyAny>` references survive inside [`NodeSpec`]; all Python callables, enum classes,
//! default values, and model classes are collected into flat [`HookTables`] owned by the
//! immutable `_CompiledModel` generation bundle.

use pyo3::prelude::*;
use pyo3::types::{PyBool, PyDict, PyList, PyString, PyTuple};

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

/// Specification of one struct/model/TypedDict/dataclass field.
#[derive(Debug, Clone)]
pub struct FieldSpec {
    pub name: String,
    pub node: NodeSpec,
    pub default: DefaultKind,
    pub aliases: Vec<AliasSpec>,
    pub serialization_alias: Option<String>,
    pub validators: Vec<ValidatorHook>,
    pub serializer: Option<SerializerHook>,
    pub exclude: bool,
    pub title: Option<String>,
    pub description: Option<String>,
}

/// Specification of a `@computed_field`.
#[derive(Debug, Clone)]
pub struct ComputedFieldSpec {
    pub name: String,
    pub alias: Option<String>,
    pub hook_id: u32,
}

/// Recursive specification of a struct-like type.
#[derive(Debug, Clone)]
pub struct StructSpec {
    pub name: String,
    pub config: PlanConfig,
    pub fields: Vec<FieldSpec>,
    pub model_validators: Vec<ValidatorHook>,
    pub model_serializers: Vec<SerializerHook>,
    pub computed_fields: Vec<ComputedFieldSpec>,
    /// Index into `_CompiledModel::model_classes` (`None` for TypedDict / plain dict).
    pub class_id: Option<u32>,
    /// If `true`, instantiate via `dataclass` constructor / class; if `false`, via `_ModelBase`.
    pub is_dataclass: bool,
    /// If `true`, return a plain Python `dict` (`TypedDict`).
    pub is_typed_dict: bool,
}

/// Recursive type specification extracted from Python typing annotations.
#[derive(Debug, Clone)]
pub enum NodeSpec {
    Any,
    None,
    Bool {
        strict: Option<bool>,
    },
    Int {
        constraints: NumConstraints,
        strict: Option<bool>,
    },
    Float {
        constraints: NumConstraints,
        strict: Option<bool>,
        allow_inf_nan: Option<bool>,
    },
    Str {
        constraints: StrConstraints,
        strict: Option<bool>,
    },
    Bytes {
        constraints: SeqConstraints,
        strict: Option<bool>,
    },
    Decimal {
        constraints: NumConstraints,
        max_digits: Option<u32>,
        decimal_places: Option<u32>,
        allow_inf_nan: Option<bool>,
        strict: Option<bool>,
    },
    Date {
        strict: Option<bool>,
    },
    DateTime {
        strict: Option<bool>,
    },
    Time {
        strict: Option<bool>,
    },
    TimeDelta {
        strict: Option<bool>,
    },
    Uuid {
        strict: Option<bool>,
    },
    Path {
        strict: Option<bool>,
    },
    Literal(Vec<LiteralValue>),
    Enum {
        enum_id: u32,
        values: Vec<LiteralValue>,
    },
    List {
        item: Box<NodeSpec>,
        constraints: SeqConstraints,
    },
    Set {
        item: Box<NodeSpec>,
        constraints: SeqConstraints,
    },
    FrozenSet {
        item: Box<NodeSpec>,
        constraints: SeqConstraints,
    },
    Tuple {
        items: Vec<NodeSpec>,
        variadic: bool,
        constraints: SeqConstraints,
    },
    Dict {
        key: Box<NodeSpec>,
        value: Box<NodeSpec>,
        constraints: SeqConstraints,
    },
    Union(Vec<NodeSpec>),
    DiscriminatedUnion {
        discriminator: String,
        variants: Vec<(String, NodeSpec)>,
    },
    Struct(Box<StructSpec>),
    /// Recursive back-reference to an enclosing struct by stack depth index (resolved during compilation).
    SelfRef(u32),
}

/// Extracted Python callback/class tables paired 1:1 with one [`NodeSpec`] generation.
#[derive(Default)]
pub struct HookTables {
    pub validators: Vec<Py<PyAny>>,
    pub serializers: Vec<Py<PyAny>>,
    pub computed: Vec<Py<PyAny>>,
    pub enum_classes: Vec<Py<PyAny>>,
    pub default_values: Vec<Py<PyAny>>,
    pub default_factories: Vec<Py<PyAny>>,
    pub model_classes: Vec<Py<PyAny>>,
}

impl HookTables {
    fn push_validator(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.validators.len() as u32;
        self.validators.push(obj.unbind());
        id
    }
    fn push_serializer(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.serializers.len() as u32;
        self.serializers.push(obj.unbind());
        id
    }
    fn push_computed(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.computed.len() as u32;
        self.computed.push(obj.unbind());
        id
    }
    fn push_enum(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.enum_classes.len() as u32;
        self.enum_classes.push(obj.unbind());
        id
    }
    fn push_default_value(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.default_values.len() as u32;
        self.default_values.push(obj.unbind());
        id
    }
    fn push_default_factory(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.default_factories.len() as u32;
        self.default_factories.push(obj.unbind());
        id
    }
    fn push_model_class(&mut self, obj: Bound<'_, PyAny>) -> u32 {
        let id = self.model_classes.len() as u32;
        self.model_classes.push(obj.unbind());
        id
    }
}

fn opt_str(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<String>> {
    match d.get_item(key)? {
        Some(v) if !v.is_none() => Ok(Some(v.extract::<String>()?)),
        _ => Ok(None),
    }
}

fn opt_bool(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<bool>> {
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

fn opt_u32(d: &Bound<'_, PyDict>, key: &str) -> PyResult<Option<u32>> {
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

fn parse_config(d: &Bound<'_, PyDict>) -> PyResult<PlanConfig> {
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

fn parse_str_constraints(d: &Bound<'_, PyDict>) -> PyResult<StrConstraints> {
    Ok(StrConstraints {
        min_len: opt_usize(d, "min_length")?,
        max_len: opt_usize(d, "max_length")?,
        pattern: opt_str(d, "pattern")?,
        format: opt_str(d, "format")?,
        strip_whitespace: opt_bool(d, "strip_whitespace")?,
    })
}

fn parse_num_constraints(d: &Bound<'_, PyDict>) -> PyResult<NumConstraints> {
    Ok(NumConstraints {
        gt: opt_f64(d, "gt")?,
        ge: opt_f64(d, "ge")?,
        lt: opt_f64(d, "lt")?,
        le: opt_f64(d, "le")?,
        multiple_of: opt_f64(d, "multiple_of")?,
    })
}

fn parse_seq_constraints(d: &Bound<'_, PyDict>) -> PyResult<SeqConstraints> {
    Ok(SeqConstraints {
        min_len: opt_usize(d, "min_length")?,
        max_len: opt_usize(d, "max_length")?,
    })
}

fn parse_literal(obj: &Bound<'_, PyAny>) -> PyResult<LiteralValue> {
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

fn parse_validator_hooks(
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

fn parse_serializer_hook(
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
    let hd = obj.cast::<PyDict>()?;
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
    let takes_self = opt_bool(hd, "takes_self")?.unwrap_or(true);
    let fn_obj = hd
        .get_item("fn")?
        .ok_or_else(|| SturyInvalidOptionError::new_err("serializer hook missing 'fn'"))?;
    let hook_id = hooks.push_serializer(fn_obj);
    Ok(Some(SerializerHook {
        kind,
        hook_id,
        when_used,
        takes_self,
    }))
}

fn parse_serializer_hooks(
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
        let hd = item.cast::<PyDict>()?;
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
        let fn_obj = hd
            .get_item("fn")?
            .ok_or_else(|| SturyInvalidOptionError::new_err("serializer hook missing 'fn'"))?;
        let hook_id = hooks.push_serializer(fn_obj);
        out.push(SerializerHook {
            kind,
            hook_id,
            when_used,
            takes_self: true,
        });
    }
    Ok(out)
}

fn parse_aliases(d: &Bound<'_, PyDict>) -> PyResult<Vec<AliasSpec>> {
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

fn parse_struct_spec(d: &Bound<'_, PyDict>, hooks: &mut HookTables) -> PyResult<StructSpec> {
    let name = opt_str(d, "name")?.unwrap_or_else(|| String::from("Model"));
    let mut config = if let Some(cfg_obj) = d.get_item("config")? {
        if cfg_obj.is_none() {
            PlanConfig::default()
        } else {
            parse_config(cfg_obj.cast::<PyDict>()?)?
        }
    } else {
        PlanConfig::default()
    };
    config.name = name.clone();

    let class_id = match d.get_item("cls")? {
        Some(c) if !c.is_none() => Some(hooks.push_model_class(c)),
        _ => None,
    };
    let is_dataclass = opt_bool(d, "is_dataclass")?.unwrap_or(false);
    let is_typed_dict = opt_bool(d, "is_typed_dict")?.unwrap_or(false);

    let mut fields = Vec::new();
    if let Some(fields_obj) = d.get_item("fields")?
        && !fields_obj.is_none()
    {
        for item in fields_obj.cast::<PyList>()?.iter() {
            let fd = item.cast::<PyDict>()?;
            let fname: String = fd
                .get_item("name")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("field missing 'name'"))?
                .extract()?;
            let node_obj = fd
                .get_item("type")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("field missing 'type'"))?;
            let node = parse_node_spec(&node_obj, hooks)?;

            let default = match opt_str(fd, "default_kind")?
                .as_deref()
                .unwrap_or("required")
            {
                "required" => DefaultKind::Required,
                "omit" => DefaultKind::Omit,
                "value" => {
                    let val = fd.get_item("default_value")?.ok_or_else(|| {
                        SturyInvalidOptionError::new_err("field missing 'default_value'")
                    })?;
                    DefaultKind::Value(hooks.push_default_value(val))
                }
                "factory" => {
                    let fac = fd.get_item("default_factory")?.ok_or_else(|| {
                        SturyInvalidOptionError::new_err("field missing 'default_factory'")
                    })?;
                    DefaultKind::Factory(hooks.push_default_factory(fac))
                }
                other => {
                    return Err(SturyInvalidOptionError::new_err(format!(
                        "invalid default_kind `{other}`"
                    )));
                }
            };

            let aliases = parse_aliases(fd)?;
            let serialization_alias = opt_str(fd, "serialization_alias")?;
            let validators = parse_validator_hooks(fd, "validators", hooks)?;
            let serializer = parse_serializer_hook(fd, "serializer", hooks)?;
            let exclude = opt_bool(fd, "exclude")?.unwrap_or(false);
            let title = opt_str(fd, "title")?;
            let description = opt_str(fd, "description")?;

            fields.push(FieldSpec {
                name: fname,
                node,
                default,
                aliases,
                serialization_alias,
                validators,
                serializer,
                exclude,
                title,
                description,
            });
        }
    }

    let model_validators = parse_validator_hooks(d, "model_validators", hooks)?;
    let model_serializers = parse_serializer_hooks(d, "model_serializers", hooks)?;

    let mut computed_fields = Vec::new();
    if let Some(cf_obj) = d.get_item("computed_fields")?
        && !cf_obj.is_none()
    {
        for item in cf_obj.cast::<PyList>()?.iter() {
            let cd = item.cast::<PyDict>()?;
            let cname: String = cd
                .get_item("name")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("computed_field missing 'name'"))?
                .extract()?;
            let alias = opt_str(cd, "alias")?;
            let fn_obj = cd
                .get_item("fn")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("computed_field missing 'fn'"))?;
            let hook_id = hooks.push_computed(fn_obj);
            computed_fields.push(ComputedFieldSpec {
                name: cname,
                alias,
                hook_id,
            });
        }
    }

    Ok(StructSpec {
        name,
        config,
        fields,
        model_validators,
        model_serializers,
        computed_fields,
        class_id,
        is_dataclass,
        is_typed_dict,
    })
}

/// Parses a Python dict-encoded type specification into a pure-Rust [`NodeSpec`] and flat [`HookTables`].
pub fn parse_node_spec(obj: &Bound<'_, PyAny>, hooks: &mut HookTables) -> PyResult<NodeSpec> {
    let d = obj.cast::<PyDict>()?;
    let kind: String = d
        .get_item("kind")?
        .ok_or_else(|| SturyInvalidOptionError::new_err("type spec missing 'kind'"))?
        .extract()?;
    match kind.as_str() {
        "any" => Ok(NodeSpec::Any),
        "none" => Ok(NodeSpec::None),
        "bool" => Ok(NodeSpec::Bool {
            strict: opt_bool(d, "strict")?,
        }),
        "int" => Ok(NodeSpec::Int {
            constraints: parse_num_constraints(d)?,
            strict: opt_bool(d, "strict")?,
        }),
        "float" => Ok(NodeSpec::Float {
            constraints: parse_num_constraints(d)?,
            strict: opt_bool(d, "strict")?,
            allow_inf_nan: opt_bool(d, "allow_inf_nan")?,
        }),
        "str" => Ok(NodeSpec::Str {
            constraints: parse_str_constraints(d)?,
            strict: opt_bool(d, "strict")?,
        }),
        "bytes" => Ok(NodeSpec::Bytes {
            constraints: parse_seq_constraints(d)?,
            strict: opt_bool(d, "strict")?,
        }),
        "decimal" => Ok(NodeSpec::Decimal {
            constraints: parse_num_constraints(d)?,
            max_digits: opt_u32(d, "max_digits")?,
            decimal_places: opt_u32(d, "decimal_places")?,
            allow_inf_nan: opt_bool(d, "allow_inf_nan")?,
            strict: opt_bool(d, "strict")?,
        }),
        "date" => Ok(NodeSpec::Date {
            strict: opt_bool(d, "strict")?,
        }),
        "datetime" => Ok(NodeSpec::DateTime {
            strict: opt_bool(d, "strict")?,
        }),
        "time" => Ok(NodeSpec::Time {
            strict: opt_bool(d, "strict")?,
        }),
        "timedelta" => Ok(NodeSpec::TimeDelta {
            strict: opt_bool(d, "strict")?,
        }),
        "uuid" => Ok(NodeSpec::Uuid {
            strict: opt_bool(d, "strict")?,
        }),
        "path" => Ok(NodeSpec::Path {
            strict: opt_bool(d, "strict")?,
        }),
        "literal" => {
            let vals_obj = d
                .get_item("values")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("literal spec missing 'values'"))?;
            let list = vals_obj.cast::<PyList>()?;
            let mut vals = Vec::with_capacity(list.len());
            for v in list.iter() {
                vals.push(parse_literal(&v)?);
            }
            Ok(NodeSpec::Literal(vals))
        }
        "enum" => {
            let cls_obj = d
                .get_item("enum_cls")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("enum spec missing 'enum_cls'"))?;
            let enum_id = hooks.push_enum(cls_obj);
            let mut values = Vec::new();
            if let Some(vals_obj) = d.get_item("values")? {
                for v in vals_obj.cast::<PyList>()?.iter() {
                    if let Ok(lit) = parse_literal(&v) {
                        values.push(lit);
                    }
                }
            }
            Ok(NodeSpec::Enum { enum_id, values })
        }
        "list" => {
            let item = d
                .get_item("item")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("list spec missing 'item'"))?;
            Ok(NodeSpec::List {
                item: Box::new(parse_node_spec(&item, hooks)?),
                constraints: parse_seq_constraints(d)?,
            })
        }
        "set" => {
            let item = d
                .get_item("item")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("set spec missing 'item'"))?;
            Ok(NodeSpec::Set {
                item: Box::new(parse_node_spec(&item, hooks)?),
                constraints: parse_seq_constraints(d)?,
            })
        }
        "frozenset" => {
            let item = d
                .get_item("item")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("frozenset spec missing 'item'"))?;
            Ok(NodeSpec::FrozenSet {
                item: Box::new(parse_node_spec(&item, hooks)?),
                constraints: parse_seq_constraints(d)?,
            })
        }
        "tuple" => {
            let items_obj = d
                .get_item("items")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("tuple spec missing 'items'"))?;
            let list = items_obj.cast::<PyList>()?;
            let mut items = Vec::with_capacity(list.len());
            for it in list.iter() {
                items.push(parse_node_spec(&it, hooks)?);
            }
            Ok(NodeSpec::Tuple {
                items,
                variadic: opt_bool(d, "variadic")?.unwrap_or(false),
                constraints: parse_seq_constraints(d)?,
            })
        }
        "dict" => {
            let key = d
                .get_item("key")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("dict spec missing 'key'"))?;
            let value = d
                .get_item("value")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("dict spec missing 'value'"))?;
            Ok(NodeSpec::Dict {
                key: Box::new(parse_node_spec(&key, hooks)?),
                value: Box::new(parse_node_spec(&value, hooks)?),
                constraints: parse_seq_constraints(d)?,
            })
        }
        "union" => {
            let arms_obj = d
                .get_item("variants")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("union spec missing 'variants'"))?;
            let list = arms_obj.cast::<PyList>()?;
            let mut arms = Vec::with_capacity(list.len());
            for a in list.iter() {
                arms.push(parse_node_spec(&a, hooks)?);
            }
            Ok(NodeSpec::Union(arms))
        }
        "discriminated_union" => {
            let disc = opt_str(d, "discriminator")?.ok_or_else(|| {
                SturyInvalidOptionError::new_err("discriminated_union spec missing 'discriminator'")
            })?;
            let map_obj = d.get_item("variants")?.ok_or_else(|| {
                SturyInvalidOptionError::new_err("discriminated_union spec missing 'variants'")
            })?;
            let list = map_obj.cast::<PyList>()?;
            let mut variants = Vec::with_capacity(list.len());
            for item in list.iter() {
                let tup = item.cast::<PyTuple>()?;
                let tag: String = tup.get_item(0)?.extract()?;
                let node = parse_node_spec(&tup.get_item(1)?, hooks)?;
                variants.push((tag, node));
            }
            Ok(NodeSpec::DiscriminatedUnion {
                discriminator: disc,
                variants,
            })
        }
        "struct" => Ok(NodeSpec::Struct(Box::new(parse_struct_spec(d, hooks)?))),
        "self_ref" => {
            let id = d
                .get_item("ref_id")?
                .ok_or_else(|| SturyInvalidOptionError::new_err("self_ref spec missing 'ref_id'"))?
                .extract::<u32>()?;
            Ok(NodeSpec::SelfRef(id))
        }
        other => Err(SturyInvalidOptionError::new_err(format!(
            "unknown type spec kind `{other}`"
        ))),
    }
}
