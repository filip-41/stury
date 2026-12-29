//! Pure-Rust immutable compiled model plan (`Arc<ModelPlan>`).
//!
//! Strictly ZERO `Py<PyAny>` references exist inside [`ModelPlan`], [`StructPlan`], [`PlanNode`],
//! or [`KeyMatcher`]; all callbacks/classes live separately in `_CompiledModel` bundled atomically
//! with one `Arc<ModelPlan>` generation.

use std::collections::HashMap;
use std::collections::hash_map::RandomState;
use std::hash::BuildHasher;
use std::sync::OnceLock;

use stury::engine::auto::{CompiledRegex, RegexOptions};
use stury::model::format_validate::is_known_format_name;

use pyo3::prelude::*;
use pyo3::types::{PyDict, PyList, PyTuple};

use super::spec::{
    AliasStep, DefaultKind, HookTables, LiteralValue, NumConstraints, PlanConfig, SeqConstraints,
    SerializerHook, StrConstraints, ValidatorHook, ValidatorKind, opt_bool, opt_str, opt_u32,
    parse_aliases, parse_config, parse_literal, parse_num_constraints, parse_seq_constraints,
    parse_serializer_hook, parse_serializer_hooks, parse_str_constraints, parse_validator_hooks,
};
use crate::error::SturyInvalidOptionError;

pub type PlanNodeId = u32;
pub type StructPlanId = u32;
pub type KeyTableId = u32;
pub type RegexId = u32;

/// One match returned by [`KeyMatcher::lookup`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyMatch {
    /// Target field index for a direct key match (`u32::MAX` if this key only serves `AliasPath` prefixes).
    pub field_idx: u32,
    /// Alias priority (`0` = highest priority; lower wins over wire order).
    pub priority: u8,
    /// `true` if one or more `AliasPath` targets start with this top-level key.
    pub is_alias_path_prefix: bool,
    /// Index into `StructPlan::alias_groups` when `is_alias_path_prefix` is true.
    pub alias_group_idx: u32,
}

impl KeyMatch {
    #[inline]
    pub const fn has_direct_field(self) -> bool {
        self.field_idx != u32::MAX
    }
}

/// One nested `AliasPath` extraction target rooted under a shared top-level key.
#[derive(Debug, Clone)]
pub struct AliasPathTarget {
    /// Remaining steps strictly after the matched top-level key.
    pub rest: Box<[AliasStep]>,
    pub field_idx: u32,
    pub priority: u8,
}

/// All `AliasPath` targets sharing one top-level prefix key.
#[derive(Debug, Clone)]
pub struct AliasPrefixGroup {
    pub targets: Box<[AliasPathTarget]>,
}

/// Seeded HashDoS-safe key matcher (length-bucketed linear scan for `N <= 16`, seeded
/// open-addressed hash table for `N > 16`).
pub struct KeyMatcher {
    entries: Box<[(Box<[u8]>, KeyMatch)]>,
    /// Length-bucket ranges indexed by key byte length (`<= 64`) for small matchers (`N <= 16`).
    linear_buckets: Option<Box<[(usize, u32, u32)]>>,
    /// Seeded open-addressed slot table (`u32::MAX` = empty) for `N > 16`.
    table: Option<(RandomState, Box<[u32]>)>,
}

impl KeyMatcher {
    /// Builds a [`KeyMatcher`] from `(key_bytes, KeyMatch)` pairs.
    pub fn build(mut pairs: Vec<(Box<[u8]>, KeyMatch)>) -> Self {
        if pairs.len() <= 16 {
            pairs.sort_by_key(|(k, _)| k.len());
            let mut buckets = Vec::new();
            let mut i = 0usize;
            while i < pairs.len() {
                let len = pairs[i].0.len();
                let start = i as u32;
                while i < pairs.len() && pairs[i].0.len() == len {
                    i += 1;
                }
                buckets.push((len, start, i as u32));
            }
            return Self {
                entries: pairs.into_boxed_slice(),
                linear_buckets: Some(buckets.into_boxed_slice()),
                table: None,
            };
        }

        let hasher = RandomState::new();
        let cap = (pairs.len() * 2).next_power_of_two().max(32);
        let mask = cap - 1;
        let mut table = vec![u32::MAX; cap];
        for (idx, (k, _)) in pairs.iter().enumerate() {
            let mut slot = (hasher.hash_one(k.as_ref()) as usize) & mask;
            while table[slot] != u32::MAX {
                slot = (slot + 1) & mask;
            }
            table[slot] = idx as u32;
        }
        Self {
            entries: pairs.into_boxed_slice(),
            linear_buckets: None,
            table: Some((hasher, table.into_boxed_slice())),
        }
    }

