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

use super::spec::{
    AliasStep, DefaultKind, LiteralValue, NodeSpec, NumConstraints, PlanConfig, SeqConstraints,
    SerializerHook, StrConstraints, StructSpec, ValidatorHook, ValidatorKind,
};
use crate::error::SturyInvalidOptionError;
use pyo3::PyResult;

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
    /// Index into `StructPlan::alias_paths` when `is_alias_path_prefix` is true.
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
    /// True if this field has any `before`, `wrap`, `plain`, or `after` validator hook.
    pub has_validators: bool,
    /// True if this field has a `before`, `wrap`, or `plain` validator (requires CaptureMode in sink).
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
    pub json_schema: OnceLock<std::sync::Arc<str>>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<ModelPlan>();
};

impl ModelPlan {
    /// Compiles a [`NodeSpec`] tree into an immutable [`ModelPlan`], validating format names
    /// (via `stury::model::format_validate::is_known_format_name`) and compiling regex patterns
    /// (via `stury::engine::auto::CompiledRegex`).
    pub fn compile(root_spec: &NodeSpec, root_config: PlanConfig) -> PyResult<Self> {
        let mut compiler = PlanCompiler {
            nodes: Vec::new(),
            struct_plans: Vec::new(),
            key_tables: Vec::new(),
            regexes: Vec::new(),
            regex_cache: HashMap::new(),
            struct_stack: Vec::new(),
        };
        let root = compiler.compile_node(root_spec)?;
        let config = match &compiler.nodes[root as usize] {
            PlanNode::Struct(sid) => compiler.struct_plans[*sid as usize].config.clone(),
            _ => root_config,
        };
        Ok(Self {
            root,
            nodes: compiler.nodes.into_boxed_slice(),
            struct_plans: compiler.struct_plans.into_boxed_slice(),
            key_tables: compiler.key_tables.into_boxed_slice(),
            regexes: compiler.regexes.into_boxed_slice(),
            config,
            json_schema: OnceLock::new(),
        })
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

    fn compile_struct(&mut self, spec: &StructSpec) -> PyResult<StructPlanId> {
        let sid = self.struct_plans.len() as StructPlanId;
        // Reserve slot so recursive `SelfRef` nodes can point directly to `sid`.
        self.struct_plans.push(StructPlan {
            name: spec.name.clone().into_boxed_str(),
            config: spec.config.clone(),
            fields: Box::new([]),
            key_table_id: 0,
            alias_groups: Box::new([]),
            model_validators: Box::new([]),
            model_serializers: Box::new([]),
            computed_fields: Box::new([]),
            class_id: spec.class_id,
            is_dataclass: spec.is_dataclass,
            is_typed_dict: spec.is_typed_dict,
            has_pre_or_wrap_model_validator: false,
            has_after_model_validator: false,
        });
        self.struct_stack.push(sid);

        let mut fields = Vec::with_capacity(spec.fields.len());
        let mut key_map: HashMap<Box<[u8]>, KeyMatch> = HashMap::new();
        let mut alias_prefix_map: HashMap<String, Vec<AliasPathTarget>> = HashMap::new();

        for (fi, fs) in spec.fields.iter().enumerate() {
            let fnode = self.compile_node(&fs.node)?;
            let fi_u32 = fi as u32;

            let has_validators = !fs.validators.is_empty();
            let has_pre_or_wrap = fs.validators.iter().any(|v| {
                matches!(
                    v.kind,
                    ValidatorKind::Before | ValidatorKind::Wrap | ValidatorKind::Plain
                )
            });

            let mut alias_display: Option<Box<str>> = None;
            if fs.aliases.is_empty() {
                let key_bytes: Box<[u8]> = fs.name.as_bytes().into();
                key_map.entry(key_bytes).or_insert(KeyMatch {
                    field_idx: fi_u32,
                    priority: 0,
                    is_alias_path_prefix: false,
                    alias_group_idx: u32::MAX,
                });
            } else {
                const MAX_ALIAS_PRIO: usize = (u8::MAX - 1) as usize;
                for (prio, alias) in fs.aliases.iter().enumerate() {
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
                if spec.config.populate_by_name {
                    let fallback_prio = fs.aliases.len().min(MAX_ALIAS_PRIO) as u8;
                    let key_bytes: Box<[u8]> = fs.name.as_bytes().into();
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
                name: fs.name.clone().into_boxed_str(),
                node: fnode,
                default: fs.default,
                serialization_alias: fs.serialization_alias.clone().map(String::into_boxed_str),
                validators: fs.validators.clone().into_boxed_slice(),
                serializer: fs.serializer,
                exclude: fs.exclude,
                title: fs.title.clone().map(String::into_boxed_str),
                description: fs.description.clone().map(String::into_boxed_str),
                has_validators,
                has_pre_or_wrap_validator: has_pre_or_wrap,
                alias_display,
            });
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

        let computed_fields: Vec<ComputedFieldPlan> = spec
            .computed_fields
            .iter()
            .map(|c| ComputedFieldPlan {
                name: c.name.clone().into_boxed_str(),
                alias: c.alias.clone().map(String::into_boxed_str),
                hook_id: c.hook_id,
            })
            .collect();

        let has_pre_or_wrap_model_validator = spec.model_validators.iter().any(|v| {
            matches!(
                v.kind,
                ValidatorKind::Before | ValidatorKind::Wrap | ValidatorKind::Plain
            )
        });
        let has_after_model_validator = spec
            .model_validators
            .iter()
            .any(|v| matches!(v.kind, ValidatorKind::After));

        self.struct_stack.pop();
        self.struct_plans[sid as usize] = StructPlan {
            name: spec.name.clone().into_boxed_str(),
            config: spec.config.clone(),
            fields: fields.into_boxed_slice(),
            key_table_id,
            alias_groups: alias_groups.into_boxed_slice(),
            model_validators: spec.model_validators.clone().into_boxed_slice(),
            model_serializers: spec.model_serializers.clone().into_boxed_slice(),
            computed_fields: computed_fields.into_boxed_slice(),
            class_id: spec.class_id,
            is_dataclass: spec.is_dataclass,
            is_typed_dict: spec.is_typed_dict,
            has_pre_or_wrap_model_validator,
            has_after_model_validator,
        };
        Ok(sid)
    }

    fn compile_node(&mut self, spec: &NodeSpec) -> PyResult<PlanNodeId> {
        let node = match spec {
            NodeSpec::Any => PlanNode::Any,
            NodeSpec::None => PlanNode::None,
            NodeSpec::Bool { strict } => PlanNode::Bool { strict: *strict },
            NodeSpec::Int {
                constraints,
                strict,
            } => PlanNode::Int {
                constraints: constraints.clone(),
                strict: *strict,
            },
            NodeSpec::Float {
                constraints,
                strict,
                allow_inf_nan,
            } => PlanNode::Float {
                constraints: constraints.clone(),
                strict: *strict,
                allow_inf_nan: *allow_inf_nan,
            },
            NodeSpec::Str {
                constraints,
                strict,
            } => PlanNode::Str {
                constraints: self.compile_str_constraints(constraints)?,
                strict: *strict,
            },
            NodeSpec::Bytes {
                constraints,
                strict,
            } => PlanNode::Bytes {
                constraints: constraints.clone(),
                strict: *strict,
            },
            NodeSpec::Decimal {
                constraints,
                max_digits,
                decimal_places,
                allow_inf_nan,
                strict,
            } => PlanNode::Decimal {
                constraints: constraints.clone(),
                max_digits: *max_digits,
                decimal_places: *decimal_places,
                allow_inf_nan: *allow_inf_nan,
                strict: *strict,
            },
            NodeSpec::Date { strict } => PlanNode::Date { strict: *strict },
            NodeSpec::DateTime { strict } => PlanNode::DateTime { strict: *strict },
            NodeSpec::Time { strict } => PlanNode::Time { strict: *strict },
            NodeSpec::TimeDelta { strict } => PlanNode::TimeDelta { strict: *strict },
            NodeSpec::Uuid { strict } => PlanNode::Uuid { strict: *strict },
            NodeSpec::Path { strict } => PlanNode::Path { strict: *strict },
            NodeSpec::Literal(v) => PlanNode::Literal(v.clone().into_boxed_slice()),
            NodeSpec::Enum { enum_id, values } => PlanNode::Enum {
                enum_id: *enum_id,
                values: values.clone().into_boxed_slice(),
            },
            NodeSpec::List { item, constraints } => PlanNode::List {
                item: self.compile_node(item)?,
                constraints: constraints.clone(),
            },
            NodeSpec::Set { item, constraints } => PlanNode::Set {
                item: self.compile_node(item)?,
                constraints: constraints.clone(),
            },
            NodeSpec::FrozenSet { item, constraints } => PlanNode::FrozenSet {
                item: self.compile_node(item)?,
                constraints: constraints.clone(),
            },
            NodeSpec::Tuple {
                items,
                variadic,
                constraints,
            } => {
                let mut ids = Vec::with_capacity(items.len());
                for it in items {
                    ids.push(self.compile_node(it)?);
                }
                PlanNode::Tuple {
                    items: ids.into_boxed_slice(),
                    variadic: *variadic,
                    constraints: constraints.clone(),
                }
            }
            NodeSpec::Dict {
                key,
                value,
                constraints,
            } => PlanNode::Dict {
                key: self.compile_node(key)?,
                value: self.compile_node(value)?,
                constraints: constraints.clone(),
            },
            NodeSpec::Union(arms) => {
                let mut ids = Vec::with_capacity(arms.len());
                for a in arms {
                    ids.push(self.compile_node(a)?);
                }
                PlanNode::Union(ids.into_boxed_slice())
            }
            NodeSpec::DiscriminatedUnion {
                discriminator,
                variants,
            } => {
                let mut out = Vec::with_capacity(variants.len());
                for (tag, arm) in variants {
                    out.push((tag.clone().into_boxed_str(), self.compile_node(arm)?));
                }
                PlanNode::DiscriminatedUnion {
                    discriminator: discriminator.clone().into_boxed_str(),
                    variants: out.into_boxed_slice(),
                }
            }
            NodeSpec::Struct(s) => PlanNode::Struct(self.compile_struct(s)?),
            NodeSpec::SelfRef(depth_idx) => {
                let idx = *depth_idx as usize;
                let sid = self.struct_stack.get(idx).copied().ok_or_else(|| {
                    SturyInvalidOptionError::new_err(format!(
                        "invalid recursive self_ref index {depth_idx}"
                    ))
                })?;
                PlanNode::Struct(sid)
            }
        };
        let id = self.nodes.len() as PlanNodeId;
        self.nodes.push(node);
        Ok(id)
    }
}
