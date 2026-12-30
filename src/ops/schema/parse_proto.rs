//! Protocol Buffers (`.proto`, proto2/proto3) schema loader into [`SchemaDoc`]
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Reuses [`crate::formats::protobuf::proto`] for parsing, import resolution, and type resolution,
//! then lowers the selected target `message` (along with nested messages, enums, `oneof` mutual
//! exclusion groups, `repeated` arrays, `map<K, V>`, scalar bounds, proto2 `required`/`optional`
//! and defaults, and recursive message references) into the unified frozen [`SchemaDoc`] IR.

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::protobuf::ProtobufError;
use crate::formats::protobuf::proto::{
    ProtoDefaultValue, ProtoField, ProtoFieldLabel, ProtoFieldType, ProtoResolver, ProtoScalarType,
    ProtoSchema, parse_proto_with_resolver,
};

use super::ir::{
    ArraySpec, BinSpec, BinaryEncoding, Decimal128, NodeKind, NodeMeta, ObjectSpec, PropEntry,
    RegexDialect, SchemaDoc, SchemaLiteral, SchemaNodeId, SchemaType, StrSpec, normalize_pattern,
};
use super::{SchemaDialect, SchemaError, SchemaLoadOptions, SchemaResolver};

const MAX_ONEOF_EXCLUSION_FIELDS: usize = 32;

struct SchemaProtoResolver<'a> {
    resolver: &'a dyn SchemaResolver,
    base_uri: Option<&'a str>,
}

impl ProtoResolver for SchemaProtoResolver<'_> {
    fn resolve(&mut self, import_path: &str) -> Result<Option<String>, ProtobufError> {
        let bytes = self.resolver.resolve(import_path).or_else(|| {
            let base = self.base_uri?;
            let joined = if base.ends_with('/') {
                format!("{base}{import_path}")
            } else {
                format!("{base}/{import_path}")
            };
            self.resolver.resolve(&joined)
        });
        let Some(raw) = bytes else {
            return Ok(None);
        };
        let text = core::str::from_utf8(raw.as_ref()).map_err(|_| {
            ProtobufError::ImportError(format!("imported proto '{import_path}' is not valid UTF-8"))
        })?;
        Ok(Some(String::from(text)))
    }
}

fn map_proto_err(err: ProtobufError) -> SchemaError {
    match err {
        ProtobufError::SchemaSyntax(off, message) => SchemaError::Syntax {
            dialect: SchemaDialect::Proto,
            offset: usize::try_from(off).unwrap_or(usize::MAX),
            message,
        },
        ProtobufError::ImportError(msg) => {
            if msg.contains("cycle") {
                SchemaError::CyclicInclude { uri: msg }
            } else {
                SchemaError::UnresolvedRef { uri: msg }
            }
        }
        ProtobufError::LimitExceeded(_, limit) => SchemaError::LimitExceeded { limit },
        ProtobufError::DepthExceeded(_) => SchemaError::LimitExceeded {
            limit: "proto nesting depth exceeded",
        },
        other => SchemaError::InvalidSchema {
            path: String::from("#"),
            message: format!("{other}"),
        },
    }
}

fn select_root_message(proto: &ProtoSchema, root_name: Option<&str>) -> Result<usize, SchemaError> {
    if proto.messages.is_empty() {
        return Err(SchemaError::invalid(
            "#",
            "proto schema contains no message declarations",
        ));
    }
    if let Some(name) = root_name.map(str::trim).filter(|s| !s.is_empty()) {
        return proto
            .find_message(name)
            .ok_or_else(|| SchemaError::UnresolvedRef {
                uri: String::from(name),
            });
    }
    // Collect nested message indices so default selection prefers top-level messages.
    let mut nested = BTreeSet::new();
    for m in &proto.messages {
        for &ni in &m.nested_messages {
            nested.insert(ni);
        }
    }
    if !proto.package.is_empty() {
        let prefix = format!("{}.", proto.package);
        if let Some(idx) = proto
            .messages
            .iter()
            .enumerate()
            .find(|(i, m)| !nested.contains(i) && m.full_name.starts_with(&prefix))
            .map(|(i, _)| i)
        {
            return Ok(idx);
        }
    }
    if let Some(idx) = (0..proto.messages.len()).find(|i| !nested.contains(i)) {
        return Ok(idx);
    }
    Ok(0)
}

