//! Multi-target code generator (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//! Lowers `SchemaDoc` to `CodegenIr` (hoisting, dedup, tagged unions, Tarjan SCC `boxed`
//! cycles) and emits Rust, TypeScript, Python, SQL DDL, JSON Schema 2020-12, Protobuf v3, and Avro.
#![forbid(unsafe_code)]
use super::SchemaError;
use super::ir::{
    ArraySpec, BinaryEncoding, Constraint, NodeKind, NumSpec, ObjectSpec, SchemaDoc, SchemaLiteral,
    SchemaNodeId, SchemaType as ST, StrSpec, StringFormat, SymbolId, format_literal_json,
    node_flags, quote_json_str as qstr, sql_decimal_type, sql_quote_ident, sql_quote_str,
    sql_scalar_literal, sql_str_type, tarjan_scc,
};
use crate::model::write::encode_hex_lower_sink;
use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt::Write as _;
const MAX_LOWER_DEPTH: usize = 128;
type Res<T> = Result<T, SchemaError>;
/// Target language or schema serialization format produced by [`emit`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum CodegenTarget {
    /// Rust structs, enums, and type aliases (`no_std + alloc` and optional `serde`).
    Rust,
    /// TypeScript interfaces, discriminated/literal unions, tuples, and `Record` maps.
    TypeScript,
    /// Python 3.10+ `@dataclass` or `TypedDict` definitions with `from __future__ import annotations`.
    Python,
    /// Standard SQL `CREATE TABLE` DDL with `NOT NULL`, `NUMERIC(p,s)`, and `CHECK(...)` rules.
    SqlDdl,
    /// Canonical sorted-key JSON Schema Draft 2020-12 document.
    JsonSchema202012,
    /// Protocol Buffers v3 (`.proto`) schema definition.
    Proto,
    /// Apache Avro 1.11.1 (`.avsc`) JSON schema definition.
    Avro,
}

