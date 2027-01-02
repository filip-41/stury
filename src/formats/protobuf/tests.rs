//! Comprehensive unit tests for `.proto` schema parsing, wire binary codec, adversarial
//! DoS guards, `.textproto` parsing/writing, and lossless CST editing.

use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use super::*;
#[cfg(feature = "cst")]
use crate::model::cst::driver::CstEditDriver;
use crate::model::typed_model::TapeBuilder;
use crate::model::write::{FormatWriter, WriteOptions};
use crate::model::{NodeKind, TreeTape};

fn node_str<'a>(tape: &'a TreeTape<'_>, idx: usize) -> &'a str {
    let n = tape.nodes()[idx];
    core::str::from_utf8(tape.raw_bytes(n).unwrap_or(&[])).unwrap_or("")
}

fn obj_get(tape: &TreeTape<'_>, obj_idx: usize, key: &str) -> Option<usize> {
    let mut found = None;
    let _ = crate::model::write::for_each_obj_pair::<core::convert::Infallible>(
        tape,
        obj_idx,
        |ki, vi| {
            if found.is_none() && node_str(tape, ki) == key {
                found = Some(vi);
            }
            Ok(())
        },
    );
    found
}

fn val_i64(tape: &TreeTape<'_>, idx: usize) -> i64 {
    let n = tape.nodes()[idx];
    assert_eq!(n.kind(), Some(NodeKind::Int));
    n.lo() as i64
}

fn val_u64(tape: &TreeTape<'_>, idx: usize) -> u64 {
    let n = tape.nodes()[idx];
    assert_eq!(n.kind(), Some(NodeKind::Uint));
    n.lo()
}

fn val_bool(tape: &TreeTape<'_>, idx: usize) -> bool {
    match tape.nodes()[idx].kind() {
        Some(NodeKind::True) => true,
        Some(NodeKind::False) => false,
        other => panic!("expected bool, got {other:?}"),
    }
}

fn get_i64(tape: &TreeTape<'_>, obj: usize, key: &str) -> i64 {
    val_i64(tape, obj_get(tape, obj, key).unwrap())
}

fn get_u64(tape: &TreeTape<'_>, obj: usize, key: &str) -> u64 {
    val_u64(tape, obj_get(tape, obj, key).unwrap())
}

fn get_str<'a>(tape: &'a TreeTape<'_>, obj: usize, key: &str) -> &'a str {
    node_str(tape, obj_get(tape, obj, key).unwrap())
}

fn arr_items(tape: &TreeTape<'_>, arr_idx: usize) -> Vec<usize> {
    let nodes = tape.nodes();
    assert_eq!(nodes[arr_idx].kind(), Some(NodeKind::Array));
    let end = arr_idx
        .saturating_add(nodes[arr_idx].n() as usize)
        .min(nodes.len());
    let mut out = Vec::new();
    let mut i = arr_idx + 1;
    while i < end {
        out.push(i);
        i = tape.next_sibling(i);
    }
    out
}

macro_rules! tape_obj {
    (@val $tb:ident, i64($v:expr)) => { $tb.i64($v); };
    (@val $tb:ident, u64($v:expr)) => { $tb.u64($v); };
    (@val $tb:ident, f64($v:expr)) => { $tb.f64($v); };
    (@val $tb:ident, bool($v:expr)) => { $tb.bool($v); };
    (@val $tb:ident, str($v:expr)) => { $tb.str($v); };
    (@val $tb:ident, bytes($v:expr)) => { $tb.bytes($v); };
    (@val $tb:ident, null) => { $tb.null(); };
    (@val $tb:ident, [ $($e:tt($ev:expr)),* $(,)? ]) => {
        $tb.begin_array();
        $( tape_obj!(@val $tb, $e($ev)); )*
        $tb.end_array();
    };
    (@val $tb:ident, { $($k:expr => $kind:tt $(($v:expr))? ),* $(,)? }) => {
        $tb.begin_object();
        $(
            $tb.key($k);
            tape_obj!(@val $tb, $kind $(($v))?);
        )*
        $tb.end_object();
    };
    ($($k:expr => $val:tt $(($v:expr))? ),* $(,)?) => {{
        let mut tb = TapeBuilder::new();
        tb.begin_object();
        $(
            tb.key($k);
            tape_obj!(@val tb, $val $(($v))?);
        )*
        tb.end_object();
        tb.finish().unwrap()
    }};
}

#[cfg(feature = "cst")]
struct CstHarness {
    drv: TextprotoCstAdapter,
    tree: crate::model::cst::tree::CstTree,
}