    /// Looks up unescaped UTF-8 key bytes.
    #[inline]
    pub fn lookup(&self, key: &[u8]) -> Option<KeyMatch> {
        if let Some(buckets) = &self.linear_buckets {
            let klen = key.len();
            for &(len, start, end) in buckets.iter() {
                if len == klen {
                    for idx in start..end {
                        let (ref ek, km) = self.entries[idx as usize];
                        if ek.as_ref() == key {
                            return Some(km);
                        }
                    }
                    return None;
                }
                if len > klen {
                    return None;
                }
            }
            return None;
        }
        if let Some((hasher, table)) = &self.table {
            let mask = table.len() - 1;
            let mut slot = (hasher.hash_one(key) as usize) & mask;
            loop {
                let entry_idx = table[slot];
                if entry_idx == u32::MAX {
                    return None;
                }
                let (ref ek, km) = self.entries[entry_idx as usize];
                if ek.as_ref() == key {
                    return Some(km);
                }
                slot = (slot + 1) & mask;
            }
        }
        None
    }
}

/// Compiled representation of string constraints with precompiled `RegexId`.
#[derive(Debug, Clone)]
pub struct CompiledStrConstraints {
    pub min_len: Option<usize>,
    pub max_len: Option<usize>,
    pub pattern_id: Option<RegexId>,
    pub pattern_src: Option<String>,
    pub format: Option<String>,
    pub strip_whitespace: Option<bool>,
}

/// Compiled representation of one model/struct field.
#[derive(Debug, Clone)]
pub struct FieldPlan {
    pub name: Box<str>,
    pub node: PlanNodeId,
    pub default: DefaultKind,
    pub serialization_alias: Option<Box<str>>,
    pub validators: Box<[ValidatorHook]>,
    pub serializer: Option<SerializerHook>,
    pub exclude: bool,
    pub title: Option<Box<str>>,
    pub description: Option<Box<str>>,
    /// True if this field has any `before`, `wrap`, `plain`, or `after` validator hook
    /// (requires `CaptureMode` in `PyModelSink`).
    pub has_validators: bool,
    /// True if this field has a `before`, `wrap`, or `plain` validator (requires converting raw
    /// `CapturedVal` input to Python before core validation).
    pub has_pre_or_wrap_validator: bool,
    /// Primary validation key alias (used for JSON Schema / error display).
    pub alias_display: Option<Box<str>>,
}

/// Compiled representation of one `@computed_field`.
#[derive(Debug, Clone)]
pub struct ComputedFieldPlan {
    pub name: Box<str>,
    pub alias: Option<Box<str>>,
    pub hook_id: u32,
}

/// Compiled representation of a struct-like type (`Model`, `TypedDict`, `dataclass`).
#[derive(Debug, Clone)]
pub struct StructPlan {
    pub name: Box<str>,
    pub config: PlanConfig,
    pub fields: Box<[FieldPlan]>,
    pub key_table_id: KeyTableId,
    pub alias_groups: Box<[AliasPrefixGroup]>,
    pub model_validators: Box<[ValidatorHook]>,
    pub model_serializers: Box<[SerializerHook]>,
    pub computed_fields: Box<[ComputedFieldPlan]>,
    pub class_id: Option<u32>,
    pub is_dataclass: bool,
    pub is_typed_dict: bool,
    /// True when any `model_validator` is `before`, `wrap`, or `plain`.
    pub has_pre_or_wrap_model_validator: bool,
    /// True when any `model_validator` is `after`.
    pub has_after_model_validator: bool,
}