struct ProtoLowerer<'a> {
    proto: &'a ProtoSchema,
    doc: SchemaDoc,
    opts: &'a SchemaLoadOptions,
    msg_nodes: BTreeMap<usize, SchemaNodeId>,
    enum_nodes: BTreeMap<usize, SchemaNodeId>,
    visiting_msgs: BTreeSet<usize>,
}

impl<'a> ProtoLowerer<'a> {
    fn new(proto: &'a ProtoSchema, opts: &'a SchemaLoadOptions) -> Self {
        Self {
            proto,
            doc: SchemaDoc::new(SchemaDialect::Proto),
            opts,
            msg_nodes: BTreeMap::new(),
            enum_nodes: BTreeMap::new(),
            visiting_msgs: BTreeSet::new(),
        }
    }

    fn lower_scalar(&mut self, s: ProtoScalarType) -> Result<SchemaNodeId, SchemaError> {
        self.doc.check_node_budget(self.opts.max_nodes)?;
        match s {
            ProtoScalarType::Bool => self.doc.push_type(SchemaType::BOOL),
            ProtoScalarType::String => self.doc.push_type(SchemaType::STRING),
            ProtoScalarType::Bytes => self.doc.push_bin(
                SchemaType::BINARY,
                BinSpec {
                    min_bytes: 0,
                    max_bytes: None,
                    encoding: BinaryEncoding::Base64,
                },
            ),
            ProtoScalarType::Float | ProtoScalarType::Double => {
                self.doc.push_type(SchemaType::JSON_NUM)
            }
            ProtoScalarType::Int32 | ProtoScalarType::Sint32 | ProtoScalarType::Sfixed32 => {
                self.doc.push_int_range(
                    SchemaType::SEMANTIC_INT,
                    i128::from(i32::MIN),
                    i128::from(i32::MAX),
                )
            }
            ProtoScalarType::Int64 | ProtoScalarType::Sint64 | ProtoScalarType::Sfixed64 => {
                self.doc.push_int_range(
                    SchemaType::SEMANTIC_INT,
                    i128::from(i64::MIN),
                    i128::from(i64::MAX),
                )
            }
            ProtoScalarType::Uint32 | ProtoScalarType::Fixed32 => {
                self.doc
                    .push_int_range(SchemaType::SEMANTIC_INT, 0, i128::from(u32::MAX))
            }
            ProtoScalarType::Uint64 | ProtoScalarType::Fixed64 => {
                self.doc
                    .push_int_range(SchemaType::SEMANTIC_INT, 0, i128::from(u64::MAX))
            }
        }
    }

    fn lower_map_key_schema(
        &mut self,
        key_ty: ProtoScalarType,
    ) -> Result<Option<SchemaNodeId>, SchemaError> {
        let pattern = match key_ty {
            ProtoScalarType::String => return Ok(None),
            ProtoScalarType::Bool => {
                self.doc.check_node_budget(self.opts.max_nodes)?;
                return Ok(Some(self.doc.push_enum(
                    SchemaType::STRING,
                    vec![
                        SchemaLiteral::String(String::from("true")),
                        SchemaLiteral::String(String::from("false")),
                    ],
                )?));
            }
            ProtoScalarType::Int32
            | ProtoScalarType::Int64
            | ProtoScalarType::Sint32
            | ProtoScalarType::Sint64
            | ProtoScalarType::Sfixed32
            | ProtoScalarType::Sfixed64 => "^-?[0-9]+$",
            ProtoScalarType::Uint32
            | ProtoScalarType::Uint64
            | ProtoScalarType::Fixed32
            | ProtoScalarType::Fixed64 => "^[0-9]+$",
            _ => return Ok(None),
        };
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let regex_id =
            self.doc
                .push_regex(normalize_pattern(pattern, RegexDialect::Ecma262, None)?)?;
        Ok(Some(self.doc.push_str(
            SchemaType::STRING,
            StrSpec {
                regex_id: Some(regex_id),
                ..StrSpec::default()
            },
        )?))
    }

