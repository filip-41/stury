//! End-to-end conformance tests for `.proto` parsing, binary wire encoding/decoding,
//! TextFormat (`.textproto`), lossless CST editing, and CLI `--proto` integration.

use stury::formats::protobuf::{
    MapProtoResolver, ProtobufOptions, TextprotoWriter, encode_wire_schemaless, encode_wire_typed,
    parse_proto, parse_textproto, parse_wire, parse_wire_typed, validate_textproto, validate_wire,
};
use stury::model::typed_model::TapeBuilder;
use stury::model::write::{FormatWriter, WriteOptions};
use stury::model::{NodeKind, TreeTape};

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
fn proto3_default_omission_matches_protoc_exact_bytes() {
    let proto = r#"
        syntax = "proto3";
        enum Status {
            STATUS_ZERO = 0;
            STATUS_ONE = 1;
        }
        message Sub {
            int32 x = 1;
        }
        message Msg {
            int32 id = 1;
            bool ok = 2;
            string name = 3;
            bytes raw = 4;
            Status st = 5;
            float fl = 6;
            double db = 7;
            optional int32 opt_id = 8;
            optional bool opt_ok = 9;
            oneof pick {
                int32 oa = 10;
                string ob = 11;
            }
            Sub sub = 12;
        }
    "#;
    let schema = parse_proto(proto, None).unwrap();

    // All proto3 implicit-presence defaults -> exact 0 bytes on wire!
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("id");
    tb.i64(0);
    tb.key("ok");
    tb.bool(false);
    tb.key("name");
    tb.str("");
    tb.key("raw");
    tb.bytes(&[]);
    tb.key("st");
    tb.str("STATUS_ZERO");
    tb.key("fl");
    tb.f64(0.0);
    tb.key("db");
    tb.f64(0.0);
    tb.end_object();
    let wire_defaults = encode_wire_typed(
        &tb.finish().unwrap(),
        &schema,
        "Msg",
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(wire_defaults, Vec::<u8>::new());

    // Negative zeros (-0.0f / -0.0d) MUST be emitted (exact protoc bytes).
    let mut tb_nz = TapeBuilder::new();
    tb_nz.begin_object();
    tb_nz.key("fl");
    tb_nz.f64(-0.0);
    tb_nz.key("db");
    tb_nz.f64(-0.0);
    tb_nz.end_object();
    let wire_nz = encode_wire_typed(
        &tb_nz.finish().unwrap(),
        &schema,
        "Msg",
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(
        wire_nz,
        vec![
            0x35, 0x00, 0x00, 0x00, 0x80, 0x39, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80
        ]
    );

    // Explicit `optional`, `oneof`, and message fields preserve presence even at zero/empty.
    let mut tb_exp = TapeBuilder::new();
    tb_exp.begin_object();
    tb_exp.key("opt_id");
    tb_exp.i64(0);
    tb_exp.key("opt_ok");
    tb_exp.bool(false);
    tb_exp.key("oa");
    tb_exp.i64(0);
    tb_exp.key("sub");
    tb_exp.begin_object();
    tb_exp.key("x");
    tb_exp.i64(0);
    tb_exp.end_object();
    tb_exp.end_object();
    let wire_exp = encode_wire_typed(
        &tb_exp.finish().unwrap(),
        &schema,
        "Msg",
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(
        wire_exp,
        vec![0x40, 0x00, 0x48, 0x00, 0x50, 0x00, 0x62, 0x00]
    );

    // Proto2 keeps default scalar values on wire!
    let p2 = parse_proto(
        r#"syntax = "proto2"; message M { optional int32 id = 1; optional bool ok = 2; }"#,
        None,
    )
    .unwrap();
    let mut tb2 = TapeBuilder::new();
    tb2.begin_object();
    tb2.key("id");
    tb2.i64(0);
    tb2.key("ok");
    tb2.bool(false);
    tb2.end_object();
    assert_eq!(
        encode_wire_typed(
            &tb2.finish().unwrap(),
            &p2,
            "M",
            stury::formats::protobuf::ProtobufOptions::default()
        )
        .unwrap(),
        vec![0x08, 0x00, 0x10, 0x00]
    );
}

#[test]
fn schemaless_nested_submessage_with_newline_tag() {
    // Wire bytes for {"1": {"1": "0123456789"}}: [0x0A, 0x0C, 0x0A, 0x0A, b'0'..=b'9'].
    // Inner payload starts with b"\n\n0123456789" (valid UTF-8 with '\n' tag byte).
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("1");
    tb.begin_object();
    tb.key("1");
    tb.str("0123456789");
    tb.end_object();
    tb.end_object();
    let wire = encode_wire_schemaless(
        &tb.finish().unwrap(),
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let decoded = parse_wire(&wire, stury::formats::protobuf::ProtobufOptions::default()).unwrap();
    let f1 = obj_get(&decoded, 0, "1").unwrap();
    assert_eq!(
        decoded.nodes()[f1].kind(),
        Some(NodeKind::Object),
        "must decode as nested message, not string"
    );
    let inner = obj_get(&decoded, f1, "1").unwrap();
    assert_eq!(node_str(&decoded, inner), "0123456789");
}

#[test]
fn proto_grammar_groups_map_replace_oneof_and_unknown_roundtrip() {
    // import before package + chained options + \uXXXX/\UXXXXXXXX + concat default + leading-dot float + root self-cycle.
    let mut res = MapProtoResolver::new();
    res.insert(
        "dep.proto",
        "syntax = \"proto2\"; package dep; message D { optional int32 v = 1; }",
    );
    let main_src = r#"
        syntax = "proto2";
        import "dep.proto";
        package app;
        option (a.b).(c.d) = "x" "y";
        option (a.b).agg = < k: 1 >;
        option (a.b).qual = .dep.D;
        message Outer {
            optional float ratio = 1 [default = .5];
            optional string greeting = 2 [default = "he" "llo\u0021\U0001F600"];
            optional group Item = 3 {
                required string label = 4;
                optional int32 count = 5;
            }
            optional dep.D d = 6;
            oneof pick {
                string a = 7;
                int32 b = 8;
            }
        }
    "#;
    let schema = parse_proto(main_src, Some(("main.proto", &mut res))).unwrap();
    let outer = &schema.messages[schema.find_message("app.Outer").unwrap()];
    assert!(outer.field_by_name("item").unwrap().is_group);

    // Root self-import cycle detection.
    let mut self_res = MapProtoResolver::new();
    self_res.insert("self.proto", "syntax = \"proto3\"; import \"self.proto\";");
    assert!(
        parse_proto(
            "syntax = \"proto3\"; import \"self.proto\";",
            Some(("self.proto", &mut self_res))
        )
        .is_err()
    );

    // Group + unknown field + oneof exclusivity roundtrip on encode/decode.
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("item");
    tb.begin_object();
    tb.key("label");
    tb.str("grp");
    tb.key("count");
    tb.i64(7);
    tb.end_object();
    tb.key("a");
    tb.str("stale");
    tb.key("b");
    tb.i64(99);
    tb.key("42");
    tb.i64(123);
    tb.end_object();
    let wire = encode_wire_typed(
        &tb.finish().unwrap(),
        &schema,
        "app.Outer",
        ProtobufOptions::default(),
    )
    .unwrap();
    validate_wire(&wire, stury::formats::protobuf::ProtobufOptions::default()).unwrap();
    let back = parse_wire_typed(
        &wire,
        &schema,
        "app.Outer",
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let item = obj_get(&back, 0, "item").unwrap();
    assert_eq!(
        node_str(&back, obj_get(&back, item, "label").unwrap()),
        "grp"
    );
    assert_eq!(val_i64(&back, obj_get(&back, item, "count").unwrap()), 7);
    assert!(
        obj_get(&back, 0, "a").is_none(),
        "oneof must keep last-wins"
    );
    assert_eq!(val_i64(&back, obj_get(&back, 0, "b").unwrap()), 99);
    assert_eq!(val_i64(&back, obj_get(&back, 0, "42").unwrap()), 123);

    // Duplicate map<string, Msg> keys REPLACE rather than merge (protobuf spec).
    let map_schema = parse_proto(
        r#"
        syntax = "proto3";
        message V { string a = 1; string b = 2; }
        message M { map<string, V> m = 1; }
        "#,
        None,
    )
    .unwrap();
    // Entry 1: key="k", value={a:"first"} -> [0x0A, 1, 'k', 0x12, 7, 0x0A, 5, 'f','i','r','s','t']
    let e1: Vec<u8> = vec![
        0x0A, 1, b'k', 0x12, 7, 0x0A, 5, b'f', b'i', b'r', b's', b't',
    ];
    // Entry 2: key="k", value={b:"second"} -> [0x0A, 1, 'k', 0x12, 8, 0x12, 6, 's','e','c','o','n','d']
    let e2: Vec<u8> = vec![
        0x0A, 1, b'k', 0x12, 8, 0x12, 6, b's', b'e', b'c', b'o', b'n', b'd',
    ];
    let mut mwire = vec![0x0A, e1.len() as u8];
    mwire.extend_from_slice(&e1);
    mwire.push(0x0A);
    mwire.push(e2.len() as u8);
    mwire.extend_from_slice(&e2);
    let mt = parse_wire_typed(
        &mwire,
        &map_schema,
        "M",
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let mm = obj_get(&mt, 0, "m").unwrap();
    let kv = obj_get(&mt, mm, "k").unwrap();
    assert!(
        obj_get(&mt, kv, "a").is_none(),
        "duplicate map<K, Msg> must replace, not merge"
    );
    assert_eq!(node_str(&mt, obj_get(&mt, kv, "b").unwrap()), "second");
}

#[test]
fn textproto_numeric_keys_spaced_any_trailing_comma_and_octal_writer() {
    let tp = r#"
        1: 42
        [type.googleapis.com / pkg.Msg] {
            items: [1, 2, 3,]
        }
    "#;
    validate_textproto(
        tp.as_bytes(),
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    let t = parse_textproto(
        tp.as_bytes(),
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();
    assert_eq!(val_i64(&t, obj_get(&t, 0, "1").unwrap()), 42);
    let any = obj_get(&t, 0, "[type.googleapis.com / pkg.Msg]").unwrap();
    assert_eq!(
        arr_items(&t, obj_get(&t, any, "items").unwrap())
            .into_iter()
            .map(|i| val_i64(&t, i))
            .collect::<Vec<_>>(),
        vec![1, 2, 3]
    );

    // Underscore inside number rejected consistently.
    assert!(
        parse_textproto(
            b"a: 1_000",
            stury::formats::protobuf::ProtobufOptions::default()
        )
        .is_err()
    );

    // TextprotoWriter emits 3-digit octal `\377\000` matching `protoc --decode`.
    let mut tb = TapeBuilder::new();
    tb.begin_object();
    tb.key("b");
    tb.bytes(&[0xFF, 0x00]);
    tb.end_object();
    let mut w = TextprotoWriter::new(WriteOptions::default());
    let mut out = Vec::new();
    w.write_tree(&tb.finish().unwrap(), None, &mut out).unwrap();
    w.finish(&mut out).unwrap();
    assert_eq!(String::from_utf8(out).unwrap(), "b: \"\\377\\000\"\n");
}

#[cfg(feature = "cst")]
#[test]
fn textproto_cst_colonless_set_repeated_fields_and_punct_comments() {
    use stury::formats::protobuf::TextprotoCstAdapter;
    use stury::model::cst::driver::CstEditDriver;
    use stury::model::cst::driver::{EditStep, ValueSpec};
    use stury::model::cst::source::SourceBuf;
    use stury::model::cst::tree::ChildId;

    let drv = TextprotoCstAdapter::default();

    // Replacing colon-less `sub { x: 1 }` with scalar inserts `:` cleanly!
    let mut tree = drv
        .parse(SourceBuf::from_utf8(b"sub { x: 1 }\n".to_vec()).unwrap())
        .unwrap();
    let sub = drv
        .resolve_path(&mut tree, &[EditStep::Key("sub")])
        .unwrap();
    drv.set(&mut tree, ChildId::node(sub).unwrap(), ValueSpec::Int(7))
        .unwrap();
    let rendered = String::from_utf8(tree.render()).unwrap();
    assert_eq!(rendered, "sub: 7\n");
    validate_textproto(
        rendered.as_bytes(),
        stury::formats::protobuf::ProtobufOptions::default(),
    )
    .unwrap();

    // Repeated fields: resolve_path `[Key("tag"), Index(1)]` selects the second occurrence.
    let mut rtree = drv
        .parse(SourceBuf::from_utf8(b"tag: \"a\"\ntag: \"b\"\n".to_vec()).unwrap())
        .unwrap();
    let tag1 = drv
        .resolve_path(&mut rtree, &[EditStep::Key("tag"), EditStep::Index(1)])
        .unwrap();
    drv.set(
        &mut rtree,
        ChildId::node(tag1).unwrap(),
        ValueSpec::String("B".into()),
    )
    .unwrap();
    let r_out = String::from_utf8(rtree.render()).unwrap();
    assert_eq!(r_out, "tag: \"a\"\ntag: \"B\"\n");

    // Comments attached to `:` / `,` / `;` are captured into TreeFacts.
    let csrc = "a: # after colon\n  1; # after semi\nb: 2\n";
    let ctree = drv
        .parse(SourceBuf::from_utf8(csrc.as_bytes().to_vec()).unwrap())
        .unwrap();
    let (tape, facts, _) = drv.project_tape(&ctree).unwrap();
    let facts = facts.expect("punct comments must produce TreeFacts");
    let total_facts: usize = (0..tape.nodes().len())
        .map(|i| facts.facts_for(i as u32).len())
        .sum();
    assert!(
        total_facts >= 2,
        "expected >= 2 punct comment facts, got {total_facts}"
    );

    // Underscore inside number rejected by CST too.
    assert!(
        drv.parse(SourceBuf::from_utf8(b"x: 1_000\n".to_vec()).unwrap())
            .is_err()
    );
}

#[cfg(feature = "cli")]
#[test]
fn cli_proto_roundtrip_and_zero_default_omission() {
    use crate::common::cli::cli_ok;
    use crate::common::mocks::TempDir;

    let dir = TempDir::new("proto-cli");
    let proto_s = dir.write_s(
        "msg.proto",
        "syntax = \"proto3\";\nmessage Item { int32 id = 1; bool ok = 2; string name = 3; }\n",
    );
    let json_s = dir.write_s("in.json", r#"{"id":0,"ok":false,"name":"hi"}"#);
    let wire_path = dir.path("out.pb");
    let wire_s = dir.path_s("out.pb");

    cli_ok(
        &[
            ".",
            "--proto",
            &proto_s,
            "--proto-message",
            "Item",
            "--to",
            "protobuf",
            "-o",
            &wire_s,
            &json_s,
        ],
        None,
    );
    let wire = std::fs::read(&wire_path).unwrap();
    // Proto3 omits id:0 and ok:false; only tag 3 len 2 "hi" remains!
    assert_eq!(wire, vec![0x1A, 0x02, b'h', b'i']);

    let dec = cli_ok(
        &[
            ".",
            "--proto",
            &proto_s,
            "--proto-message",
            "Item",
            "--from",
            "protobuf",
            "--to",
            "json",
            "-c",
            &wire_s,
        ],
        None,
    );
    assert_eq!(dec.trim(), r#"{"name":"hi"}"#);
}

#[test]
fn extract_proto_imports_handles_modifiers_concat_and_non_string() {
    use stury::formats::protobuf::extract_proto_imports;
    let src = r#"
        syntax = "proto3";
        import "a.proto";
        import public "b/" "c.proto";
        import weak "d.proto";
        import import "e.proto";
        import not_a_string;
        import public
        message M {}
    "#;
    let imports = extract_proto_imports(src, 16).unwrap();
    assert_eq!(imports, vec!["a.proto", "b/c.proto", "d.proto", "e.proto"]);
}
