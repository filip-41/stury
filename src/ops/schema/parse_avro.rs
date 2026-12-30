//! Apache Avro 1.11.1 (`.avsc`) schema loader into [`SchemaDoc`]
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Parses `.avsc` JSON via [`crate::formats::json::build`] and lowers Avro primitives, records
//! (with `doc`, `default`, required/optional field semantics), enums, arrays, maps, fixed-width
//! binaries, unions (`["null", T]` and multi-type unions), logical types (`date`,
//! `timestamp-millis`/`micros`, `local-timestamp-*`, `time-millis`/`micros`, `uuid`, `decimal`),
//! and named / recursive record references into the unified frozen [`SchemaDoc`] IR.

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::formats::json;
use crate::model::{NodeKind as TapeKind, TreeTape};

use super::ir::{
    ArraySpec, BinSpec, BinaryEncoding, Decimal128, NodeKind, NodeMeta, NumSpec, ObjectSpec,
    POW10_U128, PropEntry, SchemaDoc, SchemaLiteral, SchemaNodeId, SchemaType, StrSpec,
    StringFormat, WhiteSpaceMode,
};
use super::{SchemaDialect, SchemaError, SchemaLoadOptions};

fn avro_syn(offset: usize, msg: impl Into<String>) -> SchemaError {
    SchemaError::Syntax {
        dialect: SchemaDialect::Avro,
        offset,
        message: msg.into(),
    }
}

fn is_valid_avro_ident(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == b'_') {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn is_primitive_name(name: &str) -> bool {
    matches!(
        name,
        "null" | "boolean" | "int" | "long" | "float" | "double" | "bytes" | "string"
    )
}

fn qualify_name(
    raw_name: &str,
    explicit_ns: Option<&str>,
    enclosing_ns: Option<&str>,
    ptr: &str,
) -> Result<(String, Option<String>, String), SchemaError> {
    if raw_name.is_empty() {
        return Err(SchemaError::invalid(ptr, "empty Avro type name"));
    }
    if raw_name.contains('.') {
        if !raw_name.split('.').all(is_valid_avro_ident) {
            return Err(SchemaError::invalid(
                ptr,
                format!("invalid Avro fullname `{raw_name}`"),
            ));
        }
        let (ns, name) = raw_name.rsplit_once('.').unwrap_or(("", raw_name));
        if is_primitive_name(name) {
            return Err(SchemaError::invalid(
                ptr,
                format!("primitive type name `{name}` cannot be used as an Avro named type"),
            ));
        }
        Ok((
            String::from(name),
            Some(String::from(ns)),
            String::from(raw_name),
        ))
    } else {
        if !is_valid_avro_ident(raw_name) {
            return Err(SchemaError::invalid(
                ptr,
                format!("invalid Avro name `{raw_name}`"),
            ));
        }
        if is_primitive_name(raw_name) {
            return Err(SchemaError::invalid(
                ptr,
                format!("primitive type name `{raw_name}` cannot be used as an Avro named type"),
            ));
        }
        // Per Avro 1.11.1, explicit empty `"namespace": ""` clears the enclosing namespace.
        let eff_ns = match explicit_ns {
            Some("") => None,
            Some(ns) => Some(ns),
            None => enclosing_ns.filter(|s| !s.is_empty()),
        };
        if let Some(ns) = eff_ns {
            if !ns.split('.').all(is_valid_avro_ident) {
                return Err(SchemaError::invalid(
                    ptr,
                    format!("invalid Avro namespace `{ns}`"),
                ));
            }
            Ok((
                String::from(raw_name),
                Some(String::from(ns)),
                format!("{ns}.{raw_name}"),
            ))
        } else {
            Ok((String::from(raw_name), None, String::from(raw_name)))
        }
    }
}

struct AvroLowerer<'a> {
    tape: &'a TreeTape<'a>,
    doc: SchemaDoc,
    opts: &'a SchemaLoadOptions,
    named_nodes: BTreeMap<String, (SchemaNodeId, String)>,
    visiting: BTreeSet<String>,
    scratch: Vec<u8>,
}

impl<'a> AvroLowerer<'a> {
    fn new(tape: &'a TreeTape<'a>, opts: &'a SchemaLoadOptions) -> Self {
        Self {
            tape,
            doc: SchemaDoc::new(SchemaDialect::Avro),
            opts,
            named_nodes: BTreeMap::new(),
            visiting: BTreeSet::new(),
            scratch: Vec::new(),
        }
    }