impl CodegenTarget {
    /// Parses a canonical case-insensitive target name (`rust`, `typescript`, `python`, `sql`,
    /// `json-schema`, `proto`, `avro`).
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "rust" => Some(Self::Rust),
            "typescript" => Some(Self::TypeScript),
            "python" => Some(Self::Python),
            "sql" => Some(Self::SqlDdl),
            "json-schema" => Some(Self::JsonSchema202012),
            "proto" => Some(Self::Proto),
            "avro" => Some(Self::Avro),
            _ => None,
        }
    }
}
/// Container style emitted for Python object declarations.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum PythonStyle {
    /// Emit `@dataclass` classes with required fields ordered before defaulted optional fields.
    #[default]
    Dataclass,
    /// Emit `typing.TypedDict` structural mapping types.
    TypedDict,
}
/// Configuration options controlling [`emit`].
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct CodegenOptions {
    /// Root type name for hoisted top-level declarations (default `"Root"`).
    pub root_name: String,
    /// When `true`, emit `no_std + alloc` imports for Rust instead of `std::collections`.
    pub rust_no_std: bool,
    /// When `true`, emit `serde::Serialize` / `serde::Deserialize` derives and rename attributes.
    pub rust_serde: bool,
    /// Style for Python object declarations (`Dataclass` or `TypedDict`).
    pub python_style: PythonStyle,
    /// Optional explicit SQL table name for [`CodegenTarget::SqlDdl`] (defaults to snake_case `root_name`).
    pub sql_table_name: Option<String>,
    /// Single indentation unit used by all emitters (default `"  "`).
    pub indent: String,
}
impl Default for CodegenOptions {
    #[inline]
    fn default() -> Self {
        Self {
            root_name: "Root".into(),
            rust_no_std: true,
            rust_serde: true,
            python_style: PythonStyle::Dataclass,
            sql_table_name: None,
            indent: "  ".into(),
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
struct CodegenIr {
    root: CodegenType,
    decls: Vec<CodegenDecl>,
    proto_package: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
struct CodegenField {
    wire_name: String,
    ty: CodegenType,
    required: bool,
    description: Option<String>,
    field_num: Option<u32>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
struct CodegenVariant {
    name: String,
    tag_value: Option<String>,
    payload: CodegenType,
}
#[derive(Debug, Clone, PartialEq, Eq)]
enum CodegenDecl {
    Struct {
        name: String,
        fields: Vec<CodegenField>,
        additional: Option<CodegenType>,
        description: Option<String>,
    },
    TaggedUnion {
        name: String,
        tag_field: String,
        variants: Vec<CodegenVariant>,
        description: Option<String>,
    },
    UntaggedUnion {
        name: String,
        variants: Vec<CodegenVariant>,
        description: Option<String>,
    },
    StringEnum {
        name: String,
        values: Vec<String>,
        description: Option<String>,
    },
    Alias {
        name: String,
        target: CodegenType,
        description: Option<String>,
    },
}
impl CodegenDecl {
    fn name_desc(&self) -> (&str, Option<&str>) {
        match self {
            Self::Struct {
                name, description, ..
            }
            | Self::TaggedUnion {
                name, description, ..
            }
            | Self::UntaggedUnion {
                name, description, ..
            }
            | Self::StringEnum {
                name, description, ..
            }
            | Self::Alias {
                name, description, ..
            } => (name, description.as_deref()),
        }
    }
    fn name(&self) -> &str {
        self.name_desc().0
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
enum CodegenType {
    Any,
    Never,
    Null,
    Bool,
    Int,
    Float,
    Decimal {
        precision: Option<u8>,
        scale: Option<u8>,
    },
    String {
        format: Option<StringFormat>,
        min_len: Option<u32>,
        max_len: Option<u32>,
    },
    Bytes,
    Literal(SchemaLiteral),
    Nullable(Box<CodegenType>),
    Array(Box<CodegenType>),
    Tuple(Vec<CodegenType>),
    Map(Box<CodegenType>),
    Named {
        name: String,
        boxed: bool,
    },
    Union(Vec<CodegenType>),
}
use CodegenDecl as D;
use CodegenType as T;
fn lower(doc: &SchemaDoc, opts: &CodegenOptions) -> Res<CodegenIr> {
    let mut lo = Lowerer {
        doc,
        d: 0,
        in_deg: compute_in_degrees(doc),
        node_names: BTreeMap::new(),
        active: BTreeMap::new(),
        memo: BTreeMap::new(),
        used_names: BTreeSet::new(),
        explicit_names: BTreeSet::new(),
        decls: Vec::new(),
    };
    let h = sanitize_type_name(&opts.root_name);
    let rname = if h.is_empty() { "Root".into() } else { h };
    lo.explicit_names.insert(rname.clone());
    let root = lo.lower_node(doc.root, &rname)?;
    if !matches!(&root, T::Named { name, .. } if name == &rname)
        && !lo.decls.iter().any(|d| d.name() == rname)
    {
        lo.push_alias(rname, root.clone(), doc.root);
    }
    let mut ir = CodegenIr {
        root,
        decls: lo.decls,
        proto_package: doc.proto_package.clone(),
    };
    deduplicate_decls(&mut ir, &lo.explicit_names);
    mark_recursive_cycles_tarjan(&mut ir);
    Ok(ir)
}
/// Emits source code or cross-dialect schema output for `doc` targeting `target`.
pub fn emit(doc: &SchemaDoc, target: CodegenTarget, opts: &CodegenOptions) -> Res<String> {
    match target {
        CodegenTarget::JsonSchema202012 => emit_json_schema_202012(doc, opts),
        CodegenTarget::SqlDdl => Ok(emit_sql_ddl(doc, &lower(doc, opts)?, opts)),
        CodegenTarget::Rust => Ok(emit_rust(&lower(doc, opts)?, opts)),
        CodegenTarget::TypeScript => Ok(emit_typescript(&lower(doc, opts)?, opts)),
        CodegenTarget::Python => Ok(emit_python(&lower(doc, opts)?, opts)),
        CodegenTarget::Proto => Ok(emit_proto(&lower(doc, opts)?, opts)),
        CodegenTarget::Avro => Ok(emit_avro(&lower(doc, opts)?, opts)),
    }
}
// Lowering, structural deduplication, and iterative Tarjan SCC cycle breaking.
struct Lowerer<'a> {
    doc: &'a SchemaDoc,
    d: usize,
    in_deg: BTreeMap<SchemaNodeId, usize>,
    node_names: BTreeMap<SchemaNodeId, String>,
    active: BTreeMap<SchemaNodeId, (String, bool)>,
    memo: BTreeMap<SchemaNodeId, CodegenType>,
    used_names: BTreeSet<String>,
    explicit_names: BTreeSet<String>,
    decls: Vec<CodegenDecl>,
}
fn named(name: String) -> CodegenType {
    T::Named { name, boxed: false }
}
fn is_compound_type(ty: &CodegenType) -> bool {
    matches!(
        ty,
        T::Nullable(_) | T::Array(_) | T::Tuple(_) | T::Map(_) | T::Union(_)
    )
}
fn compute_in_degrees(doc: &SchemaDoc) -> BTreeMap<SchemaNodeId, usize> {
    let root_id = doc.deref(doc.root, true);
    let mut in_deg = BTreeMap::new();
    let mut visited = BTreeSet::new();
    let mut stack = vec![root_id];
    while let Some(u) = stack.pop() {
        if !visited.insert(u) {
            continue;
        }
        doc.for_each_child(u, |raw_c| {
            let c = doc.deref(raw_c, true);
            *in_deg.entry(c).or_insert(0) += 1;
            if !visited.contains(&c) {
                stack.push(c);
            }
        });
    }
    in_deg
}
impl Lowerer<'_> {
    fn meta_name(&self, id: SchemaNodeId) -> Option<String> {
        let m = self.doc.meta.get(&id)?;
        let p = sanitize_type_name(self.doc.sym(m.name_hint.or(m.title)?)?);
        (!p.is_empty()).then_some(p)
    }
    fn meta_desc(&self, id: SchemaNodeId) -> Option<String> {
        self.doc
            .meta
            .get(&id)?
            .description
            .and_then(|s| self.doc.sym(s))
            .map(String::from)
    }
    fn reserve(&mut self, base: &str, explicit: bool) -> String {
        let p = sanitize_type_name(base);
        let chosen = unique_name(if p.is_empty() { "Anon" } else { &p }, &mut self.used_names);
        if explicit {
            self.explicit_names.insert(chosen.clone());
        }
        chosen
    }
    fn bind(&mut self, id: SchemaNodeId, hint: &str, exp: bool) -> String {
        let name = self.reserve(hint, exp);
        self.node_names.insert(id, name.clone());
        name
    }
    fn lower_child(&mut self, id: SchemaNodeId, hint: &str) -> Res<CodegenType> {
        self.d += 1;
        let r = self.lower_node(id, hint);
        self.d -= 1;
        r
    }
    fn push_alias(&mut self, name: String, target: CodegenType, id: SchemaNodeId) {
        let description = self.meta_desc(id);
        self.decls.push(D::Alias {
            name,
            target,
            description,
        });
    }
    fn lower_node(&mut self, raw_id: SchemaNodeId, hint: &str) -> Res<CodegenType> {
        if self.d > MAX_LOWER_DEPTH {
            return Ok(T::Any);
        }
        let id = self.doc.deref(raw_id, true);
        if let Some(ty) = self.memo.get(&id) {
            return Ok(ty.clone());
        }
        if let Some(name) = self.node_names.get(&id) {
            return Ok(named(name.clone()));
        }
        if let Some((act_hint, act_exp)) = self.active.get(&id).cloned() {
            return Ok(named(self.bind(id, &act_hint, act_exp)));
        }
        let Some(node) = self.doc.node(id) else {
            return Ok(T::Any);
        };
        let mh = self.meta_name(raw_id).or_else(|| self.meta_name(id));
        let (exp, eff) = (mh.is_some(), mh.unwrap_or_else(|| hint.into()));
        self.active.insert(id, (eff.clone(), exp));
        let res = match self.doc.constraint(id) {
            Constraint::True => Ok(T::Any),
            Constraint::False => Ok(T::Never),
            Constraint::TypeOnly(m) => Ok(lower_type_mask(m)),
            Constraint::Const(l) => Ok(T::Literal(l.clone())),
            Constraint::Enum(ls) => {
                let all_str: Option<Vec<String>> = (!ls.is_empty())
                    .then(|| {
                        ls.iter()
                            .map(|l| match l {
                                SchemaLiteral::String(s) => Some(s.clone()),
                                _ => None,
                            })
                            .collect()
                    })
                    .flatten();
                if let Some(values) = all_str {
                    let (name, description) = (self.bind(id, &eff, exp), self.meta_desc(id));
                    self.decls.push(D::StringEnum {
                        name: name.clone(),
                        values,
                        description,
                    });
                    Ok(named(name))
                } else {
                    Ok(T::Union(ls.iter().cloned().map(T::Literal).collect()))
                }
            }
            Constraint::Numeric(s) => Ok(lower_numeric(node.types, s)),
            Constraint::String(s) => Ok(lower_string(node.types, s)),
            Constraint::Binary(_) => Ok(wrap_null(node.types, T::Bytes)),
            Constraint::Object(s) => self.lower_object(id, node.types, s, &eff, exp),
            Constraint::Array(s) => self.lower_array(node.types, s, &eff),
            Constraint::AllOf(l) => self.lower_all_of(id, l, &eff, exp),
            Constraint::AnyOf(l) | Constraint::OneOf(l) => self.lower_union(id, l, &eff, exp),
            Constraint::IfThenElse {
                then_id, else_id, ..
            } => match (then_id, else_id) {
                (Some(a), Some(b)) => Ok(T::Union(vec![
                    self.lower_child(a, &format!("{eff}Then"))?,
                    self.lower_child(b, &format!("{eff}Else"))?,
                ])),
                (Some(c), None) | (None, Some(c)) => self.lower_child(c, &eff),
                (None, None) => Ok(T::Any),
            },
            Constraint::XsdElement(el) => self.lower_child(el.default_type, &eff),
            Constraint::XsdComplex(cx) => self.lower_xsd_complex(id, cx, &eff, exp),
            Constraint::XsdSimple(xs) => xs.facets.map_or(
                Ok(lower_type_mask(if node.types.is_empty() {
                    ST::STRING
                } else {
                    node.types
                })),
                |f| self.lower_child(f, &eff),
            ),
            _ => Ok(T::Any),
        };
        self.active.remove(&id);
        let mut ty = res?;
        if let Some(name) = self.node_names.get(&id).cloned() {
            if !self.decls.iter().any(|d| d.name() == name) {
                let target = if matches!(&ty, T::Named { name: n, .. } if n == &name) {
                    T::Any
                } else {
                    ty
                };
                self.push_alias(name.clone(), target, id);
                ty = named(name);
            }
        } else if self.in_deg.get(&id).copied().unwrap_or(0) >= 2 && is_compound_type(&ty) {
            let name = self.bind(id, &eff, exp);
            self.push_alias(name.clone(), ty, id);
            ty = named(name);
        }
        self.memo.insert(id, ty.clone());
        Ok(ty)
    }
    fn lower_xsd_complex(
        &mut self,
        id: SchemaNodeId,
        cx: &super::ir::XsdComplexSpec,
        hint: &str,
        exp: bool,
    ) -> Res<CodegenType> {
        use super::ir::XsdContentModel;
        let name = self.bind(id, hint, exp);
        let mut fields = Vec::new();
        let mut seen = BTreeSet::new();
        for attr in &cx.attrs {
            if let Some((_, loc)) = self.doc.qname(attr.qname) {
                let wire = format!("@{loc}");
                if seen.insert(wire.clone()) {
                    let ty =
                        self.lower_child(attr.ty, &format!("{name}{}", to_pascal_case(loc)))?;
                    fields.push(CodegenField {
                        wire_name: wire,
                        ty,
                        required: attr.use_kind == super::ir::XsdAttrUseKind::Required,
                        description: None,
                        field_num: None,
                    });
                }
            }
        }
        match cx.content_kind {
            XsdContentModel::Simple => {
                let inner_id = SchemaNodeId(cx.content_target);
                let ty = self.lower_child(inner_id, &format!("{name}Text"))?;
                if fields.is_empty() {
                    self.node_names.remove(&id);
                    return Ok(ty);
                }
                fields.push(CodegenField {
                    wire_name: String::from("#text"),
                    ty,
                    required: true,
                    description: None,
                    field_num: None,
                });
            }
            XsdContentModel::ElementOnly | XsdContentModel::Mixed => {
                for (loc, en, req, repeated) in xsd_complex_child_elems(self.doc, cx) {
                    if seen.insert(loc.clone()) {
                        let child_ty =
                            self.lower_child(en, &format!("{name}{}", to_pascal_case(&loc)))?;
                        let ty = if repeated {
                            T::Array(Box::new(child_ty))
                        } else {
                            child_ty
                        };
                        fields.push(CodegenField {
                            wire_name: loc,
                            ty,
                            required: req,
                            description: self.meta_desc(en),
                            field_num: None,
                        });
                    }
                }
            }
            XsdContentModel::Empty => {}
        }
        self.push_struct(name.clone(), fields, None, id);
        Ok(named(name))
    }

    fn mk_field(
        &mut self,
        owner: &str,
        k: String,
        sid: SchemaNodeId,
        required: bool,
        field_num: Option<u32>,
    ) -> Res<CodegenField> {
        let ty = self.lower_child(sid, &format!("{owner}{}", to_pascal_case(&k)))?;
        Ok(CodegenField {
            wire_name: k,
            ty,
            required,
            description: self.meta_desc(sid),
            field_num,
        })
    }
    fn push_struct(
        &mut self,
        name: String,
        fields: Vec<CodegenField>,
        additional: Option<CodegenType>,
        id: SchemaNodeId,
    ) {
        let description = self.meta_desc(id);
        self.decls.push(D::Struct {
            name,
            fields,
            additional,
            description,
        });
    }
    fn lower_obj_fields(
        &mut self,
        obj_id: SchemaNodeId,
        spec: &ObjectSpec,
        owner: &str,
        skip: Option<&str>,
    ) -> Res<(Vec<CodegenField>, Option<CodegenType>)> {
        let req: BTreeSet<_> = spec.required.iter().copied().collect();
        let mut sorted: Vec<_> = spec
            .props
            .iter()
            .filter_map(|p| {
                self.doc.sym(p.name).map(|k| {
                    (
                        k,
                        p,
                        self.doc.proto_field_numbers.get(&(obj_id, p.name)).copied(),
                    )
                })
            })
            .filter(|&(k, _, _)| skip != Some(k))
            .collect();
        let all_numbered = !sorted.is_empty() && sorted.iter().all(|(_, _, n)| n.is_some());
        if all_numbered {
            crate::model::sort_by_cold(&mut sorted, &mut |a, b| {
                a.2.cmp(&b.2).then_with(|| a.0.cmp(b.0))
            });
        } else {
            crate::model::sort_by_cold(&mut sorted, &mut |a, b| a.0.cmp(b.0));
        }
        let mut fields = Vec::with_capacity(sorted.len());
        for (k, p, fnum) in sorted {
            fields.push(self.mk_field(owner, k.into(), p.schema, req.contains(&p.name), fnum)?);
        }
        let add = match spec.additional_props {
            Some(aid) if !is_false(self.doc, aid) => {
                Some(self.lower_child(aid, &format!("{owner}Extra"))?)
            }
            _ => None,
        };
        Ok((fields, add))
    }
    fn lower_object(
        &mut self,
        id: SchemaNodeId,
        mask: ST,
        spec: &ObjectSpec,
        hint: &str,
        exp: bool,
    ) -> Res<CodegenType> {
        if spec.props.is_empty()
            && !spec
                .additional_props
                .is_some_and(|aid| is_false(self.doc, aid))
        {
            let v = match spec.additional_props {
                Some(aid) => self.lower_child(aid, &format!("{hint}Value"))?,
                None => T::Any,
            };
            return Ok(wrap_null(mask, T::Map(Box::new(v))));
        }
        let name = self.bind(id, hint, exp);
        let (fields, additional) = self.lower_obj_fields(id, spec, &name, None)?;
        self.push_struct(name.clone(), fields, additional, id);
        Ok(wrap_null(mask, named(name)))
    }
    fn lower_array(&mut self, mask: ST, spec: &ArraySpec, hint: &str) -> Res<CodegenType> {
        let pref = self.doc.prefix_items(spec);
        let closed = spec.items.is_some_and(|it| is_false(self.doc, it));
        let rest_ty = |s: &mut Self| match spec.items {
            Some(i) => s.lower_child(i, &singularize_hint(hint)),
            None => Ok(T::Any),
        };
        if !pref.is_empty() {
            let mut es = Vec::with_capacity(pref.len());
            for (i, &p) in pref.iter().enumerate() {
                es.push(self.lower_child(p, &format!("{hint}Elem{i}"))?);
            }
            if closed {
                return Ok(wrap_null(mask, T::Tuple(es)));
            }
            let rest = rest_ty(self)?;
            if matches!(rest, T::Any) {
                return Ok(wrap_null(mask, T::Array(Box::new(T::Any))));
            }
            if !es.contains(&rest) {
                es.push(rest);
            }
            let elem = if es.len() == 1 {
                es.remove(0)
            } else {
                T::Union(es)
            };
            return Ok(wrap_null(mask, T::Array(Box::new(elem))));
        }
        Ok(wrap_null(mask, T::Array(Box::new(rest_ty(self)?))))
    }
    fn lower_all_of(
        &mut self,
        id: SchemaNodeId,
        list: &[SchemaNodeId],
        hint: &str,
        exp: bool,
    ) -> Res<CodegenType> {
        let Ok(collected) =
            self.doc
                .collect_all_of_object_props(Some(id), list, None, false, || {
                    Ok::<(), core::convert::Infallible>(())
                });
        let mut merged = BTreeMap::new();
        for (sym, schema) in collected.props {
            if let Some(k) = self.doc.sym(sym) {
                merged.entry(String::from(k)).or_insert((schema, false));
            }
        }
        for sym in collected.required {
            if let Some(k) = self.doc.sym(sym) {
                if let Some(e) = merged.get_mut(k) {
                    e.1 = true;
                } else {
                    merged.insert(String::from(k), (SchemaNodeId::NONE, true));
                }
            }
        }
        let (add_props, add_false) = (collected.additional_props, collected.additional_false);
        if merged.is_empty() {
            if !add_false && let Some(aid) = add_props {
                let v = self.lower_child(aid, &format!("{hint}Value"))?;
                return Ok(T::Map(Box::new(v)));
            }
            return list
                .first()
                .map_or(Ok(T::Any), |&f| self.lower_child(f, hint));
        }
        let (name, mut fields) = (self.bind(id, hint, exp), Vec::with_capacity(merged.len()));
        for (k, (sid, req)) in merged {
            if sid.is_none() {
                fields.push(CodegenField {
                    wire_name: k,
                    ty: T::Any,
                    required: req,
                    description: None,
                    field_num: None,
                });
            } else {
                fields.push(self.mk_field(&name, k, sid, req, None)?);
            }
        }
        let additional = if !add_false && let Some(aid) = add_props {
            Some(self.lower_child(aid, &format!("{name}Extra"))?)
        } else {
            None
        };
        self.push_struct(name.clone(), fields, additional, id);
        Ok(named(name))
    }
    fn lower_union(
        &mut self,
        id: SchemaNodeId,
        list: &[SchemaNodeId],
        hint: &str,
        exp: bool,
    ) -> Res<CodegenType> {
        if list.is_empty() {
            return Ok(T::Never);
        }
        let (mut nn, mut saw_null) = (Vec::new(), false);
        for &c in list {
            let dc = self.doc.deref(c, true);
            if matches!(self.doc.constraint(dc), Constraint::TypeOnly(ST::NULL)) {
                saw_null = true;
            } else {
                nn.push(dc);
            }
        }
        if nn.is_empty() {
            return Ok(if saw_null { T::Null } else { T::Never });
        }
        if saw_null && nn.len() == 1 {
            return Ok(T::Nullable(Box::new(self.lower_child(nn[0], hint)?)));
        }
        let (name, description) = (self.bind(id, hint, exp), self.meta_desc(id));
        let cstrs: Option<Vec<String>> = nn
            .iter()
            .map(|&c| match self.doc.constraint(c) {
                Constraint::Const(SchemaLiteral::String(s)) => Some(s.clone()),
                _ => None,
            })
            .collect();
        if let Some(values) = cstrs {
            self.decls.push(D::StringEnum {
                name: name.clone(),
                values,
                description,
            });
        } else if let Some((tag_field, tag_vals)) = self.detect_tagged(&nn) {
            let (mut variants, mut used_v) = (Vec::with_capacity(nn.len()), BTreeSet::new());
            for (i, &bid) in nn.iter().enumerate() {
                let tv = tag_vals[i].clone();
                let vn = unique_name(&variant_name_from_tag(&tag_vals[i], i), &mut used_v);
                let pn = self.reserve(&format!("{name}{vn}"), false);
                let bid_d = self.doc.deref(bid, true);
                if let Constraint::Object(spec) = self.doc.constraint(bid_d) {
                    self.d += 1;
                    let (fields, add) =
                        self.lower_obj_fields(bid_d, spec, &pn, Some(&tag_field))?;
                    self.d -= 1;
                    self.push_struct(pn.clone(), fields, add, bid);
                }
                variants.push(CodegenVariant {
                    name: vn,
                    tag_value: Some(tv),
                    payload: named(pn),
                });
            }
            self.decls.push(D::TaggedUnion {
                name: name.clone(),
                tag_field,
                variants,
                description,
            });
        } else {
            let (mut variants, mut used) = (Vec::with_capacity(nn.len()), BTreeSet::new());
            for (i, &bid) in nn.iter().enumerate() {
                let payload = self.lower_child(bid, &format!("{name}Variant{}", i + 1))?;
                let vn = unique_name(&derive_vname(&payload, i), &mut used);
                variants.push(CodegenVariant {
                    name: vn,
                    tag_value: None,
                    payload,
                });
            }
            self.decls.push(D::UntaggedUnion {
                name: name.clone(),
                variants,
                description,
            });
        }
        let ty = named(name);
        Ok(if saw_null {
            T::Nullable(Box::new(ty))
        } else {
            ty
        })
    }
    fn detect_tagged(&self, branches: &[SchemaNodeId]) -> Option<(String, Vec<String>)> {
        if branches.len() < 2 {
            return None;
        }
        let objs: Vec<_> = branches
            .iter()
            .map(|&b| match self.doc.constraint(self.doc.deref(b, true)) {
                Constraint::Object(o) => Some(o),
                _ => None,
            })
            .collect::<Option<_>>()?;
        for prop in &objs[0].props {
            let key = self.doc.sym(prop.name)?;
            let (mut vals, mut seen) = (Vec::with_capacity(objs.len()), BTreeSet::new());
            let ok = objs.iter().all(|o| {
                o.find_prop(prop.name).is_some_and(|p| {
                    match self.doc.constraint(self.doc.deref(p.schema, true)) {
                        Constraint::Const(SchemaLiteral::String(s))
                        | Constraint::Enum([SchemaLiteral::String(s)])
                            if seen.insert(s.clone()) =>
                        {
                            vals.push(s.clone());
                            true
                        }
                        _ => false,
                    }
                })
            });
            if ok {
                return Some((key.into(), vals));
            }
        }
        None
    }
}
fn is_false(doc: &SchemaDoc, id: SchemaNodeId) -> bool {
    doc.node(doc.deref(id, true)).map(|n| n.kind) == Some(NodeKind::False)
}
fn wrap_null(mask: ST, inner: CodegenType) -> CodegenType {
    if mask.intersects(ST::NULL) {
        T::Nullable(Box::new(inner))
    } else {
        inner
    }
}
fn lower_type_mask(mask: ST) -> CodegenType {
    if mask.is_empty() {
        return T::Never;
    }
    if mask.contains(ST::ANY_JSON) {
        return T::Any;
    }
    let num = if mask.intersects(ST::NUMBER) {
        (ST::NUMBER, T::Float)
    } else {
        (ST::SEMANTIC_INT, T::Int)
    };
    let str_t = T::String {
        format: None,
        min_len: None,
        max_len: None,
    };
    let mut ps: Vec<_> = [
        (ST::BOOL, T::Bool),
        num,
        (ST::STRING, str_t),
        (ST::BINARY, T::Bytes),
        (ST::ARRAY, T::Array(Box::new(T::Any))),
        (ST::OBJECT, T::Map(Box::new(T::Any))),
    ]
    .into_iter()
    .filter_map(|(b, ty)| mask.intersects(b).then_some(ty))
    .collect();
    match ps.len() {
        0 => T::Null,
        1 => wrap_null(mask, ps.remove(0)),
        _ => wrap_null(mask, T::Union(ps)),
    }
}
fn lower_numeric(mask: ST, spec: &NumSpec) -> CodegenType {
    let base = if !mask.intersects(ST::NUMBER) && mask.intersects(ST::SEMANTIC_INT) {
        T::Int
    } else if spec.max_total_digits.is_some() || spec.max_fraction_digits.is_some() {
        T::Decimal {
            precision: spec.max_total_digits,
            scale: spec.max_fraction_digits,
        }
    } else {
        T::Float
    };
    wrap_null(mask, base)
}
fn lower_string(mask: ST, spec: &StrSpec) -> CodegenType {
    let min_len = (spec.min_len_chars > 0).then_some(spec.min_len_chars);
    let format = spec
        .format
        .and_then(StringFormat::from_u16)
        .filter(|f| f.as_json_name().is_some());
    wrap_null(
        mask,
        T::String {
            format,
            min_len,
            max_len: spec.max_len_chars,
        },
    )
}
fn same_decl_shape(a: &CodegenDecl, b: &CodegenDecl) -> bool {
    match (a, b) {
        (
            D::Struct {
                fields: f1,
                additional: a1,
                ..
            },
            D::Struct {
                fields: f2,
                additional: a2,
                ..
            },
        ) => f1 == f2 && a1 == a2,
        (D::StringEnum { values: v1, .. }, D::StringEnum { values: v2, .. }) => v1 == v2,
        (
            D::TaggedUnion {
                tag_field: t1,
                variants: v1,
                ..
            },
            D::TaggedUnion {
                tag_field: t2,
                variants: v2,
                ..
            },
        ) => t1 == t2 && v1 == v2,
        (D::UntaggedUnion { variants: v1, .. }, D::UntaggedUnion { variants: v2, .. }) => v1 == v2,
        (D::Alias { target: t1, .. }, D::Alias { target: t2, .. }) => t1 == t2,
        _ => false,
    }
}
fn deduplicate_decls(ir: &mut CodegenIr, explicit: &BTreeSet<String>) {
    loop {
        let (mut rename, mut kept): (BTreeMap<String, String>, Vec<CodegenDecl>) =
            (BTreeMap::new(), Vec::new());
        for decl in ir.decls.drain(..) {
            let name = String::from(decl.name());
            if explicit.contains(&name) {
                kept.push(decl);
                continue;
            }
            if let Some(prev) = kept
                .iter()
                .find(|d| !explicit.contains(d.name()) && same_decl_shape(d, &decl))
            {
                rename.insert(name, String::from(prev.name()));
            } else {
                kept.push(decl);
            }
        }
        ir.decls = kept;
        if rename.is_empty() {
            break;
        }
        let mut rw = |n: &mut String, _: &mut bool| {
            if let Some(t) = rename.get(n.as_str()) {
                *n = t.clone();
            }
        };
        visit_types_mut(&mut ir.root, true, &mut rw);
        ir.decls
            .iter_mut()
            .for_each(|d| visit_decl_mut(d, true, &mut rw));
    }
}
fn visit_types(ty: &CodegenType, heap: bool, f: &mut impl FnMut(&CodegenType)) {
    f(ty);
    match ty {
        T::Nullable(i) => visit_types(i, heap, f),
        T::Array(i) | T::Map(i) if heap => visit_types(i, heap, f),
        T::Tuple(es) | T::Union(es) => es.iter().for_each(|e| visit_types(e, heap, f)),
        _ => {}
    }
}
fn visit_decl(decl: &CodegenDecl, heap: bool, f: &mut impl FnMut(&CodegenType)) {
    match decl {
        D::Struct {
            fields, additional, ..
        } => {
            fields.iter().for_each(|fl| visit_types(&fl.ty, heap, f));
            if heap && let Some(a) = additional {
                visit_types(a, heap, f);
            }
        }
        D::TaggedUnion { variants, .. } | D::UntaggedUnion { variants, .. } => {
            variants
                .iter()
                .for_each(|v| visit_types(&v.payload, heap, f));
        }
        D::Alias { target, .. } => visit_types(target, heap, f),
        D::StringEnum { .. } => {}
    }
}
fn visit_types_mut(ty: &mut CodegenType, heap: bool, f: &mut impl FnMut(&mut String, &mut bool)) {
    match ty {
        T::Named { name, boxed } => f(name, boxed),
        T::Nullable(i) => visit_types_mut(i, heap, f),
        T::Array(i) | T::Map(i) if heap => visit_types_mut(i, heap, f),
        T::Tuple(es) | T::Union(es) => es.iter_mut().for_each(|e| visit_types_mut(e, heap, f)),
        _ => {}
    }
}
fn visit_decl_mut(decl: &mut CodegenDecl, heap: bool, f: &mut impl FnMut(&mut String, &mut bool)) {
    match decl {
        D::Struct {
            fields, additional, ..
        } => {
            fields
                .iter_mut()
                .for_each(|fl| visit_types_mut(&mut fl.ty, heap, f));
            if heap && let Some(a) = additional {
                visit_types_mut(a, heap, f);
            }
        }
        D::TaggedUnion { variants, .. } | D::UntaggedUnion { variants, .. } => {
            variants
                .iter_mut()
                .for_each(|v| visit_types_mut(&mut v.payload, heap, f));
        }
        D::Alias { target, .. } => visit_types_mut(target, heap, f),
        D::StringEnum { .. } => {}
    }
}
#[allow(clippy::type_complexity)]
fn decl_scc(
    decls: &[CodegenDecl],
    aliases_only: bool,
    heap: bool,
) -> (
    BTreeMap<String, usize>,
    Vec<usize>,
    Vec<usize>,
    Vec<Vec<usize>>,
) {
    let mut map = BTreeMap::new();
    for d in decls {
        if !aliases_only || matches!(d, D::Alias { .. }) {
            let next = map.len();
            map.entry(String::from(d.name())).or_insert(next);
        }
    }
    let n = map.len();
    let mut adj = vec![Vec::new(); n];
    for d in decls {
        if let Some(&u) = map.get(d.name()) {
            visit_decl(d, heap, &mut |t| {
                if let T::Named { name, .. } = t
                    && let Some(&v) = map.get(name.as_str())
                {
                    adj[u].push(v);
                }
            });
        }
    }
    let (mut scc_id, mut scc_sz) = (vec![0usize; n], Vec::new());
    tarjan_scc(&adj, |comp| {
        for &w in comp {
            scc_id[w] = scc_sz.len();
        }
        scc_sz.push(comp.len());
    });
    (map, scc_id, scc_sz, adj)
}
fn mark_recursive_cycles_tarjan(ir: &mut CodegenIr) {
    let (map, scc_id, scc_sz, _) = decl_scc(&ir.decls, false, false);
    for decl in &mut ir.decls {
        let Some(&u) = map.get(decl.name()) else {
            continue;
        };
        let us = scc_id[u];
        visit_decl_mut(decl, false, &mut |name, boxed| {
            if let Some(&v) = map.get(name.as_str())
                && scc_id[v] == us
                && (u == v || scc_sz[us] > 1)
            {
                *boxed = true;
            }
        });
    }
}
fn ir_uses_never(ir: &CodegenIr) -> bool {
    let mut found = false;
    visit_types(&ir.root, true, &mut |t| found |= matches!(t, T::Never));
    for d in &ir.decls {
        if !found {
            visit_decl(d, true, &mut |t| found |= matches!(t, T::Never));
        }
    }
    found
}
fn find_cyclic_aliases(ir: &CodegenIr) -> BTreeSet<String> {
    let (map, scc_id, scc_sz, adj) = decl_scc(&ir.decls, true, true);
    map.into_iter()
        .filter(|(_, u)| scc_sz[scc_id[*u]] > 1 || adj[*u].contains(u))
        .map(|(n, _)| n)
        .collect()
}
fn rs_rename(out: &mut String, ind: &str, sr: bool, wire: &str, ident: &str) {
    if sr && ident.strip_prefix("r#").unwrap_or(ident) != wire {
        let _ = writeln!(out, "{ind}#[serde(rename = \"{}\")]", escape_str(wire));
    }
}
#[derive(Default, Clone, Copy)]
struct RustImports {
    uses_box: bool,
    uses_map: bool,
    uses_str: bool,
    uses_vec: bool,
}
impl RustImports {
    fn merge(&mut self, other: Self) {
        self.uses_box |= other.uses_box;
        self.uses_map |= other.uses_map;
        self.uses_str |= other.uses_str;
        self.uses_vec |= other.uses_vec;
    }
}
fn emit_rust(ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let (ind, sr) = (&opts.indent, opts.rust_serde);
    let drv = if sr {
        "#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]\n"
    } else {
        "#[derive(Debug, Clone, PartialEq)]\n"
    };
    let mut body = String::new();
    if sr && ir_uses_never(ir) {
        let _ = writeln!(body, "\n{drv}pub enum Never {{}}");
    }
    let mut needs_req_nullable = false;
    let mut imports = RustImports::default();
    let cyclic_aliases = find_cyclic_aliases(ir);
    for decl in &ir.decls {
        body.push('\n');
        emit_doc(&mut body, "///", decl.name_desc().1, "");
        match decl {
            D::Struct {
                name,
                fields,
                additional,
                ..
            } => {
                let _ = writeln!(body, "{drv}pub struct {name} {{");
                let mut used_fields = BTreeSet::new();
                for f in fields {
                    emit_doc(&mut body, "///", f.description.as_deref(), ind);
                    let id = unique_rust_field(&f.wire_name, &mut used_fields);
                    rs_rename(&mut body, ind, sr, &f.wire_name, &id);
                    if sr && !f.required {
                        let _ = writeln!(
                            body,
                            "{ind}#[serde(default, skip_serializing_if = \"Option::is_none\")]"
                        );
                    } else if sr && f.required && matches!(f.ty, T::Nullable(_)) {
                        needs_req_nullable = true;
                        let _ = writeln!(
                            body,
                            "{ind}#[serde(deserialize_with = \"deserialize_required_nullable\")]"
                        );
                    }
                    let base = rust_type(&f.ty, sr, &mut imports);
                    let ty = if f.required || matches!(f.ty, T::Nullable(_)) {
                        base
                    } else {
                        format!("Option<{base}>")
                    };
                    let _ = writeln!(body, "{ind}pub {id}: {ty},");
                }
                if let Some(a) = additional {
                    if sr {
                        let _ = writeln!(body, "{ind}#[serde(flatten)]");
                    }
                    let eid = unique_name("extra", &mut used_fields);
                    imports.uses_map = true;
                    imports.uses_str = true;
                    let at = rust_type(a, sr, &mut imports);
                    let _ = writeln!(body, "{ind}pub {eid}: BTreeMap<String, {at}>,");
                }
                body.push_str("}\n");
            }
            D::TaggedUnion { name, variants, .. } | D::UntaggedUnion { name, variants, .. } => {
                body.push_str(drv);
                if sr {
                    if let D::TaggedUnion { tag_field, .. } = decl {
                        let _ = writeln!(body, "#[serde(tag = \"{}\")]", escape_str(tag_field));
                    } else {
                        body.push_str("#[serde(untagged)]\n");
                    }
                }
                let _ = writeln!(body, "pub enum {name} {{");
                for v in variants {
                    if let Some(tv) = &v.tag_value {
                        rs_rename(&mut body, ind, sr, tv, &v.name);
                    }
                    let _ = writeln!(
                        body,
                        "{ind}{}({}),",
                        v.name,
                        rust_type(&v.payload, sr, &mut imports)
                    );
                }
                body.push_str("}\n");
            }
            D::StringEnum { name, values, .. } => {
                let _ = writeln!(body, "{drv}pub enum {name} {{");
                let mut used = BTreeSet::new();
                for (i, val) in values.iter().enumerate() {
                    let vn = unique_name(&variant_name_from_tag(val, i), &mut used);
                    rs_rename(&mut body, ind, sr, val, &vn);
                    let _ = writeln!(body, "{ind}{vn},");
                }
                body.push_str("}\n");
            }
            D::Alias { name, target, .. } => {
                let target_ty = rust_type(target, sr, &mut imports);
                if cyclic_aliases.contains(name) {
                    body.push_str(drv);
                    if sr {
                        body.push_str("#[serde(transparent)]\n");
                    }
                    let _ = writeln!(body, "pub struct {name}(pub {target_ty});");
                } else {
                    let _ = writeln!(body, "pub type {name} = {target_ty};");
                }
            }
        }
    }
    let RustImports {
        uses_box,
        uses_map,
        uses_str,
        uses_vec,
    } = imports;
    let mut out = String::new();
    if opts.rust_no_std {
        if uses_box || uses_map || uses_str || uses_vec {
            out.push_str("extern crate alloc;\n");
        }
        if uses_box {
            out.push_str("use alloc::boxed::Box;\n");
        }
        if uses_map {
            out.push_str("use alloc::collections::BTreeMap;\n");
        }
        if uses_str {
            out.push_str("use alloc::string::String;\n");
        }
        if uses_vec {
            out.push_str("use alloc::vec::Vec;\n");
        }
    } else if uses_map {
        out.push_str("use std::collections::BTreeMap;\n");
    }
    if sr {
        out.push_str("use serde::{Deserialize, Serialize};\n");
    }
    if needs_req_nullable {
        out.push_str(
            "\nfn deserialize_required_nullable<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>\nwhere\n    D: serde::Deserializer<'de>,\n    T: Deserialize<'de>,\n{\n    Option::<T>::deserialize(deserializer)\n}\n",
        );
    }
    if out.is_empty() {
        body.trim_start_matches('\n').into()
    } else {
        out.push_str(&body);
        out
    }
}
fn rust_type(ty: &CodegenType, sr: bool, imports: &mut RustImports) -> String {
    let dt = if sr { "serde_json::Value" } else { "String" };
    match ty {
        T::Nullable(i) => format!("Option<{}>", rust_type(i, sr, imports)),
        T::Array(i) => {
            imports.uses_vec = true;
            format!("Vec<{}>", rust_type(i, sr, imports))
        }
        T::Map(v) => {
            imports.uses_map = true;
            imports.uses_str = true;
            format!("BTreeMap<String, {}>", rust_type(v, sr, imports))
        }
        T::Named { name, boxed } => {
            if *boxed {
                imports.uses_box = true;
                format!("Box<{name}>")
            } else {
                name.clone()
            }
        }
        T::Tuple(es) if es.len() == 1 => format!("({},)", rust_type(&es[0], sr, imports)),
        T::Tuple(es) if es.len() > 12 => {
            imports.uses_vec = true;
            let mut first_imp = RustImports::default();
            let first = rust_type(&es[0], sr, &mut first_imp);
            let mut scratch_imp = RustImports::default();
            if es
                .iter()
                .skip(1)
                .all(|e| rust_type(e, sr, &mut scratch_imp) == first)
            {
                imports.merge(first_imp);
                format!("Vec<{first}>")
            } else {
                if !sr {
                    imports.uses_str = true;
                }
                format!("Vec<{dt}>")
            }
        }
        T::Tuple(es) => format!("({})", join_map(es, ", ", |e| rust_type(e, sr, imports))),
        _ => String::from(match ty {
            T::Never => {
                if sr {
                    "Never"
                } else {
                    "core::convert::Infallible"
                }
            }
            T::Null | T::Literal(SchemaLiteral::Null) => "()",
            T::Bool | T::Literal(SchemaLiteral::Bool(_)) => "bool",
            T::Int => "i64",
            T::Float | T::Decimal { .. } => "f64",
            T::String { .. } | T::Literal(SchemaLiteral::String(_)) => {
                imports.uses_str = true;
                "String"
            }
            T::Bytes | T::Literal(SchemaLiteral::Binary(_)) => {
                imports.uses_vec = true;
                "Vec<u8>"
            }
            T::Literal(SchemaLiteral::Number(d)) if d.is_integer() => "i64",
            T::Literal(SchemaLiteral::Number(_)) => "f64",
            _ => {
                if !sr {
                    imports.uses_str = true;
                }
                dt
            }
        }),
    }
}
// Target 2: TypeScript emitter.
fn emit_ts_doc(out: &mut String, ind: &str, desc: Option<&str>) {
    if let Some(d) = desc {
        let _ = writeln!(out, "{ind}/** {} */", d.replace("*/", "* /"));
    }
}
fn emit_typescript(ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let (ind, mut out) = (&opts.indent, String::new());
    for (idx, decl) in ir.decls.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        emit_ts_doc(&mut out, "", decl.name_desc().1);
        match decl {
            D::Struct {
                name,
                fields,
                additional,
                ..
            } => {
                let _ = writeln!(out, "export interface {name} {{");
                for f in fields {
                    emit_ts_doc(&mut out, ind, f.description.as_deref());
                    let opt = if f.required { "" } else { "?" };
                    let _ = writeln!(
                        out,
                        "{ind}{}{opt}: {};",
                        ts_prop_key(&f.wire_name),
                        ts_type(&f.ty)
                    );
                }
                if let Some(a) = additional {
                    let base_ty = ts_type(a);
                    let idx_ty = if fields.is_empty() || base_ty == "unknown" {
                        base_ty
                    } else {
                        let mut parts = vec![base_ty];
                        let mut has_opt = false;
                        for f in fields {
                            let ft = ts_type(&f.ty);
                            if !parts.iter().any(|p| p == &ft) {
                                parts.push(ft);
                            }
                            if !f.required {
                                has_opt = true;
                            }
                        }
                        if has_opt && !parts.iter().any(|p| p == "undefined") {
                            parts.push(String::from("undefined"));
                        }
                        parts.join(" | ")
                    };
                    let _ = writeln!(out, "{ind}[key: string]: {idx_ty};");
                }
                out.push_str("}\n");
            }
            D::TaggedUnion {
                name,
                tag_field,
                variants,
                ..
            } if !variants.is_empty() => {
                let _ = writeln!(out, "export type {name} =");
                let tk = ts_prop_key(tag_field);
                for (i, v) in variants.iter().enumerate() {
                    let tv = escape_str(v.tag_value.as_deref().unwrap_or(&v.name));
                    let sep = if i + 1 == variants.len() { ";" } else { "" };
                    let _ = writeln!(
                        out,
                        "{ind}| ({{ readonly {tk}: \"{tv}\" }} & {}){sep}",
                        ts_type(&v.payload)
                    );
                }
            }
            _ => {
                let rhs = match decl {
                    D::TaggedUnion { .. } => String::from("never"),
                    D::UntaggedUnion { variants, .. } => {
                        if variants.is_empty() {
                            String::from("never")
                        } else {
                            join_map(variants, " | ", |v| ts_type(&v.payload))
                        }
                    }
                    D::StringEnum { values, .. } => {
                        if values.is_empty() {
                            String::from("never")
                        } else {
                            join_map(values, " | ", |v| qstr(v))
                        }
                    }
                    D::Alias { target, .. } => ts_type(target),
                    D::Struct { .. } => unreachable!(),
                };
                let _ = writeln!(out, "export type {} = {rhs};", decl.name());
            }
        }
    }
    out
}
fn ts_type(ty: &CodegenType) -> String {
    match ty {
        T::Literal(SchemaLiteral::Number(d)) => format!("{d}"),
        T::Literal(SchemaLiteral::String(s)) => qstr(s),
        T::Nullable(i) => format!("{} | null", ts_type(i)),
        T::Array(i) => {
            let s = ts_type(i);
            if s.contains(" | ") {
                format!("({s})[]")
            } else {
                format!("{s}[]")
            }
        }
        T::Tuple(es) => format!("readonly [{}]", join_map(es, ", ", ts_type)),
        T::Map(v) => format!("Record<string, {}>", ts_type(v)),
        T::Named { name, .. } => name.clone(),
        T::Union(ps) if ps.is_empty() => String::from("never"),
        T::Union(ps) => join_map(ps, " | ", ts_type),
        _ => String::from(match ty {
            T::Never => "never",
            T::Null | T::Literal(SchemaLiteral::Null) => "null",
            T::Bool => "boolean",
            T::Int | T::Float | T::Decimal { .. } => "number",
            T::String { .. } => "string",
            T::Bytes => "Uint8Array",
            T::Literal(SchemaLiteral::Bool(true)) => "true",
            T::Literal(SchemaLiteral::Bool(false)) => "false",
            _ => "unknown",
        }),
    }
}
// Target 3: Python emitter (`@dataclass` / `TypedDict`).
fn emit_py_class(out: &mut String, ind: &str, hdr: &str, desc: Option<&str>, lines: &[String]) {
    let _ = writeln!(out, "{hdr}");
    if let Some(d) = desc {
        let _ = writeln!(out, "{ind}\"\"\"{}\"\"\"", escape_str(d));
    }
    if lines.is_empty() {
        let _ = writeln!(out, "{ind}pass");
    }
    for l in lines {
        let _ = writeln!(out, "{ind}{l}");
    }
}
fn emit_python(ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let (ind, is_dc) = (&opts.indent, opts.python_style == PythonStyle::Dataclass);
    let mut out = String::from(if is_dc {
        "from __future__ import annotations\nfrom dataclasses import dataclass\nfrom typing import Any, Literal, Union\n"
    } else {
        "from __future__ import annotations\nfrom typing import Any, Literal, TypedDict, Union\n"
    });
    for decl in &ir.decls {
        out.push_str("\n\n");
        match decl {
            D::Struct {
                name,
                fields,
                description,
                ..
            } => {
                let mut used = BTreeSet::new();
                let nfs: Vec<(String, &CodegenField)> = fields
                    .iter()
                    .map(|f| (unique_name(&py_ident(&f.wire_name), &mut used), f))
                    .collect();
                let desc = description.as_deref();
                if is_dc {
                    let mut ord: Vec<_> = nfs.iter().collect();
                    crate::model::sort_by_cold(&mut ord, &mut |a, b| {
                        (!a.1.required).cmp(&!b.1.required)
                    });
                    let ls: Vec<_> = ord
                        .into_iter()
                        .map(|(id, f)| {
                            let suf = if f.required {
                                ""
                            } else if matches!(f.ty, T::Nullable(_)) {
                                " = None"
                            } else {
                                " | None = None"
                            };
                            format!("{id}: {}{suf}", py_type(&f.ty))
                        })
                        .collect();
                    emit_py_class(
                        &mut out,
                        ind,
                        &format!("@dataclass\nclass {name}:"),
                        desc,
                        &ls,
                    );
                } else {
                    let (req_fs, opt_fs): (Vec<_>, Vec<_>) =
                        nfs.iter().partition(|(_, f)| f.required);
                    let fmt_td = |fs: &[&(String, &CodegenField)]| -> Vec<String> {
                        fs.iter()
                            .map(|(id, f)| format!("{id}: {}", py_type(&f.ty)))
                            .collect()
                    };
                    if !req_fs.is_empty() && !opt_fs.is_empty() {
                        let base = format!("_{name}Required");
                        emit_py_class(
                            &mut out,
                            ind,
                            &format!("class {base}(TypedDict):"),
                            None,
                            &fmt_td(&req_fs),
                        );
                        out.push_str("\n\n");
                        emit_py_class(
                            &mut out,
                            ind,
                            &format!("class {name}({base}, total=False):"),
                            desc,
                            &fmt_td(&opt_fs),
                        );
                    } else {
                        let tot = if opt_fs.is_empty() {
                            ""
                        } else {
                            ", total=False"
                        };
                        let all: Vec<_> = nfs.iter().collect();
                        emit_py_class(
                            &mut out,
                            ind,
                            &format!("class {name}(TypedDict{tot}):"),
                            desc,
                            &fmt_td(&all),
                        );
                    }
                }
            }
            D::TaggedUnion {
                name,
                tag_field,
                variants,
                ..
            } if !variants.is_empty() => {
                let (mut ms, tk) = (Vec::with_capacity(variants.len()), py_ident(tag_field));
                for v in variants {
                    let tv = escape_str(v.tag_value.as_deref().unwrap_or(&v.name));
                    let (cls, pt) = (format!("{name}_{}", v.name), py_type(&v.payload));
                    let (pfx, def) = if is_dc {
                        ("@dataclass\n", format!(" = \"{tv}\""))
                    } else {
                        ("", String::new())
                    };
                    let _ = writeln!(
                        out,
                        "{pfx}class {cls}({pt}):\n{ind}{tk}: Literal[\"{tv}\"]{def}\n"
                    );
                    ms.push(cls);
                }
                let _ = writeln!(out, "{name} = Union[{}]", ms.join(", "));
            }
            _ => {
                let rhs = match decl {
                    D::UntaggedUnion { variants, .. } if !variants.is_empty() => {
                        format!(
                            "Union[{}]",
                            join_map(variants, ", ", |v| py_type(&v.payload))
                        )
                    }
                    D::StringEnum { values, .. } if !values.is_empty() => {
                        format!("Literal[{}]", join_map(values, ", ", |v| qstr(v)))
                    }
                    D::Alias { target, .. } => py_type(target),
                    _ => String::from("Any"),
                };
                let _ = writeln!(out, "{} = {rhs}", decl.name());
            }
        }
    }
    out
}
fn py_type(ty: &CodegenType) -> String {
    match ty {
        T::Literal(SchemaLiteral::Number(d)) if d.is_integer() => format!("Literal[{d}]"),
        T::Literal(SchemaLiteral::String(s)) => format!("Literal[{}]", qstr(s)),
        T::Nullable(i) => format!("{} | None", py_type(i)),
        T::Array(i) => format!("list[{}]", py_type(i)),
        T::Tuple(es) if es.is_empty() => String::from("tuple[()]"),
        T::Tuple(es) => format!("tuple[{}]", join_map(es, ", ", py_type)),
        T::Map(v) => format!("dict[str, {}]", py_type(v)),
        T::Named { name, .. } => name.clone(),
        T::Union(ps) if ps.is_empty() => String::from("Any"),
        T::Union(ps) => format!("Union[{}]", join_map(ps, ", ", py_type)),
        _ => String::from(match ty {
            T::Null | T::Literal(SchemaLiteral::Null) => "None",
            T::Bool => "bool",
            T::Int => "int",
            T::Float | T::Decimal { .. } => "float",
            T::String { .. } => "str",
            T::Bytes => "bytes",
            T::Literal(SchemaLiteral::Bool(true)) => "Literal[True]",
            T::Literal(SchemaLiteral::Bool(false)) => "Literal[False]",
            _ => "Any",
        }),
    }
}
// Target 4: SQL DDL emitter (`CREATE TABLE`).
fn resolve_root_struct(ir: &CodegenIr) -> Option<&[CodegenField]> {
    let mut cur = &ir.root;
    let mut seen = BTreeSet::new();
    for _ in 0..=ir.decls.len() {
        cur = match cur {
            T::Nullable(inner) => inner,
            other => other,
        };
        let T::Named { name, .. } = cur else {
            return None;
        };
        if !seen.insert(name.as_str()) {
            return None;
        }
        let decl = ir.decls.iter().find(|d| d.name() == name)?;
        match decl {
            D::Struct { fields, .. } => return Some(fields),
            D::Alias { target, .. } => cur = target,
            _ => return None,
        }
    }
    None
}
fn node_allows_null(doc: &SchemaDoc, id: SchemaNodeId, depth: usize) -> bool {
    if depth > MAX_LOWER_DEPTH {
        return true;
    }
    let id = doc.deref(id, true);
    let Some(node) = doc.node(id) else {
        return true;
    };
    match doc.constraint(id) {
        Constraint::False => false,
        Constraint::Const(l) => matches!(l, SchemaLiteral::Null),
        Constraint::Enum(ls) => ls.iter().any(|l| matches!(l, SchemaLiteral::Null)),
        Constraint::AnyOf(l) | Constraint::OneOf(l) => {
            l.iter().any(|&c| node_allows_null(doc, c, depth + 1))
        }
        Constraint::AllOf(l) => {
            l.is_empty() || l.iter().all(|&c| node_allows_null(doc, c, depth + 1))
        }
        _ => node.types.intersects(ST::NULL),
    }
}
fn unique_sql_col(raw: &str, used: &mut BTreeSet<String>) -> String {
    let base = if raw.is_empty() { "field" } else { raw };
    let key = base.to_ascii_lowercase();
    if used.insert(key) {
        return sql_ident(base);
    }
    for i in 2..100_000usize {
        let cand = format!("{base}{i}");
        if used.insert(cand.to_ascii_lowercase()) {
            return sql_ident(&cand);
        }
    }
    sql_ident(base)
}
fn emit_sql_ddl(doc: &SchemaDoc, ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let ind = &opts.indent;
    let raw = opts
        .sql_table_name
        .clone()
        .unwrap_or_else(|| to_snake_case(&opts.root_name));
    let mut out = format!(
        "CREATE TABLE {} (\n",
        sql_ident(if raw.is_empty() { "root" } else { &raw })
    );
    let root_id = doc.deref(doc.root, true);
    let mut used_cols = BTreeSet::new();
    if let Constraint::Object(obj) = doc.constraint(root_id)
        && !obj.props.is_empty()
    {
        let req: BTreeSet<_> = obj.required.iter().copied().collect();
        let mut sorted: Vec<_> = obj
            .props
            .iter()
            .filter_map(|p| doc.sym(p.name).map(|k| (k, p)))
            .collect();
        crate::model::sort_by_cold(&mut sorted, &mut |a, b| a.0.cmp(b.0));
        for (i, (k, prop)) in sorted.iter().enumerate() {
            let (col, target) = (
                unique_sql_col(k, &mut used_cols),
                doc.deref(prop.schema, true),
            );
            let node = doc.node(target);
            let (ty, checks) = sql_col_type_and_checks(doc, target, &col);
            let _ = write!(out, "{ind}{col} {ty}");
            if req.contains(&prop.name) && !node_allows_null(doc, target, 0) {
                out.push_str(" NOT NULL");
            }
            let fl = node.map_or(0, |n| n.flags);
            if (fl & node_flags::PRIMARY_KEY) != 0 {
                out.push_str(" PRIMARY KEY");
            } else if (fl & node_flags::UNIQUE_COLUMN) != 0 {
                out.push_str(" UNIQUE");
            }
            for chk in checks {
                let _ = write!(out, " CHECK ({chk})");
            }
            out.push_str(if i + 1 < sorted.len() { ",\n" } else { "\n" });
        }
    } else if let Some(fields) = resolve_root_struct(ir)
        && !fields.is_empty()
    {
        for (i, f) in fields.iter().enumerate() {
            let nn = if f.required && !matches!(f.ty, T::Nullable(_) | T::Null) {
                " NOT NULL"
            } else {
                ""
            };
            let c = if i + 1 < fields.len() { "," } else { "" };
            let _ = writeln!(
                out,
                "{ind}{} {}{nn}{c}",
                unique_sql_col(&f.wire_name, &mut used_cols),
                sql_type_from_ir(&f.ty)
            );
        }
    } else {
        let nn = if matches!(ir.root, T::Nullable(_) | T::Null) {
            ""
        } else {
            " NOT NULL"
        };
        let _ = writeln!(out, "{ind}value {}{nn}", sql_type_from_ir(&ir.root));
    }
    out.push_str(");\n");
    out
}
fn common_sql_enum_type(types: &[&'static str]) -> Option<&'static str> {
    let first = *types.first()?;
    if types.iter().all(|&t| t == first) {
        Some(first)
    } else if types
        .iter()
        .all(|&t| matches!(t, "BIGINT" | "DOUBLE PRECISION"))
    {
        Some("DOUBLE PRECISION")
    } else {
        None
    }
}
fn sql_col_type_and_checks(doc: &SchemaDoc, id: SchemaNodeId, col: &str) -> (String, Vec<String>) {
    let mut checks = Vec::new();
    if doc.node(id).is_none() {
        return ("JSON".into(), checks);
    }
    let ty = match doc.constraint(id) {
        Constraint::TypeOnly(_) | Constraint::Binary(_) => {
            doc.infer_sql_type(id, "JSON", true, true)
        }
        Constraint::Numeric(s) => {
            for (bd, excl, op) in [
                (s.min, s.min_exclusive, (">", ">=")),
                (s.max, s.max_exclusive, ("<", "<=")),
            ] {
                if let Some(v) = bd {
                    checks.push(format!("{col} {} {v}", if excl { op.0 } else { op.1 }));
                }
            }
            doc.infer_sql_type(id, "JSON", true, true)
        }
        Constraint::String(s) => {
            let ty = doc.infer_sql_type(id, "JSON", true, true);
            if s.min_len_chars > 0 && (ty == "TEXT" || ty.starts_with("VARCHAR(")) {
                checks.push(format!("LENGTH({col}) >= {}", s.min_len_chars));
            }
            ty
        }
        Constraint::Const(SchemaLiteral::Null) => {
            checks.push(format!("{col} IS NULL"));
            "TEXT".into()
        }
        Constraint::Const(l) => {
            let (t, v) = sql_lit(l);
            checks.push(format!("{col} = {v}"));
            t.into()
        }
        Constraint::Enum(ls) if !ls.is_empty() => {
            let has_null = ls.iter().any(|l| matches!(l, SchemaLiteral::Null));
            let non_null: Vec<_> = ls
                .iter()
                .filter(|l| !matches!(l, SchemaLiteral::Null))
                .map(sql_lit)
                .collect();
            if non_null.is_empty() {
                checks.push(format!("{col} IS NULL"));
                "TEXT".into()
            } else {
                let ts: Vec<&'static str> = non_null.iter().map(|&(t, _)| t).collect();
                if let Some(ct) = common_sql_enum_type(&ts) {
                    let in_expr = format!(
                        "{col} IN ({})",
                        join_map(&non_null, ", ", |(_, v)| v.clone())
                    );
                    checks.push(if has_null {
                        format!("({in_expr} OR {col} IS NULL)")
                    } else {
                        in_expr
                    });
                    ct.into()
                } else {
                    "JSON".into()
                }
            }
        }
        Constraint::Object(_)
        | Constraint::Array(_)
        | Constraint::OneOf(_)
        | Constraint::AnyOf(_) => "JSON".into(),
        _ => "TEXT".into(),
    };
    (ty, checks)
}
fn sql_lit(lit: &SchemaLiteral) -> (&'static str, String) {
    if let Some(pair) = sql_scalar_literal(lit) {
        return pair;
    }
    match lit {
        SchemaLiteral::Null => ("TEXT", "NULL".into()),
        SchemaLiteral::Binary(b) => {
            let mut h = String::with_capacity(b.len() * 2 + 4);
            h.push_str("'\\x");
            encode_hex_lower_sink(b, &mut h);
            h.push('\'');
            ("BYTEA", h)
        }
        SchemaLiteral::Array(_) | SchemaLiteral::Object(_) => (
            "JSON",
            sql_quote_str(&format_literal_json(lit, BinaryEncoding::Base64, true)),
        ),
        _ => unreachable!(),
    }
}
fn sql_type_from_ir(ty: &CodegenType) -> String {
    match ty {
        T::Nullable(i) => sql_type_from_ir(i),
        T::Decimal { precision, scale } => sql_decimal_type(*precision, *scale),
        T::String {
            format, max_len, ..
        } => sql_str_type(*format, *max_len, true),
        T::Bool => String::from("BOOLEAN"),
        T::Int => String::from("BIGINT"),
        T::Float => String::from("DOUBLE PRECISION"),
        T::Bytes => String::from("BYTEA"),
        _ => String::from("JSON"),
    }
}
// Target 5: Canonical sorted-key JSON Schema Draft 2020-12 emitter.
type JMap = BTreeMap<String, String>;
struct JObj(JMap);
impl JObj {
    fn s(&mut self, k: &str, v: String) {
        self.0.insert(k.into(), v);
    }
    fn opt(&mut self, k: &str, v: Option<String>) {
        if let Some(s) = v {
            self.s(k, s);
        }
    }
    fn u32(&mut self, k: &str, v: Option<u32>) {
        if let Some(n) = v {
            self.s(k, format!("{n}"));
        }
    }
    fn b(&mut self, k: &str, v: bool) {
        if v {
            self.s(k, "true".into());
        }
    }
    fn fmt(&self, ind: &str, lvl: usize) -> String {
        fmt_jobj(&self.0, ind, lvl)
    }
}
fn fmt_jseq(open: char, close: char, items: &[String], ind: &str, lvl: usize) -> String {
    if items.is_empty() {
        return format!("{open}{close}");
    }
    let (mut out, pad) = (format!("{open}\n"), ind.repeat(lvl));
    for (i, item) in items.iter().enumerate() {
        let sep = if i + 1 < items.len() { ",\n" } else { "\n" };
        let _ = write!(out, "{pad}{ind}{item}{sep}");
    }
    let _ = write!(out, "{pad}{close}");
    out
}
fn fmt_jpairs<K: AsRef<str>, V: AsRef<str>>(
    pairs: impl IntoIterator<Item = (K, V)>,
    ind: &str,
    lvl: usize,
) -> String {
    let items: Vec<String> = pairs
        .into_iter()
        .map(|(k, v)| format!("{}: {}", qstr(k.as_ref()), v.as_ref()))
        .collect();
    fmt_jseq('{', '}', &items, ind, lvl)
}
fn fmt_jobj(m: &JMap, ind: &str, lvl: usize) -> String {
    fmt_jpairs(m, ind, lvl)
}
fn emit_json_schema_202012(doc: &SchemaDoc, opts: &CodegenOptions) -> Res<String> {
    let root_id = doc.deref(doc.root, true);
    let in_deg = compute_in_degrees(doc);
    let hoist: BTreeSet<SchemaNodeId> = in_deg
        .into_iter()
        .filter(|&(id, deg)| {
            id != root_id
                && deg >= 2
                && !matches!(doc.constraint(id), Constraint::True | Constraint::False)
        })
        .map(|(id, _)| id)
        .collect();
    let mut em = JsonSchemaEmitter {
        doc,
        ind: &opts.indent,
        d: 0,
        hoist,
        in_prog: BTreeSet::new(),
        def_names: BTreeMap::new(),
        used_def_names: BTreeSet::new(),
        defs: JMap::new(),
    };
    let mut out = if matches!(doc.constraint(root_id), Constraint::False) {
        "false".into()
    } else {
        let mut o = em.emit_obj(root_id)?;
        if let Some(dn) = em.def_names.get(&root_id).cloned() {
            em.defs.insert(dn, o.fmt(em.ind, 2));
        }
        o.s(
            "$schema",
            qstr("https://json-schema.org/draft/2020-12/schema"),
        );
        if !em.defs.is_empty() {
            o.s("$defs", fmt_jobj(&em.defs, em.ind, 1));
        }
        o.fmt(em.ind, 0)
    };
    out.push('\n');
    Ok(out)
}
struct JsonSchemaEmitter<'a> {
    doc: &'a SchemaDoc,
    ind: &'a str,
    d: usize,
    hoist: BTreeSet<SchemaNodeId>,
    in_prog: BTreeSet<SchemaNodeId>,
    def_names: BTreeMap<SchemaNodeId, String>,
    used_def_names: BTreeSet<String>,
    defs: JMap,
}
impl JsonSchemaEmitter<'_> {
    fn sym_q(&self, id: Option<SymbolId>) -> Option<String> {
        id.and_then(|s| self.doc.sym(s)).map(qstr)
    }
    fn syms_arr(&self, ids: &[SymbolId], lvl: usize) -> Option<String> {
        let mut xs: Vec<_> = ids
            .iter()
            .filter_map(|&x| self.doc.sym(x).map(qstr))
            .collect();
        xs.sort();
        (!xs.is_empty()).then(|| fmt_jseq('[', ']', &xs, self.ind, lvl))
    }
    fn def_name(&mut self, id: SchemaNodeId) -> String {
        if let Some(n) = self.def_names.get(&id) {
            return n.clone();
        }
        let hint = self
            .doc
            .meta
            .get(&id)
            .and_then(|m| m.name_hint.or(m.title))
            .and_then(|s| self.doc.sym(s))
            .map(to_pascal_case);
        let base = hint
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("Def{}", id.0));
        let name = unique_name(&base, &mut self.used_def_names);
        self.def_names.insert(id, name.clone());
        name
    }
    fn ref_json(&self, name: &str, lvl: usize) -> String {
        fmt_jseq(
            '{',
            '}',
            &[format!("\"$ref\": {}", qstr(&format!("#/$defs/{name}")))],
            self.ind,
            lvl,
        )
    }
    fn emit_node(&mut self, raw_id: SchemaNodeId, lvl: usize) -> Res<String> {
        if lvl > MAX_LOWER_DEPTH {
            return Ok("true".into());
        }
        let id = self.doc.deref(raw_id, true);
        if matches!(self.doc.constraint(id), Constraint::False) {
            return Ok("false".into());
        }
        if self.in_prog.contains(&id) {
            let dn = self.def_name(id);
            return Ok(self.ref_json(&dn, lvl));
        }
        if self.hoist.contains(&id) {
            let dn = self.def_name(id);
            if !self.defs.contains_key(&dn) {
                let prev = core::mem::replace(&mut self.d, 2);
                let o = self.emit_obj(id)?;
                self.d = prev;
                self.defs.insert(dn.clone(), o.fmt(self.ind, 2));
            }
            return Ok(self.ref_json(&dn, lvl));
        }
        let prev = core::mem::replace(&mut self.d, lvl);
        let o = self.emit_obj(id)?;
        self.d = prev;
        let txt = o.fmt(self.ind, lvl);
        if let Some(dn) = self.def_names.get(&id).cloned() {
            self.defs
                .entry(dn.clone())
                .or_insert_with(|| o.fmt(self.ind, 2));
            if id != self.doc.deref(self.doc.root, true) {
                return Ok(self.ref_json(&dn, lvl));
            }
        }
        Ok(txt)
    }
    fn emit_obj(&mut self, id: SchemaNodeId) -> Res<JObj> {
        self.in_prog.insert(id);
        let res = self.emit_inner(id);
        self.in_prog.remove(&id);
        res
    }
    fn emit_list(&mut self, list: &[SchemaNodeId]) -> Res<String> {
        let mut xs = Vec::with_capacity(list.len());
        for &c in list {
            xs.push(self.emit_node(c, self.d + 2)?);
        }
        Ok(fmt_jseq('[', ']', &xs, self.ind, self.d + 1))
    }
    fn emit_subs(&mut self, o: &mut JObj, pairs: &[(&str, Option<SchemaNodeId>)]) -> Res<()> {
        for &(k, opt) in pairs {
            if let Some(c) = opt {
                o.s(k, self.emit_node(c, self.d + 1)?);
            }
        }
        Ok(())
    }
    fn emit_sym_map(
        &mut self,
        o: &mut JObj,
        k: &str,
        pairs: impl Iterator<Item = (SymbolId, SchemaNodeId)>,
    ) -> Res<()> {
        let mut m = JMap::new();
        for (sym, cid) in pairs {
            if let Some(key) = self.doc.sym(sym) {
                m.insert(key.into(), self.emit_node(cid, self.d + 2)?);
            }
        }
        if !m.is_empty() {
            o.s(k, fmt_jobj(&m, self.ind, self.d + 1));
        }
        Ok(())
    }
    fn emit_inner(&mut self, id: SchemaNodeId) -> Res<JObj> {
        let Some(node) = self.doc.node(id) else {
            return Ok(JObj(JMap::new()));
        };
        let (mut o, d) = (JObj(JMap::new()), self.d);
        let bin_enc = match self.doc.constraint(id) {
            Constraint::Binary(s) => s.encoding,
            _ => BinaryEncoding::Base64,
        };
        if let Some(m) = self.doc.meta.get(&id) {
            o.opt("title", self.sym_q(m.title));
            o.opt("description", self.sym_q(m.description));
            let dl = m
                .default_literal
                .and_then(|i| self.doc.literals.get(i as usize))
                .map(|l| format_literal_json(l, bin_enc, true));
            o.opt("default", dl);
            o.b("deprecated", m.deprecated);
            o.b("readOnly", m.read_only);
            o.b("writeOnly", m.write_only);
        }
        let ins_ty = |o: &mut JObj, mask| insert_type_kw(&mut o.0, mask, self.ind, d + 1);
        match self.doc.constraint(id) {
            Constraint::True | Constraint::False => {}
            Constraint::TypeOnly(m) => ins_ty(&mut o, m),
            Constraint::Const(l) => o.s("const", format_literal_json(l, bin_enc, true)),
            Constraint::Enum(ls) => {
                let xs: Vec<_> = ls
                    .iter()
                    .map(|l| format_literal_json(l, bin_enc, true))
                    .collect();
                o.s("enum", fmt_jseq('[', ']', &xs, self.ind, d + 1));
            }
            Constraint::Numeric(s) => {
                ins_ty(&mut o, node.types);
                o.opt(
                    if s.min_exclusive {
                        "exclusiveMinimum"
                    } else {
                        "minimum"
                    },
                    s.min.map(|n| format!("{n}")),
                );
                o.opt(
                    if s.max_exclusive {
                        "exclusiveMaximum"
                    } else {
                        "maximum"
                    },
                    s.max.map(|n| format!("{n}")),
                );
                o.opt("multipleOf", s.multiple_of.map(|n| format!("{n}")));
            }
            Constraint::String(s) => {
                ins_ty(&mut o, node.types);
                o.u32(
                    "minLength",
                    (s.min_len_chars > 0).then_some(s.min_len_chars),
                );
                o.u32("maxLength", s.max_len_chars);
                let pat = s
                    .regex_id
                    .and_then(|r| self.doc.regex_specs.get(r as usize))
                    .map(|p| qstr(&p.raw));
                o.opt("pattern", pat);
                o.opt(
                    "format",
                    s.format
                        .and_then(StringFormat::from_u16)
                        .and_then(StringFormat::as_json_name)
                        .map(qstr),
                );
            }
            Constraint::Binary(s) => {
                ins_ty(&mut o, node.types.without(ST::BINARY).union(ST::STRING));
                let is_hex = s.encoding == BinaryEncoding::Hex;
                o.s(
                    "contentEncoding",
                    qstr(if is_hex { "base16" } else { "base64" }),
                );
                let enc_len = |n: u32| {
                    if is_hex {
                        n.saturating_mul(2)
                    } else {
                        n.div_ceil(3).saturating_mul(4)
                    }
                };
                o.u32("minLength", (s.min_bytes > 0).then(|| enc_len(s.min_bytes)));
                o.u32("maxLength", s.max_bytes.map(enc_len));
            }
            Constraint::Object(s) => {
                ins_ty(&mut o, node.types);
                self.emit_sym_map(
                    &mut o,
                    "properties",
                    s.props.iter().map(|p| (p.name, p.schema)),
                )?;
                o.opt("required", self.syms_arr(&s.required, d + 1));
                let pps: Vec<_> = s
                    .pattern_props
                    .iter()
                    .filter_map(|p| {
                        self.doc
                            .regex_specs
                            .get(p.regex_id as usize)
                            .map(|r| (r.raw.clone(), p.schema))
                    })
                    .collect();
                if !pps.is_empty() {
                    let mut m = JMap::new();
                    for (key, cid) in pps {
                        m.insert(key, self.emit_node(cid, d + 2)?);
                    }
                    o.s("patternProperties", fmt_jobj(&m, self.ind, d + 1));
                }
                self.emit_subs(
                    &mut o,
                    &[
                        ("propertyNames", s.property_names),
                        ("additionalProperties", s.additional_props),
                        ("unevaluatedProperties", s.unevaluated_props),
                    ],
                )?;
                let mut dm = JObj(JMap::new());
                for dr in &s.dep_required {
                    if let Some(t) = self.doc.sym(dr.trigger) {
                        dm.opt(t, self.syms_arr(&dr.required, d + 2));
                    }
                }
                if !dm.0.is_empty() {
                    o.s("dependentRequired", dm.fmt(self.ind, d + 1));
                }
                self.emit_sym_map(
                    &mut o,
                    "dependentSchemas",
                    s.dep_schemas.iter().map(|ds| (ds.trigger, ds.schema)),
                )?;
                o.u32("minProperties", (s.min_props > 0).then_some(s.min_props));
                o.u32("maxProperties", s.max_props);
            }
            Constraint::Array(s) => {
                ins_ty(&mut o, node.types);
                let pref = self.doc.prefix_items(s);
                if !pref.is_empty() {
                    o.s("prefixItems", self.emit_list(pref)?);
                }
                self.emit_subs(
                    &mut o,
                    &[
                        ("items", s.items),
                        ("contains", s.contains),
                        ("unevaluatedItems", s.unevaluated_items),
                    ],
                )?;
                o.u32(
                    "minContains",
                    (s.contains.is_some() && s.min_contains != 1).then_some(s.min_contains),
                );
                o.u32("maxContains", s.contains.and(s.max_contains));
                o.u32("minItems", (s.min_items > 0).then_some(s.min_items));
                o.u32("maxItems", s.max_items);
                o.b("uniqueItems", s.unique_items);
            }
            ref c @ (Constraint::AllOf(l) | Constraint::AnyOf(l) | Constraint::OneOf(l)) => {
                let k = match c {
                    Constraint::AllOf(_) => "allOf",
                    Constraint::AnyOf(_) => "anyOf",
                    _ => "oneOf",
                };
                o.s(k, self.emit_list(l)?);
            }
            Constraint::Not(inner) => o.s("not", self.emit_node(inner, d + 1)?),
            Constraint::IfThenElse {
                cond,
                then_id,
                else_id,
            } => self.emit_subs(
                &mut o,
                &[("if", Some(cond)), ("then", then_id), ("else", else_id)],
            )?,
            Constraint::XsdElement(el) => {
                return self.emit_obj(el.default_type);
            }
            Constraint::XsdSimple(xs) => {
                if let Some(f) = xs.facets {
                    return self.emit_obj(f);
                }
                ins_ty(
                    &mut o,
                    if node.types.is_empty() {
                        ST::STRING
                    } else {
                        node.types
                    },
                );
            }
            Constraint::XsdComplex(cx) => {
                use super::ir::{XsdAttrUseKind, XsdContentModel};
                ins_ty(&mut o, ST::OBJECT);
                let mut props = JMap::new();
                let mut req = Vec::new();
                for attr in &cx.attrs {
                    if let Some((_, loc)) = self.doc.qname(attr.qname) {
                        let k = format!("@{loc}");
                        if attr.use_kind == XsdAttrUseKind::Required {
                            req.push(k.clone());
                        }
                        props.insert(k, self.emit_node(attr.ty, d + 2)?);
                    }
                }
                match cx.content_kind {
                    XsdContentModel::Simple => {
                        let inner_id = SchemaNodeId(cx.content_target);
                        if props.is_empty() {
                            return self.emit_obj(inner_id);
                        }
                        req.push(String::from("#text"));
                        props.insert(String::from("#text"), self.emit_node(inner_id, d + 2)?);
                    }
                    XsdContentModel::ElementOnly | XsdContentModel::Mixed => {
                        let mut seen = BTreeSet::new();
                        for (loc, en, is_req, repeated) in xsd_complex_child_elems(self.doc, cx) {
                            if !seen.insert(loc.clone()) {
                                continue;
                            }
                            let sub = self.emit_node(en, d + if repeated { 3 } else { 2 })?;
                            let ty_s = if repeated {
                                let mut arr = JObj(JMap::new());
                                arr.s("type", qstr("array"));
                                arr.s("items", sub);
                                arr.fmt(self.ind, d + 2)
                            } else {
                                sub
                            };
                            if is_req {
                                req.push(loc.clone());
                            }
                            props.insert(loc, ty_s);
                        }
                    }
                    XsdContentModel::Empty => {}
                }
                if !props.is_empty() {
                    o.s("properties", fmt_jobj(&props, self.ind, d + 1));
                }
                if !req.is_empty() {
                    let rs: Vec<String> = req.iter().map(|s| qstr(s)).collect();
                    o.s("required", fmt_jseq('[', ']', &rs, self.ind, d + 1));
                }
            }
            _ => {}
        }
        Ok(o)
    }
}
fn xsd_complex_child_elems(
    doc: &SchemaDoc,
    cx: &super::ir::XsdComplexSpec,
) -> Vec<(String, SchemaNodeId, bool, bool)> {
    use super::ir::GlushkovMatch;
    let Some(auto) = doc.automata.get(cx.content_target as usize) else {
        return Vec::new();
    };
    let mut out: Vec<(String, SchemaNodeId, bool, bool)> = Vec::new();
    if auto.is_all_group {
        for &(qn, en, min_c, max_c) in &auto.all_items {
            if let Some((_, loc)) = doc.qname(qn) {
                out.push((String::from(loc), en, min_c > 0, max_c != Some(1)));
            }
        }
    } else {
        for tr in &auto.transitions {
            if let GlushkovMatch::Element { qname, elem_node } = tr.matcher
                && let Some((_, loc)) = doc.qname(qname)
                && !out.iter().any(|(n, _, _, _)| n == loc)
            {
                let repeated = auto.transitions.iter().any(|t2| {
                    t2.from_pos == tr.to_pos
                        && matches!(t2.matcher, GlushkovMatch::Element { qname: q2, .. } if q2 == qname)
                }) || tr.counter_ops.iter().any(|&(ci, _)| {
                    auto.counters
                        .get(ci as usize)
                        .is_some_and(|b| b.max != Some(1))
                });
                let req = !auto.nullable
                    && tr
                        .counter_ops
                        .iter()
                        .all(|&(ci, _)| auto.counters.get(ci as usize).is_none_or(|b| b.min > 0));
                out.push((String::from(loc), elem_node, req, repeated));
            }
        }
    }
    out
}

fn insert_type_kw(obj: &mut JMap, mask: ST, ind: &str, lvl: usize) {
    if mask.is_empty() || mask.contains(ST::ANY_JSON) {
        return;
    }
    let mut ns: Vec<_> = [
        (ST::ARRAY, "array"),
        (ST::BOOL, "boolean"),
        (ST::NULL, "null"),
        (ST::OBJECT, "object"),
        (ST::STRING, "string"),
    ]
    .into_iter()
    .filter(|&(t, _)| mask.intersects(t))
    .map(|(_, n)| qstr(n))
    .collect();
    if mask.intersects(ST::NUMBER) {
        ns.push("\"number\"".into());
    } else if mask.intersects(ST::SEMANTIC_INT) {
        ns.push("\"integer\"".into());
    }
    ns.sort_unstable();
    if ns.len() == 1 {
        obj.insert("type".into(), ns.remove(0));
    } else if !ns.is_empty() {
        obj.insert("type".into(), fmt_jseq('[', ']', &ns, ind, lvl));
    }
}
// Identifier sanitization, keyword escaping, and format helpers.
fn join_map<X>(xs: &[X], sep: &str, f: impl FnMut(&X) -> String) -> String {
    xs.iter().map(f).collect::<Vec<_>>().join(sep)
}
fn emit_doc(out: &mut String, pfx: &str, desc: Option<&str>, ind: &str) {
    if let Some(d) = desc {
        for l in d.lines() {
            let _ = writeln!(out, "{ind}{pfx} {l}");
        }
    }
}
fn escape_str(s: &str) -> String {
    let q = qstr(s);
    String::from(&q[1..q.len() - 1])
}
fn to_pascal_case(raw: &str) -> String {
    let (mut out, mut cap) = (String::new(), true);
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(if cap { ch.to_ascii_uppercase() } else { ch });
            cap = false;
        } else {
            cap = true;
        }
    }
    if out.as_bytes().first().is_some_and(u8::is_ascii_digit) {
        out.insert(0, 'T');
    }
    out
}
fn to_snake_case(raw: &str) -> String {
    let (mut out, mut sep, mut low) = (String::new(), true, false);
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            if ch.is_ascii_uppercase() && low && !sep {
                out.push('_');
            }
            out.push(ch.to_ascii_lowercase());
            (sep, low) = (false, ch.is_ascii_lowercase());
        } else if !sep {
            out.push('_');
            (sep, low) = (true, false);
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    if out.is_empty() {
        return "field".into();
    }
    if out.as_bytes()[0].is_ascii_digit() {
        out.insert(0, '_');
    }
    out
}
fn singularize_hint(h: &str) -> String {
    if let Some(s) = h.strip_suffix("ies").filter(|s| !s.is_empty()) {
        format!("{s}y")
    } else if let Some(s) = h
        .strip_suffix('s')
        .filter(|s| s.len() >= 2 && !s.ends_with('s'))
    {
        s.into()
    } else {
        format!("{h}Item")
    }
}
fn sanitize_type_name(raw: &str) -> String {
    let mut p = to_pascal_case(raw);
    if p.is_empty() {
        return p;
    }
    if matches!(
        p.as_str(),
        "Self"
            | "Box"
            | "String"
            | "Vec"
            | "BTreeMap"
            | "Option"
            | "Result"
            | "Serialize"
            | "Deserialize"
            | "Never"
            | "True"
            | "False"
            | "None"
    ) || has_kw(RUST_KW, &p)
        || has_kw(PY_KW, &p)
        || has_kw(TS_KW, &p)
    {
        p.push_str("Type");
    }
    p
}
fn variant_name_from_tag(tag: &str, idx: usize) -> String {
    let mut p = to_pascal_case(tag);
    if p.is_empty() {
        return format!("Variant{}", idx + 1);
    }
    if p == "Self" || has_kw(RUST_KW, &p) || has_kw(PY_KW, &p) {
        p.push_str("Item");
    }
    p
}
fn unique_name(base: &str, used: &mut BTreeSet<String>) -> String {
    if used.insert(base.into()) {
        return base.into();
    }
    (2..100_000usize)
        .map(|i| format!("{base}{i}"))
        .find(|c| used.insert(c.clone()))
        .unwrap_or_else(|| base.into())
}
fn derive_vname(ty: &CodegenType, idx: usize) -> String {
    match ty {
        T::Named { name, .. } => name.clone(),
        T::Bool => "Bool".into(),
        T::Int => "Int".into(),
        T::Float | T::Decimal { .. } => "Number".into(),
        T::String { .. } => "String".into(),
        T::Array(_) => "List".into(),
        T::Map(_) => "Map".into(),
        T::Null => "Null".into(),
        _ => format!("Variant{}", idx + 1),
    }
}
fn has_kw(list: &str, word: &str) -> bool {
    list.split_ascii_whitespace().any(|k| k == word)
}
const RUST_KW: &str = "abstract as async await become box break const continue do dyn else enum extern false final fn for gen if impl in let loop macro match mod move mut override priv pub ref return static struct trait true try type typeof unsafe unsized use virtual where while yield";
const TS_KW: &str = "break case catch class const continue debugger default delete do else enum export extends false finally for function if import in instanceof new null return super switch this throw true try typeof var void while with yield";
const PY_KW: &str = "False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case type";
const SQL_KW: &str = "all alter and as by case check create date default delete distinct drop else end from group having in index insert into is join key limit not null offset on or order primary select set table then time timestamp type union unique update user value values when where";
fn rust_field_ident(wire: &str) -> String {
    let s = to_snake_case(wire);
    if matches!(s.as_str(), "self" | "Self" | "super" | "crate") {
        format!("{s}_")
    } else if has_kw(RUST_KW, &s) {
        format!("r#{s}")
    } else {
        s
    }
}
fn unique_rust_field(wire: &str, used: &mut BTreeSet<String>) -> String {
    let base = rust_field_ident(wire);
    let bare = base.strip_prefix("r#").unwrap_or(&base);
    if used.insert(String::from(bare)) {
        return base;
    }
    let cand = unique_name(bare, used);
    if has_kw(RUST_KW, &cand) {
        format!("r#{cand}")
    } else {
        cand
    }
}
fn is_bare_ident(w: &str, allow_dollar: bool) -> bool {
    let ok_s = |b: &u8| b.is_ascii_alphabetic() || *b == b'_' || (allow_dollar && *b == b'$');
    w.as_bytes().first().is_some_and(ok_s)
        && w.bytes().all(|b| b.is_ascii_alphanumeric() || ok_s(&b))
}
fn ts_prop_key(w: &str) -> String {
    if is_bare_ident(w, true) && !has_kw(TS_KW, w) {
        w.into()
    } else {
        qstr(w)
    }
}
fn py_ident(wire: &str) -> String {
    let s = to_snake_case(wire);
    if has_kw(PY_KW, &s) {
        format!("{s}_")
    } else {
        s
    }
}
fn sql_ident(w: &str) -> String {
    if w.is_empty() {
        "\"field\"".into()
    } else if is_bare_ident(w, false) && !has_kw(SQL_KW, &w.to_ascii_lowercase()) {
        w.into()
    } else {
        sql_quote_ident(w)
    }
}

fn sanitize_ascii_ident(raw: &str, fallback: &str, digit_prefix: &str, uppercase: bool) -> String {
    if is_bare_ident(raw, false) {
        return String::from(raw);
    }
    let mut out = String::new();
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            out.push(if uppercase {
                ch.to_ascii_uppercase()
            } else {
                ch
            });
        } else if !out.ends_with('_') && !out.is_empty() {
            out.push('_');
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    if out.is_empty() {
        String::from(fallback)
    } else if out.as_bytes()[0].is_ascii_digit() {
        format!("{digit_prefix}{out}")
    } else {
        out
    }
}

// Target 6: Protocol Buffers v3 (`.proto`) emitter.

fn next_proto_tag(tag: &mut u32) -> u32 {
    if *tag == 19_000 {
        *tag = 20_000;
    }
    let cur = *tag;
    *tag = tag.saturating_add(1);
    cur
}

fn proto_singular_type(ty: &CodegenType) -> String {
    match ty {
        T::Nullable(i) => proto_singular_type(i),
        T::Bool | T::Literal(SchemaLiteral::Bool(_)) => String::from("bool"),
        T::Int => String::from("int64"),
        T::Literal(SchemaLiteral::Number(d)) if d.is_integer() => String::from("int64"),
        T::Float | T::Decimal { .. } | T::Literal(SchemaLiteral::Number(_)) => {
            String::from("double")
        }
        T::Bytes | T::Literal(SchemaLiteral::Binary(_)) => String::from("bytes"),
        T::Named { name, .. } => name.clone(),
        T::Union(ps) => {
            let non_null: Vec<_> = ps.iter().filter(|p| !matches!(p, T::Null)).collect();
            if non_null.len() == 1 {
                proto_singular_type(non_null[0])
            } else {
                String::from("string")
            }
        }
        _ => String::from("string"),
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_proto_field_line(
    out: &mut String,
    ind: &str,
    fname: &str,
    ty: &CodegenType,
    required: bool,
    explicit_num: Option<u32>,
    used_tags: &mut BTreeSet<u32>,
    tag: &mut u32,
) {
    let inner = match ty {
        T::Nullable(i) => i.as_ref(),
        other => other,
    };
    let is_opt = !required || matches!(ty, T::Nullable(_));
    let num = if let Some(n) = explicit_num {
        used_tags.insert(n);
        n
    } else {
        loop {
            let cand = next_proto_tag(tag);
            if used_tags.insert(cand) {
                break cand;
            }
        }
    };
    match inner {
        T::Array(elem) => {
            let et = proto_singular_type(elem);
            let _ = writeln!(out, "{ind}repeated {et} {fname} = {num};");
        }
        T::Tuple(elems) => {
            let et = if let Some(first) = elems.first() {
                let ft = proto_singular_type(first);
                if elems.iter().skip(1).all(|e| proto_singular_type(e) == ft) {
                    ft
                } else {
                    String::from("string")
                }
            } else {
                String::from("string")
            };
            let _ = writeln!(out, "{ind}repeated {et} {fname} = {num};");
        }
        T::Map(val) => {
            let vt = proto_singular_type(val);
            let _ = writeln!(out, "{ind}map<string, {vt}> {fname} = {num};");
        }
        _ => {
            let st = proto_singular_type(inner);
            let pfx = if is_opt { "optional " } else { "" };
            let _ = writeln!(out, "{ind}{pfx}{st} {fname} = {num};");
        }
    }
}

fn order_proto_decls<'a>(ir: &'a CodegenIr) -> Vec<&'a CodegenDecl> {
    let by_name: BTreeMap<&str, &'a CodegenDecl> = ir.decls.iter().map(|d| (d.name(), d)).collect();
    let mut ordered = Vec::with_capacity(ir.decls.len());
    let mut seen = BTreeSet::new();
    let mut queue = Vec::new();
    visit_types(&ir.root, true, &mut |t| {
        if let T::Named { name, .. } = t {
            queue.push(name.clone());
        }
    });
    let mut qi = 0;
    while qi < queue.len() {
        let cur = queue[qi].clone();
        qi += 1;
        if !seen.insert(cur.clone()) {
            continue;
        }
        if let Some(&decl) = by_name.get(cur.as_str()) {
            ordered.push(decl);
            visit_decl(decl, true, &mut |t| {
                if let T::Named { name, .. } = t
                    && !seen.contains(name)
                {
                    queue.push(name.clone());
                }
            });
        }
    }
    ordered
}

fn emit_proto(ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let ind = &opts.indent;
    let mut out = String::from("syntax = \"proto3\";\n");
    if let Some(pkg) = ir.proto_package.as_deref().filter(|s| !s.is_empty()) {
        let _ = writeln!(out, "\npackage {pkg};");
    }
    let ordered = order_proto_decls(ir);
    let direct_root_name = match &ir.root {
        T::Named { name, .. } => Some(name.as_str()),
        T::Nullable(inner) => match inner.as_ref() {
            T::Named { name, .. } => Some(name.as_str()),
            _ => None,
        },
        _ => None,
    };
    let root_is_named_decl =
        direct_root_name.is_some_and(|rn| ordered.iter().any(|d| d.name() == rn));
    if !root_is_named_decl {
        let mut used_names: BTreeSet<String> =
            ordered.iter().map(|d| String::from(d.name())).collect();
        let base_rname = sanitize_type_name(&opts.root_name);
        let base_rname = if base_rname.is_empty() {
            String::from("Root")
        } else {
            base_rname
        };
        let rname = unique_name(&base_rname, &mut used_names);
        let _ = writeln!(out, "\nmessage {rname} {{");
        let mut used_tags = BTreeSet::new();
        let mut tag = 1u32;
        emit_proto_field_line(
            &mut out,
            ind,
            "value",
            &ir.root,
            true,
            None,
            &mut used_tags,
            &mut tag,
        );
        out.push_str("}\n");
    }
    let mut used_enum_vals = BTreeSet::new();
    for decl in ordered {
        out.push('\n');
        emit_doc(&mut out, "//", decl.name_desc().1, "");
        match decl {
            D::Struct {
                name,
                fields,
                additional,
                ..
            } => {
                let _ = writeln!(out, "message {name} {{");
                let mut used = BTreeSet::new();
                let mut used_tags: BTreeSet<u32> =
                    fields.iter().filter_map(|f| f.field_num).collect();
                let mut tag = 1u32;
                for f in fields {
                    emit_doc(&mut out, "//", f.description.as_deref(), ind);
                    let fname = unique_name(
                        &sanitize_ascii_ident(&f.wire_name, "field", "f_", false),
                        &mut used,
                    );
                    emit_proto_field_line(
                        &mut out,
                        ind,
                        &fname,
                        &f.ty,
                        f.required,
                        f.field_num,
                        &mut used_tags,
                        &mut tag,
                    );
                }
                if let Some(add) = additional {
                    let fname = unique_name("extra", &mut used);
                    let vt = proto_singular_type(add);
                    let num = loop {
                        let cand = next_proto_tag(&mut tag);
                        if used_tags.insert(cand) {
                            break cand;
                        }
                    };
                    let _ = writeln!(out, "{ind}map<string, {vt}> {fname} = {num};");
                }
                out.push_str("}\n");
            }
            D::StringEnum { name, values, .. } => {
                let _ = writeln!(out, "enum {name} {{");
                if values.is_empty() {
                    let vn = unique_name("UNSPECIFIED", &mut used_enum_vals);
                    let _ = writeln!(out, "{ind}{vn} = 0;");
                } else {
                    for (i, v) in values.iter().enumerate() {
                        let base = sanitize_ascii_ident(v, &format!("VALUE_{i}"), "V_", true);
                        let vn = unique_name(&base, &mut used_enum_vals);
                        let _ = writeln!(out, "{ind}{vn} = {i};");
                    }
                }
                out.push_str("}\n");
            }
            D::TaggedUnion { name, variants, .. } | D::UntaggedUnion { name, variants, .. } => {
                let _ = writeln!(out, "message {name} {{");
                if !variants.is_empty() {
                    let _ = writeln!(out, "{ind}oneof value {{");
                    let mut used = BTreeSet::new();
                    let mut tag = 1u32;
                    let ind2 = format!("{ind}{ind}");
                    for v in variants {
                        let vn = unique_name(
                            &sanitize_ascii_ident(&to_snake_case(&v.name), "variant", "f_", false),
                            &mut used,
                        );
                        let vt = proto_singular_type(&v.payload);
                        let num = next_proto_tag(&mut tag);
                        let _ = writeln!(out, "{ind2}{vt} {vn} = {num};");
                    }
                    let _ = writeln!(out, "{ind}}}");
                }
                out.push_str("}\n");
            }
            D::Alias { name, target, .. } => {
                let _ = writeln!(out, "message {name} {{");
                let mut used_tags = BTreeSet::new();
                let mut tag = 1u32;
                emit_proto_field_line(
                    &mut out,
                    ind,
                    "value",
                    target,
                    true,
                    None,
                    &mut used_tags,
                    &mut tag,
                );
                out.push_str("}\n");
            }
        }
    }
    out
}

// Target 7: Apache Avro 1.11.1 (`.avsc`) JSON schema emitter.
fn is_avro_primitive_kw(s: &str) -> bool {
    matches!(
        s,
        "null" | "boolean" | "int" | "long" | "float" | "double" | "bytes" | "string"
    )
}

fn avro_ident(raw: &str, fallback: &str, avoid_primitive: bool) -> String {
    let mut out = sanitize_ascii_ident(raw, fallback, "_", false);
    if avoid_primitive && is_avro_primitive_kw(&out) {
        out.push_str("_type");
    }
    out
}

struct AvroEmitter<'a> {
    decls: BTreeMap<&'a str, &'a CodegenDecl>,
    ind: &'a str,
    defined: BTreeSet<String>,
}