    fn lower_enum(&mut self, enum_idx: usize) -> Result<SchemaNodeId, SchemaError> {
        if let Some(&id) = self.enum_nodes.get(&enum_idx) {
            return Ok(id);
        }
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let pe = self
            .proto
            .enums
            .get(enum_idx)
            .ok_or_else(|| SchemaError::invalid("#", "invalid protobuf enum index"))?;
        let lits: Vec<SchemaLiteral> = pe
            .values
            .iter()
            .map(|(n, _)| SchemaLiteral::String(n.clone()))
            .collect();
        let id = self.doc.push_enum(SchemaType::STRING, lits)?;
        let name_sym = self.doc.intern(&pe.name);
        let title_sym = self.doc.intern(&pe.full_name);
        self.doc.meta.insert(
            id,
            NodeMeta {
                title: Some(title_sym),
                name_hint: Some(name_sym),
                ..NodeMeta::default()
            },
        );
        self.enum_nodes.insert(enum_idx, id);
        Ok(id)
    }

    fn lower_field_type(
        &mut self,
        ty: &ProtoFieldType,
        depth: usize,
    ) -> Result<SchemaNodeId, SchemaError> {
        if depth > self.opts.max_depth {
            return Err(SchemaError::LimitExceeded {
                limit: "proto lowering depth exceeded",
            });
        }
        match ty {
            ProtoFieldType::Scalar(s) => self.lower_scalar(*s),
            ProtoFieldType::Enum(idx) => self.lower_enum(*idx),
            ProtoFieldType::Message(idx) => self.lower_message_ref(*idx, depth + 1),
            ProtoFieldType::Map(key_ty, val_ty) => {
                let property_names = self.lower_map_key_schema(*key_ty)?;
                let val_id = self.lower_field_type(val_ty, depth + 1)?;
                self.doc.check_node_budget(self.opts.max_nodes)?;
                self.doc.push_obj(
                    SchemaType::OBJECT,
                    ObjectSpec {
                        property_names,
                        additional_props: Some(val_id),
                        ..ObjectSpec::default()
                    },
                )
            }
            ProtoFieldType::Unresolved(name) => {
                Err(SchemaError::UnresolvedRef { uri: name.clone() })
            }
        }
    }

    fn lower_field(
        &mut self,
        field: &ProtoField,
        depth: usize,
    ) -> Result<SchemaNodeId, SchemaError> {
        let base_id = self.lower_field_type(&field.ty, depth)?;
        let mut field_id = if matches!(field.label, ProtoFieldLabel::Repeated)
            && !matches!(field.ty, ProtoFieldType::Map(_, _))
        {
            self.doc.check_node_budget(self.opts.max_nodes)?;
            self.doc.push_arr(
                SchemaType::ARRAY,
                ArraySpec {
                    items: Some(base_id),
                    ..ArraySpec::default()
                },
                0,
            )?
        } else {
            base_id
        };

        if let Some(ref def) = field.default
            && let Some(lit) = default_to_literal(def)
        {
            // Wrap shared message/enum targets in a StaticRef so we do not mutate their NodeMeta.
            let is_shared = matches!(
                field.ty,
                ProtoFieldType::Message(_) | ProtoFieldType::Enum(_)
            ) && !matches!(field.label, ProtoFieldLabel::Repeated);
            if is_shared {
                self.doc.check_node_budget(self.opts.max_nodes)?;
                field_id = self.doc.push_static_ref(field_id)?;
            }
            let lit_idx = self.doc.push_literal_raw(lit)?;
            self.doc.meta.entry(field_id).or_default().default_literal = Some(lit_idx);
        }
        Ok(field_id)
    }

    fn lower_message_ref(
        &mut self,
        msg_idx: usize,
        depth: usize,
    ) -> Result<SchemaNodeId, SchemaError> {
        if let Some(&existing) = self.msg_nodes.get(&msg_idx) {
            if self.visiting_msgs.contains(&msg_idx) {
                self.doc.check_node_budget(self.opts.max_nodes)?;
                return self.doc.push_static_ref(existing);
            }
            return Ok(existing);
        }
        self.lower_message(msg_idx, depth)
    }

