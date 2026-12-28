//! Comprehensive unit tests for `.proto` schema parsing, wire binary codec, adversarial
//! DoS guards, `.textproto` parsing/writing, and lossless CST editing.

use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use super::*;
use crate::model::typed_model::TapeBuilder;
use crate::model::write::{FormatWriter, WriteOptions};
use crate::model::{NodeKind, TreeTape};

fn node_str<'a>(tape: &'a TreeTape<'_>, idx: usize) -> &'a str {
    let n = tape.nodes()[idx];
    core::str::from_utf8(tape.raw_bytes(n).unwrap_or(&[])).unwrap_or("")
}

fn obj_get(tape: &TreeTape<'_>, obj_idx: usize, key: &str) -> Option<usize> {
    let nodes = tape.nodes();
    let end = obj_idx
        .saturating_add(nodes[obj_idx].n() as usize)
        .min(nodes.len());
    let mut ki = obj_idx + 1;
    while ki < end {
        let vi = tape.next_sibling(ki);
        if vi >= end {
            break;
        }
        if node_str(tape, ki) == key {
            return Some(vi);
        }
        ki = tape.next_sibling(vi);
    }
    None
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
    let schema = parse_proto_with_resolver(main, &mut resolver).unwrap();
    assert_eq!(schema.syntax, ProtoSyntax::Proto3);
    assert_eq!(schema.package, "app");
    let u_idx = schema.find_message("User").unwrap();
    let u = &schema.messages[u_idx];
    assert_eq!(u.full_name, "app.User");
    assert_eq!(u.oneofs.len(), 1);
    assert_eq!(u.oneofs[0].name, "contact");
    assert_eq!(u.oneofs[0].fields.len(), 2);
    assert_eq!(u.nested_messages.len(), 1);
    assert_eq!(u.reserved_numbers, vec![(99, 99), (100, 105)]);
    assert_eq!(u.reserved_names, vec!["legacy_name"]);
    let meta_f = u.field_by_name("meta").unwrap();
    assert!(matches!(meta_f.ty, ProtoFieldType::Message(_)));
    let st_f = u.field_by_name("status").unwrap();
    assert!(matches!(st_f.ty, ProtoFieldType::Enum(_)));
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
    let schema = parse_proto(p2).unwrap();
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

    // Emit defaults on message containing required field `id`.
    let opts = ProtobufOptions {
        emit_defaults: true,
        ..Default::default()
    };
    let tape = parse_wire_typed_with_options(&[0x08, 0x01], &schema, "Item", opts).unwrap();
    assert_eq!(
        node_str(&tape, obj_get(&tape, 0, "label").unwrap()),
        "hello"
    );
    assert!(val_bool(&tape, obj_get(&tape, 0, "flag").unwrap()));
    // Missing proto2 required field must error.
    assert!(parse_wire_typed_with_options(&[], &schema, "Item", opts).is_err());

    // Reject reserved field number reuse, duplicate field numbers, missing import, cycles, proto3 required
    assert!(parse_proto("message M { reserved 5; int32 a = 5; }").is_err());
    assert!(parse_proto("message M { reserved \"x\"; int32 x = 1; }").is_err());
    assert!(parse_proto("message M { int32 a = 1; int32 b = 1; }").is_err());
    assert!(parse_proto("message M { int32 a = 0; }").is_err());
    assert!(parse_proto("message M { int32 a = 19000; }").is_err());
    assert!(parse_proto("syntax = \"proto3\"; message M { required int32 a = 1; }").is_err());
    assert!(parse_proto("import \"missing.proto\";").is_err());
    let mut cyc = MapProtoResolver::new();
    cyc.insert("a.proto", "import \"b.proto\";");
    cyc.insert("b.proto", "import \"a.proto\";");
    assert!(parse_proto_with_resolver("import \"a.proto\";", &mut cyc).is_err());
    assert!(parse_proto("syntax = \"proto3\"; message M { map<float, string> m = 1; }").is_err());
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
    let schema = parse_proto(proto).unwrap();
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("i32");
    tb.i64(-42);
    tb.key("i64");
    tb.i64(-1_000_000_000_000);
    tb.key("u32");
    tb.u64(42);
    tb.key("u64");
    tb.u64(u64::MAX - 5);
    tb.key("s32");
    tb.i64(-12345);
    tb.key("s64");
    tb.i64(-987_654_321_000);
    tb.key("f32");
    tb.u64(777);
    tb.key("f64");
    tb.u64(888888);
    tb.key("sf32");
    tb.i64(-999);
    tb.key("sf64");
    tb.i64(-123456789);
    tb.key("flt");
    tb.f64(1.5);
    tb.key("dbl");
    tb.f64(3.25);
    tb.key("b");
    tb.bool(true);
    tb.key("s");
    tb.str("hello world");
    tb.key("raw");
    tb.bytes(&[0x00, 0xFF, 0x10]);
    tb.key("color");
    tb.str("BLUE");
    tb.key("packed_s");
    tb.begin_array();
    tb.i64(-1);
    tb.i64(0);
    tb.i64(2);
    tb.i64(-100);
    tb.end_array();
    tb.key("sub");
    tb.begin_object();
    tb.key("note");
    tb.str("nested");
    tb.key("count");
    tb.i64(7);
    tb.end_object();
    tb.key("scores");
    tb.begin_object();
    tb.key("alice");
    tb.i64(10);
    tb.key("bob");
    tb.i64(20);
    tb.end_object();
    tb.key("beta");
    tb.i64(55);
    tb.end_object();
    let input_tape = tb.finish().unwrap();

    let mut wire = encode_wire_typed(&input_tape, &schema, "AllTypes").unwrap();
    wire.extend_from_slice(&[0x98, 0x06, 123]);
    validate_wire(&wire).unwrap();

    let decoded = parse_wire_typed(&wire, &schema, "AllTypes").unwrap();
    assert_eq!(val_i64(&decoded, obj_get(&decoded, 0, "i32").unwrap()), -42);
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, 0, "i64").unwrap()),
        -1_000_000_000_000
    );
    assert_eq!(val_u64(&decoded, obj_get(&decoded, 0, "u32").unwrap()), 42);
    assert_eq!(
        val_u64(&decoded, obj_get(&decoded, 0, "u64").unwrap()),
        u64::MAX - 5
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, 0, "s32").unwrap()),
        -12345
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, 0, "s64").unwrap()),
        -987_654_321_000
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, 0, "sf32").unwrap()),
        -999
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, 0, "sf64").unwrap()),
        -123456789
    );
    assert_eq!(
        node_str(&decoded, obj_get(&decoded, 0, "color").unwrap()),
        "BLUE"
    );
    assert_eq!(
        arr_items(&decoded, obj_get(&decoded, 0, "packed_s").unwrap())
            .into_iter()
            .map(|i| val_i64(&decoded, i))
            .collect::<Vec<_>>(),
        vec![-1, 0, 2, -100]
    );
    let sub = obj_get(&decoded, 0, "sub").unwrap();
    assert_eq!(
        node_str(&decoded, obj_get(&decoded, sub, "note").unwrap()),
        "nested"
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, sub, "count").unwrap()),
        7
    );
    let scores = obj_get(&decoded, 0, "scores").unwrap();
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, scores, "alice").unwrap()),
        10
    );
    assert_eq!(
        val_i64(&decoded, obj_get(&decoded, scores, "bob").unwrap()),
        20
    );
    assert_eq!(val_i64(&decoded, obj_get(&decoded, 0, "beta").unwrap()), 55);
    assert_eq!(val_i64(&decoded, obj_get(&decoded, 0, "99").unwrap()), 123);

    // Singular message merging: encode field 18 twice with {note:"a"} then {count:9}
    let mut t1 = TapeBuilder::new();
    t1.begin_object();
    t1.key("sub");
    t1.begin_object();
    t1.key("note");
    t1.str("a");
    t1.end_object();
    t1.end_object();
    let mut t2 = TapeBuilder::new();
    t2.begin_object();
    t2.key("sub");
    t2.begin_object();
    t2.key("count");
    t2.i64(9);
    t2.end_object();
    t2.end_object();
    let mut merged_wire = encode_wire_typed(&t1.finish().unwrap(), &schema, "AllTypes").unwrap();
    merged_wire
        .extend_from_slice(&encode_wire_typed(&t2.finish().unwrap(), &schema, "AllTypes").unwrap());
    let merged = parse_wire_typed(&merged_wire, &schema, "AllTypes").unwrap();
    let msub = obj_get(&merged, 0, "sub").unwrap();
    assert_eq!(
        node_str(&merged, obj_get(&merged, msub, "note").unwrap()),
        "a"
    );
    assert_eq!(
        val_i64(&merged, obj_get(&merged, msub, "count").unwrap()),
        9
    );
}