impl<'a> AvroEmitter<'a> {
    fn new(ir: &'a CodegenIr, ind: &'a str) -> Self {
        Self {
            decls: ir.decls.iter().map(|d| (d.name(), d)).collect(),
            ind,
            defined: BTreeSet::new(),
        }
    }

    fn collect_union_branches(
        &mut self,
        ty: &CodegenType,
        lvl: usize,
        out: &mut Vec<String>,
        seen_keys: &mut BTreeSet<String>,
        depth: usize,
    ) {
        if depth > MAX_LOWER_DEPTH {
            return;
        }
        match ty {
            T::Nullable(inner) => {
                if seen_keys.insert(String::from("null")) {
                    out.push(String::from("\"null\""));
                }
                self.collect_union_branches(inner, lvl, out, seen_keys, depth + 1);
            }
            T::Union(ps) => {
                for p in ps {
                    self.collect_union_branches(p, lvl, out, seen_keys, depth + 1);
                }
            }
            T::Named { name, .. } => {
                if let Some(&decl) = self.decls.get(name.as_str()) {
                    match decl {
                        D::TaggedUnion { variants, .. } | D::UntaggedUnion { variants, .. } => {
                            for v in variants {
                                self.collect_union_branches(
                                    &v.payload,
                                    lvl,
                                    out,
                                    seen_keys,
                                    depth + 1,
                                );
                            }
                            return;
                        }
                        D::Alias { target, .. } => {
                            self.collect_union_branches(target, lvl, out, seen_keys, depth + 1);
                            return;
                        }
                        _ => {}
                    }
                }
                if let Some(s) = self.emit_non_union(ty, lvl, depth + 1, Some(seen_keys)) {
                    out.push(s);
                }
            }
            T::Any => {
                for (k, j) in [
                    ("null", "\"null\""),
                    ("boolean", "\"boolean\""),
                    ("long", "\"long\""),
                    ("double", "\"double\""),
                    ("string", "\"string\""),
                ] {
                    if seen_keys.insert(String::from(k)) {
                        out.push(String::from(j));
                    }
                }
            }
            _ => {
                if let Some(s) = self.emit_non_union(ty, lvl, depth + 1, Some(seen_keys)) {
                    out.push(s);
                }
            }
        }
    }