    fn lower_message(&mut self, msg_idx: usize, depth: usize) -> Result<SchemaNodeId, SchemaError> {
        if depth > self.opts.max_depth {
            return Err(SchemaError::LimitExceeded {
                limit: "proto lowering depth exceeded",
            });
        }
        if let Some(&existing) = self.msg_nodes.get(&msg_idx) {
            return Ok(existing);
        }
        self.doc.check_node_budget(self.opts.max_nodes)?;
        let msg = self
            .proto
            .messages
            .get(msg_idx)
            .ok_or_else(|| SchemaError::invalid("#", "invalid protobuf message index"))?;

        // Pre-allocate placeholder slot so recursive message fields resolve to this node.
        let slot = self.doc.push_true()?;
        self.msg_nodes.insert(msg_idx, slot);
        self.visiting_msgs.insert(msg_idx);

        let name_sym = self.doc.intern(&msg.name);
        let title_sym = self.doc.intern(&msg.full_name);

        let mut props = Vec::with_capacity(msg.fields.len());
        let mut required = Vec::new();
        for f in &msg.fields {
            let fname_sym = self.doc.intern(&f.name);
            let fnode = self.lower_field(f, depth + 1)?;
            props.push(PropEntry {
                name: fname_sym,
                schema: fnode,
            });
            if matches!(f.label, ProtoFieldLabel::Required) {
                required.push(fname_sym);
            }
        }

        // Collect multi-field `oneof` groups requiring mutual-exclusion constraints.
        let mut oneof_nodes = Vec::new();
        for oneof in &msg.oneofs {
            if oneof.fields.len() > MAX_ONEOF_EXCLUSION_FIELDS {
                return Err(SchemaError::LimitExceeded {
                    limit: "proto oneof field count exceeded",
                });
            }
            if oneof.fields.len() < 2 {
                continue;
            }
            let syms: Vec<_> = oneof
                .fields
                .iter()
                .filter_map(|&fi| msg.fields.get(fi).map(|f| self.doc.intern(&f.name)))
                .collect();
            if syms.len() < 2 {
                continue;
            }
            let mut branches = Vec::with_capacity(syms.len() + 1);
            // Branch 0: none of the oneof fields are present.
            let false_id = self.doc.push_false()?;
            let none_props: Vec<PropEntry> = syms
                .iter()
                .map(|&name| PropEntry {
                    name,
                    schema: false_id,
                })
                .collect();
            self.doc.check_node_budget(self.opts.max_nodes)?;
            branches.push(self.doc.push_obj(
                SchemaType::OBJECT,
                ObjectSpec {
                    props: none_props,
                    ..ObjectSpec::default()
                },
            )?);
            // Branch i+1: exactly `syms[i]` is present, all other `syms[j]` forbidden.
            for (i, &chosen) in syms.iter().enumerate() {
                let mut forbid = Vec::with_capacity(syms.len() - 1);
                for (j, &other) in syms.iter().enumerate() {
                    if i != j {
                        forbid.push(PropEntry {
                            name: other,
                            schema: false_id,
                        });
                    }
                }
                self.doc.check_node_budget(self.opts.max_nodes)?;
                branches.push(self.doc.push_obj(
                    SchemaType::OBJECT,
                    ObjectSpec {
                        props: forbid,
                        required: vec![chosen],
                        ..ObjectSpec::default()
                    },
                )?);
            }
            self.doc.check_node_budget(self.opts.max_nodes)?;
            oneof_nodes.push(self.doc.push_list_node(
                NodeKind::AnyOf,
                SchemaType::OBJECT,
                &branches,
            )?);
        }

        let false_add = self.doc.push_false()?;
        let obj_spec = ObjectSpec {
            props,
            required,
            additional_props: Some(false_add),
            ..ObjectSpec::default()
        };

        if oneof_nodes.is_empty() {
            self.doc.overwrite_obj(slot, SchemaType::OBJECT, obj_spec)?;
        } else {
            self.doc.check_node_budget(self.opts.max_nodes)?;
            let base_obj = self.doc.push_obj(SchemaType::OBJECT, obj_spec)?;
            let mut all = Vec::with_capacity(1 + oneof_nodes.len());
            all.push(base_obj);
            all.extend(oneof_nodes);
            self.doc
                .overwrite_list_node(slot, NodeKind::AllOf, SchemaType::OBJECT, &all)?;
        }

        self.doc.meta.insert(
            slot,
            NodeMeta {
                title: Some(title_sym),
                name_hint: Some(name_sym),
                ..NodeMeta::default()
            },
        );
        self.visiting_msgs.remove(&msg_idx);
        Ok(slot)
    }
}