#[test]
fn schemaless_wire_roundtrip_and_adversarial_dos_guards() {
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("1");
    tb.i64(42);
    tb.key("2");
    tb.str("hello");
    tb.key("3");
    tb.begin_object();
    tb.key("1");
    tb.i64(7);
    tb.end_object();
    tb.key("4");
    tb.begin_array();
    tb.i64(10);
    tb.i64(20);
    tb.end_array();
    tb.end_object();
    let wire = encode_wire_schemaless(&tb.finish().unwrap()).unwrap();
    validate_wire(&wire).unwrap();
    let back = parse_wire(&wire).unwrap();
    assert_eq!(val_i64(&back, obj_get(&back, 0, "1").unwrap()), 42);
    assert_eq!(node_str(&back, obj_get(&back, 0, "2").unwrap()), "hello");
    assert_eq!(
        arr_items(&back, obj_get(&back, 0, "4").unwrap())
            .into_iter()
            .map(|i| val_i64(&back, i))
            .collect::<Vec<_>>(),
        vec![10, 20]
    );

    // Truncated varint
    assert!(validate_wire(&[0x08, 0x80]).is_err());
    // Overlong varint (> 10 bytes)
    let overlong = [
        0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01,
    ];
    assert!(validate_wire(&overlong).is_err());
    // Overflow 10th byte (> 0x01)
    let overflow10 = [
        0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02,
    ];
    assert!(validate_wire(&overflow10).is_err());
    // Invalid wire types 6 and 7
    assert!(validate_wire(&[0x0E]).is_err());
    assert!(validate_wire(&[0x0F]).is_err());
    // Field number 0
    assert!(validate_wire(&[0x00, 0x01]).is_err());
    // Length > remaining bytes
    assert!(validate_wire(&[0x12, 0x10, b'a', b'b']).is_err());
    // Huge scalar length bomb
    assert!(validate_wire(&[0x12, 0x80, 0x80, 0x80, 0x80, 0x04]).is_err());
    // Truncated fixed32 / fixed64
    assert!(validate_wire(&[0x0D, 0x01, 0x02]).is_err());
    assert!(validate_wire(&[0x09, 0x01, 0x02, 0x03, 0x04]).is_err());
    // Unclosed group
    assert!(validate_wire(&[0x0B, 0x08, 0x01]).is_err());
    // Depth bomb using nested groups
    let mut deep = vec![0x0B; 20];
    deep.resize(40, 0x0C);
    assert!(
        validate_wire_with_options(
            &deep,
            ProtobufOptions {
                max_depth: 5,
                ..Default::default()
            }
        )
        .is_err()
    );
    // max_nodes limit
    assert!(
        validate_wire_with_options(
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
    let tape = parse_textproto(src.as_bytes()).unwrap();
    assert_eq!(
        node_str(&tape, obj_get(&tape, 0, "name").unwrap()),
        "hello world\n\tABC😀"
    );
    assert_eq!(
        node_str(&tape, obj_get(&tape, 0, "single").unwrap()),
        "it's ok"
    );
    assert!(val_bool(&tape, obj_get(&tape, 0, "flag").unwrap()));
    assert_eq!(val_i64(&tape, obj_get(&tape, 0, "neg").unwrap()), -42);
    assert_eq!(val_i64(&tape, obj_get(&tape, 0, "hex").unwrap()), 255);
    assert_eq!(val_i64(&tape, obj_get(&tape, 0, "oct").unwrap()), 63);
    assert_eq!(
        node_str(&tape, obj_get(&tape, 0, "enum_val").unwrap()),
        "FOO_BAR"
    );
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
    assert_eq!(val_i64(&tape, obj_get(&tape, nested, "inner").unwrap()), 10);
    let angle = obj_get(&tape, 0, "angle").unwrap();
    assert_eq!(val_i64(&tape, obj_get(&tape, angle, "x").unwrap()), 20);
    assert!(
        tape.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Float))
    );

    // Sort keys & pretty write roundtrip
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("z");
    tb.i64(1);
    tb.key("a");
    tb.str("hi");
    tb.key("m");
    tb.begin_object();
    tb.key("y");
    tb.bool(true);
    tb.key("x");
    tb.i64(2);
    tb.end_object();
    tb.end_object();
    let t2 = tb.finish().unwrap();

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
    validate_textproto(rendered.as_bytes()).unwrap();
}