    fn kind(&self, idx: usize) -> Option<TapeKind> {
        self.tape.nodes().get(idx).and_then(|n| n.kind())
    }

    fn decode_str(&mut self, idx: usize) -> Option<String> {
        let node = *self.tape.nodes().get(idx)?;
        if node.kind() != Some(TapeKind::String) {
            return None;
        }
        Some(self.tape.decode_string_lossy(node, &mut self.scratch))
    }

    fn decode_i64(&self, idx: usize) -> Option<i64> {
        let node = *self.tape.nodes().get(idx)?;
        if node.kind() != Some(TapeKind::Number) {
            return None;
        }
        let s = core::str::from_utf8(self.tape.raw_bytes(node)?).ok()?;
        let d = Decimal128::from_str_exact(s)?;
        if !d.is_integer() {
            return None;
        }
        i64::try_from(d.mantissa).ok()
    }

    fn obj_entries(&mut self, idx: usize) -> Option<Vec<(String, usize)>> {
        let node = *self.tape.nodes().get(idx)?;
        if node.kind() != Some(TapeKind::Object) {
            return None;
        }
        let end = idx + (node.n() as usize).max(1);
        let mut cur = idx + 1;
        let mut out = Vec::new();
        while cur + 1 < end {
            let knode = self.tape.nodes()[cur];
            let k = self.tape.decode_string_lossy(knode, &mut self.scratch);
            let v_idx = cur + 1;
            out.push((k, v_idx));
            cur = self.tape.next_sibling(v_idx);
        }
        Some(out)
    }

    fn obj_get(entries: &[(String, usize)], key: &str) -> Option<usize> {
        entries
            .iter()
            .rev()
            .find(|(k, _)| k == key)
            .map(|&(_, v)| v)
    }

    fn arr_items(&self, idx: usize) -> Option<Vec<usize>> {
        let node = *self.tape.nodes().get(idx)?;
        if node.kind() != Some(TapeKind::Array) {
            return None;
        }
        let end = idx + (node.n() as usize).max(1);
        let mut cur = idx + 1;
        let mut out = Vec::new();
        while cur < end {
            out.push(cur);
            cur = self.tape.next_sibling(cur);
        }
        Some(out)
    }

    fn tape_to_literal(&mut self, idx: usize, depth: usize) -> Option<SchemaLiteral> {
        if depth > self.opts.max_depth {
            return None;
        }
        let node = *self.tape.nodes().get(idx)?;
        match node.kind()? {
            TapeKind::Null => Some(SchemaLiteral::Null),
            TapeKind::False => Some(SchemaLiteral::Bool(false)),
            TapeKind::True => Some(SchemaLiteral::Bool(true)),
            TapeKind::String => Some(SchemaLiteral::String(
                self.tape.decode_string_lossy(node, &mut self.scratch),
            )),
            TapeKind::Number => {
                let s = core::str::from_utf8(self.tape.raw_bytes(node)?).ok()?;
                Decimal128::from_str_exact(s).map(SchemaLiteral::Number)
            }
            TapeKind::Array => {
                let items = self.arr_items(idx)?;
                let mut out = Vec::with_capacity(items.len());
                for it in items {
                    out.push(self.tape_to_literal(it, depth + 1)?);
                }
                Some(SchemaLiteral::Array(out))
            }
            TapeKind::Object => {
                let entries = self.obj_entries(idx)?;
                let mut out = Vec::with_capacity(entries.len());
                for (k, v) in entries {
                    out.push((k, self.tape_to_literal(v, depth + 1)?));
                }
                Some(SchemaLiteral::object(out))
            }
            _ => None,
        }
    }

    fn push_str_format(&mut self, fmt: StringFormat) -> Result<SchemaNodeId, SchemaError> {
        self.doc.check_node_budget(self.opts.max_nodes)?;
        self.doc.push_str(
            SchemaType::STRING,
            StrSpec {
                format: Some(fmt as u16),
                assert_format: true,
                whitespace: WhiteSpaceMode::Preserve,
                ..StrSpec::default()
            },
        )
    }

    fn push_decimal(&mut self, precision: u8, scale: u8) -> Result<SchemaNodeId, SchemaError> {
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let mut spec = NumSpec {
            multiple_of: Decimal128::new(1, scale),
            max_total_digits: Some(precision),
            max_fraction_digits: Some(scale),
            ..NumSpec::default()
        };
        if (1..=38).contains(&precision) {
            let lim = (POW10_U128[usize::from(precision)] - 1) as i128;
            spec.min = Decimal128::new(-lim, scale);
            spec.max = Decimal128::new(lim, scale);
        }
        self.doc.push_num(SchemaType::JSON_NUM, spec)
    }