/// Compiled validation IR node.
#[derive(Debug, Clone)]
pub enum PlanNode {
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
        constraints: CompiledStrConstraints,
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
    Literal(Box<[LiteralValue]>),
    Enum {
        enum_id: u32,
        values: Box<[LiteralValue]>,
    },
    List {
        item: PlanNodeId,
        constraints: SeqConstraints,
    },
    Set {
        item: PlanNodeId,
        constraints: SeqConstraints,
    },
    FrozenSet {
        item: PlanNodeId,
        constraints: SeqConstraints,
    },
    Tuple {
        items: Box<[PlanNodeId]>,
        variadic: bool,
        constraints: SeqConstraints,
    },
    Dict {
        key: PlanNodeId,
        value: PlanNodeId,
        constraints: SeqConstraints,
    },
    Union(Box<[PlanNodeId]>),
    DiscriminatedUnion {
        discriminator: Box<str>,
        discriminator_key_id: u32,
        variants: Box<[(Box<str>, PlanNodeId)]>,
    },
    Struct(StructPlanId),
}

/// Pure-Rust, immutable, `Send + Sync + 'static` compiled model plan.
///
/// Contains ZERO Python object references (`Py<PyAny>`).
pub struct ModelPlan {
    pub root: PlanNodeId,
    pub nodes: Box<[PlanNode]>,
    pub struct_plans: Box<[StructPlan]>,
    pub key_tables: Box<[KeyMatcher]>,
    pub regexes: Box<[CompiledRegex]>,
    pub config: PlanConfig,
    /// Precomputed per-node reachability: `true` if validating `nodes[i]` can produce
    /// `fields_set_count > 0` (direct `Struct`/`DiscriminatedUnion` or container/union reaching one).
    can_have_fields_set: Box<[bool]>,
    /// Precomputed per-node reachability: `true` if validating `nodes[i]` can invoke any Python
    /// hook — field/model validators, dataclass constructors (`is_dataclass`), enum constructors /
    /// `_missing_` (`PlanNode::Enum`), or `default_factory` (`DefaultKind::Factory`) — directly or
    /// transitively through containers, unions, or struct fields.
    can_have_hooks: Box<[bool]>,
    pub json_schema: OnceLock<std::sync::Arc<str>>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<ModelPlan>();
};

impl ModelPlan {
    /// Compiles a Python dict-encoded model/type specification directly into an immutable
    /// [`ModelPlan`] and flat [`HookTables`] (zero throwaway intermediate AST).
    pub fn compile_from_py(
        root_obj: &Bound<'_, PyAny>,
        hooks: &mut HookTables,
        root_config: PlanConfig,
    ) -> PyResult<Self> {
        let mut compiler = PlanCompiler {
            nodes: Vec::new(),
            struct_plans: Vec::new(),
            key_tables: Vec::new(),
            regexes: Vec::new(),
            regex_cache: HashMap::new(),
            struct_stack: Vec::new(),
        };
        let root = compiler.compile_node_py(root_obj, hooks)?;
        let config = match &compiler.nodes[root as usize] {
            PlanNode::Struct(sid) => compiler.struct_plans[*sid as usize].config.clone(),
            _ => root_config,
        };
        let nodes = compiler.nodes.into_boxed_slice();
        let struct_plans = compiler.struct_plans.into_boxed_slice();
        let can_have_fields_set = compute_can_have_fields_set(&nodes);
        let can_have_hooks = compute_can_have_hooks(&nodes, &struct_plans);
        Ok(Self {
            root,
            nodes,
            struct_plans,
            key_tables: compiler.key_tables.into_boxed_slice(),
            regexes: compiler.regexes.into_boxed_slice(),
            config,
            can_have_fields_set,
            can_have_hooks,
            json_schema: OnceLock::new(),
        })
    }

    /// Returns `true` if validating `id` can produce `fields_set_count > 0`.
    #[inline]
    pub fn can_have_fields_set(&self, id: PlanNodeId) -> bool {
        self.can_have_fields_set[id as usize]
    }

    /// Returns `true` if validating `id` can invoke any field/model validator hook, dataclass
    /// constructor (`is_dataclass`), enum constructor / `_missing_` (`PlanNode::Enum`), or
    /// `default_factory` (`DefaultKind::Factory`).
    #[inline]
    pub fn can_have_hooks(&self, id: PlanNodeId) -> bool {
        self.can_have_hooks[id as usize]
    }