    fn emit_union_with_opt_null(
        &mut self,
        ty: &CodegenType,
        force_null_first: bool,
        lvl: usize,
        depth: usize,
    ) -> String {
        let mut branches = Vec::new();
        let mut seen = BTreeSet::new();
        if force_null_first {
            seen.insert(String::from("null"));
            branches.push(String::from("\"null\""));
        }
        self.collect_union_branches(ty, lvl + 1, &mut branches, &mut seen, depth);
        if branches.is_empty() {
            return String::from("\"null\"");
        }
        if branches.len() == 1 {
            return branches.remove(0);
        }
        fmt_jseq('[', ']', &branches, self.ind, lvl)
    }

    fn emit_type(&mut self, ty: &CodegenType, lvl: usize, depth: usize) -> String {
        if depth > MAX_LOWER_DEPTH {
            return String::from("\"null\"");
        }
        match ty {
            T::Nullable(_) | T::Union(_) | T::Any => {
                self.emit_union_with_opt_null(ty, false, lvl, depth + 1)
            }
            T::Named { name, .. } => {
                if let Some(&decl) = self.decls.get(name.as_str()) {
                    match decl {
                        D::TaggedUnion { .. } | D::UntaggedUnion { .. } => {
                            return self.emit_union_with_opt_null(ty, false, lvl, depth + 1);
                        }
                        D::Alias { target, .. } => {
                            return self.emit_type(target, lvl, depth + 1);
                        }
                        _ => {}
                    }
                }
                self.emit_non_union(ty, lvl, depth + 1, None)
                    .unwrap_or_else(|| String::from("\"null\""))
            }
            _ => self
                .emit_non_union(ty, lvl, depth + 1, None)
                .unwrap_or_else(|| String::from("\"null\"")),
        }
    }