    fn parse_decimal_params(
        &self,
        entries: &[(String, usize)],
        fixed_size: Option<usize>,
    ) -> Option<(u8, u8)> {
        let prec_raw = Self::obj_get(entries, "precision").and_then(|i| self.decode_i64(i))?;
        if !(1..=38).contains(&prec_raw) {
            return None;
        }
        let scale_raw = match Self::obj_get(entries, "scale") {
            Some(i) => self.decode_i64(i)?,
            None => 0,
        };
        if scale_raw < 0 || scale_raw > prec_raw {
            return None;
        }
        if let Some(sz) = fixed_size {
            if sz == 0 {
                return None;
            }
            if sz <= 16 {
                let max_unscaled = (1u128 << (8 * sz - 1)) - 1;
                let mut need = 1u128;
                for _ in 0..prec_raw {
                    need = need.checked_mul(10)?;
                }
                if need - 1 > max_unscaled {
                    return None;
                }
            }
        }
        Some((prec_raw as u8, scale_raw as u8))
    }

    /// Lowers an Avro schema node and returns `(SchemaNodeId, union_uniqueness_key, is_shared_named)`.
    fn lower_node(
        &mut self,
        idx: usize,
        enclosing_ns: Option<&str>,
        depth: usize,
        ptr: &str,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        if depth > self.opts.max_depth {
            return Err(SchemaError::LimitExceeded {
                limit: "avro schema nesting depth exceeded",
            });
        }
        match self.kind(idx) {
            Some(TapeKind::String) => {
                let s = self
                    .decode_str(idx)
                    .ok_or_else(|| avro_syn(0, "invalid Avro string schema"))?;
                self.lower_name_or_prim(&s, enclosing_ns)
            }
            Some(TapeKind::Array) => self.lower_union(idx, enclosing_ns, depth, ptr),
            Some(TapeKind::Object) => self.lower_object_schema(idx, enclosing_ns, depth, ptr),
            _ => Err(SchemaError::invalid(
                ptr,
                "Avro schema node must be a string, array (union), or object",
            )),
        }
    }

    fn lower_name_or_prim(
        &mut self,
        name: &str,
        enclosing_ns: Option<&str>,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        self.doc.check_node_budget(self.opts.max_nodes)?;
        match name {
            "null" => Ok((
                self.doc.push_type(SchemaType::NULL)?,
                String::from("null"),
                false,
            )),
            "boolean" => Ok((
                self.doc.push_type(SchemaType::BOOL)?,
                String::from("boolean"),
                false,
            )),
            "int" => Ok((
                self.doc.push_int_range(
                    SchemaType::SEMANTIC_INT,
                    i128::from(i32::MIN),
                    i128::from(i32::MAX),
                )?,
                String::from("int"),
                false,
            )),
            "long" => Ok((
                self.doc.push_int_range(
                    SchemaType::SEMANTIC_INT,
                    i128::from(i64::MIN),
                    i128::from(i64::MAX),
                )?,
                String::from("long"),
                false,
            )),
            "float" => Ok((
                self.doc.push_type(SchemaType::JSON_NUM)?,
                String::from("float"),
                false,
            )),
            "double" => Ok((
                self.doc.push_type(SchemaType::JSON_NUM)?,
                String::from("double"),
                false,
            )),
            "bytes" => Ok((
                self.doc.push_bin(
                    SchemaType::BINARY,
                    BinSpec {
                        min_bytes: 0,
                        max_bytes: None,
                        encoding: BinaryEncoding::Raw,
                    },
                )?,
                String::from("bytes"),
                false,
            )),
            "string" => Ok((
                self.doc.push_type(SchemaType::STRING)?,
                String::from("string"),
                false,
            )),
            other => {
                let fq = if other.contains('.') {
                    String::from(other)
                } else if let Some(ns) = enclosing_ns.filter(|s| !s.is_empty()) {
                    format!("{ns}.{other}")
                } else {
                    String::from(other)
                };
                if let Some((target, ukey)) = self.named_nodes.get(&fq).cloned() {
                    if self.visiting.contains(&fq) {
                        let r = self.doc.push_static_ref(target)?;
                        return Ok((r, ukey, true));
                    }
                    return Ok((target, ukey, true));
                }
                Err(SchemaError::UnresolvedRef { uri: fq })
            }
        }
    }