    #[inline]
    pub fn node(&self, id: PlanNodeId) -> &PlanNode {
        &self.nodes[id as usize]
    }

    #[inline]
    pub fn struct_plan(&self, id: StructPlanId) -> &StructPlan {
        &self.struct_plans[id as usize]
    }

    #[inline]
    pub fn key_table(&self, id: KeyTableId) -> &KeyMatcher {
        &self.key_tables[id as usize]
    }

    #[inline]
    pub fn regex(&self, id: RegexId) -> &CompiledRegex {
        &self.regexes[id as usize]
    }

    /// Returns the root [`StructPlan`] when the compiled root node is a struct.
    #[inline]
    pub fn root_struct(&self) -> Option<&StructPlan> {
        match &self.nodes[self.root as usize] {
            PlanNode::Struct(sid) => Some(&self.struct_plans[*sid as usize]),
            _ => None,
        }
    }
}

fn compute_can_have_fields_set(nodes: &[PlanNode]) -> Box<[bool]> {
    let n = nodes.len();
    let mut preds: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut flags = vec![false; n];
    let mut queue = Vec::new();
    for (idx, node) in nodes.iter().enumerate() {
        match node {
            PlanNode::Struct(_) | PlanNode::DiscriminatedUnion { .. } => {
                flags[idx] = true;
                queue.push(idx);
            }
            PlanNode::Union(arms) => {
                for &child in arms {
                    preds[child as usize].push(idx);
                }
            }
            PlanNode::List { item, .. }
            | PlanNode::Set { item, .. }
            | PlanNode::FrozenSet { item, .. } => {
                preds[*item as usize].push(idx);
            }
            PlanNode::Tuple { items, .. } => {
                for &child in items {
                    preds[child as usize].push(idx);
                }
            }
            PlanNode::Dict { key, value, .. } => {
                preds[*key as usize].push(idx);
                preds[*value as usize].push(idx);
            }
            _ => {}
        }
    }
    let mut head = 0;
    while head < queue.len() {
        let cur = queue[head];
        head += 1;
        for &p in &preds[cur] {
            if !flags[p] {
                flags[p] = true;
                queue.push(p);
            }
        }
    }
    flags.into_boxed_slice()
}

fn compute_can_have_hooks(nodes: &[PlanNode], struct_plans: &[StructPlan]) -> Box<[bool]> {
    let n = nodes.len();
    let mut preds: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut flags = vec![false; n];
    let mut queue = Vec::new();
    for (idx, node) in nodes.iter().enumerate() {
        match node {
            PlanNode::Struct(sid) => {
                let sp = &struct_plans[*sid as usize];
                if !sp.model_validators.is_empty()
                    || sp.is_dataclass
                    || sp.fields.iter().any(|fp| {
                        fp.has_validators || matches!(fp.default, DefaultKind::Factory(_))
                    })
                {
                    flags[idx] = true;
                    queue.push(idx);
                }
                for fp in sp.fields.iter() {
                    preds[fp.node as usize].push(idx);
                }
            }
            PlanNode::Enum { .. } => {
                flags[idx] = true;
                queue.push(idx);
            }
            PlanNode::Union(arms) => {
                for &child in arms {
                    preds[child as usize].push(idx);
                }
            }
            PlanNode::DiscriminatedUnion { variants, .. } => {
                for &(_, child) in variants {
                    preds[child as usize].push(idx);
                }
            }
            PlanNode::List { item, .. }
            | PlanNode::Set { item, .. }
            | PlanNode::FrozenSet { item, .. } => {
                preds[*item as usize].push(idx);
            }
            PlanNode::Tuple { items, .. } => {
                for &child in items {
                    preds[child as usize].push(idx);
                }
            }
            PlanNode::Dict { key, value, .. } => {
                preds[*key as usize].push(idx);
                preds[*value as usize].push(idx);
            }
            _ => {}
        }
    }
    let mut head = 0;
    while head < queue.len() {
        let cur = queue[head];
        head += 1;
        for &p in &preds[cur] {
            if !flags[p] {
                flags[p] = true;
                queue.push(p);
            }
        }
    }
    flags.into_boxed_slice()
}