#[cfg(feature = "cst")]
impl CstHarness {
    fn new(src: &str) -> Self {
        use crate::model::cst::source::SourceBuf;
        let drv = TextprotoCstAdapter::default();
        let tree = drv
            .parse(SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap())
            .unwrap();
        Self { drv, tree }
    }

    fn resolve(
        &mut self,
        path: &[crate::model::cst::driver::EditStep<'_>],
    ) -> crate::model::cst::tree::ChildId {
        let n = self.drv.resolve_path(&mut self.tree, path).unwrap();
        crate::model::cst::tree::ChildId::node(n).unwrap()
    }

    fn root(&self) -> crate::model::cst::tree::ChildId {
        let n = self.drv.root_value_node(&self.tree).unwrap();
        crate::model::cst::tree::ChildId::node(n).unwrap()
    }

    fn render(&self) -> String {
        String::from_utf8(self.tree.render()).unwrap()
    }
}

#[test]
fn proto3_schema_full_features_and_imports() {
    let common = r#"
        syntax = "proto3";
        package common;
        enum Status {
            STATUS_UNKNOWN = 0;
            STATUS_ACTIVE = 1;
            STATUS_DISABLED = 2;
        }
        message Meta {
            string trace_id = 1 [json_name = "traceId"];
        }
    "#;
    let main = r#"
        syntax = "proto3";
        package app;
        import "common.proto";

        // User record
        message User {
            reserved 99, 100 to 105;
            reserved "legacy_name";

            int32 id = 1;
            string name = 2;
            common.Status status = 3;
            repeated int32 scores = 4 [packed = true];
            map<string, string> labels = 5;
            oneof contact {
                string email = 6;
                string phone = 7;
            }
            message Address {
                string city = 1;
                string zip = 2;
            }
            Address addr = 8;
            common.Meta meta = 9;
        }
    "#;
    let mut resolver = MapProtoResolver::new();
    resolver.insert("common.proto", common);
    let schema = parse_proto(main, Some(("<root>", &mut resolver))).unwrap();
    assert_eq!(schema.syntax, ProtoSyntax::Proto3);
    assert_eq!(schema.package, "app");
    let u = &schema.messages[schema.find_message("User").unwrap()];
    assert_eq!(u.full_name, "app.User");
    assert_eq!(u.oneofs.len(), 1);
    assert_eq!(u.oneofs[0].name, "contact");
    assert_eq!(u.oneofs[0].fields.len(), 2);
    assert_eq!(u.nested_messages.len(), 1);
    assert_eq!(u.reserved_numbers, vec![(99, 99), (100, 105)]);
    assert_eq!(u.reserved_names, vec!["legacy_name"]);
    assert!(matches!(
        u.field_by_name("meta").unwrap().ty,
        ProtoFieldType::Message(_)
    ));
    assert!(matches!(
        u.field_by_name("status").unwrap().ty,
        ProtoFieldType::Enum(_)
    ));
}

#[test]
fn proto2_defaults_required_packed_and_malformed_rejection() {
    let p2 = r#"
        syntax = "proto2";
        package p2;
        message Item {
            required int32 id = 1;
            optional string label = 2 [default = "hello"];
            optional bool flag = 3 [default = true];
            repeated uint32 nums = 4 [packed = true];
        }
    "#;
    let schema = parse_proto(p2, None).unwrap();
    assert_eq!(schema.syntax, ProtoSyntax::Proto2);
    let item = &schema.messages[schema.find_message("p2.Item").unwrap()];
    assert_eq!(
        item.field_by_number(1).unwrap().label,
        ProtoFieldLabel::Required
    );
    assert_eq!(
        item.field_by_number(2).unwrap().default,
        Some(ProtoDefaultValue::String("hello".into()))
    );
    assert!(item.field_by_number(4).unwrap().is_packed_default());

    let opts = ProtobufOptions {
        emit_defaults: true,
        ..Default::default()
    };
    let tape = parse_wire_typed(&[0x08, 0x01], &schema, "Item", opts).unwrap();
    assert_eq!(get_str(&tape, 0, "label"), "hello");
    assert!(val_bool(&tape, obj_get(&tape, 0, "flag").unwrap()));
    assert!(parse_wire_typed(&[], &schema, "Item", opts).is_err());

    for bad in [
        "message M { reserved 5; int32 a = 5; }",
        "message M { reserved \"x\"; int32 x = 1; }",
        "message M { int32 a = 1; int32 b = 1; }",
        "message M { int32 a = 0; }",
        "message M { int32 a = 19000; }",
        "syntax = \"proto3\"; message M { required int32 a = 1; }",
        "import \"missing.proto\";",
        "syntax = \"proto3\"; message M { map<float, string> m = 1; }",
    ] {
        assert!(parse_proto(bad, None).is_err(), "expected error for: {bad}");
    }
    let mut cyc = MapProtoResolver::new();
    cyc.insert("a.proto", "import \"b.proto\";");
    cyc.insert("b.proto", "import \"a.proto\";");
    assert!(parse_proto("import \"a.proto\";", Some(("<root>", &mut cyc))).is_err());
}

#[test]
fn typed_wire_roundtrip_all_scalar_types_packed_oneof_map_and_unknown() {
    let proto = r#"
        syntax = "proto3";
        enum Color {
            RED = 0;
            GREEN = 1;
            BLUE = 2;
        }
        message Sub {
            string note = 1;
            int32 count = 2;
        }
        message AllTypes {
            int32 i32 = 1;
            int64 i64 = 2;
            uint32 u32 = 3;
            uint64 u64 = 4;
            sint32 s32 = 5;
            sint64 s64 = 6;
            fixed32 f32 = 7;
            fixed64 f64 = 8;
            sfixed32 sf32 = 9;
            sfixed64 sf64 = 10;
            float flt = 11;
            double dbl = 12;
            bool b = 13;
            string s = 14;
            bytes raw = 15;
            Color color = 16;
            repeated sint32 packed_s = 17;
            Sub sub = 18;
            map<string, int32> scores = 19;
            oneof choice {
                string alpha = 20;
                int32 beta = 21;
            }
        }
    "#;
    let schema = parse_proto(proto, None).unwrap();
    let input_tape = tape_obj!(
        "i32" => i64(-42),
        "i64" => i64(-1_000_000_000_000),
        "u32" => u64(42),
        "u64" => u64(u64::MAX - 5),
        "s32" => i64(-12345),
        "s64" => i64(-987_654_321_000),
        "f32" => u64(777),
        "f64" => u64(888888),
        "sf32" => i64(-999),
        "sf64" => i64(-123456789),
        "flt" => f64(1.5),
        "dbl" => f64(3.25),
        "b" => bool(true),
        "s" => str("hello world"),
        "raw" => bytes(&[0x00, 0xFF, 0x10]),
        "color" => str("BLUE"),
        "packed_s" => [i64(-1), i64(0), i64(2), i64(-100)],
        "sub" => { "note" => str("nested"), "count" => i64(7) },
        "scores" => { "alice" => i64(10), "bob" => i64(20) },
        "beta" => i64(55),
    );

    let mut wire = encode_wire_typed(
        &input_tape,
        &schema,
        "AllTypes",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    wire.extend_from_slice(&[0x98, 0x06, 123]);
    validate_wire(&wire, crate::formats::protobuf::ProtobufOptions::default()).unwrap();

    let decoded = parse_wire_typed(
        &wire,
        &schema,
        "AllTypes",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(get_i64(&decoded, 0, "i32"), -42);
    assert_eq!(get_i64(&decoded, 0, "i64"), -1_000_000_000_000);
    assert_eq!(get_u64(&decoded, 0, "u32"), 42);
    assert_eq!(get_u64(&decoded, 0, "u64"), u64::MAX - 5);
    assert_eq!(get_i64(&decoded, 0, "s32"), -12345);
    assert_eq!(get_i64(&decoded, 0, "s64"), -987_654_321_000);
    assert_eq!(get_i64(&decoded, 0, "sf32"), -999);
    assert_eq!(get_i64(&decoded, 0, "sf64"), -123456789);
    assert_eq!(get_str(&decoded, 0, "color"), "BLUE");
    assert_eq!(
        arr_items(&decoded, obj_get(&decoded, 0, "packed_s").unwrap())
            .into_iter()
            .map(|i| val_i64(&decoded, i))
            .collect::<Vec<_>>(),
        vec![-1, 0, 2, -100]
    );
    let sub = obj_get(&decoded, 0, "sub").unwrap();
    assert_eq!(get_str(&decoded, sub, "note"), "nested");
    assert_eq!(get_i64(&decoded, sub, "count"), 7);
    let scores = obj_get(&decoded, 0, "scores").unwrap();
    assert_eq!(get_i64(&decoded, scores, "alice"), 10);
    assert_eq!(get_i64(&decoded, scores, "bob"), 20);
    assert_eq!(get_i64(&decoded, 0, "beta"), 55);
    assert_eq!(get_i64(&decoded, 0, "99"), 123);

    // Singular message merging: encode field 18 twice with {note:"a"} then {count:9}
    let t1 = tape_obj!("sub" => { "note" => str("a") });
    let t2 = tape_obj!("sub" => { "count" => i64(9) });
    let mut merged_wire = encode_wire_typed(
        &t1,
        &schema,
        "AllTypes",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    merged_wire.extend_from_slice(
        &encode_wire_typed(
            &t2,
            &schema,
            "AllTypes",
            crate::formats::protobuf::ProtobufOptions::default(),
        )
        .unwrap(),
    );
    let merged = parse_wire_typed(
        &merged_wire,
        &schema,
        "AllTypes",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let msub = obj_get(&merged, 0, "sub").unwrap();
    assert_eq!(get_str(&merged, msub, "note"), "a");
    assert_eq!(get_i64(&merged, msub, "count"), 9);
}

#[test]
fn schemaless_wire_roundtrip_and_adversarial_dos_guards() {
    let input = tape_obj!(
        "1" => i64(42),
        "2" => str("hello"),
        "3" => { "1" => i64(7) },
        "4" => [i64(10), i64(20)],
    );
    let wire = encode_wire_schemaless(&input, crate::formats::protobuf::ProtobufOptions::default())
        .unwrap();
    validate_wire(&wire, crate::formats::protobuf::ProtobufOptions::default()).unwrap();
    let back = parse_wire(&wire, crate::formats::protobuf::ProtobufOptions::default()).unwrap();
    assert_eq!(get_i64(&back, 0, "1"), 42);
    assert_eq!(get_str(&back, 0, "2"), "hello");
    assert_eq!(
        arr_items(&back, obj_get(&back, 0, "4").unwrap())
            .into_iter()
            .map(|i| val_i64(&back, i))
            .collect::<Vec<_>>(),
        vec![10, 20]
    );

    let bad_wire: &[&[u8]] = &[
        &[0x08, 0x80], // truncated varint
        &[
            0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01,
        ], // >10B varint
        &[
            0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02,
        ], // 10th byte overflow
        &[0x0E],       // wire type 6
        &[0x0F],       // wire type 7
        &[0x00, 0x01], // field number 0
        &[0x12, 0x10, b'a', b'b'], // len > remaining
        &[0x12, 0x80, 0x80, 0x80, 0x80, 0x04], // huge scalar len
        &[0x0D, 0x01, 0x02], // truncated fixed32
        &[0x09, 0x01, 0x02, 0x03, 0x04], // truncated fixed64
        &[0x0B, 0x08, 0x01], // unclosed group
    ];
    for case in bad_wire {
        assert!(
            validate_wire(case, crate::formats::protobuf::ProtobufOptions::default()).is_err(),
            "expected error for {case:x?}"
        );
    }

    let mut deep = vec![0x0B; 20];
    deep.resize(40, 0x0C);
    assert!(
        validate_wire(
            &deep,
            ProtobufOptions {
                max_depth: 5,
                ..Default::default()
            }
        )
        .is_err()
    );
    assert!(
        validate_wire(
            &[0x08, 0x01, 0x10, 0x02, 0x18, 0x03],
            ProtobufOptions {
                max_nodes: 2,
                ..Default::default()
            }
        )
        .is_err()
    );
}

#[test]
fn textproto_parse_write_sort_keys_and_syntax_features() {
    let src = r#"
        # Top comment
        name: "hello "
              "world\n\t\x41\102\u0043\U0001F600"
        single: 'it\'s ok'
        flag: true
        neg: -42
        hex: 0xff
        oct: 077
        flt: 1.5f
        pos_inf: inf
        neg_inf: -inf
        nan_v: nan
        enum_val: FOO_BAR
        tag: "a"
        tag: "b"
        nums: [1, 2, 3]
        nested {
          inner: 10
        }
        angle <
          x: 20
        >
    "#;
    let tape = parse_textproto(
        src.as_bytes(),
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(get_str(&tape, 0, "name"), "hello world\n\tABC😀");
    assert_eq!(get_str(&tape, 0, "single"), "it's ok");
    assert!(val_bool(&tape, obj_get(&tape, 0, "flag").unwrap()));
    assert_eq!(get_i64(&tape, 0, "neg"), -42);
    assert_eq!(get_i64(&tape, 0, "hex"), 255);
    assert_eq!(get_i64(&tape, 0, "oct"), 63);
    assert_eq!(get_str(&tape, 0, "enum_val"), "FOO_BAR");
    assert_eq!(
        arr_items(&tape, obj_get(&tape, 0, "tag").unwrap())
            .into_iter()
            .map(|i| node_str(&tape, i))
            .collect::<Vec<_>>(),
        vec!["a", "b"]
    );
    assert_eq!(
        arr_items(&tape, obj_get(&tape, 0, "nums").unwrap())
            .into_iter()
            .map(|i| val_i64(&tape, i))
            .collect::<Vec<_>>(),
        vec![1, 2, 3]
    );
    let nested = obj_get(&tape, 0, "nested").unwrap();
    assert_eq!(get_i64(&tape, nested, "inner"), 10);
    let angle = obj_get(&tape, 0, "angle").unwrap();
    assert_eq!(get_i64(&tape, angle, "x"), 20);
    assert!(
        tape.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Float))
    );

    let t2 = tape_obj!(
        "z" => i64(1),
        "a" => str("hi"),
        "m" => { "y" => bool(true), "x" => i64(2) },
    );
    let mut w = TextprotoWriter::new(WriteOptions {
        sort_keys: true,
        indent: 2,
        ..Default::default()
    });
    let mut out = Vec::new();
    w.write_tree(&t2, None, &mut out).unwrap();
    w.finish(&mut out).unwrap();
    let rendered = String::from_utf8(out).unwrap();
    assert_eq!(rendered, "a: \"hi\"\nm {\n  x: 2\n  y: true\n}\nz: 1\n");
    validate_textproto(
        rendered.as_bytes(),
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
}

#[cfg(feature = "cst")]
#[test]
fn textproto_cst_lossless_roundtrip_and_edits() {
    use crate::model::cst::driver::{EditStep, InsertSpec, Position, ValueSpec};
    use crate::model::cst::trivia::CommentPolicy;

    let orig = "# header comment\nname: \"alice\" # inline\nitem <\n  count: 1\n  # keep me\n  label: 'old'\n>\n";
    let mut h = CstHarness::new(orig);
    assert_eq!(h.render(), orig);

    let label = h.resolve(&[EditStep::Key("item"), EditStep::Key("label")]);
    h.drv
        .set(&mut h.tree, label, ValueSpec::String("new".into()))
        .unwrap();
    let after_set = h.render();
    for want in [
        "# header comment",
        "# inline",
        "# keep me",
        "label: 'new'",
        "item <",
    ] {
        assert!(after_set.contains(want), "{after_set}");
    }

    let root = h.root();
    h.drv
        .insert(
            &mut h.tree,
            root,
            Position::Last,
            InsertSpec::Member {
                key: "extra".into(),
                value: ValueSpec::Int(42),
            },
        )
        .unwrap();
    assert!(h.render().contains("extra: 42"));

    let name_n = h.resolve(&[EditStep::Key("name")]);
    h.drv.rename(&mut h.tree, name_n, "user_name").unwrap();
    assert!(h.render().contains("user_name: \"alice\" # inline"));

    let extra_n = h.resolve(&[EditStep::Key("extra")]);
    h.drv
        .delete(&mut h.tree, extra_n, CommentPolicy::PreserveDetached)
        .unwrap();
    let after_del = h.render();
    assert!(!after_del.contains("extra:"), "{after_del}");
    assert!(after_del.contains("# header comment"), "{after_del}");
    assert!(after_del.contains("# keep me"), "{after_del}");
}

#[test]
fn proto_wire_textproto_and_cst_edge_guards() {
    // 1. Deeply nested .proto fails cleanly instead of overflowing stack.
    let mut deep_proto = String::from("syntax = \"proto3\"; ");
    for i in 0..80 {
        deep_proto.push_str(&alloc::format!("message M{i} {{ "));
    }
    for _ in 0..80 {
        deep_proto.push('}');
    }
    assert!(matches!(
        parse_proto(&deep_proto, None),
        Err(ProtobufError::DepthExceeded(_))
    ));

    // 2. Proto conformance rejects invalid identifiers, octal, proto2 bare fields, proto3 defaults/enum!=0.
    for bad in [
        "syntax = \"proto3\"; message foo.bar {}",
        "syntax = \"proto3\"; message M { int32 a.b = 1; }",
        "syntax = \"proto2\"; message M { int32 a = 1; }",
        "syntax = \"proto3\"; enum E { A = 1; }",
        "syntax = \"proto3\"; message M { int32 a = 1 [default = 5]; }",
        "syntax = \"proto3\"; message M { int32 a = 08; }",
        "syntax = \"proto3\"; message M { int32 a = 1; int32 a = 2; }",
        "syntax = \"proto3\"; enum E { A = 0; } enum E { B = 0; }",
    ] {
        assert!(parse_proto(bad, None).is_err(), "expected error for: {bad}");
    }
    assert!(
        parse_proto(
            "syntax = \"proto2\"; message M { optional float f = 1 [default = 1.5e-3]; }",
            None
        )
        .is_ok()
    );

    // 3. Recursive merge_typed_msg + oneof exclusivity.
    let ms = parse_proto(
        r#"
        syntax = "proto3";
        message Inner { string a = 1; string b = 2; }
        message Outer {
            Inner inner = 1;
            oneof pick { string x = 2; int32 y = 3; }
        }
    "#,
        None,
    )
    .unwrap();
    let b1 = tape_obj!("inner" => { "a" => str("one") }, "x" => str("first"));
    let b2 = tape_obj!("inner" => { "b" => str("two") }, "y" => i64(9));
    let mut wire = encode_wire_typed(
        &b1,
        &ms,
        "Outer",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    wire.extend_from_slice(
        &encode_wire_typed(
            &b2,
            &ms,
            "Outer",
            crate::formats::protobuf::ProtobufOptions::default(),
        )
        .unwrap(),
    );
    let decoded = parse_wire_typed(
        &wire,
        &ms,
        "Outer",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let inner = obj_get(&decoded, 0, "inner").unwrap();
    assert_eq!(get_str(&decoded, inner, "a"), "one");
    assert_eq!(get_str(&decoded, inner, "b"), "two");
    assert!(
        obj_get(&decoded, 0, "x").is_none(),
        "oneof sibling must be cleared"
    );
    assert_eq!(get_i64(&decoded, 0, "y"), 9);

    // 4. Colliding WIRE_END_GROUP returns InvalidGroup, and WIRE_START_GROUP in map entry skips cleanly.
    let coll_proto = parse_proto("syntax = \"proto3\"; message M { int32 f = 1; }", None).unwrap();
    assert!(matches!(
        parse_wire_typed(
            &[0x0C],
            &coll_proto,
            "M",
            crate::formats::protobuf::ProtobufOptions::default()
        ),
        Err(ProtobufError::InvalidGroup(_))
    ));
    let map_proto = parse_proto(
        "syntax = \"proto3\"; message M { map<string, int32> m = 1; }",
        None,
    )
    .unwrap();
    let entry: &[u8] = &[0x0A, 1, b'k', 0x1B, 0x08, 0x01, 0x1C, 0x10, 7];
    let mut mwire = vec![0x0A, entry.len() as u8];
    mwire.extend_from_slice(entry);
    let mt = parse_wire_typed(
        &mwire,
        &map_proto,
        "M",
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let mm = obj_get(&mt, 0, "m").unwrap();
    assert_eq!(get_i64(&mt, mm, "k"), 7);

    // 5. Schemaless max_nodes propagates through nested WIRE_LEN payloads.
    let nested_wire = [0x12, 0x04, 0x08, 0x01, 0x10, 0x02];
    assert!(matches!(
        parse_wire(
            &nested_wire,
            ProtobufOptions {
                max_nodes: 2,
                ..Default::default()
            }
        ),
        Err(ProtobufError::LimitExceeded(_, _))
    ));

    // 6. Non-UTF-8 bytes roundtrip in textproto + nested list & bad octal rejection.
    let bt = parse_textproto(
        br#"raw: "\xff\x00\xfe""#,
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let rv = obj_get(&bt, 0, "raw").unwrap();
    assert_eq!(bt.nodes()[rv].kind(), Some(NodeKind::Bytes));
    assert_eq!(
        bt.raw_bytes(bt.nodes()[rv]),
        Some(&[0xFFu8, 0x00, 0xFE][..])
    );
    assert!(
        parse_textproto(
            b"a: [[1, 2]]",
            crate::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );
    assert!(
        parse_textproto(
            b"a: 08",
            crate::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );

    // 7. TextprotoWriter rejects injectable keys and null inside arrays.
    let mut w = TextprotoWriter::new(WriteOptions::default());
    let mut out = Vec::new();
    let bad_k = tape_obj!("x: 1\nadmin" => i64(1));
    assert!(w.write_tree(&bad_k, None, &mut out).is_err());
    let mut bad_null_arr = TapeBuilder::new();
    bad_null_arr.begin_object();
    bad_null_arr.key("a");
    bad_null_arr.begin_array();
    bad_null_arr.i64(1);
    bad_null_arr.null();
    bad_null_arr.end_array();
    bad_null_arr.end_object();
    assert!(
        w.write_tree(&bad_null_arr.finish().unwrap(), None, &mut out)
            .is_err()
    );
}

#[cfg(feature = "cst")]
#[test]
fn textproto_cst_facts_provenance_injection_and_structural_edits() {
    use crate::model::cst::driver::{EditStep, InsertSpec, Position, ValueSpec};
    use crate::model::cst::trivia::CommentPolicy;

    let mut h = CstHarness::new("# banner\na: 1 # inline\nb: 2\nnums: [1, 2]\n");
    let (tape, facts, prov) = h.drv.project_tape(&h.tree).unwrap();
    assert!(
        facts.is_some_and(|f| !f.is_empty()),
        "expected comment facts"
    );
    assert_eq!(
        prov.len(),
        tape.nodes().len(),
        "TapeProvenance must align 1:1 with tape.nodes()"
    );

    // ValueSpec::Raw rejects field injection, comments, and multi-token strings.
    let a = h.resolve(&[EditStep::Key("a")]);
    for bad in ["1\ninjected: 2", "1 # c", "\"a\" \"b\""] {
        assert!(
            h.drv
                .set(&mut h.tree, a, ValueSpec::Raw(bad.into()))
                .is_err()
        );
    }

    // set scalar -> object preserves trailing inline comment.
    h.drv
        .set(
            &mut h.tree,
            a,
            ValueSpec::Object(vec![("x".into(), ValueSpec::Int(9))]),
        )
        .unwrap();
    assert!(h.render().contains("# inline"));

    // Array insert & delete keep valid comma separators (no dangling comma).
    let nums = h.resolve(&[EditStep::Key("nums")]);
    h.drv
        .insert(
            &mut h.tree,
            nums,
            Position::Last,
            InsertSpec::Item(ValueSpec::Int(3)),
        )
        .unwrap();
    assert!(h.render().contains("[1, 2, 3]"));
    let last_it = h.resolve(&[EditStep::Key("nums"), EditStep::Index(2)]);
    h.drv
        .delete(&mut h.tree, last_it, CommentPolicy::PreserveDetached)
        .unwrap();
    assert!(h.render().contains("[1, 2]"));

    // Reorder array & root object maintain separators.
    h.drv.reorder(&mut h.tree, nums, &[1, 0]).unwrap();
    let after_reord = h.render();
    assert!(after_reord.contains("[2, 1]"), "{after_reord}");
    validate_textproto(
        after_reord.as_bytes(),
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();

    // move_node rejects cycle and mismatched container/item kind.
    let a_obj = h.resolve(&[EditStep::Key("a")]);
    assert!(
        h.drv
            .move_node(
                &mut h.tree,
                a_obj,
                a_obj,
                Position::Last,
                CommentPolicy::PreserveDetached
            )
            .is_err()
    );
    let b_val = h.resolve(&[EditStep::Key("b")]);
    assert!(
        h.drv
            .move_node(
                &mut h.tree,
                b_val,
                nums,
                Position::Last,
                CommentPolicy::PreserveDetached
            )
            .is_err()
    );

    // delete with PreserveDetached keeps detached comment.
    let mut h2 = CstHarness::new("# detached\n\n# attached\nx: 1\ny: 2\n");
    let x_n = h2.resolve(&[EditStep::Key("x")]);
    h2.drv
        .delete(&mut h2.tree, x_n, CommentPolicy::PreserveDetached)
        .unwrap();
    let r2 = h2.render();
    assert!(
        r2.contains("# detached") && !r2.contains("# attached") && r2.contains("y: 2"),
        "{r2}"
    );
}

#[cfg(feature = "cst")]
#[test]
fn cst_move_node_same_array_forward_and_object_without_trailing_nl() {
    use crate::model::cst::driver::{EditStep, Position};
    use crate::model::cst::trivia::CommentPolicy;

    let mut arr = CstHarness::new("nums: [1, 2, 3]\n");
    let nums = arr.resolve(&[EditStep::Key("nums")]);
    let first = arr.resolve(&[EditStep::Key("nums"), EditStep::Index(0)]);
    arr.drv
        .move_node(
            &mut arr.tree,
            first,
            nums,
            Position::Last,
            CommentPolicy::PreserveDetached,
        )
        .unwrap();
    let rendered = arr.render();
    assert_eq!(rendered, "nums: [2, 3, 1]\n");
    validate_textproto(
        rendered.as_bytes(),
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();

    // Moving first object member after second member without trailing newline must insert '\n'.
    let mut obj = CstHarness::new("a: 1\nb: 2");
    let root = obj.root();
    let a = obj.resolve(&[EditStep::Key("a")]);
    obj.drv
        .move_node(
            &mut obj.tree,
            a,
            root,
            Position::Last,
            CommentPolicy::PreserveDetached,
        )
        .unwrap();
    let rendered_obj = obj.render();
    assert_eq!(rendered_obj, "b: 2\na: 1\n");
    validate_textproto(
        rendered_obj.as_bytes(),
        crate::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
}

#[test]
fn proto2_required_split_nested_message_and_encode_check() {
    let schema = parse_proto(
        r#"
        syntax = "proto2";
        message Sub { required int32 x = 1; }
        message Outer { required Sub sub = 1; }
        "#,
        None,
    )
    .unwrap();

    for bytes in [
        &[0x0A, 0x00, 0x0A, 0x02, 0x08, 0x01][..],
        &[0x0A, 0x02, 0x08, 0x01, 0x0A, 0x00][..],
    ] {
        let tape = parse_wire_typed(
            bytes,
            &schema,
            "Outer",
            crate::formats::protobuf::ProtobufOptions::default(),
        )
        .unwrap();
        let sub = obj_get(&tape, 0, "sub").unwrap();
        assert_eq!(get_i64(&tape, sub, "x"), 1);
    }

    assert!(
        parse_wire_typed(
            &[0x0A, 0x00],
            &schema,
            "Outer",
            crate::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );
    assert!(
        encode_wire_typed(
            &tape_obj!("sub" => {}),
            &schema,
            "Outer",
            crate::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );
    assert!(
        encode_wire_typed(
            &tape_obj!(),
            &schema,
            "Outer",
            crate::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );
}

#[test]
fn textproto_writer_rejects_nested_arrays() {
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("a");
    tb.begin_array();
    tb.begin_array();
    tb.i64(2);
    tb.i64(3);
    tb.end_array();
    tb.end_array();
    tb.end_object();
    let tape = tb.finish().unwrap();
    let mut w = TextprotoWriter::new(WriteOptions::default());
    assert!(w.write_tree(&tape, None, &mut Vec::new()).is_err());
}

#[test]
fn protobuf_editions_2023_and_2024_features_and_presence() {
    let ed2023 = parse_proto(
        r#"
        edition = "2023";
        package demo;
        option features.repeated_field_encoding = EXPANDED;

        enum ClosedKind {
            option features.enum_type = CLOSED;
            FIRST = 1;
            SECOND = 2;
        }

        message Item {
            int32 explicit_def = 1 [default = 7];
            int32 implicit_field = 2 [features.field_presence = IMPLICIT];
            int32 legacy_req = 3 [features.field_presence = LEGACY_REQUIRED];
            repeated int32 nums = 4;
            repeated int32 packed_nums = 5 [features.repeated_field_encoding = PACKED];
            ClosedKind kind = 6;
        }
        "#,
        None,
    )
    .unwrap();
    let msg = &ed2023.messages[ed2023.find_message("Item").unwrap()];
    assert!(
        msg.field_by_name("explicit_def")
            .unwrap()
            .has_explicit_presence()
    );
    assert!(msg.field_by_name("explicit_def").unwrap().default.is_some());
    assert!(
        !msg.field_by_name("implicit_field")
            .unwrap()
            .has_explicit_presence()
    );
    assert_eq!(
        msg.field_by_name("legacy_req").unwrap().label,
        ProtoFieldLabel::Required
    );
    assert!(!msg.field_by_name("nums").unwrap().is_packed_default());
    assert!(
        msg.field_by_name("packed_nums")
            .unwrap()
            .is_packed_default()
    );

    // Edition 2024 export/local visibility modifiers + DELIMITED on scalars stays false + custom feature value.
    let ed2024 = parse_proto(
        r#"
        edition = "2024";
        option features.message_encoding = DELIMITED;
        option features.(custom.ext) = "ok";
        export message PublicMsg {
            local enum Inner {
                INNER_UNSPECIFIED = 0;
            }
            message Child { int32 v = 1; }
            Inner kind = 1;
            int32 scalar_num = 2 [features.field_presence = IMPLICIT];
            Child sub = 3;
        }
        "#,
        None,
    )
    .unwrap();
    let pmsg = &ed2024.messages[ed2024.find_message("PublicMsg").unwrap()];
    assert!(!pmsg.field_by_name("scalar_num").unwrap().is_group);
    assert!(
        !pmsg
            .field_by_name("scalar_num")
            .unwrap()
            .has_explicit_presence()
    );
    assert!(pmsg.field_by_name("sub").unwrap().is_group);

    // Invalid edition options and legacy keywords are rejected.
    assert!(
        parse_proto(
            r#"edition = "2023"; message M { optional int32 x = 1; }"#,
            None
        )
        .is_err()
    );
    assert!(
        parse_proto(r#"edition = "2023"; message M { int32 x = 1 [features.field_presence = IMPLICIT, default = 1]; }"#, None)
        .is_err()
    );
}