    fn lower_union(
        &mut self,
        idx: usize,
        enclosing_ns: Option<&str>,
        depth: usize,
        ptr: &str,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        let items = self
            .arr_items(idx)
            .ok_or_else(|| SchemaError::invalid(ptr, "expected union array"))?;
        if items.is_empty() {
            return Err(SchemaError::invalid(ptr, "Avro union cannot be empty"));
        }
        let mut branch_ids = Vec::with_capacity(items.len());
        let mut seen_keys = BTreeSet::new();
        let mut first_is_shared = false;
        for (i, b_idx) in items.into_iter().enumerate() {
            if self.kind(b_idx) == Some(TapeKind::Array) {
                return Err(SchemaError::invalid(
                    format!("{ptr}/{i}"),
                    "Avro union cannot directly contain another union",
                ));
            }
            let (bid, ukey, shared) =
                self.lower_node(b_idx, enclosing_ns, depth + 1, &format!("{ptr}/{i}"))?;
            if i == 0 {
                first_is_shared = shared;
            }
            if !seen_keys.insert(ukey.clone()) {
                return Err(SchemaError::invalid(
                    format!("{ptr}/{i}"),
                    format!("duplicate type `{ukey}` in Avro union"),
                ));
            }
            branch_ids.push(bid);
        }
        if branch_ids.len() == 1 {
            return Ok((branch_ids[0], String::from("union"), first_is_shared));
        }
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let node = self
            .doc
            .push_list_node(NodeKind::AnyOf, SchemaType::ANY_JSON, &branch_ids)?;
        Ok((node, String::from("union"), false))
    }

    fn lower_object_schema(
        &mut self,
        idx: usize,
        enclosing_ns: Option<&str>,
        depth: usize,
        ptr: &str,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        let entries = self
            .obj_entries(idx)
            .ok_or_else(|| SchemaError::invalid(ptr, "expected schema object"))?;
        let ty_idx = Self::obj_get(&entries, "type")
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro schema object missing `type`"))?;
        let ty_name = self
            .decode_str(ty_idx)
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro schema `type` must be a string"))?;
        let logical = Self::obj_get(&entries, "logicalType").and_then(|i| self.decode_str(i));
        let doc_str = Self::obj_get(&entries, "doc").and_then(|i| self.decode_str(i));

        match (ty_name.as_str(), logical.as_deref()) {
            ("int", Some("date")) => Ok((
                self.push_str_format(StringFormat::Date)?,
                String::from("int"),
                false,
            )),
            ("int", Some("time-millis")) => Ok((
                self.push_str_format(StringFormat::Time)?,
                String::from("int"),
                false,
            )),
            (
                "long",
                Some(
                    "timestamp-millis"
                    | "timestamp-micros"
                    | "local-timestamp-millis"
                    | "local-timestamp-micros",
                ),
            ) => Ok((
                self.push_str_format(StringFormat::DateTime)?,
                String::from("long"),
                false,
            )),
            ("long", Some("time-micros")) => Ok((
                self.push_str_format(StringFormat::Time)?,
                String::from("long"),
                false,
            )),
            ("bytes", Some("decimal")) => {
                if let Some((p, s)) = self.parse_decimal_params(&entries, None) {
                    Ok((self.push_decimal(p, s)?, String::from("bytes"), false))
                } else {
                    self.lower_name_or_prim("bytes", enclosing_ns)
                }
            }
            ("string", Some("uuid")) => Ok((
                self.push_str_format(StringFormat::Uuid)?,
                String::from("string"),
                false,
            )),
            ("array", _) => {
                let items_idx = Self::obj_get(&entries, "items").ok_or_else(|| {
                    SchemaError::invalid(ptr, "Avro array schema missing `items`")
                })?;
                let (elem_id, _, _) =
                    self.lower_node(items_idx, enclosing_ns, depth + 1, &format!("{ptr}/items"))?;
                self.doc.check_node_budget(self.opts.max_nodes)?;
                let id = self.doc.push_arr(
                    SchemaType::ARRAY,
                    ArraySpec {
                        items: Some(elem_id),
                        ..ArraySpec::default()
                    },
                    0,
                )?;
                Ok((id, String::from("array"), false))
            }
            ("map", _) => {
                let vals_idx = Self::obj_get(&entries, "values")
                    .ok_or_else(|| SchemaError::invalid(ptr, "Avro map schema missing `values`"))?;
                let (val_id, _, _) =
                    self.lower_node(vals_idx, enclosing_ns, depth + 1, &format!("{ptr}/values"))?;
                self.doc.check_node_budget(self.opts.max_nodes)?;
                let id = self.doc.push_obj(
                    SchemaType::OBJECT,
                    ObjectSpec {
                        additional_props: Some(val_id),
                        ..ObjectSpec::default()
                    },
                )?;
                Ok((id, String::from("map"), false))
            }
            ("record" | "error", _) => {
                self.lower_record(&entries, enclosing_ns, depth, ptr, doc_str)
            }
            ("enum", _) => self.lower_enum(&entries, enclosing_ns, ptr, doc_str),
            ("fixed", _) => {
                self.lower_fixed(&entries, enclosing_ns, ptr, logical.as_deref(), doc_str)
            }
            (other, _) => self.lower_name_or_prim(other, enclosing_ns),
        }
    }