struct PlanCompiler {
    nodes: Vec<PlanNode>,
    struct_plans: Vec<StructPlan>,
    key_tables: Vec<KeyMatcher>,
    regexes: Vec<CompiledRegex>,
    regex_cache: HashMap<String, RegexId>,
    /// Stack of `StructPlanId` indexed by `SelfRef` depth for resolving recursive back-edges.
    struct_stack: Vec<StructPlanId>,
}

impl PlanCompiler {
    fn compile_str_constraints(&mut self, sc: &StrConstraints) -> PyResult<CompiledStrConstraints> {
        if let Some(ref fmt_name) = sc.format
            && !is_known_format_name(fmt_name)
        {
            return Err(SturyInvalidOptionError::new_err(format!(
                "unknown string format `{fmt_name}` (expected a standard JSON Schema format name)"
            )));
        }
        let pattern_id = if let Some(ref pat) = sc.pattern {
            if let Some(&id) = self.regex_cache.get(pat) {
                Some(id)
            } else {
                let opts = RegexOptions::default();
                let compiled = CompiledRegex::compile_match_only(pat, &opts).map_err(|e| {
                    SturyInvalidOptionError::new_err(format!("invalid regex pattern `{pat}`: {e}"))
                })?;
                let id = self.regexes.len() as RegexId;
                self.regexes.push(compiled);
                self.regex_cache.insert(pat.clone(), id);
                Some(id)
            }
        } else {
            None
        };
        Ok(CompiledStrConstraints {
            min_len: sc.min_len,
            max_len: sc.max_len,
            pattern_id,
            pattern_src: sc.pattern.clone(),
            format: sc.format.clone(),
            strip_whitespace: sc.strip_whitespace,
        })
    }