fn default_to_literal(def: &ProtoDefaultValue) -> Option<SchemaLiteral> {
    match def {
        ProtoDefaultValue::Bool(b) => Some(SchemaLiteral::Bool(*b)),
        ProtoDefaultValue::Int(i) => Some(SchemaLiteral::Number(Decimal128::from_i64(*i))),
        ProtoDefaultValue::Uint(u) => {
            Some(SchemaLiteral::Number(Decimal128::from_i128(i128::from(*u))))
        }
        ProtoDefaultValue::Float(f) => {
            if !f.is_finite() {
                return None;
            }
            Decimal128::from_str_exact(&format!("{f}")).map(SchemaLiteral::Number)
        }
        ProtoDefaultValue::String(s) => Some(SchemaLiteral::String(s.clone())),
        ProtoDefaultValue::Bytes(b) => Some(SchemaLiteral::Binary(b.clone())),
        ProtoDefaultValue::Enum(e) => Some(SchemaLiteral::String(e.clone())),
    }
}

/// Parses and compiles a `.proto` (proto2/proto3) schema into a compiled [`SchemaDoc`].
pub fn parse_proto_schema(
    src: &[u8],
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<SchemaDoc, SchemaError> {
    let text = core::str::from_utf8(src).map_err(|_| SchemaError::Syntax {
        dialect: SchemaDialect::Proto,
        offset: 0,
        message: String::from(".proto input is not valid UTF-8"),
    })?;
    let mut proto_resolver = SchemaProtoResolver {
        resolver,
        base_uri: opts.base_uri.as_deref(),
    };
    let proto = parse_proto_with_resolver(text, &mut proto_resolver).map_err(map_proto_err)?;
    let root_idx = select_root_message(&proto, opts.root_name.as_deref())?;
    let mut lowerer = ProtoLowerer::new(&proto, opts);
    let root = lowerer.lower_message(root_idx, 0)?;
    lowerer.doc.root = root;
    lowerer.doc.compile()?;
    Ok(lowerer.doc)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::schema::{
        EmptyResolver, MapResolver, ValidateOptions, ValidateScratch, validate_json_bytes,
    };

    fn load(src: &str) -> SchemaDoc {
        parse_proto_schema(
            src.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .expect("parse_proto_schema")
    }

    fn valid(doc: &SchemaDoc, json: &[u8]) -> bool {
        let mut sc = ValidateScratch::new();
        validate_json_bytes(doc, json, &ValidateOptions::default(), &mut sc).valid
    }

    #[test]
    fn proto3_scalars_enum_repeated_map_and_nested() {
        let proto = r#"
            syntax = "proto3";
            package acme.v1;

            enum Role {
                ROLE_UNSPECIFIED = 0;
                ADMIN = 1;
                MEMBER = 2;
            }

            message Address {
                string city = 1;
                uint32 zip = 2;
            }

            message User {
                int32 id = 1;
                string name = 2;
                bool active = 3;
                double score = 4;
                bytes avatar = 5;
                Role role = 6;
                repeated string tags = 7;
                map<string, int64> counters = 8;
                Address address = 9;
            }
        "#;
        let opts = SchemaLoadOptions {
            root_name: Some(String::from("User")),
            ..SchemaLoadOptions::default()
        };
        let doc = parse_proto_schema(proto.as_bytes(), &opts, &EmptyResolver).unwrap();
        assert_eq!(doc.dialect, SchemaDialect::Proto);
        assert!(valid(
            &doc,
            br#"{"id":42,"name":"Ada","active":true,"score":9.5,"avatar":"YWJj","role":"ADMIN","tags":["a","b"],"counters":{"k":100},"address":{"city":"London","zip":12345}}"#
        ));
        assert!(valid(&doc, br#"{}"#));
        // int32 overflow rejected
        assert!(!valid(&doc, br#"{"id":3000000000}"#));
        // uint32 negative rejected
        assert!(!valid(&doc, br#"{"address":{"zip":-1}}"#));
        // invalid enum rejected
        assert!(!valid(&doc, br#"{"role":"UNKNOWN"}"#));
        // invalid base64 bytes rejected
        assert!(!valid(&doc, br#"{"avatar":"not!base64!!!"}"#));
        // wrong map value type rejected
        assert!(!valid(&doc, br#"{"counters":{"k":"oops"}}"#));
    }

    #[test]
    fn proto2_required_optional_and_defaults() {
        let proto = r#"
            syntax = "proto2";
            message Order {
                required int64 id = 1;
                optional string note = 2 [default = "none"];
                optional uint32 qty = 3 [default = 1];
            }
        "#;
        let doc = load(proto);
        assert!(valid(&doc, br#"{"id":1}"#));
        assert!(valid(&doc, br#"{"id":1,"note":"hi","qty":5}"#));
        assert!(!valid(&doc, br#"{"note":"missing id"}"#));
        assert!(!valid(&doc, br#"{"id":1,"qty":-2}"#));
    }

    #[test]
    fn proto3_oneof_enforces_mutual_exclusion() {
        let proto = r#"
            syntax = "proto3";
            message Payment {
                string id = 1;
                oneof method {
                    string card_last4 = 2;
                    string bank_iban = 3;
                }
            }
        "#;
        let doc = load(proto);
        assert!(valid(&doc, br#"{"id":"p1"}"#));
        assert!(valid(&doc, br#"{"id":"p1","card_last4":"4242"}"#));
        assert!(valid(&doc, br#"{"id":"p1","bank_iban":"DE89"}"#));
        assert!(!valid(
            &doc,
            br#"{"id":"p1","card_last4":"4242","bank_iban":"DE89"}"#
        ));
    }

    #[test]
    fn proto_recursive_message_and_imports() {
        let common = r#"
            syntax = "proto3";
            package common;
            message Meta { string trace_id = 1; }
        "#;
        let main_proto = r#"
            syntax = "proto3";
            package tree;
            import "common.proto";
            message Node {
                int32 value = 1;
                Node left = 2;
                Node right = 3;
                common.Meta meta = 4;
            }
        "#;
        let mut resolver = MapResolver::new();
        resolver.insert("common.proto", common.as_bytes());
        let doc = parse_proto_schema(
            main_proto.as_bytes(),
            &SchemaLoadOptions::default(),
            &resolver,
        )
        .unwrap();
        assert!(valid(
            &doc,
            br#"{"value":1,"left":{"value":2,"right":{"value":3}},"meta":{"trace_id":"abc"}}"#
        ));
        assert!(!valid(
            &doc,
            br#"{"value":1,"left":{"value":"not_an_int"}}"#
        ));
    }

    #[test]
    fn proto_oneof_exceeding_limit_returns_limit_exceeded() {
        let mut fields = String::new();
        for i in 1..=33 {
            fields.push_str(&format!("string f{i} = {i};\n"));
        }
        let proto = format!("syntax = \"proto3\"; message Big {{ oneof choice {{ {fields} }} }}");
        let err = parse_proto_schema(
            proto.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap_err();
        assert!(matches!(err, SchemaError::LimitExceeded { .. }), "{err:?}");
    }

    #[test]
    fn proto_map_non_string_keys_enforce_property_names() {
        let proto = r#"
            syntax = "proto3";
            message Maps {
                map<bool, string> flags = 1;
                map<int32, string> signed_m = 2;
                map<uint64, string> unsigned_m = 3;
                map<string, int32> free_m = 4;
            }
        "#;
        let doc = load(proto);
        assert!(valid(
            &doc,
            br#"{"flags":{"true":"yes","false":"no"},"signed_m":{"-5":"a","0":"b","42":"c"},"unsigned_m":{"0":"a","99":"b"},"free_m":{"any-key!":1}}"#
        ));
        assert!(!valid(&doc, br#"{"flags":{"maybe":"x"}}"#));
        assert!(!valid(&doc, br#"{"flags":{"TRUE":"x"}}"#));
        assert!(!valid(&doc, br#"{"signed_m":{"abc":"a"}}"#));
        assert!(!valid(&doc, br#"{"signed_m":{"1.5":"a"}}"#));
        assert!(!valid(&doc, br#"{"unsigned_m":{"-1":"a"}}"#));
        assert!(!valid(&doc, br#"{"unsigned_m":{"abc":"a"}}"#));
    }
}