    fn lower_record(
        &mut self,
        entries: &[(String, usize)],
        enclosing_ns: Option<&str>,
        depth: usize,
        ptr: &str,
        doc_str: Option<String>,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        let raw_name = Self::obj_get(entries, "name")
            .and_then(|i| self.decode_str(i))
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro record schema missing `name`"))?;
        let explicit_ns = Self::obj_get(entries, "namespace").and_then(|i| self.decode_str(i));
        let (name, namespace, fullname) =
            qualify_name(&raw_name, explicit_ns.as_deref(), enclosing_ns, ptr)?;
        if self.named_nodes.contains_key(&fullname) {
            return Err(SchemaError::invalid(
                ptr,
                format!("duplicate Avro named type `{fullname}`"),
            ));
        }
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let slot = self.doc.push_true()?;
        let ukey = format!("record:{fullname}");
        self.named_nodes
            .insert(fullname.clone(), (slot, ukey.clone()));
        self.visiting.insert(fullname.clone());

        let fields_idx = Self::obj_get(entries, "fields")
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro record schema missing `fields`"))?;
        let field_nodes = self
            .arr_items(fields_idx)
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro record `fields` must be an array"))?;

        let mut props = Vec::with_capacity(field_nodes.len());
        let mut required = Vec::new();
        let mut seen_fields = BTreeSet::new();
        for (fi, f_idx) in field_nodes.into_iter().enumerate() {
            let fptr = format!("{ptr}/fields/{fi}");
            let fentries = self.obj_entries(f_idx).ok_or_else(|| {
                SchemaError::invalid(&fptr, "Avro record field must be an object")
            })?;
            let fname = Self::obj_get(&fentries, "name")
                .and_then(|i| self.decode_str(i))
                .ok_or_else(|| SchemaError::invalid(&fptr, "Avro record field missing `name`"))?;
            if !is_valid_avro_ident(&fname) {
                return Err(SchemaError::invalid(
                    &fptr,
                    format!("invalid Avro field name `{fname}`"),
                ));
            }
            if !seen_fields.insert(fname.clone()) {
                return Err(SchemaError::invalid(
                    &fptr,
                    format!("duplicate field `{fname}` in record `{fullname}`"),
                ));
            }
            let ftype_idx = Self::obj_get(&fentries, "type")
                .ok_or_else(|| SchemaError::invalid(&fptr, "Avro record field missing `type`"))?;
            let (mut fnode, _, is_shared) = self.lower_node(
                ftype_idx,
                namespace.as_deref(),
                depth + 1,
                &format!("{fptr}/type"),
            )?;

            let fdoc = Self::obj_get(&fentries, "doc").and_then(|i| self.decode_str(i));
            let fdef_idx = Self::obj_get(&fentries, "default");
            let has_default = fdef_idx.is_some();
            let fdef_lit = fdef_idx.and_then(|di| self.tape_to_literal(di, depth + 1));

            if fdoc.is_some() || fdef_lit.is_some() {
                if is_shared {
                    self.doc.check_node_budget(self.opts.max_nodes)?;
                    fnode = self.doc.push_static_ref(fnode)?;
                }
                let fdoc_sym = fdoc.as_deref().map(|d| self.doc.intern(d));
                let def_idx = fdef_lit.map(|l| self.doc.push_literal_raw(l)).transpose()?;
                let meta = self.doc.meta.entry(fnode).or_default();
                if let Some(ds) = fdoc_sym {
                    meta.description = Some(ds);
                }
                if let Some(di) = def_idx {
                    meta.default_literal = Some(di);
                }
            }

            let fname_sym = self.doc.intern(&fname);
            props.push(PropEntry {
                name: fname_sym,
                schema: fnode,
            });
            // Avro spec: fields without a `default` are required for reader compatibility.
            if !has_default {
                required.push(fname_sym);
            }
        }

        self.visiting.remove(&fullname);
        let false_add = self.doc.push_false()?;
        self.doc.overwrite_obj(
            slot,
            SchemaType::OBJECT,
            ObjectSpec {
                props,
                required,
                additional_props: Some(false_add),
                ..ObjectSpec::default()
            },
        )?;
        let name_sym = self.doc.intern(&name);
        let title_sym = self.doc.intern(&fullname);
        let desc_sym = doc_str.as_deref().map(|d| self.doc.intern(d));
        self.doc.meta.insert(
            slot,
            NodeMeta {
                title: Some(title_sym),
                description: desc_sym,
                name_hint: Some(name_sym),
                ..NodeMeta::default()
            },
        );
        Ok((slot, ukey, true))
    }