#[cfg(feature = "cst")]
#[test]
fn textproto_cst_lossless_roundtrip_and_edits() {
    use crate::model::cst::driver::{CstEditDriver, EditStep, InsertSpec, Position, ValueSpec};
    use crate::model::cst::source::SourceBuf;
    use crate::model::cst::tree::ChildId;
    use crate::model::cst::trivia::CommentPolicy;

    let orig = "# header comment\nname: \"alice\" # inline\nitem <\n  count: 1\n  # keep me\n  label: 'old'\n>\n";
    let src = SourceBuf::from_utf8(orig.as_bytes().to_vec()).unwrap();
    let drv = TextprotoCstAdapter::default();
    let mut tree = drv.parse(src).unwrap();
    assert_eq!(tree.render(), orig.as_bytes());

    let label = drv
        .resolve_path(&mut tree, &[EditStep::Key("item"), EditStep::Key("label")])
        .unwrap();
    drv.set(
        &mut tree,
        ChildId::node(label).unwrap(),
        ValueSpec::String("new".into()),
    )
    .unwrap();
    let after_set = String::from_utf8(tree.render()).unwrap();
    assert!(after_set.contains("# header comment"), "{after_set}");
    assert!(after_set.contains("# inline"), "{after_set}");
    assert!(after_set.contains("# keep me"), "{after_set}");
    assert!(after_set.contains("label: 'new'"), "{after_set}");
    assert!(after_set.contains("item <"), "{after_set}");

    let root = drv.root_value_node(&tree).unwrap();
    drv.insert(
        &mut tree,
        ChildId::node(root).unwrap(),
        Position::Last,
        InsertSpec::Member {
            key: "extra".into(),
            value: ValueSpec::Int(42),
        },
    )
    .unwrap();
    let after_ins = String::from_utf8(tree.render()).unwrap();
    assert!(after_ins.contains("extra: 42"), "{after_ins}");

    let name_n = drv
        .resolve_path(&mut tree, &[EditStep::Key("name")])
        .unwrap();
    drv.rename(&mut tree, ChildId::node(name_n).unwrap(), "user_name")
        .unwrap();
    let after_ren = String::from_utf8(tree.render()).unwrap();
    assert!(
        after_ren.contains("user_name: \"alice\" # inline"),
        "{after_ren}"
    );

    let extra_n = drv
        .resolve_path(&mut tree, &[EditStep::Key("extra")])
        .unwrap();
    drv.delete(
        &mut tree,
        ChildId::node(extra_n).unwrap(),
        CommentPolicy::PreserveDetached,
    )
    .unwrap();
    let after_del = String::from_utf8(tree.render()).unwrap();
    assert!(!after_del.contains("extra:"), "{after_del}");
    assert!(after_del.contains("# header comment"), "{after_del}");
    assert!(after_del.contains("# keep me"), "{after_del}");
}