    fn emit_non_union(
        &mut self,
        ty: &CodegenType,
        lvl: usize,
        depth: usize,
        mut seen: Option<&mut BTreeSet<String>>,
    ) -> Option<String> {
        let mut take = |k: &str| {
            seen.as_deref_mut()
                .is_none_or(|s| s.insert(String::from(k)))
        };
        let prim = |take: &mut dyn FnMut(&str) -> bool, k: &str| take(k).then(|| qstr(k));
        match ty {
            T::Null | T::Never | T::Literal(SchemaLiteral::Null) => prim(&mut take, "null"),
            T::Bool | T::Literal(SchemaLiteral::Bool(_)) => prim(&mut take, "boolean"),
            T::Int => prim(&mut take, "long"),
            T::Literal(SchemaLiteral::Number(d)) if d.is_integer() => prim(&mut take, "long"),
            T::Float | T::Literal(SchemaLiteral::Number(_)) => prim(&mut take, "double"),
            T::Bytes | T::Literal(SchemaLiteral::Binary(_)) => prim(&mut take, "bytes"),
            T::Decimal { precision, scale } => take("bytes").then(|| {
                let p = precision.unwrap_or(38).clamp(1, 38);
                let s = scale.unwrap_or(0).min(p);
                fmt_jpairs(
                    [
                        ("type", qstr("bytes")),
                        ("logicalType", qstr("decimal")),
                        ("precision", format!("{p}")),
                        ("scale", format!("{s}")),
                    ],
                    self.ind,
                    lvl,
                )
            }),
            T::String {
                format:
                    Some(
                        f @ (StringFormat::Date
                        | StringFormat::Time
                        | StringFormat::DateTime
                        | StringFormat::Uuid),
                    ),
                ..
            } => {
                let (base, logical) = match f {
                    StringFormat::Date => ("int", "date"),
                    StringFormat::Time => ("int", "time-millis"),
                    StringFormat::DateTime => ("long", "timestamp-millis"),
                    StringFormat::Uuid => ("string", "uuid"),
                    _ => unreachable!(),
                };
                take(base).then(|| {
                    fmt_jpairs(
                        [("type", qstr(base)), ("logicalType", qstr(logical))],
                        self.ind,
                        lvl,
                    )
                })
            }
            T::Array(elem) => take("array").then(|| {
                let items = self.emit_type(elem, lvl + 1, depth + 1);
                fmt_jpairs([("type", qstr("array")), ("items", items)], self.ind, lvl)
            }),
            T::Tuple(elems) => take("array").then(|| {
                let items = match elems.as_slice() {
                    [] => String::from("\"null\""),
                    [only] => self.emit_type(only, lvl + 1, depth + 1),
                    _ => self.emit_union_with_opt_null(
                        &T::Union(elems.clone()),
                        false,
                        lvl + 1,
                        depth + 1,
                    ),
                };
                fmt_jpairs([("type", qstr("array")), ("items", items)], self.ind, lvl)
            }),
            T::Map(val) => take("map").then(|| {
                let values = self.emit_type(val, lvl + 1, depth + 1);
                fmt_jpairs([("type", qstr("map")), ("values", values)], self.ind, lvl)
            }),
            T::Named { name, .. } => {
                let aname = avro_ident(name, "Record", true);
                match self.decls.get(name.as_str()).copied() {
                    None => take(&format!("record:{aname}")).then(|| qstr(&aname)),
                    Some(D::Struct {
                        fields,
                        additional,
                        description,
                        ..
                    }) => take(&format!("record:{aname}")).then(|| {
                        if !self.defined.insert(aname.clone()) {
                            return qstr(&aname);
                        }
                        let mut fitems =
                            Vec::with_capacity(fields.len() + usize::from(additional.is_some()));
                        let mut used_fields = BTreeSet::new();
                        for f in fields {
                            let fname = unique_name(
                                &avro_ident(&f.wire_name, "field", false),
                                &mut used_fields,
                            );
                            let ftype = if !f.required {
                                self.emit_union_with_opt_null(&f.ty, true, lvl + 3, depth + 1)
                            } else {
                                self.emit_type(&f.ty, lvl + 3, depth + 1)
                            };
                            let mut fpairs = vec![("name", qstr(&fname)), ("type", ftype)];
                            if let Some(ref d) = f.description {
                                fpairs.push(("doc", qstr(d)));
                            }
                            if !f.required {
                                fpairs.push(("default", String::from("null")));
                            }
                            fitems.push(fmt_jpairs(fpairs, self.ind, lvl + 2));
                        }
                        if let Some(add) = additional {
                            let fname = unique_name("extra", &mut used_fields);
                            let ftype = self.emit_union_with_opt_null(
                                &T::Map(Box::new(add.clone())),
                                true,
                                lvl + 3,
                                depth + 1,
                            );
                            fitems.push(fmt_jpairs(
                                [
                                    ("name", qstr(&fname)),
                                    ("type", ftype),
                                    ("default", String::from("null")),
                                ],
                                self.ind,
                                lvl + 2,
                            ));
                        }
                        let mut rpairs = vec![("type", qstr("record")), ("name", qstr(&aname))];
                        if let Some(d) = description {
                            rpairs.push(("doc", qstr(d)));
                        }
                        rpairs.push(("fields", fmt_jseq('[', ']', &fitems, self.ind, lvl + 1)));
                        fmt_jpairs(rpairs, self.ind, lvl)
                    }),
                    Some(D::StringEnum {
                        values,
                        description,
                        ..
                    }) if !values.is_empty() => take(&format!("enum:{aname}")).then(|| {
                        if !self.defined.insert(aname.clone()) {
                            return qstr(&aname);
                        }
                        let mut used_syms = BTreeSet::new();
                        let syms: Vec<String> = values
                            .iter()
                            .enumerate()
                            .map(|(i, v)| {
                                let base = avro_ident(v, &format!("S_{i}"), false);
                                qstr(&unique_name(&base, &mut used_syms))
                            })
                            .collect();
                        let mut epairs = vec![("type", qstr("enum")), ("name", qstr(&aname))];
                        if let Some(d) = description {
                            epairs.push(("doc", qstr(d)));
                        }
                        epairs.push(("symbols", fmt_jseq('[', ']', &syms, self.ind, lvl + 1)));
                        fmt_jpairs(epairs, self.ind, lvl)
                    }),
                    _ => prim(&mut take, "string"),
                }
            }
            _ => prim(&mut take, "string"),
        }
    }
}