    fn compile_struct_dict(
        &mut self,
        d: &Bound<'_, PyDict>,
        hooks: &mut HookTables,
    ) -> PyResult<StructPlanId> {
        let name = opt_str(d, "name")?.unwrap_or_else(|| String::from("Model"));
        let mut config = match d.get_item("config")? {
            Some(cfg_obj) if !cfg_obj.is_none() => parse_config(cfg_obj.cast::<PyDict>()?)?,
            _ => PlanConfig::default(),
        };
        config.name = name.clone();

        let class_id = match d.get_item("cls")? {
            Some(c) if !c.is_none() => Some(hooks.push_model_class(c)),
            _ => None,
        };
        let is_dataclass = opt_bool(d, "is_dataclass")?.unwrap_or(false);
        let is_typed_dict = opt_bool(d, "is_typed_dict")?.unwrap_or(false);

        let sid = self.struct_plans.len() as StructPlanId;
        // Reserve slot so recursive `self_ref` nodes can point directly to `sid`.
        self.struct_plans.push(StructPlan {
            name: name.clone().into_boxed_str(),
            config: config.clone(),
            fields: Box::new([]),
            key_table_id: 0,
            alias_groups: Box::new([]),
            model_validators: Box::new([]),
            model_serializers: Box::new([]),
            computed_fields: Box::new([]),
            class_id,
            is_dataclass,
            is_typed_dict,
            has_pre_or_wrap_model_validator: false,
            has_after_model_validator: false,
        });
        self.struct_stack.push(sid);

        let mut fields = Vec::new();
        let mut key_map: HashMap<Box<[u8]>, KeyMatch> = HashMap::new();
        let mut alias_prefix_map: HashMap<String, Vec<AliasPathTarget>> = HashMap::new();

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
                let fnode = self.compile_node_py(&node_obj, hooks)?;
                let fi_u32 = fields.len() as u32;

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

                let has_validators = !validators.is_empty();
                let has_pre_or_wrap = validators.iter().any(|v| {
                    matches!(
                        v.kind,
                        ValidatorKind::Before | ValidatorKind::Wrap | ValidatorKind::Plain
                    )
                });

                let mut alias_display: Option<Box<str>> = None;
                if aliases.is_empty() {
                    let key_bytes: Box<[u8]> = fname.as_bytes().into();
                    key_map.entry(key_bytes).or_insert(KeyMatch {
                        field_idx: fi_u32,
                        priority: 0,
                        is_alias_path_prefix: false,
                        alias_group_idx: u32::MAX,
                    });
                } else {
                    const MAX_ALIAS_PRIO: usize = (u8::MAX - 1) as usize;
                    for (prio, alias) in aliases.iter().enumerate() {
                        let prio_u8 = prio.min(MAX_ALIAS_PRIO) as u8;
                        if alias.path.len() == 1
                            && let AliasStep::Key(ref k) = alias.path[0]
                        {
                            if alias_display.is_none() {
                                alias_display = Some(k.clone().into_boxed_str());
                            }
                            let key_bytes: Box<[u8]> = k.as_bytes().into();
                            key_map
                                .entry(key_bytes)
                                .and_modify(|km| {
                                    if !km.has_direct_field() || prio_u8 < km.priority {
                                        km.field_idx = fi_u32;
                                        km.priority = prio_u8;
                                    }
                                })
                                .or_insert(KeyMatch {
                                    field_idx: fi_u32,
                                    priority: prio_u8,
                                    is_alias_path_prefix: false,
                                    alias_group_idx: u32::MAX,
                                });
                        } else if let Some(AliasStep::Key(first_k)) = alias.path.first() {
                            alias_prefix_map.entry(first_k.clone()).or_default().push(
                                AliasPathTarget {
                                    rest: alias.path[1..].to_vec().into_boxed_slice(),
                                    field_idx: fi_u32,
                                    priority: prio_u8,
                                },
                            );
                        }
                    }
                    if config.populate_by_name {
                        let fallback_prio = aliases.len().min(MAX_ALIAS_PRIO) as u8;
                        let key_bytes: Box<[u8]> = fname.as_bytes().into();
                        key_map
                            .entry(key_bytes)
                            .and_modify(|km| {
                                if !km.has_direct_field() {
                                    km.field_idx = fi_u32;
                                    km.priority = fallback_prio;
                                }
                            })
                            .or_insert(KeyMatch {
                                field_idx: fi_u32,
                                priority: fallback_prio,
                                is_alias_path_prefix: false,
                                alias_group_idx: u32::MAX,
                            });
                    }
                }

                fields.push(FieldPlan {
                    name: fname.into_boxed_str(),
                    node: fnode,
                    default,
                    serialization_alias: serialization_alias.map(String::into_boxed_str),
                    validators: validators.into_boxed_slice(),
                    serializer,
                    exclude,
                    title: title.map(String::into_boxed_str),
                    description: description.map(String::into_boxed_str),
                    has_validators,
                    has_pre_or_wrap_validator: has_pre_or_wrap,
                    alias_display,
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
                    .ok_or_else(|| {
                        SturyInvalidOptionError::new_err("computed_field missing 'name'")
                    })?
                    .extract()?;
                let alias = opt_str(cd, "alias")?;
                let fn_obj = cd.get_item("fn")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("computed_field missing 'fn'")
                })?;
                let hook_id = hooks.push_computed(fn_obj);
                computed_fields.push(ComputedFieldPlan {
                    name: cname.into_boxed_str(),
                    alias: alias.map(String::into_boxed_str),
                    hook_id,
                });
            }
        }

        // Attach shared-prefix `AliasPath` groups into `key_map`.
        let mut alias_groups = Vec::with_capacity(alias_prefix_map.len());
        let mut prefix_keys: Vec<(String, Vec<AliasPathTarget>)> =
            alias_prefix_map.into_iter().collect();
        prefix_keys.sort_by(|a, b| a.0.cmp(&b.0));
        for (prefix_key, targets) in prefix_keys {
            let gid = alias_groups.len() as u32;
            alias_groups.push(AliasPrefixGroup {
                targets: targets.into_boxed_slice(),
            });
            let key_bytes: Box<[u8]> = prefix_key.as_bytes().into();
            key_map
                .entry(key_bytes)
                .and_modify(|km| {
                    km.is_alias_path_prefix = true;
                    km.alias_group_idx = gid;
                })
                .or_insert(KeyMatch {
                    field_idx: u32::MAX,
                    priority: u8::MAX,
                    is_alias_path_prefix: true,
                    alias_group_idx: gid,
                });
        }

        let pairs: Vec<(Box<[u8]>, KeyMatch)> = key_map.into_iter().collect();
        let key_table_id = self.key_tables.len() as KeyTableId;
        self.key_tables.push(KeyMatcher::build(pairs));

        let has_pre_or_wrap_model_validator = model_validators.iter().any(|v| {
            matches!(
                v.kind,
                ValidatorKind::Before | ValidatorKind::Wrap | ValidatorKind::Plain
            )
        });
        let has_after_model_validator = model_validators
            .iter()
            .any(|v| matches!(v.kind, ValidatorKind::After));

        self.struct_stack.pop();
        self.struct_plans[sid as usize] = StructPlan {
            name: name.into_boxed_str(),
            config,
            fields: fields.into_boxed_slice(),
            key_table_id,
            alias_groups: alias_groups.into_boxed_slice(),
            model_validators: model_validators.into_boxed_slice(),
            model_serializers: model_serializers.into_boxed_slice(),
            computed_fields: computed_fields.into_boxed_slice(),
            class_id,
            is_dataclass,
            is_typed_dict,
            has_pre_or_wrap_model_validator,
            has_after_model_validator,
        };
        Ok(sid)
    }

    fn compile_node_py(
        &mut self,
        obj: &Bound<'_, PyAny>,
        hooks: &mut HookTables,
    ) -> PyResult<PlanNodeId> {
        let d = obj.cast::<PyDict>()?;
        let kind: String = d
            .get_item("kind")?
            .ok_or_else(|| SturyInvalidOptionError::new_err("type spec missing 'kind'"))?
            .extract()?;
        let node = match kind.as_str() {
            "any" => PlanNode::Any,
            "none" => PlanNode::None,
            "bool" => PlanNode::Bool {
                strict: opt_bool(d, "strict")?,
            },
            "int" => PlanNode::Int {
                constraints: parse_num_constraints(d)?,
                strict: opt_bool(d, "strict")?,
            },
            "float" => PlanNode::Float {
                constraints: parse_num_constraints(d)?,
                strict: opt_bool(d, "strict")?,
                allow_inf_nan: opt_bool(d, "allow_inf_nan")?,
            },
            "str" => {
                let sc = parse_str_constraints(d)?;
                PlanNode::Str {
                    constraints: self.compile_str_constraints(&sc)?,
                    strict: opt_bool(d, "strict")?,
                }
            }
            "bytes" => PlanNode::Bytes {
                constraints: parse_seq_constraints(d)?,
                strict: opt_bool(d, "strict")?,
            },
            "decimal" => PlanNode::Decimal {
                constraints: parse_num_constraints(d)?,
                max_digits: opt_u32(d, "max_digits")?,
                decimal_places: opt_u32(d, "decimal_places")?,
                allow_inf_nan: opt_bool(d, "allow_inf_nan")?,
                strict: opt_bool(d, "strict")?,
            },
            "date" => PlanNode::Date {
                strict: opt_bool(d, "strict")?,
            },
            "datetime" => PlanNode::DateTime {
                strict: opt_bool(d, "strict")?,
            },
            "time" => PlanNode::Time {
                strict: opt_bool(d, "strict")?,
            },
            "timedelta" => PlanNode::TimeDelta {
                strict: opt_bool(d, "strict")?,
            },
            "uuid" => PlanNode::Uuid {
                strict: opt_bool(d, "strict")?,
            },
            "path" => PlanNode::Path {
                strict: opt_bool(d, "strict")?,
            },
            "literal" => {
                let vals_obj = d.get_item("values")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("literal spec missing 'values'")
                })?;
                let list = vals_obj.cast::<PyList>()?;
                let mut vals = Vec::with_capacity(list.len());
                for v in list.iter() {
                    vals.push(parse_literal(&v)?);
                }
                PlanNode::Literal(vals.into_boxed_slice())
            }
            "enum" => {
                let cls_obj = d.get_item("enum_cls")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("enum spec missing 'enum_cls'")
                })?;
                let enum_id = hooks.push_enum(cls_obj);
                let mut values = Vec::new();
                if let Some(vals_obj) = d.get_item("values")? {
                    for v in vals_obj.cast::<PyList>()?.iter() {
                        if let Ok(lit) = parse_literal(&v) {
                            values.push(lit);
                        }
                    }
                }
                PlanNode::Enum {
                    enum_id,
                    values: values.into_boxed_slice(),
                }
            }
            "list" | "set" | "frozenset" => {
                let item_obj = d.get_item("item")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("collection spec missing 'item'")
                })?;
                let item = self.compile_node_py(&item_obj, hooks)?;
                let constraints = parse_seq_constraints(d)?;
                match kind.as_str() {
                    "list" => PlanNode::List { item, constraints },
                    "set" => PlanNode::Set { item, constraints },
                    _ => PlanNode::FrozenSet { item, constraints },
                }
            }
            "tuple" => {
                let items_obj = d.get_item("items")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("tuple spec missing 'items'")
                })?;
                let list = items_obj.cast::<PyList>()?;
                let mut ids = Vec::with_capacity(list.len());
                for it in list.iter() {
                    ids.push(self.compile_node_py(&it, hooks)?);
                }
                PlanNode::Tuple {
                    items: ids.into_boxed_slice(),
                    variadic: opt_bool(d, "variadic")?.unwrap_or(false),
                    constraints: parse_seq_constraints(d)?,
                }
            }
            "dict" => {
                let key_obj = d
                    .get_item("key")?
                    .ok_or_else(|| SturyInvalidOptionError::new_err("dict spec missing 'key'"))?;
                let val_obj = d
                    .get_item("value")?
                    .ok_or_else(|| SturyInvalidOptionError::new_err("dict spec missing 'value'"))?;
                PlanNode::Dict {
                    key: self.compile_node_py(&key_obj, hooks)?,
                    value: self.compile_node_py(&val_obj, hooks)?,
                    constraints: parse_seq_constraints(d)?,
                }
            }
            "union" => {
                let arms_obj = d.get_item("variants")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("union spec missing 'variants'")
                })?;
                let list = arms_obj.cast::<PyList>()?;
                let mut ids = Vec::with_capacity(list.len());
                for a in list.iter() {
                    ids.push(self.compile_node_py(&a, hooks)?);
                }
                PlanNode::Union(ids.into_boxed_slice())
            }
            "discriminated_union" => {
                let disc = opt_str(d, "discriminator")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err(
                        "discriminated_union spec missing 'discriminator'",
                    )
                })?;
                let map_obj = d.get_item("variants")?.ok_or_else(|| {
                    SturyInvalidOptionError::new_err("discriminated_union spec missing 'variants'")
                })?;
                let list = map_obj.cast::<PyList>()?;
                let mut out = Vec::with_capacity(list.len());
                for item in list.iter() {
                    let tup = item.cast::<PyTuple>()?;
                    let tag: String = tup.get_item(0)?.extract()?;
                    let nid = self.compile_node_py(&tup.get_item(1)?, hooks)?;
                    out.push((tag.into_boxed_str(), nid));
                }
                let discriminator_key_id = hooks.push_field_key(obj.py(), &disc);
                PlanNode::DiscriminatedUnion {
                    discriminator: disc.into_boxed_str(),
                    discriminator_key_id,
                    variants: out.into_boxed_slice(),
                }
            }
            "struct" => PlanNode::Struct(self.compile_struct_dict(d, hooks)?),
            "self_ref" => {
                let depth_idx = d
                    .get_item("ref_id")?
                    .ok_or_else(|| {
                        SturyInvalidOptionError::new_err("self_ref spec missing 'ref_id'")
                    })?
                    .extract::<u32>()?;
                let sid = self
                    .struct_stack
                    .get(depth_idx as usize)
                    .copied()
                    .ok_or_else(|| {
                        SturyInvalidOptionError::new_err(format!(
                            "invalid recursive self_ref index {depth_idx}"
                        ))
                    })?;
                PlanNode::Struct(sid)
            }
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "unknown type spec kind `{other}`"
                )));
            }
        };
        let id = self.nodes.len() as PlanNodeId;
        self.nodes.push(node);
        Ok(id)
    }
}