    fn lower_enum(
        &mut self,
        entries: &[(String, usize)],
        enclosing_ns: Option<&str>,
        ptr: &str,
        doc_str: Option<String>,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        let raw_name = Self::obj_get(entries, "name")
            .and_then(|i| self.decode_str(i))
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro enum schema missing `name`"))?;
        let explicit_ns = Self::obj_get(entries, "namespace").and_then(|i| self.decode_str(i));
        let (name, _ns, fullname) =
            qualify_name(&raw_name, explicit_ns.as_deref(), enclosing_ns, ptr)?;
        if self.named_nodes.contains_key(&fullname) {
            return Err(SchemaError::invalid(
                ptr,
                format!("duplicate Avro named type `{fullname}`"),
            ));
        }
        let syms_idx = Self::obj_get(entries, "symbols")
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro enum schema missing `symbols`"))?;
        let sym_nodes = self
            .arr_items(syms_idx)
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro enum `symbols` must be an array"))?;
        if sym_nodes.is_empty() {
            return Err(SchemaError::invalid(
                ptr,
                "Avro enum schema requires at least one symbol",
            ));
        }
        let mut lits = Vec::with_capacity(sym_nodes.len());
        let mut seen = BTreeSet::new();
        for s_idx in sym_nodes {
            let sym = self
                .decode_str(s_idx)
                .ok_or_else(|| SchemaError::invalid(ptr, "Avro enum symbol must be a string"))?;
            if !is_valid_avro_ident(&sym) {
                return Err(SchemaError::invalid(
                    ptr,
                    format!("invalid Avro enum symbol `{sym}`"),
                ));
            }
            if !seen.insert(sym.clone()) {
                return Err(SchemaError::invalid(
                    ptr,
                    format!("duplicate Avro enum symbol `{sym}` in `{fullname}`"),
                ));
            }
            lits.push(SchemaLiteral::String(sym));
        }
        let default_lit = match Self::obj_get(entries, "default") {
            Some(di) => {
                let d = self.decode_str(di).ok_or_else(|| {
                    SchemaError::invalid(ptr, "Avro enum `default` must be a string")
                })?;
                if !seen.contains(&d) {
                    return Err(SchemaError::invalid(
                        ptr,
                        format!("Avro enum default `{d}` not in symbols of `{fullname}`"),
                    ));
                }
                Some(self.doc.push_literal_raw(SchemaLiteral::String(d))?)
            }
            None => None,
        };
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let id = self.doc.push_enum(SchemaType::STRING, lits)?;
        let name_sym = self.doc.intern(&name);
        let title_sym = self.doc.intern(&fullname);
        let desc_sym = doc_str.as_deref().map(|d| self.doc.intern(d));
        self.doc.meta.insert(
            id,
            NodeMeta {
                title: Some(title_sym),
                description: desc_sym,
                default_literal: default_lit,
                name_hint: Some(name_sym),
                ..NodeMeta::default()
            },
        );
        let ukey = format!("enum:{fullname}");
        self.named_nodes.insert(fullname, (id, ukey.clone()));
        Ok((id, ukey, true))
    }