fn emit_avro(ir: &CodegenIr, opts: &CodegenOptions) -> String {
    let mut em = AvroEmitter::new(ir, &opts.indent);
    let mut out = em.emit_type(&ir.root, 0, 0);
    out.push('\n');
    out
}

#[cfg(test)]
mod tests {
    use super::super::test_util as tu;
    use super::*;

    fn load(src: &str) -> SchemaDoc {
        tu::json_doc(src.as_bytes())
    }
    fn em(doc: &SchemaDoc, target: CodegenTarget) -> String {
        emit(doc, target, &CodegenOptions::default()).unwrap()
    }
    fn em_root(doc: &SchemaDoc, target: CodegenTarget, root: &str) -> String {
        emit(
            doc,
            target,
            &CodegenOptions {
                root_name: root.into(),
                ..CodegenOptions::default()
            },
        )
        .unwrap()
    }
    fn assert_has(hay: &str, needles: &[&str]) {
        for n in needles {
            assert!(hay.contains(n), "missing `{n}` in:\n{hay}");
        }
    }

    #[test]
    fn recursive_cycle_marks_box_in_rust_and_roundtrips_json_schema() {
        let doc = load(
            r##"{"$schema":"https://json-schema.org/draft/2020-12/schema","title":"TreeNode","type":"object","required":["val"],"properties":{"val":{"type":"integer"},"next":{"$ref":"#"},"children":{"type":"array","items":{"$ref":"#"}}}}"##,
        );
        assert_has(
            &em_root(&doc, CodegenTarget::Rust, "TreeNode"),
            &[
                "pub next: Option<Box<TreeNode>>,",
                "pub children: Option<Vec<TreeNode>>,",
            ],
        );
        let js = em_root(&doc, CodegenTarget::JsonSchema202012, "TreeNode");
        assert_has(&js, &["\"$defs\"", "\"$ref\""]);
        assert!(load(&js).compiled);
    }