#[test]
fn review_regression_guards_proto_wire_textproto_and_cst() {
    // 1. Deeply nested .proto fails cleanly instead of overflowing stack.
    let mut deep_proto = String::from("syntax = \"proto3\"; ");
    for i in 0..80 {
        deep_proto.push_str(&alloc::format!("message M{i} {{ "));
    }
    for _ in 0..80 {
        deep_proto.push('}');
    }
    assert!(matches!(
        parse_proto(&deep_proto),
        Err(ProtobufError::DepthExceeded(_))
    ));

    // 2. Proto conformance rejects invalid identifiers, octal, proto2 bare fields, proto3 defaults/enum!=0.
    assert!(parse_proto("syntax = \"proto3\"; message foo.bar {}").is_err());
    assert!(parse_proto("syntax = \"proto3\"; message M { int32 a.b = 1; }").is_err());
    assert!(parse_proto("syntax = \"proto2\"; message M { int32 a = 1; }").is_err());
    assert!(parse_proto("syntax = \"proto3\"; enum E { A = 1; }").is_err());
    assert!(parse_proto("syntax = \"proto3\"; message M { int32 a = 1 [default = 5]; }").is_err());
    assert!(parse_proto("syntax = \"proto3\"; message M { int32 a = 08; }").is_err());
    assert!(
        parse_proto("syntax = \"proto2\"; message M { optional float f = 1 [default = 1.5e-3]; }")
            .is_ok()
    );
    assert!(parse_proto("syntax = \"proto3\"; message M { int32 a = 1; int32 a = 2; }").is_err());
    assert!(parse_proto("syntax = \"proto3\"; enum E { A = 0; } enum E { B = 0; }").is_err());

    // 3. Recursive merge_typed_msg + oneof exclusivity.
    let mp = r#"
        syntax = "proto3";
        message Inner { string a = 1; string b = 2; }
        message Outer {
            Inner inner = 1;
            oneof pick { string x = 2; int32 y = 3; }
        }
    "#;
    let ms = parse_proto(mp).unwrap();
    let mut b1 = TapeBuilder::new();
    b1.begin_object();
    b1.key("inner");
    b1.begin_object();
    b1.key("a");
    b1.str("one");
    b1.end_object();
    b1.key("x");
    b1.str("first");
    b1.end_object();
    let mut b2 = TapeBuilder::new();
    b2.begin_object();
    b2.key("inner");
    b2.begin_object();
    b2.key("b");
    b2.str("two");
    b2.end_object();
    b2.key("y");
    b2.i64(9);
    b2.end_object();
    let mut wire = encode_wire_typed(&b1.finish().unwrap(), &ms, "Outer").unwrap();
    wire.extend_from_slice(&encode_wire_typed(&b2.finish().unwrap(), &ms, "Outer").unwrap());
    let decoded = parse_wire_typed(&wire, &ms, "Outer").unwrap();
    let inner = obj_get(&decoded, 0, "inner").unwrap();
    assert_eq!(
        node_str(&decoded, obj_get(&decoded, inner, "a").unwrap()),
        "one"
    );
    assert_eq!(
        node_str(&decoded, obj_get(&decoded, inner, "b").unwrap()),
        "two"
    );
    assert!(
        obj_get(&decoded, 0, "x").is_none(),
        "oneof sibling must be cleared"
    );
    assert_eq!(val_i64(&decoded, obj_get(&decoded, 0, "y").unwrap()), 9);

    // 4. Colliding WIRE_END_GROUP returns InvalidGroup, and WIRE_START_GROUP in map entry skips cleanly.
    let coll_proto = parse_proto("syntax = \"proto3\"; message M { int32 f = 1; }").unwrap();
    assert!(matches!(
        parse_wire_typed(&[0x0C], &coll_proto, "M"),
        Err(ProtobufError::InvalidGroup(_))
    ));
    let map_proto =
        parse_proto("syntax = \"proto3\"; message M { map<string, int32> m = 1; }").unwrap();
    let entry: &[u8] = &[0x0A, 1, b'k', 0x1B, 0x08, 0x01, 0x1C, 0x10, 7];
    let mut mwire = vec![0x0A, entry.len() as u8];
    mwire.extend_from_slice(entry);
    let mt = parse_wire_typed(&mwire, &map_proto, "M").unwrap();
    let mm = obj_get(&mt, 0, "m").unwrap();
    assert_eq!(val_i64(&mt, obj_get(&mt, mm, "k").unwrap()), 7);

    // 5. Schemaless max_nodes propagates through nested WIRE_LEN payloads.
    let nested_wire = [0x12, 0x04, 0x08, 0x01, 0x10, 0x02];
    assert!(matches!(
        parse_wire_with_options(
            &nested_wire,
            ProtobufOptions {
                max_nodes: 2,
                ..Default::default()
            }
        ),
        Err(ProtobufError::LimitExceeded(_, _))
    ));

    // 6. Non-UTF-8 bytes roundtrip in textproto + nested list & bad octal rejection.
    let bt = parse_textproto(br#"raw: "\xff\x00\xfe""#).unwrap();
    let rv = obj_get(&bt, 0, "raw").unwrap();
    assert_eq!(bt.nodes()[rv].kind(), Some(NodeKind::Bytes));
    assert_eq!(
        bt.raw_bytes(bt.nodes()[rv]),
        Some(&[0xFFu8, 0x00, 0xFE][..])
    );
    assert!(parse_textproto(b"a: [[1, 2]]").is_err());
    assert!(parse_textproto(b"a: 08").is_err());

    // 7. TextprotoWriter rejects injectable keys and null inside arrays.
    let mut bad_k = TapeBuilder::new();
    bad_k.begin_object();
    bad_k.key("x: 1\nadmin");
    bad_k.i64(1);
    bad_k.end_object();
    let mut w = TextprotoWriter::new(WriteOptions::default());
    let mut out = Vec::new();
    assert!(
        w.write_tree(&bad_k.finish().unwrap(), None, &mut out)
            .is_err()
    );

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
    use crate::model::cst::source::SourceBuf;
    use crate::model::cst::tree::ChildId;
    use crate::model::cst::trivia::CommentPolicy;

    let src_text = "# banner\na: 1 # inline\nb: 2\nnums: [1, 2]\n";
    let drv = TextprotoCstAdapter::default();
    let mut tree = drv
        .parse(SourceBuf::from_utf8(src_text.as_bytes().to_vec()).unwrap())
        .unwrap();

    // Facts contain comments and provenance is 1:1 aligned with tape.nodes().
    let (tape, facts, prov) = drv.project_tape(&tree).unwrap();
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
    let a = drv.resolve_path(&mut tree, &[EditStep::Key("a")]).unwrap();
    assert!(
        drv.set(
            &mut tree,
            ChildId::node(a).unwrap(),
            ValueSpec::Raw("1\ninjected: 2".into())
        )
        .is_err()
    );
    assert!(
        drv.set(
            &mut tree,
            ChildId::node(a).unwrap(),
            ValueSpec::Raw("1 # c".into())
        )
        .is_err()
    );
    assert!(
        drv.set(
            &mut tree,
            ChildId::node(a).unwrap(),
            ValueSpec::Raw("\"a\" \"b\"".into())
        )
        .is_err()
    );

    // set scalar -> object preserves trailing inline comment.
    drv.set(
        &mut tree,
        ChildId::node(a).unwrap(),
        ValueSpec::Object(vec![("x".into(), ValueSpec::Int(9))]),
    )
    .unwrap();
    let after_obj = String::from_utf8(tree.render()).unwrap();
    assert!(after_obj.contains("# inline"), "{after_obj}");

    // Array insert & delete keep valid comma separators (no dangling comma).
    let nums = drv
        .resolve_path(&mut tree, &[EditStep::Key("nums")])
        .unwrap();
    drv.insert(
        &mut tree,
        ChildId::node(nums).unwrap(),
        Position::Last,
        InsertSpec::Item(ValueSpec::Int(3)),
    )
    .unwrap();
    let after_ins = String::from_utf8(tree.render()).unwrap();
    assert!(after_ins.contains("[1, 2, 3]"), "{after_ins}");
    let last_it = drv
        .resolve_path(&mut tree, &[EditStep::Key("nums"), EditStep::Index(2)])
        .unwrap();
    drv.delete(
        &mut tree,
        ChildId::node(last_it).unwrap(),
        CommentPolicy::PreserveDetached,
    )
    .unwrap();
    let after_del = String::from_utf8(tree.render()).unwrap();
    assert!(after_del.contains("[1, 2]"), "{after_del}");

    // Reorder array & root object maintain separators.
    drv.reorder(&mut tree, ChildId::node(nums).unwrap(), &[1, 0])
        .unwrap();
    let after_reord = String::from_utf8(tree.render()).unwrap();
    assert!(after_reord.contains("[2, 1]"), "{after_reord}");
    validate_textproto(after_reord.as_bytes()).unwrap();

    // move_node rejects cycle and mismatched container/item kind.
    let a_obj = drv.resolve_path(&mut tree, &[EditStep::Key("a")]).unwrap();
    assert!(
        drv.move_node(
            &mut tree,
            ChildId::node(a_obj).unwrap(),
            ChildId::node(a_obj).unwrap(),
            Position::Last,
            CommentPolicy::PreserveDetached,
        )
        .is_err()
    );
    let b_val = drv.resolve_path(&mut tree, &[EditStep::Key("b")]).unwrap();
    assert!(
        drv.move_node(
            &mut tree,
            ChildId::node(b_val).unwrap(),
            ChildId::node(nums).unwrap(),
            Position::Last,
            CommentPolicy::PreserveDetached,
        )
        .is_err()
    );

    // delete with PreserveDetached keeps detached comment.
    let src2 = "# detached\n\n# attached\nx: 1\ny: 2\n";
    let mut t2 = drv
        .parse(SourceBuf::from_utf8(src2.as_bytes().to_vec()).unwrap())
        .unwrap();
    let x_n = drv.resolve_path(&mut t2, &[EditStep::Key("x")]).unwrap();
    drv.delete(
        &mut t2,
        ChildId::node(x_n).unwrap(),
        CommentPolicy::PreserveDetached,
    )
    .unwrap();
    let r2 = String::from_utf8(t2.render()).unwrap();
    assert!(r2.contains("# detached"), "{r2}");
    assert!(!r2.contains("# attached"), "{r2}");
    assert!(r2.contains("y: 2"), "{r2}");
}

#[cfg(feature = "cst")]
#[test]
fn cst_move_node_same_array_forward_and_object_without_trailing_nl() {
    use crate::model::cst::driver::{CstEditDriver, EditStep, Position};
    use crate::model::cst::source::SourceBuf;
    use crate::model::cst::tree::ChildId;
    use crate::model::cst::trivia::CommentPolicy;

    let drv = TextprotoCstAdapter::default();
    let mut arr_tree = drv
        .parse(SourceBuf::from_utf8(b"nums: [1, 2, 3]\n".to_vec()).unwrap())
        .unwrap();
    let nums = drv
        .resolve_path(&mut arr_tree, &[EditStep::Key("nums")])
        .unwrap();
    let first = drv
        .resolve_path(&mut arr_tree, &[EditStep::Key("nums"), EditStep::Index(0)])
        .unwrap();
    drv.move_node(
        &mut arr_tree,
        ChildId::node(first).unwrap(),
        ChildId::node(nums).unwrap(),
        Position::Last,
        CommentPolicy::PreserveDetached,
    )
    .unwrap();
    let rendered = String::from_utf8(arr_tree.render()).unwrap();
    assert_eq!(rendered, "nums: [2, 3, 1]\n");
    validate_textproto(rendered.as_bytes()).unwrap();

    // Moving first object member after second member without trailing newline must insert '\n'.
    let mut obj_tree = drv
        .parse(SourceBuf::from_utf8(b"a: 1\nb: 2".to_vec()).unwrap())
        .unwrap();
    let root = drv.root_value_node(&obj_tree).unwrap();
    let a = drv
        .resolve_path(&mut obj_tree, &[EditStep::Key("a")])
        .unwrap();
    drv.move_node(
        &mut obj_tree,
        ChildId::node(a).unwrap(),
        ChildId::node(root).unwrap(),
        Position::Last,
        CommentPolicy::PreserveDetached,
    )
    .unwrap();
    let rendered_obj = String::from_utf8(obj_tree.render()).unwrap();
    assert_eq!(rendered_obj, "b: 2\na: 1\n");
    validate_textproto(rendered_obj.as_bytes()).unwrap();
}

#[test]
fn proto2_required_split_nested_message_and_encode_check() {
    let schema = parse_proto(
        r#"
        syntax = "proto2";
        message Sub {
          required int32 x = 1;
        }
        message Outer {
          required Sub sub = 1;
        }
        "#,
    )
    .unwrap();

    // Split wire occurrences: sub {} followed by sub { x: 1 } (and reversed).
    let fwd = [0x0A, 0x00, 0x0A, 0x02, 0x08, 0x01];
    let rev = [0x0A, 0x02, 0x08, 0x01, 0x0A, 0x00];
    for bytes in [&fwd[..], &rev[..]] {
        let tape = parse_wire_typed(bytes, &schema, "Outer").unwrap();
        let sub = obj_get(&tape, 0, "sub").unwrap();
        assert_eq!(val_i64(&tape, obj_get(&tape, sub, "x").unwrap()), 1);
    }

    // Missing required field on decode and encode must both fail.
    assert!(parse_wire_typed(&[0x0A, 0x00], &schema, "Outer").is_err());

    let mut missing = TapeBuilder::new();
    missing.begin_object();
    missing.key("sub");
    missing.begin_object();
    missing.end_object();
    missing.end_object();
    let missing_tape = missing.finish().unwrap();
    assert!(encode_wire_typed(&missing_tape, &schema, "Outer").is_err());

    let mut empty = TapeBuilder::new();
    empty.begin_object();
    empty.end_object();
    let empty_tape = empty.finish().unwrap();
    assert!(encode_wire_typed(&empty_tape, &schema, "Outer").is_err());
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
    let mut out = Vec::new();
    assert!(w.write_tree(&tape, None, &mut out).is_err());
}