    fn lower_fixed(
        &mut self,
        entries: &[(String, usize)],
        enclosing_ns: Option<&str>,
        ptr: &str,
        logical: Option<&str>,
        doc_str: Option<String>,
    ) -> Result<(SchemaNodeId, String, bool), SchemaError> {
        let raw_name = Self::obj_get(entries, "name")
            .and_then(|i| self.decode_str(i))
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro fixed schema missing `name`"))?;
        let explicit_ns = Self::obj_get(entries, "namespace").and_then(|i| self.decode_str(i));
        let (name, _ns, fullname) =
            qualify_name(&raw_name, explicit_ns.as_deref(), enclosing_ns, ptr)?;
        if self.named_nodes.contains_key(&fullname) {
            return Err(SchemaError::invalid(
                ptr,
                format!("duplicate Avro named type `{fullname}`"),
            ));
        }
        let size_raw = Self::obj_get(entries, "size")
            .and_then(|i| self.decode_i64(i))
            .ok_or_else(|| SchemaError::invalid(ptr, "Avro fixed schema missing integer `size`"))?;
        let size_u32 = u32::try_from(size_raw).map_err(|_| {
            SchemaError::invalid(ptr, format!("invalid Avro fixed size `{size_raw}`"))
        })?;
        let id = if logical == Some("decimal")
            && let Some((p, s)) = self.parse_decimal_params(entries, Some(size_u32 as usize))
        {
            self.push_decimal(p, s)?
        } else {
            self.doc.check_node_budget(self.opts.max_nodes)?;
            self.doc.push_bin(
                SchemaType::BINARY,
                BinSpec {
                    min_bytes: size_u32,
                    max_bytes: Some(size_u32),
                    encoding: BinaryEncoding::Raw,
                },
            )?
        };
        let name_sym = self.doc.intern(&name);
        let title_sym = self.doc.intern(&fullname);
        let desc_sym = doc_str.as_deref().map(|d| self.doc.intern(d));
        self.doc.meta.insert(
            id,
            NodeMeta {
                title: Some(title_sym),
                description: desc_sym,
                name_hint: Some(name_sym),
                ..NodeMeta::default()
            },
        );
        let ukey = format!("fixed:{fullname}");
        self.named_nodes.insert(fullname, (id, ukey.clone()));
        Ok((id, ukey, true))
    }
}