    #[test]
    fn keyword_escaping_and_all_five_targets() {
        let doc = load(
            r#"{"type":"object","required":["type","match","from","select","score","tags"],"properties":{"type":{"type":"string","enum":["alpha","beta"]},"match":{"type":"string","minLength":1,"maxLength":64},"from":{"type":"string","format":"date-time"},"select":{"type":"integer","minimum":0,"maximum":100},"score":{"type":"number"},"tags":{"type":"array","items":{"type":"string"}},"pair":{"type":"array","prefixItems":[{"type":"string"},{"type":"integer"}],"items":false},"meta":{"type":"object","additionalProperties":{"type":"boolean"}}}}"#,
        );
        let opts = CodegenOptions {
            root_name: "Event".into(),
            ..CodegenOptions::default()
        };
        assert_has(
            &emit(&doc, CodegenTarget::Rust, &opts).unwrap(),
            &[
                "extern crate alloc;",
                "pub r#type:",
                "pub r#match: String,",
                "pub pair: Option<(String, i64)>,",
                "BTreeMap<String, bool>",
            ],
        );
        let pr = emit(
            &doc,
            CodegenTarget::Rust,
            &CodegenOptions {
                rust_no_std: false,
                rust_serde: false,
                ..opts.clone()
            },
        )
        .unwrap();
        assert!(pr.contains("use std::collections::BTreeMap;") && !pr.contains("serde"));
        assert_has(
            &emit(&doc, CodegenTarget::TypeScript, &opts).unwrap(),
            &[
                "export interface Event",
                "readonly [string, number]",
                "Record<string, boolean>",
                "\"alpha\" | \"beta\"",
            ],
        );
        assert_has(
            &emit(&doc, CodegenTarget::Python, &opts).unwrap(),
            &[
                "from __future__ import annotations",
                "@dataclass",
                "from_: str",
                "type_:",
                "dict[str, bool]",
            ],
        );
        assert_has(
            &emit(
                &doc,
                CodegenTarget::Python,
                &CodegenOptions {
                    python_style: PythonStyle::TypedDict,
                    ..opts.clone()
                },
            )
            .unwrap(),
            &["TypedDict", "total=False"],
        );
        let sql = emit(&doc, CodegenTarget::SqlDdl, &opts).unwrap();
        assert_has(
            &sql,
            &[
                "CREATE TABLE event",
                "\"select\" BIGINT NOT NULL",
                "CHECK (\"select\" >= 0)",
                "CHECK (\"type\" IN ('alpha', 'beta'))",
            ],
        );
        assert!(tu::ddl_doc(&sql).compiled);
        let js = emit(&doc, CodegenTarget::JsonSchema202012, &opts).unwrap();
        assert_has(
            &js,
            &["\"$schema\": \"https://json-schema.org/draft/2020-12/schema\""],
        );
        assert!(load(&js).compiled);
    }

    #[test]
    fn discriminated_tagged_union_and_structural_dedup() {
        let doc = load(
            r#"{"oneOf":[{"type":"object","required":["kind","radius"],"properties":{"kind":{"const":"circle"},"radius":{"type":"number"}}},{"type":"object","required":["kind","width","height"],"properties":{"kind":{"const":"rect"},"width":{"type":"number"},"height":{"type":"number"}}}]}"#,
        );
        assert_has(
            &em_root(&doc, CodegenTarget::Rust, "Shape"),
            &["#[serde(tag = \"kind\")]", "Circle(ShapeCircle)"],
        );
        assert_has(
            &em_root(&doc, CodegenTarget::TypeScript, "Shape"),
            &["readonly kind: \"circle\"", "readonly kind: \"rect\""],
        );
        assert_has(
            &em_root(&doc, CodegenTarget::Python, "Shape"),
            &[
                "Shape = Union[Shape_Circle, Shape_Rect]",
                "kind: Literal[\"circle\"]",
            ],
        );
        let dedup_doc = load(
            r#"{"type":"object","properties":{"billing":{"type":"object","required":["zip"],"properties":{"zip":{"type":"string"}}},"shipping":{"type":"object","required":["zip"],"properties":{"zip":{"type":"string"}}}}}"#,
        );
        assert_eq!(
            lower(&dedup_doc, &CodegenOptions::default())
                .unwrap()
                .decls
                .len(),
            2
        );
    }

    #[test]
    fn sql_ddl_emits_numeric_precision_scale_and_mutual_cycle_boxes() {
        let doc = tu::ddl_doc(
            "CREATE TABLE ledger (id BIGINT PRIMARY KEY, amount NUMERIC(12, 2) NOT NULL);",
        );
        let opts = CodegenOptions {
            sql_table_name: Some("ledger".into()),
            ..CodegenOptions::default()
        };
        assert!(
            emit(&doc, CodegenTarget::SqlDdl, &opts)
                .unwrap()
                .contains("NUMERIC(12, 2) NOT NULL")
        );
        let mut_doc = load(
            r##"{"$defs":{"A":{"type":"object","properties":{"b":{"$ref":"#/$defs/B"}}},"B":{"type":"object","properties":{"a":{"$ref":"#/$defs/A"}}}},"$ref":"#/$defs/A"}"##,
        );
        assert_has(
            &em(&mut_doc, CodegenTarget::Rust),
            &["Option<Box<B>>", "Option<Box<A>>"],
        );
    }