/// Parses and compiles an Apache Avro 1.11.1 `.avsc` JSON schema into a compiled [`SchemaDoc`].
pub fn parse_avro_schema(src: &[u8], opts: &SchemaLoadOptions) -> Result<SchemaDoc, SchemaError> {
    let tape = json::build(src).map_err(|e| {
        avro_syn(
            usize::try_from(e.offset).unwrap_or(usize::MAX),
            format!("{e}"),
        )
    })?;
    if tape.nodes().is_empty() {
        return Err(avro_syn(0, "empty Avro schema document"));
    }
    let mut lowerer = AvroLowerer::new(&tape, opts);
    let (root, _, _) = lowerer.lower_node(0, None, 0, "#")?;
    lowerer.doc.root = root;
    lowerer.doc.compile()?;
    Ok(lowerer.doc)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::schema::{ValidateOptions, ValidateScratch, validate_json_bytes};

    fn load(src: &str) -> SchemaDoc {
        parse_avro_schema(src.as_bytes(), &SchemaLoadOptions::default()).expect("parse_avro_schema")
    }

    fn valid(doc: &SchemaDoc, json: &[u8]) -> bool {
        let mut sc = ValidateScratch::new();
        validate_json_bytes(doc, json, &ValidateOptions::default(), &mut sc).valid
    }

    #[test]
    fn avro_record_primitives_logical_types_and_unions() {
        let avsc = r#"{
            "type": "record",
            "name": "Event",
            "namespace": "com.acme",
            "doc": "Domain event",
            "fields": [
                {"name": "id", "type": {"type": "string", "logicalType": "uuid"}},
                {"name": "created_at", "type": {"type": "long", "logicalType": "timestamp-millis"}},
                {"name": "day", "type": {"type": "int", "logicalType": "date"}},
                {"name": "amount", "type": {"type": "bytes", "logicalType": "decimal", "precision": 10, "scale": 2}},
                {"name": "kind", "type": {"type": "enum", "name": "Kind", "symbols": ["CLICK", "VIEW"]}},
                {"name": "tags", "type": {"type": "array", "items": "string"}},
                {"name": "attrs", "type": {"type": "map", "values": "int"}},
                {"name": "digest", "type": {"type": "fixed", "name": "Hash4", "size": 4}},
                {"name": "note", "type": ["null", "string"], "default": null},
                {"name": "payload", "type": ["string", "int"]}
            ]
        }"#;
        let doc = load(avsc);
        assert_eq!(doc.dialect, SchemaDialect::Avro);
        assert!(valid(
            &doc,
            br#"{"id":"550e8400-e29b-41d4-a716-446655440000","created_at":"2025-05-01T12:00:00Z","day":"2025-05-01","amount":12.34,"kind":"CLICK","tags":["x"],"attrs":{"a":1},"digest":"abcd","payload":"ok"}"#
        ));
        assert!(valid(
            &doc,
            br#"{"id":"550e8400-e29b-41d4-a716-446655440000","created_at":"2025-05-01T12:00:00Z","day":"2025-05-01","amount":12.34,"kind":"VIEW","tags":[],"attrs":{},"digest":"abcd","note":null,"payload":42}"#
        ));
        // Invalid UUID rejected
        assert!(!valid(
            &doc,
            br#"{"id":"not-a-uuid","created_at":"2025-05-01T12:00:00Z","day":"2025-05-01","amount":12.34,"kind":"CLICK","tags":[],"attrs":{},"digest":"abcd","payload":1}"#
        ));
        // Invalid fixed length rejected
        assert!(!valid(
            &doc,
            br#"{"id":"550e8400-e29b-41d4-a716-446655440000","created_at":"2025-05-01T12:00:00Z","day":"2025-05-01","amount":12.34,"kind":"CLICK","tags":[],"attrs":{},"digest":"ab","payload":1}"#
        ));
        // Missing required field `payload` rejected
        assert!(!valid(
            &doc,
            br#"{"id":"550e8400-e29b-41d4-a716-446655440000","created_at":"2025-05-01T12:00:00Z","day":"2025-05-01","amount":12.34,"kind":"CLICK","tags":[],"attrs":{},"digest":"abcd"}"#
        ));
    }

    #[test]
    fn avro_recursive_record_and_named_refs() {
        let avsc = r#"{
            "type": "record",
            "name": "ListNode",
            "namespace": "ds",
            "fields": [
                {"name": "value", "type": "int"},
                {"name": "next", "type": ["null", "ListNode"], "default": null}
            ]
        }"#;
        let doc = load(avsc);
        assert!(valid(&doc, br#"{"value":1}"#));
        assert!(valid(
            &doc,
            br#"{"value":1,"next":{"value":2,"next":null}}"#
        ));
        assert!(!valid(&doc, br#"{"value":1,"next":{"value":"bad"}}"#));
    }

    #[test]
    fn avro_rejects_invalid_union_and_unknown_ref() {
        assert!(parse_avro_schema(br#"[]"#, &SchemaLoadOptions::default()).is_err());
        assert!(
            parse_avro_schema(br#"["string", "string"]"#, &SchemaLoadOptions::default()).is_err()
        );
        assert!(
            parse_avro_schema(br#"[["null", "string"]]"#, &SchemaLoadOptions::default()).is_err()
        );
        assert!(parse_avro_schema(br#""MissingType""#, &SchemaLoadOptions::default()).is_err());
    }

    #[test]
    fn avro_error_record_type_supported() {
        let avsc = r#"{
            "type": "error",
            "name": "AuthError",
            "namespace": "com.acme",
            "fields": [
                {"name": "code", "type": "int"},
                {"name": "message", "type": "string"}
            ]
        }"#;
        let doc = load(avsc);
        assert_eq!(doc.dialect, SchemaDialect::Avro);
        assert!(valid(&doc, br#"{"code":401,"message":"unauthorized"}"#));
        assert!(!valid(&doc, br#"{"code":"bad","message":"unauthorized"}"#));
        assert!(!valid(&doc, br#"{"code":401}"#));
    }

    #[test]
    fn avro_single_element_union_preserves_shared_type_metadata() {
        let avsc = r#"{
            "type": "record",
            "name": "Holder",
            "fields": [
                {
                    "name": "orig",
                    "type": {
                        "type": "record",
                        "name": "Shared",
                        "doc": "shared-doc",
                        "fields": [{"name": "x", "type": "int"}]
                    }
                },
                {
                    "name": "wrapped",
                    "doc": "field-only-doc",
                    "type": ["Shared"]
                }
            ]
        }"#;
        let doc = load(avsc);
        let super::super::Constraint::Object(obj) = doc.constraint(doc.root) else {
            panic!("expected Object");
        };
        let orig_id = obj.props[0].schema;
        let wrapped_id = obj.props[1].schema;
        assert_ne!(
            orig_id, wrapped_id,
            "field doc on 1-elem union must wrap shared ref"
        );
        let orig_desc = doc
            .meta
            .get(&orig_id)
            .and_then(|m| m.description)
            .and_then(|s| doc.sym(s));
        assert_eq!(orig_desc, Some("shared-doc"));
    }
}