    #[test]
    fn cyclic_containers_and_diamond_dag_do_not_blow_up() {
        let arr_doc = load(r##"{"type":"array","items":{"$ref":"#"}}"##);
        assert_has(
            &em(&arr_doc, CodegenTarget::Rust),
            &["#[serde(transparent)]\npub struct Root(pub Vec<Root>);"],
        );
        assert_has(
            &em(&arr_doc, CodegenTarget::TypeScript),
            &["export type Root = Root[];"],
        );
        assert_has(&em(&arr_doc, CodegenTarget::Python), &["Root = list[Root]"]);
        assert_has(
            &em(
                &load(r##"{"type":"object","additionalProperties":{"$ref":"#"}}"##),
                CodegenTarget::Rust,
            ),
            &["pub struct Root(pub BTreeMap<String, Root>);"],
        );
        assert_has(
            &em(
                &load(r##"{"anyOf":[{"type":"null"},{"$ref":"#"}]}"##),
                CodegenTarget::Rust,
            ),
            &["pub struct Root(pub Option<Box<Root>>);"],
        );
        assert!(em(&load(r##"{"allOf":[{"$ref":"#"}]}"##), CodegenTarget::Rust).len() < 512);
        let ite_ts = em(
            &load(r##"{"if":{"type":"string"},"then":{"$ref":"#"},"else":{"type":"integer"}}"##),
            CodegenTarget::TypeScript,
        );
        assert!(
            ite_ts.contains("Root | number") && ite_ts.len() < 512,
            "{ite_ts}"
        );

        let mut defs = String::from(r##"{"$defs":{"D0":{"type":"integer"}"##);
        for i in 1..=24 {
            let p = i - 1;
            let _ = write!(
                defs,
                r##","D{i}":{{"type":"array","prefixItems":[{{"$ref":"#/$defs/D{p}"}},{{"$ref":"#/$defs/D{p}"}}],"items":false}}"##
            );
        }
        defs.push_str(r##"},"$ref":"#/$defs/D24"}"##);
        let dag_doc = load(&defs);
        let dag_js = em(&dag_doc, CodegenTarget::JsonSchema202012);
        assert!(dag_js.contains("\"$defs\"") && dag_js.len() < 12_000 && load(&dag_js).compiled);
        assert!(
            lower(&dag_doc, &CodegenOptions::default())
                .unwrap()
                .decls
                .len()
                <= 26
        );
    }

    #[test]
    fn rust_compile_safety_dedup_keywords_never_and_large_tuples() {
        let int13 = [r#"{"type":"integer"}"#; 13].join(",");
        let het13 = format!(
            r#"{{"type":"integer"}},{{"type":"string"}},{},{{"type":"boolean"}}"#,
            [r#"{"type":"integer"}"#; 10].join(",")
        );
        let doc = load(&format!(
            r#"{{"type":"object","title":"Box","properties":{{"foo-bar":{{"type":"string"}},"foo_bar":{{"type":"string"}},"self":{{"type":"integer"}},"self_":{{"type":"integer"}},"名前":{{"type":"string"}},"年齢":{{"type":"integer"}},"extra":{{"type":"boolean"}},"never_field":false,"big_homo":{{"type":"array","prefixItems":[{int13}],"items":false}},"big_hetero":{{"type":"array","prefixItems":[{het13}],"items":false}}}},"additionalProperties":{{"type":"string"}}}}"#
        ));
        let rs = em_root(&doc, CodegenTarget::Rust, "Self");
        assert!(
            !rs.contains("pub struct Box ")
                && !rs.contains("pub struct Self ")
                && !rs.contains("Infallible"),
            "{rs}"
        );
        assert_has(
            &rs,
            &[
                "pub struct BoxType {",
                "pub type SelfType = BoxType;",
                "pub foo_bar:",
                "pub foo_bar2:",
                "pub self_:",
                "pub self_2:",
                "pub field:",
                "pub field2:",
                "pub extra:",
                "pub extra2: BTreeMap<String, String>",
                "pub enum Never {}",
                "pub never_field: Option<Never>",
                "pub big_homo: Option<Vec<i64>>",
                "pub big_hetero: Option<Vec<serde_json::Value>>",
            ],
        );

        let tu_rs = em(
            &load(
                r#"{"oneOf":[{"type":"object","properties":{"t":{"const":"foo-bar"},"a":{"type":"integer"}}},{"type":"object","properties":{"t":{"const":"foo_bar"},"b":{"type":"string"}}},{"type":"object","properties":{"t":{"const":"self"},"c":{"type":"boolean"}}}]}"#,
            ),
            CodegenTarget::Rust,
        );
        assert_has(&tu_rs, &["FooBar(", "FooBar2(", "SelfItem("]);
        assert!(!tu_rs.contains("\n  Self("), "{tu_rs}");
    }

    #[test]
    fn empty_unions_empty_tuple_and_python_typeddict_fixes() {
        let null_union = load(r#"{"oneOf":[{"type":"null"}]}"#);
        let (ts, py) = (
            em(&null_union, CodegenTarget::TypeScript),
            em(&null_union, CodegenTarget::Python),
        );
        assert!(ts.contains("export type Root = null;") && !ts.contains("= ;"));
        assert!(py.contains("Root = None") && !py.contains("Union[]"));
        assert_eq!(py_type(&T::Tuple(Vec::new())), "tuple[()]");

        let tu_doc = load(
            r#"{"oneOf":[{"type":"object","required":["kind","x"],"properties":{"kind":{"const":"foo-bar"},"x":{"type":"integer"},"opt":{"type":"string"}}},{"type":"object","required":["kind"],"properties":{"kind":{"const":"foo_bar"},"from":{"type":"string"},"from_":{"type":"integer"}}}]}"#,
        );
        let td = emit(
            &tu_doc,
            CodegenTarget::Python,
            &CodegenOptions {
                root_name: "True".into(),
                python_style: PythonStyle::TypedDict,
                ..CodegenOptions::default()
            },
        )
        .unwrap();
        assert!(
            !td.contains("class True(")
                && !td.contains("class True:")
                && !td.contains("= \"foo-bar\""),
            "{td}"
        );
        assert_has(
            &td,
            &[
                "TrueType = Union[TrueType_FooBar, TrueType_FooBar2]",
                "kind: Literal[\"foo-bar\"]\n",
                "class _TrueTypeFooBarRequired(TypedDict):",
                "class TrueTypeFooBar(_TrueTypeFooBarRequired, total=False):",
                "from_: str",
                "from_2: int",
            ],
        );
    }

    #[test]
    fn sql_ddl_allof_root_null_checks_quoting_and_uuid() {
        let allof_sql = em(
            &load(
                r#"{"allOf":[{"type":"object","required":["id"],"properties":{"id":{"type":"integer"},"child":{"type":"object","properties":{"nested":{"type":"string"}}}}},{"type":"object","required":["name"],"properties":{"name":{"type":"string"}}}]}"#,
            ),
            CodegenTarget::SqlDdl,
        );
        assert!(
            allof_sql.contains("id BIGINT NOT NULL")
                && allof_sql.contains("name TEXT NOT NULL")
                && !allof_sql.contains("nested")
        );

        let sql = em(
            &load(
                r#"{"type":"object","required":["c_null","c_enull","c_mixed","c_obj","c_uuid","c_nn_union","c_null_union"],"properties":{"c_null":{"const":null},"c_enull":{"enum":["a",null]},"c_mixed":{"enum":[1,"a"]},"c_obj":{"const":{"k":1}},"c_uuid":{"type":"string","format":"uuid","minLength":36},"c_nn_union":{"oneOf":[{"type":"string"},{"type":"integer"}]},"c_null_union":{"oneOf":[{"type":"string"},{"type":"null"}]},"foo-bar":{"type":"integer"},"foo_bar":{"type":"integer"},"---":{"type":"string"},"+++":{"type":"string"}}}"#,
            ),
            CodegenTarget::SqlDdl,
        );
        assert_has(
            &sql,
            &[
                "c_null TEXT CHECK (c_null IS NULL)",
                "CHECK ((c_enull IN ('a') OR c_enull IS NULL))",
                "c_mixed JSON NOT NULL",
                "CHECK (c_obj = '{\"k\": 1}')",
                "c_uuid UUID NOT NULL",
                "c_nn_union JSON NOT NULL",
                "\"foo-bar\" BIGINT",
                "foo_bar BIGINT",
                "\"---\" TEXT",
                "\"+++\" TEXT",
            ],
        );
        assert!(
            !sql.contains("= NULL")
                && !sql.contains("IN (1, 'a')")
                && !sql.contains("LENGTH(c_uuid)")
                && !sql.contains("c_null_union JSON NOT NULL")
        );
    }

    #[test]
    fn json_schema_binary_literals_nullability_and_bounds() {
        use super::super::SchemaDialect;
        use super::super::ir::{BinSpec, NodeMeta};
        let mk_bin = |ty, min_bytes, encoding| {
            let mut doc = SchemaDoc::new(SchemaDialect::JsonDraft202012);
            let lit = doc.literals.len() as u32;
            doc.literals
                .push(SchemaLiteral::Binary(vec![0xde, 0xad, 0xbe, 0xef]));
            let n = doc
                .push_bin(
                    ty,
                    BinSpec {
                        min_bytes,
                        max_bytes: Some(4),
                        encoding,
                    },
                )
                .unwrap();
            doc.meta.insert(
                n,
                NodeMeta {
                    default_literal: Some(lit),
                    ..NodeMeta::default()
                },
            );
            doc.root = n;
            doc.compile().unwrap();
            em(&doc, CodegenTarget::JsonSchema202012)
        };
        let js_hex = mk_bin(ST::BINARY.union(ST::NULL), 2, BinaryEncoding::Hex);
        assert_has(
            &js_hex,
            &[
                "\"contentEncoding\": \"base16\"",
                "\"default\": \"deadbeef\"",
                "\"null\"",
                "\"string\"",
                "\"minLength\": 4",
                "\"maxLength\": 8",
            ],
        );
        assert!(load(&js_hex).compiled);
        let js_b64 = mk_bin(ST::BINARY, 1, BinaryEncoding::Base64);
        assert_has(
            &js_b64,
            &[
                "\"default\": \"3q2+7w==\"",
                "\"minLength\": 4",
                "\"maxLength\": 8",
            ],
        );
        assert!(load(&js_b64).compiled);
    }

    #[test]
    fn lowering_prefix_items_allof_dedup_and_open_object() {
        let lo = |s: &str| lower(&load(s), &CodegenOptions::default()).unwrap();
        assert_eq!(
            lo(r#"{"type":"array","prefixItems":[{"type":"string"},{"type":"integer"}]}"#).root,
            T::Array(Box::new(T::Any))
        );
        assert!(
            matches!(lo(r#"{"type":"array","prefixItems":[{"type":"string"}],"items":{"type":"integer"}}"#).root, T::Array(b) if matches!(*b, T::Union(ref u) if u.len() == 2))
        );

        let allof_ir = lo(
            r##"{"$defs":{"Base":{"type":"object","properties":{"id":{"type":"string"}}}},"allOf":[{"$ref":"#/$defs/Base"},{"required":["id"]},{"additionalProperties":{"type":"number"}}]}"##,
        );
        let D::Struct {
            fields, additional, ..
        } = allof_ir.decls.iter().find(|d| d.name() == "Root").unwrap()
        else {
            panic!();
        };
        assert!(
            fields.iter().any(|f| f.wire_name == "id" && f.required)
                && *additional == Some(T::Float)
        );

        assert_eq!(lo(r#"{"type":"object","properties":{"a":{"type":"object","properties":{"x":{"type":"object","properties":{"v":{"type":"integer"}}}}},"b":{"type":"object","properties":{"x":{"type":"object","properties":{"v":{"type":"integer"}}}}}}}"#).decls.len(), 3);
        let root_same_ir = lower(&load(r##"{"$defs":{"Node":{"type":"object","properties":{"next":{"$ref":"#/$defs/Node"}}}},"type":"object","properties":{"next":{"$ref":"#/$defs/Node"}}}"##), &CodegenOptions { root_name: "CustomRoot".into(), ..CodegenOptions::default() }).unwrap();
        assert!(root_same_ir.decls.iter().any(|d| d.name() == "CustomRoot"));
        assert_eq!(
            lo(r#"{"type":"object","minProperties":1}"#).root,
            T::Map(Box::new(T::Any))
        );
        assert!(matches!(
            lo(r#"{"type":"object","additionalProperties":false}"#).root,
            T::Named { .. }
        ));
    }

    #[test]
    fn proto_and_avro_targets_roundtrip_and_handle_recursion() {
        let doc = load(
            r##"{"$schema":"https://json-schema.org/draft/2020-12/schema","title":"Order","type":"object","required":["id","status","created_at"],"properties":{"id":{"type":"string","format":"uuid"},"status":{"type":"string","enum":["PENDING","PAID","FAILED"]},"created_at":{"type":"string","format":"date-time"},"total":{"type":"number"},"tags":{"type":"array","items":{"type":"string"}},"labels":{"type":"object","additionalProperties":{"type":"string"}},"parent":{"$ref":"#"}}}"##,
        );
        let proto_src = em_root(&doc, CodegenTarget::Proto, "Order");
        assert!(proto_src.starts_with("syntax = \"proto3\";"), "{proto_src}");
        assert_has(
            &proto_src,
            &[
                "message Order {",
                "enum OrderStatus {",
                "PENDING = 0;",
                "repeated string tags =",
                "map<string, string> labels =",
                "optional Order parent =",
            ],
        );
        #[cfg(feature = "fmt-protobuf")]
        assert!(tu::proto_doc(&proto_src).compiled);

        let avro_src = em_root(&doc, CodegenTarget::Avro, "Order");
        assert_has(
            &avro_src,
            &[
                "\"type\": \"record\"",
                "\"name\": \"Order\"",
                "\"logicalType\": \"uuid\"",
                "\"logicalType\": \"timestamp-millis\"",
                "\"type\": \"enum\"",
                "\"Order\"",
            ],
        );
        #[cfg(feature = "fmt-avro")]
        assert!(tu::avro_doc(avro_src.as_bytes()).compiled);
    }

    #[test]
    fn avro_union_duplicate_key_drop_does_not_suppress_later_named_definition() {
        let doc = load(
            r##"{"$defs":{"Item":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}},"type":"object","required":["mixed","item"],"properties":{"mixed":{"anyOf":[{"type":"array","items":{"type":"string"}},{"type":"array","items":{"$ref":"#/$defs/Item"}}]},"item":{"$ref":"#/$defs/Item"}}}"##,
        );
        let avro_src = em_root(&doc, CodegenTarget::Avro, "Container");
        assert_has(&avro_src, &["\"name\": \"Item\""]);
        #[cfg(feature = "fmt-avro")]
        assert!(tu::avro_doc(avro_src.as_bytes()).compiled);
    }

    #[test]
    fn proto_sibling_enums_and_empty_enums_have_file_unique_value_names() {
        let proto_src = em_root(
            &load(
                r#"{"type":"object","properties":{"account_status":{"type":"string","enum":["active","suspended"]},"billing_status":{"type":"string","enum":["active","past_due"]}}}"#,
            ),
            CodegenTarget::Proto,
            "Account",
        );
        assert_has(&proto_src, &["active = 0;", "active2 = 0;"]);
        #[cfg(feature = "fmt-protobuf")]
        assert!(tu::proto_doc(&proto_src).compiled);

        let mk_field = |wire: &str, ty| CodegenField {
            wire_name: wire.into(),
            ty,
            required: true,
            description: None,
            field_num: None,
        };
        let ir = CodegenIr {
            root: named("Holder".into()),
            proto_package: None,
            decls: vec![
                D::Struct {
                    name: "Holder".into(),
                    description: None,
                    fields: ["EmptyOne", "EmptyTwo", "StatusOne", "StatusTwo"]
                        .into_iter()
                        .enumerate()
                        .map(|(i, n)| mk_field(&format!("f{i}"), named(n.into())))
                        .collect(),
                    additional: None,
                },
                D::StringEnum {
                    name: "EmptyOne".into(),
                    description: None,
                    values: Vec::new(),
                },
                D::StringEnum {
                    name: "EmptyTwo".into(),
                    description: None,
                    values: Vec::new(),
                },
                D::StringEnum {
                    name: "StatusOne".into(),
                    description: None,
                    values: vec!["active".into()],
                },
                D::StringEnum {
                    name: "StatusTwo".into(),
                    description: None,
                    values: vec!["active".into()],
                },
            ],
        };
        let ir_proto = emit_proto(&ir, &CodegenOptions::default());
        assert_has(
            &ir_proto,
            &[
                "UNSPECIFIED = 0;",
                "UNSPECIFIED2 = 0;",
                "active = 0;",
                "active2 = 0;",
            ],
        );
        #[cfg(feature = "fmt-protobuf")]
        assert!(tu::proto_doc(&ir_proto).compiled);

        let tuple_ir = CodegenIr {
            proto_package: None,
            root: T::Tuple(vec![named("Alpha".into()), named("Beta".into())]),
            decls: vec![
                D::Struct {
                    name: "Alpha".into(),
                    description: None,
                    fields: vec![mk_field("a", T::Bool)],
                    additional: None,
                },
                D::Struct {
                    name: "Beta".into(),
                    description: None,
                    fields: vec![mk_field(
                        "b",
                        T::String {
                            format: None,
                            min_len: None,
                            max_len: None,
                        },
                    )],
                    additional: None,
                },
            ],
        };
        let proto_tuple = emit_proto(
            &tuple_ir,
            &CodegenOptions {
                root_name: "PairRoot".into(),
                ..CodegenOptions::default()
            },
        );
        let (p_root, p_alpha, p_beta) = (
            proto_tuple.find("message PairRoot {").unwrap(),
            proto_tuple.find("message Alpha {").unwrap(),
            proto_tuple.find("message Beta {").unwrap(),
        );
        assert!(p_root < p_alpha && p_root < p_beta, "{proto_tuple}");
    }

    #[test]
    fn rust_imports_ignore_field_names_and_docs() {
        let ir = CodegenIr {
            proto_package: None,
            root: named("OnlyInts".into()),
            decls: vec![D::Struct {
                name: "OnlyInts".into(),
                description: Some("Mentions String, Box<T>, Vec<T>, and BTreeMap<K, V>".into()),
                fields: vec![CodegenField {
                    wire_name: "String".into(),
                    ty: T::Int,
                    required: true,
                    description: Some("Not actually a String or Box<i64>".into()),
                    field_num: None,
                }],
                additional: None,
            }],
        };
        let rs = emit_rust(
            &ir,
            &CodegenOptions {
                rust_no_std: true,
                rust_serde: false,
                ..CodegenOptions::default()
            },
        );
        assert!(!rs.contains("extern crate alloc;"), "{rs}");
        assert!(!rs.contains("use alloc::string::String;"), "{rs}");
        assert!(!rs.contains("use alloc::boxed::Box;"), "{rs}");
        assert!(!rs.contains("use alloc::vec::Vec;"), "{rs}");
        assert!(!rs.contains("use alloc::collections::BTreeMap;"), "{rs}");
    }
}
