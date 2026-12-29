use super::*;
#[cfg(feature = "__columnar")]
use crate::ops::schema::load_ddl_schema;
use crate::ops::schema::{EmptyResolver, MapResolver, SchemaLoadOptions, load_json_schema};

#[test]
fn tier1_streaming_validates_skips_and_fails_fast() {
    let doc = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":1,"maximum":1000},"name":{"type":"string","minLength":2,"maxLength":10,"pattern":"^[a-z]+$"},"meta":{"type":"object"}}}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    ).unwrap();
    let mut s = ValidateScratch::new();
    let rep = validate_json_bytes(
        &doc,
        br#"{"id":42,"name":"alice","meta":{"deep":[1,2,3]},"extra":{"a":1}}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(
        rep.valid
            && rep.max_tier_used == ExecTier::Tier1Stream
            && rep.result.findings.is_empty()
            && rep.stats.skipped_subtrees >= 2
    );
    let rep_all = validate_json_bytes(
        &doc,
        br#"{"id":0,"name":"A"}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(!rep_all.valid && rep_all.result.error_count >= 3);
    let rep_ff = validate_json_bytes(
        &doc,
        br#"{"id":0,"name":"A"}"#,
        &ValidateOptions::fail_fast(),
        &mut s,
    );
    assert!(!rep_ff.valid && rep_ff.result.error_count == 1 && rep_ff.truncated);
}

#[test]
fn draft04_lex_int_vs_draft07_math_int_and_decimal128_multiple_of() {
    let d04 = load_json_schema(
        br#"{"$schema":"http://json-schema.org/draft-04/schema#","type":"integer"}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let d07 = load_json_schema(
        br#"{"$schema":"http://json-schema.org/draft-07/schema#","type":"integer"}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut s = ValidateScratch::new();
    assert!(validate_json_bytes(&d04, b"1", &ValidateOptions::default(), &mut s).valid);
    assert!(!validate_json_bytes(&d04, b"1.0", &ValidateOptions::default(), &mut s).valid);
    assert!(validate_json_bytes(&d07, b"1.0", &ValidateOptions::default(), &mut s).valid);
    assert!(!validate_json_bytes(&d07, b"1.5", &ValidateOptions::default(), &mut s).valid);
    let mult = load_json_schema(
        br#"{"type":"number","multipleOf":0.1}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(validate_json_bytes(&mult, b"0.3", &ValidateOptions::default(), &mut s).valid);
    assert!(!validate_json_bytes(&mult, b"0.35", &ValidateOptions::default(), &mut s).valid);
}

#[test]
fn unicode_char_length_and_formats() {
    let schema = load_json_schema(
        br#"{"type":"string","minLength":2,"maxLength":2}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut s = ValidateScratch::new();
    assert!(
        validate_json_bytes(
            &schema,
            "\"🦀🔥\"".as_bytes(),
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &schema,
            "\"🦀\"".as_bytes(),
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    for (fmt, good, bad) in [
        ("date-time", "2026-02-28T23:59:59Z", "2026-02-29T00:00:00Z"),
        ("date", "2024-02-29", "2025-02-29"),
        ("time", "23:59:60Z", "23:58:60Z"),
        ("duration", "P1Y2M3DT4H5M6S", "P"),
        ("email", "alice@example.com", "not-an-email"),
        ("hostname", "sub.example.com", "-bad.example.com"),
        ("ipv4", "192.168.0.1", "256.0.0.1"),
        ("ipv6", "2001:db8::1", "2001:::1"),
        (
            "uuid",
            "550e8400-e29b-41d4-a716-446655440000",
            "550e8400-e29b-41d4-a716-44665544000Z",
        ),
        ("uri", "https://example.com/a%20b", "no-scheme"),
        ("json-pointer", "/a/b~1c/0", "/bad~2esc"),
        ("regex", "^[a-z]+$", "[unclosed"),
    ] {
        let sc = load_json_schema(
            format!(r#"{{"type":"string","format":"{fmt}"}}"#).as_bytes(),
            &SchemaLoadOptions {
                assert_format: Some(true),
                ..SchemaLoadOptions::default()
            },
            &EmptyResolver,
        )
        .unwrap();
        assert!(
            validate_json_bytes(
                &sc,
                format!("\"{good}\"").as_bytes(),
                &ValidateOptions::default(),
                &mut s
            )
            .valid,
            "{fmt}:{good}"
        );
        assert!(
            !validate_json_bytes(
                &sc,
                format!("\"{bad}\"").as_bytes(),
                &ValidateOptions::default(),
                &mut s
            )
            .valid,
            "{fmt}:{bad}"
        );
    }
}

#[test]
fn tier2_combinators_unique_items_contains_and_dependencies() {
    let doc = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"kind":{"enum":["a","b"]},"vals":{"type":"array","uniqueItems":true,"contains":{"type":"integer","minimum":10},"minContains":1,"maxContains":2},"x":{"oneOf":[{"type":"integer","multipleOf":2},{"type":"integer","multipleOf":3}]}},"dependentRequired":{"card":["cvv"]},"if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["x"]},"else":{"not":{"required":["x"]}}}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    ).unwrap();
    let mut s = ValidateScratch::new();
    assert!(
        validate_json_bytes(
            &doc,
            br#"{"kind":"a","x":4,"vals":[1,10,12]}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &doc,
            br#"{"kind":"a","x":6}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &doc,
            br#"{"kind":"b","vals":[1,1.0,10]}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &doc,
            br#"{"kind":"b","vals":[10,11,12]}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &doc,
            br#"{"kind":"b","card":"4111"}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
}

#[test]
fn tier1_streams_dep_required_property_names_and_contains_edge_cases() {
    let mut s = ValidateScratch::new();
    let d6 = load_json_schema(
        br##"{"$schema":"http://json-schema.org/draft-06/schema#","type":"object","required":["id"],"propertyNames":{"minLength":2,"maxLength":8},"properties":{"id":{"type":"integer"},"tags":{"type":"array","minItems":1,"contains":{"type":"string","minLength":3},"items":{"type":"string"}}},"dependencies":{"status":["ok"]}}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let ok = validate_json_bytes(
        &d6,
        br#"{"id":1,"status":200,"ok":true,"tags":["abc","z"]}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(ok.valid && ok.stats.spooled_subtrees == 0);
    let bad_pn = validate_json_bytes(
        &d6,
        br#"{"id":1,"x":2}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(!bad_pn.valid && bad_pn.details[0].instance_path == "/x");
    assert!(
        validate_json_bytes(
            &d6,
            br#"{"id":1,"a\u00e9":2}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &d6,
            br#"{"id":1,"status":200}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &d6,
            br#"{"id":1,"tags":["a","bb"]}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );

    let obj_c = load_json_schema(
        br##"{"type":"array","contains":{"type":"object"},"minContains":1,"maxContains":1}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(
        validate_json_bytes(
            &obj_c,
            br#"[1,{},"x"]"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(!validate_json_bytes(&obj_c, br#"[{},{}]"#, &ValidateOptions::default(), &mut s).valid);
    let zero_c = load_json_schema(
        br##"{"type":"array","contains":{"type":"integer"},"minContains":0,"maxContains":0}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(
        validate_json_bytes(
            &zero_c,
            br#"["a",true]"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_json_bytes(&zero_c, br#"["a",1]"#, &ValidateOptions::default(), &mut s).valid
    );

    let reqs: Vec<String> = (0..66).map(|i| format!("\"k{i}\"")).collect();
    let big_dep_schema = format!(
        r#"{{"type":"object","required":[{}],"dependentRequired":{{"trig":["k65","extra"]}}}}"#,
        reqs.join(",")
    );
    let big = load_json_schema(
        big_dep_schema.as_bytes(),
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut ok_fields: Vec<String> = (0..66).map(|i| format!("\"k{i}\":1")).collect();
    ok_fields.push("\"trig\":1".into());
    let bad_big = format!("{{{}}}", ok_fields.join(","));
    assert!(
        !validate_json_bytes(
            &big,
            bad_big.as_bytes(),
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    ok_fields.push("\"extra\":1".into());
    let ok_big = format!("{{{}}}", ok_fields.join(","));
    let r = validate_json_bytes(&big, ok_big.as_bytes(), &ValidateOptions::default(), &mut s);
    assert!(r.valid && r.stats.spooled_subtrees == 0);
}

#[test]
fn tier3_dynamic_ref_bookending_and_unevaluated_cousin_isolation() {
    let mut resolver = MapResolver::new();
    resolver.insert("https://example.com/tree", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/tree","$dynamicAnchor":"node","type":"object","properties":{"data":true,"children":{"type":"array","items":{"$dynamicRef":"#node"}}}}"##.to_vec());
    let doc = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/strict-tree","$dynamicAnchor":"node","$ref":"https://example.com/tree","unevaluatedProperties":false}"##, &SchemaLoadOptions::default(), &resolver).unwrap();
    let mut s = ValidateScratch::new();
    let r1 = validate_json_bytes(
        &doc,
        br#"{"data":1,"children":[{"data":2,"children":[]}]}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(r1.valid && r1.max_tier_used == ExecTier::Tier3Dynamic);
    assert!(
        !validate_json_bytes(
            &doc,
            br#"{"data":1,"children":[{"data":2,"typo":true}]}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );

    let cousin = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":{"type":"integer"}}},{"unevaluatedProperties":false}]}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    assert!(
        !validate_json_bytes(&cousin, br#"{"a":1}"#, &ValidateOptions::default(), &mut s).valid
    );

    let c2020 = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","prefixItems":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    assert!(validate_json_bytes(&c2020, br#"["a",42]"#, &ValidateOptions::default(), &mut s).valid);
    assert!(
        !validate_json_bytes(
            &c2020,
            br#"["a",42,true]"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );

    let c2019 = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2019-09/schema","items":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    assert!(
        !validate_json_bytes(&c2019, br#"["a",42]"#, &ValidateOptions::default(), &mut s).valid
    );
}

#[test]
fn tier1_localized_subtree_spooling_and_schema_false_annotation_discard() {
    let schema = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","payload"],"properties":{"id":{"type":"integer"},"payload":{"oneOf":[{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}},{"type":"object","required":["b"],"properties":{"b":{"type":"string"}}}]}}}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    ).unwrap();
    let mut s = ValidateScratch::new();
    let ok = validate_json_bytes(
        &schema,
        br#"{"id":1,"payload":{"a":7}}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(ok.valid && ok.stats.spooled_subtrees == 1);
    let bad = validate_json_bytes(
        &schema,
        br#"{"id":1,"payload":{"a":7,"b":"x"}}"#,
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(
        !bad.valid
            && bad.details[0].instance_path == "/payload"
            && bad.details[0].rule_id == "oneOf"
    );

    let discard = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","anyOf":[{"properties":{"foo":{"type":"string"}},"required":["missing_req"]},{"properties":{"bar":{"type":"integer"}}}],"unevaluatedProperties":false}"##, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    assert!(
        !validate_json_bytes(
            &discard,
            br#"{"foo":"hi","bar":1}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        validate_json_bytes(
            &discard,
            br#"{"bar":1}"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );

    let mut res = MapResolver::new();
    res.insert("https://example.com/inner", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/inner","$defs":{"t":{"$anchor":"x","type":"string"}},"$dynamicRef":"#x"}"##.to_vec());
    let outer = load_json_schema(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/outer","$defs":{"override":{"$dynamicAnchor":"x","type":"integer"}},"$ref":"https://example.com/inner"}"##, &SchemaLoadOptions::default(), &res).unwrap();
    assert!(validate_json_bytes(&outer, br#""ok""#, &ValidateOptions::default(), &mut s).valid);
    assert!(!validate_json_bytes(&outer, b"123", &ValidateOptions::default(), &mut s).valid);

    let low = ValidateOptions {
        max_steps: 1,
        ..ValidateOptions::default()
    };
    let trunc = validate_json_bytes(&schema, br#"{"id":1,"payload":{"a":7}}"#, &low, &mut s);
    assert!(!trunc.valid && trunc.truncated);
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd10_validates_namespaces_counting_automaton_facets_and_xsi_nil() {
    use crate::ops::schema::load_xsd_schema;
    let xsd = br#"<?xml version="1.0"?><xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:ord" xmlns:t="urn:ord" elementFormDefault="qualified"><xs:simpleType name="Code"><xs:restriction base="xs:token"><xs:pattern value="[A-Z]{2}-[0-9]{2}"/></xs:restriction></xs:simpleType><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="item" type="t:Code" minOccurs="2" maxOccurs="3"/><xs:element name="note" type="xs:string" minOccurs="0" nillable="true"/></xs:sequence><xs:attribute name="id" type="xs:positiveInteger" use="required"/></xs:complexType></xs:element></xs:schema>"#;
    let doc = load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let mut s = ValidateScratch::new();
    assert!(validate_xml_bytes(&doc, br#"<o:order xmlns:o="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="7"><o:item> AB-12 </o:item><o:item>CD-34</o:item><o:note xsi:nil="true"/></o:order>"#, &ValidateOptions::default(), &mut s).valid);
    assert!(
        !validate_xml_bytes(
            &doc,
            br#"<order xmlns="urn:ord" id="7"><item>AB-12</item></order>"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(
        !validate_xml_bytes(
            &doc,
            br#"<order xmlns="urn:ord" id="0"><item>AB-12</item><item>CD-34</item></order>"#,
            &ValidateOptions::default(),
            &mut s
        )
        .valid
    );
    assert!(!validate_xml_bytes(&doc, br#"<order xmlns="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="1"><item>AB-12</item><item>CD-34</item><note xsi:nil="true">nope</note></order>"#, &ValidateOptions::default(), &mut s).valid);
}

#[cfg(feature = "__columnar")]
#[test]
fn vector_batch_pushdown_matches_tape_with_dict_bounds_and_dep_required() {
    use crate::model::columnar::{
        BufferBackingList, ColumnData, ColumnVector, LogicalType, StringView, ValidityBitmap,
        VectorBatch,
    };
    let doc = load_ddl_schema("CREATE TABLE t (id BIGINT NOT NULL CHECK (id >= 1 AND id <= 100), status VARCHAR(16) NOT NULL CHECK (status IN ('open','closed')))").unwrap();
    let dv = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::try_new_inline(b"open").unwrap(),
                StringView::try_new_inline(b"closed").unwrap(),
                StringView::try_new_inline(b"bad").unwrap(),
            ],
            buffers: BufferBackingList::Empty,
        },
    );
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 50, 10, 200]),
            ),
            ColumnVector::wrap_dictionary(vec![0, 1, 2, 0], &dv),
        ],
        4,
        0,
    );
    let mut s = ValidateScratch::new();
    let rep = validate_batch_named(
        &doc,
        &batch,
        &["id", "status"],
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(!rep.valid && rep.stats.rows_validated == 4 && rep.result.error_count == 2);

    let dep_doc = load_json_schema(
        br#"{"type":"object","dependentRequired":{"card":["cvv"]}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut card = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
    let mut cvv = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![111, 222, 333]));
    let mut abs = ValidityBitmap::all_null(3);
    abs.set_valid(1);
    cvv.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs)));
    card.set_absent(2);
    let dep_rep = validate_batch_named(
        &dep_doc,
        &VectorBatch::dense(vec![card, cvv], 3, 0),
        &["card", "cvv"],
        &ValidateOptions::default(),
        &mut s,
    );
    assert!(
        !dep_rep.valid
            && dep_rep.result.error_count == 1
            && dep_rep.details[0].rule_id == "dependentRequired"
            && dep_rep.details[0].instance_path == "/1"
    );
}

#[test]
fn base64_numeric_cousin_isolation_spool_and_format_edges() {
    let mut s = ValidateScratch::new();
    let def = ValidateOptions::default();

    // base64 underflow on "=" / "=="
    assert_eq!(decoded_b64_len(b"="), None);
    assert_eq!(decoded_b64_len(b"=="), None);
    assert_eq!(decoded_b64_len(b"==="), None);
    assert_eq!(decoded_b64_len(b"YQ=="), Some(1));

    // Tier 1 rejects 1e100 against Numeric, Const, and Enum (matching Tier 2)
    for sch in [
        r#"{"type":"number","maximum":10}"#,
        r#"{"const":1}"#,
        r#"{"enum":[1,2]}"#,
    ] {
        let doc = load_json_schema(
            sch.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let r1 = validate_json_bytes(&doc, b"1e100", &def, &mut s);
        let tape = json::build(b"1e100").unwrap();
        let r2 = validate_tape(&doc, &tape, &def, &mut s);
        assert!(!r1.valid && !r2.valid, "sch={sch}");
    }

    // cousin isolation with $ref / anyOf + dual unevaluatedProperties/unevaluatedItems
    let ref_cousin = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$defs":{"has_a":{"properties":{"a":true}}},"allOf":[{"$ref":"#/$defs/has_a"},{"unevaluatedProperties":false}]}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(!validate_json_bytes(&ref_cousin, br#"{"a":1}"#, &def, &mut s).valid);

    let any_cousin = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"unevaluatedProperties":false},{"anyOf":[{"properties":{"a":true}}]}]}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(!validate_json_bytes(&any_cousin, br#"{"a":1}"#, &def, &mut s).valid);

    let dual_uneval = load_json_schema(
        br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":true}}],"unevaluatedProperties":false,"unevaluatedItems":false}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(validate_json_bytes(&dual_uneval, br#"{"a":1}"#, &def, &mut s).valid);
    assert!(!validate_json_bytes(&dual_uneval, br#"{"a":1,"b":2}"#, &def, &mut s).valid);
    assert!(!validate_json_bytes(&dual_uneval, br#"[1]"#, &def, &mut s).valid);

    // lazy Tier 1 paths preserve RFC 6901 escaping and array indices
    let p_doc = load_json_schema(
        br#"{"type":"object","properties":{"a~b/c":{"type":"array","items":{"type":"integer"}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep = validate_json_bytes(&p_doc, br#"{"a~b/c":[1,"bad"]}"#, &def, &mut s);
    assert!(!rep.valid && rep.details[0].instance_path == "/a~0b~1c/1");

    // T1Sink::spool fails closed on out-of-bounds slice and invalid JSON syntax
    let sp_doc = load_json_schema(
        br#"{"oneOf":[{"type":"integer"},{"type":"string"}]}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let shallow = ValidateOptions {
        max_depth: 2,
        ..ValidateOptions::default()
    };
    {
        let mut sink = T1Sink {
            doc: &sp_doc,
            root: sp_doc.root,
            src: b"{bad",
            opts: &def,
            scratch: &mut s,
            cancel: None,
            diag: Diag::new(&def, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: false,
        };
        sink.spool(10, 20, sp_doc.root);
        let r_oob = sink.diag.finish(sink.tier, sink.stats);
        assert!(!r_oob.valid && r_oob.truncated);
    }
    {
        let mut sink = T1Sink {
            doc: &sp_doc,
            root: sp_doc.root,
            src: b"{bad",
            opts: &def,
            scratch: &mut s,
            cancel: None,
            diag: Diag::new(&def, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: false,
        };
        sink.spool(0, 4, sp_doc.root);
        let r_syn = sink.diag.finish(sink.tier, sink.stats);
        assert!(!r_syn.valid && r_syn.truncated);
    }

    // depth cap in tape_eq_lit / tape_eq on deep tape
    let deep_tape = json::build(b"[[[[1]]]]").unwrap();
    let deep_c = load_json_schema(
        br#"{"const":[[[[1]]]]}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let dc_rep = validate_tape(&deep_c, &deep_tape, &shallow, &mut s);
    assert!(!dc_rep.valid && dc_rep.truncated);

    // RFC / XSD format edge cases
    assert!(!validate_format(StringFormat::Time, "12:00:00z", true));
    assert!(!validate_format(StringFormat::Time, "12:00:00+14:01", true));
    assert!(validate_format(StringFormat::Time, "12:00:00+14:00", true));
    assert!(!validate_format(StringFormat::Time, "23:59:60Z", true));
    assert!(!validate_format(StringFormat::Date, "0000-01-01", true));
    assert!(validate_format(StringFormat::Date, "10000-01-01", true));
    assert!(!validate_format(StringFormat::Date, "00001-01-01", true));
    assert!(!validate_format(
        StringFormat::Uri,
        "https://a.com#a#b",
        false
    ));
    assert!(!validate_format(
        StringFormat::Uri,
        "https://a.com/[bad]",
        false
    ));
    assert!(validate_format(
        StringFormat::Uri,
        "https://[::1]:8080/ok",
        false
    ));
    assert!(!validate_format(
        StringFormat::Iri,
        "https://a.com/\u{0085}",
        false
    ));
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd10_list_facets_int_float_lex_global_any_and_steps() {
    use crate::ops::schema::load_xsd_schema;
    let mut s = ValidateScratch::new();
    let def = ValidateOptions::default();

    // NMTOKENS rejects empty string; list restriction maxLength enforced
    let x_list = load_xsd_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:simpleType><xs:restriction base="xs:NMTOKENS"><xs:maxLength value="2"/></xs:restriction></xs:simpleType></xs:element></xs:schema>"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(!validate_xml_bytes(&x_list, b"<r></r>", &def, &mut s).valid);
    assert!(validate_xml_bytes(&x_list, b"<r>a b</r>", &def, &mut s).valid);
    assert!(!validate_xml_bytes(&x_list, b"<r>a b c</r>", &def, &mut s).valid);

    // xs:integer rejects "1.0" and "1e2"
    let x_int = load_xsd_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:integer"/></xs:schema>"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(validate_xml_bytes(&x_int, b"<r>-42</r>", &def, &mut s).valid);
    assert!(!validate_xml_bytes(&x_int, b"<r>1.0</r>", &def, &mut s).valid);
    assert!(!validate_xml_bytes(&x_int, b"<r>1e2</r>", &def, &mut s).valid);

    // xs:double lexical space
    let x_dbl = load_xsd_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:double"/></xs:schema>"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    for ok in ["INF", "-INF", "NaN", "1.5e-2"] {
        assert!(
            validate_xml_bytes(&x_dbl, format!("<r>{ok}</r>").as_bytes(), &def, &mut s).valid,
            "{ok}"
        );
    }
    for bad in ["inf", "infinity", "nan", "+INF", "-NaN"] {
        assert!(
            !validate_xml_bytes(&x_dbl, format!("<r>{bad}</r>").as_bytes(), &def, &mut s).valid,
            "{bad}"
        );
    }

    // xs:any strict resolves ONLY global declarations, never local elements
    let x_any = load_xsd_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:any processContents="strict"/></xs:sequence></xs:complexType></xs:element><xs:element name="other"><xs:complexType><xs:sequence><xs:element name="localOnly" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(!validate_xml_bytes(&x_any, b"<r><localOnly>hi</localOnly></r>", &def, &mut s).valid);
    assert!(
        validate_xml_bytes(
            &x_any,
            b"<r><other><localOnly>hi</localOnly></other></r>",
            &def,
            &mut s
        )
        .valid
    );

    // max_steps respected inside xs:list loop
    let low = ValidateOptions {
        max_steps: 4,
        ..ValidateOptions::default()
    };
    let rep = validate_xml_bytes(&x_list, b"<r>a b c d e f</r>", &low, &mut s);
    assert!(!rep.valid && rep.truncated);
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_absent_f64_trailing_extra_sel_and_pushdowns() {
    use crate::model::columnar::{
        BufferBackingList, ColumnData, ColumnVector, LogicalType, StringView, ValidityBitmap,
        VectorBatch,
    };
    let mut s = ValidateScratch::new();
    let def = ValidateOptions::default();

    // absent optional cell with placeholder 0 must NOT be rejected by minimum: 10
    let opt_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut x = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![15, 0, 20]));
    let mut abs = ValidityBitmap::all_null(3);
    abs.set_valid(1);
    x.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs)));
    assert!(
        validate_batch_named(
            &opt_doc,
            &VectorBatch::dense(vec![x], 3, 0),
            &["x"],
            &def,
            &mut s
        )
        .valid
    );

    // exact cmp_decimal_vs_f64 rejects 9007199254740992.0 against minimum: 9007199254740993
    let f64_doc = load_json_schema(
        br#"{"type":"object","properties":{"v":{"type":"number","minimum":9007199254740993}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let fcol = ColumnVector::new(
        LogicalType::Float64,
        ColumnData::FlatF64(vec![9007199254740992.0, 9007199254740994.0]),
    );
    let frep = validate_batch_named(
        &f64_doc,
        &VectorBatch::dense(vec![fcol], 2, 0),
        &["v"],
        &def,
        &mut s,
    );
    assert!(!frep.valid && frep.result.error_count == 1 && frep.details[0].instance_path == "/0/v");

    // trailing validity bitmap words past raw_len do not skip value checks
    let mut tcol = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 5]));
    let mut big_vbm = ValidityBitmap::all_valid(128);
    big_vbm.set_null(70); // bit past raw_len=2
    tcol.set_validity_and_absent(Some(big_vbm), None);
    let trep = validate_batch_named(
        &opt_doc,
        &VectorBatch::dense(vec![tcol], 2, 0),
        &["x"],
        &def,
        &mut s,
    );
    assert!(!trep.valid && trep.result.error_count == 2);

    // extra unnamed columns past obj.props.len() rejected when additionalProperties: false
    let closed = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"}},"additionalProperties":false}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let b_extra = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![2])),
        ],
        1,
        0,
    );
    assert!(!validate_batch(&closed, &b_extra, &def, &mut s).valid);

    // StringView, FlatU64, FlatI128, multipleOf, and batch.sel pushdowns
    let p_doc = load_json_schema(
        br#"{"type":"object","properties":{"u":{"type":"integer","minimum":10,"multipleOf":5},"d":{"type":"number","minimum":1.5},"s":{"type":"string","minLength":3}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![10, 12, 15])),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 10,
                    scale: 1,
                },
                ColumnData::FlatI128(vec![15, 10, 20]),
            ),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![
                        StringView::try_new_inline(b"abc").unwrap(),
                        StringView::try_new_inline(b"x").unwrap(),
                        StringView::try_new_inline(b"xyz").unwrap(),
                    ],
                    buffers: BufferBackingList::Empty,
                },
            ),
        ],
        3,
        0,
    );
    // Select only rows 0 and 2 (both valid; row 1 has violations in all 3 cols!)
    batch.sel = Some(vec![0, 2]);
    assert!(validate_batch_named(&p_doc, &batch, &["u", "d", "s"], &def, &mut s).valid);
    batch.sel = Some(vec![1]);
    let bad_sel = validate_batch_named(&p_doc, &batch, &["u", "d", "s"], &def, &mut s);
    assert!(!bad_sel.valid && bad_sel.result.error_count == 3);

    // large dictionary (> MAX_DICT_PUSH) with null in values & col.validity() == None
    #[cfg(not(miri))]
    {
        let n = MAX_DICT_PUSH + 2;
        let mut dv = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1; n]));
        let mut dv_bm = ValidityBitmap::all_valid(n);
        dv_bm.set_null(n - 1);
        dv.set_validity_and_absent(Some(dv_bm), None);
        let dcol = ColumnVector::wrap_dictionary(vec![0, (n - 1) as u32], &dv);
        let int_doc = load_json_schema(
            br#"{"type":"object","properties":{"k":{"type":"integer"}}}"#,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let drep = validate_batch_named(
            &int_doc,
            &VectorBatch::dense(vec![dcol], 2, 0),
            &["k"],
            &def,
            &mut s,
        );
        assert!(
            !drep.valid && drep.result.error_count == 1 && drep.details[0].instance_path == "/1/k"
        );
    }
}

#[test]
fn scalar_combinator_step_overflow_allof_rollback_and_unique_items_depth() {
    let mut s = ValidateScratch::default();

    // `not` and `if`/`then`/`else` must never return `valid: true` when `max_steps`
    // overflows while `diag.silent == true`.
    let not_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    for limit in [1usize, 2, 3] {
        let opts = ValidateOptions {
            max_steps: limit,
            ..ValidateOptions::default()
        };
        let rep = validate_json_bytes(&not_doc, br#"{"x":"hello"}"#, &opts, &mut s);
        assert!(
            !rep.valid && rep.result.error_count >= 1,
            "not with max_steps={limit} must never return valid:true, got {rep:?}"
        );
    }

    let ite_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"if":{"type":"string"},"then":{"minLength":99}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    for limit in [1usize, 2, 3] {
        let opts = ValidateOptions {
            max_steps: limit,
            ..ValidateOptions::default()
        };
        let rep = validate_json_bytes(&ite_doc, br#"{"x":"hello"}"#, &opts, &mut s);
        assert!(
            !rep.valid && rep.result.error_count >= 1,
            "if-then-else with max_steps={limit} must never return valid:true, got {rep:?}"
        );
    }

    // `allOf` where branch 0 fails and branch 1 falls back to `spool()` via max_depth
    // must NOT duplicate branch 0's error.
    let allof_doc = load_json_schema(
        br##"{
            "$defs": {
                "r1": {"$ref": "#/$defs/r2"},
                "r2": {"$ref": "#/$defs/r3"},
                "r3": {"$ref": "#/$defs/r4"},
                "r4": {"type": "integer"}
            },
            "type": "object",
            "properties": {
                "x": {
                    "allOf": [
                        {"type": "integer", "minimum": 10},
                        {"$ref": "#/$defs/r1"}
                    ]
                }
            }
        }"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let allof_opts = ValidateOptions {
        max_depth: 3,
        max_errors: 16,
        ..ValidateOptions::default()
    };
    let allof_rep = validate_json_bytes(&allof_doc, br#"{"x":5}"#, &allof_opts, &mut s);
    let min_errs = allof_rep
        .details
        .iter()
        .filter(|d| d.rule_id == "minimum")
        .count();
    assert!(
        !allof_rep.valid && min_errs == 1,
        "expected exactly 1 minimum error (no duplicate from spool fallback), got {allof_rep:?}"
    );

    // `finish_unique_large_or_container` must record an error and set `truncated = true`
    // when `json::build_with_options(sub, po)` fails (never silently pass `uniqueItems: true`).
    let uq_doc = load_json_schema(
        br#"{"type":"array","uniqueItems":true}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let uq_src = br#"[[[1]],[[1]]]"#;
    let uq_opts = ValidateOptions {
        max_depth: 2,
        ..ValidateOptions::default()
    };
    let mut sink = T1Sink {
        doc: &uq_doc,
        root: uq_doc.root,
        src: uq_src,
        opts: &uq_opts,
        scratch: &mut s,
        cancel: None,
        diag: Diag::new(&uq_opts, "json"),
        frames: Vec::new(),
        stats: ValidationStats::default(),
        nodes: 0,
        tier: ExecTier::Tier2TapeVec,
        root_pending: false,
    };
    sink.finish_unique_large_or_container(
        uq_doc.root,
        UniqueArrState {
            base: 0,
            arr_start: 0,
            has_container: true,
            dup_found: false,
        },
        uq_src.len() - 1,
    );
    let uq_rep = sink.diag.finish(sink.tier, sink.stats);
    assert!(
        !uq_rep.valid && uq_rep.truncated && uq_rep.result.error_count == 1,
        "finish_unique_large_or_container parse error must fail closed, got {uq_rep:?}"
    );
}

#[test]
fn cancel_token_aborts_tier1_and_tier2_without_inverting_silent_probes() {
    struct AlwaysCancel;
    impl CancelToken for AlwaysCancel {
        fn is_cancelled(&self) -> bool {
            true
        }
    }
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();

    // Tier 1 JSON with `not` (must not invert cancel to valid=true).
    let t1_doc = load_json_schema(
        br#"{"not":{"type":"string"}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep1 = validate_json_bytes_with_cancel(
        &t1_doc,
        br#""hello""#,
        &opts,
        &mut sc,
        Some(&AlwaysCancel),
    );
    assert!(rep1.cancelled && rep1.truncated && !rep1.valid, "{rep1:?}");

    // Tier 2 JSON cancels before parsing invalid JSON syntax.
    let t2_json_doc = load_json_schema(
        br#"{"type":"object","unevaluatedProperties":false}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep1_t2 = validate_json_bytes_with_cancel(
        &t2_json_doc,
        br#"{not valid json"#,
        &opts,
        &mut sc,
        Some(&AlwaysCancel),
    );
    assert!(
        rep1_t2.cancelled && rep1_t2.truncated && !rep1_t2.valid,
        "{rep1_t2:?}"
    );

    // Tier 2 Tape with `not`, `if/then/else`, `anyOf`, `oneOf`, `contains`.
    let t2_doc = load_json_schema(
        br#"{"allOf":[{"not":{"type":"integer"}},{"if":{"type":"array"},"then":{"contains":{"type":"integer"}},"else":{"type":"null"}},{"anyOf":[{"type":"array"},{"type":"string"}]},{"oneOf":[{"type":"array"},{"type":"object"}]}]}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let tape = json::build(br#"[1,2]"#).unwrap();
    let rep2 = validate_tape_with_cancel(&t2_doc, &tape, &opts, &mut sc, Some(&AlwaysCancel));
    assert!(rep2.cancelled && rep2.truncated && !rep2.valid, "{rep2:?}");

    // Diag::merge propagates cancelled.
    let mut parent = Diag::new(&opts, "json");
    parent.merge(rep2, None);
    let merged = parent.finish(ExecTier::Tier2TapeVec, ValidationStats::default());
    assert!(
        merged.cancelled && merged.truncated && !merged.valid,
        "{merged:?}"
    );

    // XSD union cancellation (when fmt-xml enabled).
    #[cfg(feature = "fmt-xml")]
    {
        let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
          <xs:element name="v">
            <xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType>
          </xs:element>
        </xs:schema>"#;
        let xdoc =
            crate::ops::schema::load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver)
                .unwrap();
        let xrep = validate_xml_bytes_with_cancel(
            &xdoc,
            br#"<v>42</v>"#,
            &opts,
            &mut sc,
            Some(&AlwaysCancel),
        );
        assert!(xrep.cancelled && xrep.truncated && !xrep.valid, "{xrep:?}");

        // XML cancels before parsing malformed XML.
        let xrep_bad = validate_xml_bytes_with_cancel(
            &xdoc,
            br#"<unclosed"#,
            &opts,
            &mut sc,
            Some(&AlwaysCancel),
        );
        assert!(
            xrep_bad.cancelled && xrep_bad.truncated && !xrep_bad.valid,
            "{xrep_bad:?}"
        );
    }
}

#[test]
fn max_nodes_enforced_on_json_and_tape() {
    let doc = load_json_schema(
        br#"{"type":"array"}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let tight = ValidateOptions::default().with_max_nodes(Some(3));
    let mut sc = ValidateScratch::new();

    // Streamable JSON schema enforces max_nodes in Tier 1 streaming.
    let rep_json = validate_json_bytes(&doc, br#"[1,2,3,4]"#, &tight, &mut sc);
    assert!(!rep_json.valid, "expected max_nodes failure on JSON");
    assert!(rep_json.truncated, "expected truncated=true on max_nodes");
    assert_eq!(rep_json.max_tier_used, ExecTier::Tier1Stream);
    assert_eq!(
        rep_json.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    // Large 50,000-element JSON array fails fast under max_nodes = Some(50).
    let mut big = Vec::with_capacity(100_002);
    big.push(b'[');
    for i in 0..50_000 {
        if i > 0 {
            big.push(b',');
        }
        big.push(b'0');
    }
    big.push(b']');
    let cap50 = ValidateOptions::default().with_max_nodes(Some(50));
    let rep_big = validate_json_bytes(&doc, &big, &cap50, &mut sc);
    assert!(!rep_big.valid, "expected max_nodes failure on large array");
    assert!(rep_big.truncated, "expected truncated=true on large array");
    assert_eq!(rep_big.max_tier_used, ExecTier::Tier1Stream);
    assert_eq!(
        rep_big.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    // Non-streamable JSON schema (with `not`) enforces max_nodes during TapeSink build.
    let doc_t2 = load_json_schema(
        br#"{"allOf":[{"type":"array"},{"not":{"type":"string"}}]}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep_json_t2 = validate_json_bytes(&doc_t2, br#"[1,2,3,4]"#, &tight, &mut sc);
    assert!(!rep_json_t2.valid, "expected max_nodes failure on T2 JSON");
    assert!(rep_json_t2.truncated, "expected truncated=true on T2 JSON");
    assert_eq!(rep_json_t2.max_tier_used, ExecTier::Tier2TapeVec);
    assert_eq!(
        rep_json_t2.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    let rep_big_t2 = validate_json_bytes(&doc_t2, &big, &cap50, &mut sc);
    assert!(!rep_big_t2.valid, "expected max_nodes failure on large T2");
    assert!(rep_big_t2.truncated, "expected truncated=true on large T2");
    assert_eq!(rep_big_t2.max_tier_used, ExecTier::Tier2TapeVec);
    assert_eq!(
        rep_big_t2.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    // Unconstrained object schema with skipped array property still enforces max_nodes.
    let doc_obj = load_json_schema(
        br#"{"type":"object","properties":{"a":true}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut big_obj = Vec::with_capacity(big.len() + 6);
    big_obj.extend_from_slice(br#"{"a":"#);
    big_obj.extend_from_slice(&big);
    big_obj.push(b'}');
    let rep_obj = validate_json_bytes(&doc_obj, &big_obj, &cap50, &mut sc);
    assert!(!rep_obj.valid, "expected max_nodes failure on skipped prop");
    assert!(rep_obj.truncated, "expected truncated=true on skipped prop");
    assert_eq!(
        rep_obj.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    // Direct tape validation enforces max_nodes.
    let tape = json::build(br#"[1,2,3,4]"#).unwrap();
    let rep_tape = validate_tape(&doc, &tape, &tight, &mut sc);
    assert!(!rep_tape.valid, "expected max_nodes failure on tape");
    assert!(rep_tape.truncated, "expected truncated=true on tape");
    assert_eq!(rep_tape.max_tier_used, ExecTier::Tier2TapeVec);
    assert_eq!(
        rep_tape.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );

    // Small doc within max_nodes passes.
    let rep_ok = validate_json_bytes(&doc, br#"[1]"#, &tight, &mut sc);
    assert!(rep_ok.valid, "expected small JSON doc to pass: {rep_ok:?}");
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xml_depth_and_node_limits_distinguished() {
    let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="a">
        <xs:complexType><xs:sequence>
          <xs:element name="b">
            <xs:complexType><xs:sequence>
              <xs:element name="c" type="xs:string"/>
            </xs:sequence></xs:complexType>
          </xs:element>
        </xs:sequence></xs:complexType>
      </xs:element>
    </xs:schema>"#;
    let xdoc =
        crate::ops::schema::load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver)
            .unwrap();
    let xml = b"<a><b><c/></b></a>";
    let mut sc = ValidateScratch::new();

    for max_nodes in [Some(100), None] {
        let mut opts = ValidateOptions::default().with_max_nodes(max_nodes);
        opts.max_depth = 2;
        let rep = validate_xml_bytes(&xdoc, xml, &opts, &mut sc);
        assert!(
            !rep.valid,
            "expected depth failure (max_nodes={max_nodes:?}): {rep:?}"
        );
        assert!(
            rep.truncated,
            "expected truncated=true (max_nodes={max_nodes:?})"
        );
        assert_eq!(rep.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(rep.details.first().map(|d| d.rule_id), Some("max-depth"));
        assert_eq!(
            rep.result.findings[0].loc.as_ref().map(|l| l.offset),
            Some(6),
            "expected exact byte offset of <c/>"
        );
    }

    let opts_nodes = ValidateOptions::default().with_max_nodes(Some(2));
    let rep_nodes = validate_xml_bytes(&xdoc, xml, &opts_nodes, &mut sc);
    assert!(
        !rep_nodes.valid,
        "expected node limit failure: {rep_nodes:?}"
    );
    assert!(rep_nodes.truncated, "expected truncated=true on max-nodes");
    assert_eq!(rep_nodes.max_tier_used, ExecTier::Tier2TapeVec);
    assert_eq!(
        rep_nodes.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );
    assert_eq!(
        rep_nodes.result.findings[0].loc.as_ref().map(|l| l.offset),
        Some(0),
        "expected exact failing byte offset of <a> for XML max_nodes=2"
    );

    let opts_nodes_3 = ValidateOptions::default().with_max_nodes(Some(3));
    let rep_nodes_3 = validate_xml_bytes(&xdoc, xml, &opts_nodes_3, &mut sc);
    assert!(
        !rep_nodes_3.valid,
        "expected node limit failure: {rep_nodes_3:?}"
    );
    assert!(
        rep_nodes_3.truncated,
        "expected truncated=true on max-nodes=3"
    );
    assert_eq!(rep_nodes_3.max_tier_used, ExecTier::Tier2TapeVec);
    assert_eq!(
        rep_nodes_3.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );
    assert_eq!(
        rep_nodes_3.result.findings[0]
            .loc
            .as_ref()
            .map(|l| l.offset),
        Some(3),
        "expected exact failing byte offset of <b> for XML max_nodes=3"
    );

    let rep_self_close = validate_xml_bytes(&xdoc, b"<a/>", &opts_nodes, &mut sc);
    assert!(
        !rep_self_close.valid,
        "expected node limit failure on <a/>: {rep_self_close:?}"
    );
    assert!(rep_self_close.truncated);
    assert_eq!(
        rep_self_close.details.first().map(|d| d.rule_id),
        Some("max-nodes")
    );
    assert_eq!(
        rep_self_close.result.findings[0]
            .loc
            .as_ref()
            .map(|l| l.offset),
        Some(0),
        "expected exact failing byte offset of <a/> for XML max_nodes=2"
    );
}

#[test]
fn t1_sink_stops_immediately_after_spool_truncation() {
    // Default ValidateOptions: fail_fast = false, max_errors = 64.
    let schema =
        br#"{"type":"object","properties":{"a":{"not":{"type":"null"}},"b":{"type":"integer"}}}"#;
    let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let src = br#"{"a":{"x":[1,2,3]},"b":"wrong"}"#;
    let mut sc = ValidateScratch::new();

    // 1. max_nodes truncation inside spool() must stop before checking "b".
    let opts_nodes = ValidateOptions::default().with_max_nodes(Some(3));
    assert!(!opts_nodes.fail_fast);
    assert_eq!(opts_nodes.max_errors, 64);
    let rep_nodes = validate_json_bytes(&doc, src, &opts_nodes, &mut sc);
    assert!(rep_nodes.truncated);
    assert_eq!(rep_nodes.details.len(), 1, "got: {rep_nodes:?}");
    assert_eq!(rep_nodes.details[0].rule_id, "max-nodes");

    // 2. max_depth truncation inside spool() must stop before checking "b".
    let opts_depth = ValidateOptions {
        max_depth: 2,
        ..ValidateOptions::default()
    };
    let rep_depth = validate_json_bytes(&doc, src, &opts_depth, &mut sc);
    assert!(rep_depth.truncated);
    assert_eq!(rep_depth.details.len(), 1, "got: {rep_depth:?}");
    assert_eq!(rep_depth.details[0].rule_id, "max-depth");

    // 3. max_steps truncation inside spool() must stop before checking "b".
    let s_allof =
        br#"{"type":"object","properties":{"a":{"allOf":[{"type":"object"}]},"b":{"type":"integer"}}}"#;
    let doc_allof =
        load_json_schema(s_allof, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let opts_steps = ValidateOptions {
        max_steps: 4,
        ..ValidateOptions::default()
    };
    let rep_steps = validate_json_bytes(&doc_allof, src, &opts_steps, &mut sc);
    assert!(rep_steps.truncated);
    assert_eq!(rep_steps.details.len(), 1, "got: {rep_steps:?}");
    assert_eq!(rep_steps.details[0].rule_id, "max-steps");

    // 4. skipped_subtrees matches with and without max_nodes for both scalar and container skips.
    let s2 = br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#;
    let doc2 = load_json_schema(s2, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let src2 = br#"{"keep":1,"skip_scalar":"x","skip_obj":{"k":2}}"#;
    let rep_unbounded = validate_json_bytes(&doc2, src2, &ValidateOptions::default(), &mut sc);
    let rep_bounded = validate_json_bytes(
        &doc2,
        src2,
        &ValidateOptions::default().with_max_nodes(Some(100)),
        &mut sc,
    );
    assert!(rep_unbounded.valid && rep_bounded.valid);
    assert_eq!(rep_unbounded.stats.skipped_subtrees, 2);
    assert_eq!(
        rep_bounded.stats.skipped_subtrees,
        rep_unbounded.stats.skipped_subtrees
    );
}

#[test]
fn tape_val_eval_silent_propagates_max_steps_and_max_depth() {
    let cases: &[(&str, &[u8], &[u8])] = &[
        ("not-depth", br#"{"not":{"type":"object"}}"#, br#"{"x":1}"#),
        (
            "if-depth",
            br#"{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"object"}}"#,
            br#"{"x":1}"#,
        ),
        (
            "oneOf-depth",
            br#"{"oneOf":[{"type":"object"},{"type":"integer"}]}"#,
            br#"{"x":1}"#,
        ),
    ];
    let mut sc = ValidateScratch::new();

    for &(name, schema, src) in cases {
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

        // Direct Tier 2 hitting max_depth inside eval_silent.
        let opts_d = ValidateOptions {
            max_depth: 0,
            ..ValidateOptions::default()
        };
        let rep_d = validate_tape_node(&doc, doc.root, &tape, 0, &opts_d, &mut sc, 0, "", None);
        assert!(
            !rep_d.valid && rep_d.truncated && !rep_d.details.is_empty(),
            "{name} tier2 max_depth: {rep_d:?}"
        );
        assert_eq!(rep_d.details[0].rule_id, "max-depth", "{name}: {rep_d:?}");

        // Direct Tier 2 hitting max_steps inside eval_silent.
        let opts_s = ValidateOptions {
            max_steps: 1,
            ..ValidateOptions::default()
        };
        let rep_s = validate_tape_node(&doc, doc.root, &tape, 0, &opts_s, &mut sc, 0, "", None);
        assert!(
            !rep_s.valid && rep_s.truncated && !rep_s.details.is_empty(),
            "{name} tier2 max_steps: {rep_s:?}"
        );
        assert_eq!(rep_s.details[0].rule_id, "max-steps", "{name}: {rep_s:?}");
    }

    // Tier 1 spool() with trailing invalid sibling "b":"wrong".
    let spool_cases: &[(&str, &[u8], &str, usize, usize)] = &[
        (
            "not-spool-depth",
            br#"{"type":"object","properties":{"a":{"not":{"type":"object","properties":{"x":{"not":{"type":"string"}}}}},"b":{"type":"integer"}}}"#,
            "max-depth",
            2,
            ValidateOptions::default().max_steps,
        ),
        (
            "not-spool-steps",
            br#"{"type":"object","properties":{"a":{"not":{"type":"object"}},"b":{"type":"integer"}}}"#,
            "max-steps",
            ValidateOptions::default().max_depth,
            2,
        ),
        (
            "if-spool-depth",
            br#"{"type":"object","properties":{"a":{"if":{"type":"object","properties":{"x":{"not":{"type":"string"}}}},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#,
            "max-depth",
            2,
            ValidateOptions::default().max_steps,
        ),
        (
            "if-spool-steps",
            br#"{"type":"object","properties":{"a":{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#,
            "max-steps",
            ValidateOptions::default().max_depth,
            2,
        ),
        (
            "oneOf-spool-depth",
            br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object","properties":{"x":{"not":{"type":"string"}}}},{"type":"integer"}]},"b":{"type":"integer"}}}"#,
            "max-depth",
            2,
            ValidateOptions::default().max_steps,
        ),
        (
            "oneOf-spool-steps",
            br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object"},{"type":"integer"}]},"b":{"type":"integer"}}}"#,
            "max-steps",
            ValidateOptions::default().max_depth,
            2,
        ),
    ];
    let src = br#"{"a":{"x":1},"b":"wrong"}"#;
    for &(name, schema, expected_rule, max_depth, max_steps) in spool_cases {
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let opts = ValidateOptions {
            max_depth,
            max_steps,
            ..ValidateOptions::default()
        };
        let rep = validate_json_bytes(&doc, src, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated && !rep.details.is_empty(),
            "{name}: {rep:?}"
        );
        assert_eq!(rep.details[0].rule_id, expected_rule, "{name}: {rep:?}");
        assert_eq!(
            rep.details.len(),
            1,
            "{name} should stop before trailing invalid sibling b: {rep:?}"
        );
    }
}

#[test]
fn tape_val_eval_silent_fails_fast_when_already_truncated() {
    let mut sc = ValidateScratch::new();
    let tail_cases: &[(&str, &[u8], &[u8])] = &[
        (
            "allOf-if",
            br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"null"}}]}"#,
            br#"{"x":{}}"#,
        ),
        (
            "allOf-anyOf",
            br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"anyOf":[{"type":"string"},{"type":"integer"}]}]}"#,
            br#"{"x":{}}"#,
        ),
        (
            "allOf-oneOf",
            br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"oneOf":[{"type":"string"},{"type":"integer"}]}]}"#,
            br#"{"x":{}}"#,
        ),
        (
            "allOf-not",
            br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"not":{"type":"object"}}]}"#,
            br#"{"x":{}}"#,
        ),
        (
            "items-contains",
            br#"{"type":"array","items":{"type":"object","properties":{"x":{"type":"object"}}},"contains":{"type":"string"},"unevaluatedItems":false}"#,
            br#"[{"x":{}}]"#,
        ),
        (
            "contains-unique-uneval",
            br#"{"type":"array","contains":{"type":"object","properties":{"x":{"type":"object"}}},"uniqueItems":true,"unevaluatedItems":false}"#,
            br#"[{"x":{}},{"x":{}}]"#,
        ),
    ];

    for &(name, schema, src) in tail_cases {
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

        for (mode, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 1,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 2,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_tape_node(&doc, doc.root, &tape, 0, &opts, &mut sc, 0, "", None);
            assert!(
                !rep.valid && rep.truncated,
                "{name}/{mode} should be invalid+truncated: {rep:?}"
            );
            assert_eq!(
                rep.details.len(),
                1,
                "{name}/{mode} should not emit extra errors after truncation: {rep:?}"
            );
            assert_eq!(rep.details[0].rule_id, mode, "{name}/{mode}: {rep:?}");
        }
    }

    // uniqueItems hitting max-depth when steps == max_steps must not fall into unevaluatedItems.
    let uq_schema = br#"{"type":"array","uniqueItems":true,"unevaluatedItems":false}"#;
    let uq_doc =
        load_json_schema(uq_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let uq_tape =
        crate::formats::json::build_with_options(br#"[[1],[2]]"#, ParseOptions::default()).unwrap();
    let uq_opts = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        max_depth: 1,
        max_steps: 1,
        ..ValidateOptions::default()
    };
    let uq_rep = validate_tape_node(
        &uq_doc,
        uq_doc.root,
        &uq_tape,
        0,
        &uq_opts,
        &mut sc,
        0,
        "",
        None,
    );
    assert!(
        !uq_rep.valid && uq_rep.truncated,
        "uniqueItems should truncate: {uq_rep:?}"
    );
    assert_eq!(
        uq_rep.details.len(),
        1,
        "uniqueItems must not fall into eval_uneval: {uq_rep:?}"
    );
    assert_eq!(uq_rep.details[0].rule_id, "max-depth", "{uq_rep:?}");

    // Direct TapeVal::eval_silent check with pt == true (both silent = false and silent = true).
    let simple_doc = load_json_schema(
        br#"{"type":"object"}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let simple_tape =
        crate::formats::json::build_with_options(br#"{}"#, ParseOptions::default()).unwrap();
    let opts = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        ..ValidateOptions::default()
    };
    for silent_mode in [false, true] {
        let mut diag = Diag::new(&opts, "json");
        diag.truncated = true;
        diag.silent = silent_mode;
        let mut tv = TapeVal {
            doc: &simple_doc,
            tape: &simple_tape,
            opts: &opts,
            sc: &mut sc,
            cancel: None,
            diag,
            dyn_sc: DynScope::new(&simple_doc),
            stats: ValidationStats::default(),
            tier: ExecTier::Tier2TapeVec,
        };
        let res = tv.eval_silent(simple_doc.root, 0, 0, &mut Ann::default());
        assert_eq!(res, Err(()));
        assert_eq!(tv.stats.steps, 0);
        assert_eq!(tv.diag.silent_failed, silent_mode);
        assert!(tv.diag.details.is_empty());
    }
}

#[test]
fn nested_eval_silent_propagates_depth_steps_and_cancel() {
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            let cur = self.left.load(Ordering::Relaxed);
            if cur == 0 {
                true
            } else {
                self.left.fetch_sub(1, Ordering::Relaxed);
                false
            }
        }
    }

    struct NestedCase {
        name: &'static str,
        schema: &'static [u8],
        src: &'static [u8],
        max_depth: usize,
        max_steps: usize,
    }
    let cases = [
        NestedCase {
            name: "not-in-not",
            schema: br#"{"not":{"not":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#,
            src: br#"{"x":1}"#,
            max_depth: 2,
            max_steps: 3,
        },
        NestedCase {
            name: "oneOf-in-anyOf",
            schema: br#"{"anyOf":[{"oneOf":[{"type":"object","properties":{"x":{"type":"integer"}}},{"type":"string"}]},{"type":"null"}]}"#,
            src: br#"{"x":1}"#,
            max_depth: 2,
            max_steps: 3,
        },
        NestedCase {
            name: "contains-in-not",
            schema: br#"{"not":{"type":"array","contains":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#,
            src: br#"[{"x":1}]"#,
            max_depth: 2,
            max_steps: 3,
        },
    ];

    let mut sc = ValidateScratch::new();
    for NestedCase {
        name,
        schema,
        src,
        max_depth,
        max_steps,
    } in cases
    {
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

        let opts_d = ValidateOptions {
            max_depth,
            fail_fast: false,
            max_errors: 64,
            ..ValidateOptions::default()
        };
        let rep_d = validate_tape_node(&doc, doc.root, &tape, 0, &opts_d, &mut sc, 0, "", None);
        assert!(
            !rep_d.valid && rep_d.truncated && rep_d.details.len() == 1,
            "{name} max_depth: {rep_d:?}"
        );
        assert_eq!(rep_d.details[0].rule_id, "max-depth", "{name}: {rep_d:?}");

        let opts_s = ValidateOptions {
            max_steps,
            fail_fast: false,
            max_errors: 64,
            ..ValidateOptions::default()
        };
        let rep_s = validate_tape_node(&doc, doc.root, &tape, 0, &opts_s, &mut sc, 0, "", None);
        assert!(
            !rep_s.valid && rep_s.truncated && rep_s.details.len() == 1,
            "{name} max_steps: {rep_s:?}"
        );
        assert_eq!(rep_s.details[0].rule_id, "max-steps", "{name}: {rep_s:?}");

        let tok = CancelAfter {
            left: AtomicUsize::new(2),
        };
        let opts_c = ValidateOptions {
            fail_fast: false,
            max_errors: 64,
            ..ValidateOptions::default()
        };
        let rep_c = validate_tape_node(
            &doc,
            doc.root,
            &tape,
            0,
            &opts_c,
            &mut sc,
            0,
            "",
            Some(&tok),
        );
        assert!(
            !rep_c.valid && rep_c.truncated && rep_c.cancelled,
            "{name} cancel: {rep_c:?}"
        );
    }
}

#[test]
fn t1_sink_count_only_depth_cancel_and_skipped_parity() {
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            let cur = self.left.load(Ordering::Relaxed);
            if cur == 0 {
                true
            } else {
                self.left.fetch_sub(1, Ordering::Relaxed);
                false
            }
        }
    }

    let schema = br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#;
    let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let mut sc = ValidateScratch::new();

    // 1. CountOnly frame hitting max_depth inside a skipped container under max_nodes = Some.
    let deep_src = br#"{"a":[[[1]]]}"#;
    let opts_depth = ValidateOptions {
        max_depth: 2,
        ..ValidateOptions::default()
    }
    .with_max_nodes(Some(100));
    let rep_depth = validate_json_bytes(&doc, deep_src, &opts_depth, &mut sc);
    assert!(!rep_depth.valid && rep_depth.truncated, "{rep_depth:?}");
    assert_eq!(rep_depth.details.len(), 1, "{rep_depth:?}");
    assert_eq!(rep_depth.details[0].rule_id, "max-depth", "{rep_depth:?}");

    // 2. CancelToken firing inside a skipped container under max_nodes = Some.
    let tok = CancelAfter {
        left: AtomicUsize::new(2),
    };
    let opts_nodes = ValidateOptions::default().with_max_nodes(Some(100));
    let rep_cancel =
        validate_json_bytes_with_cancel(&doc, deep_src, &opts_nodes, &mut sc, Some(&tok));
    assert!(
        !rep_cancel.valid && rep_cancel.truncated && rep_cancel.cancelled,
        "{rep_cancel:?}"
    );

    // 3. skipped_subtrees and step-count parity for {"a":[1,2]} and {"a":1} under
    //    max_nodes = Some(100) vs None.
    for parity_src in [br#"{"a":[1,2]}"#.as_slice(), br#"{"a":1}"#.as_slice()] {
        let rep_unbounded =
            validate_json_bytes(&doc, parity_src, &ValidateOptions::default(), &mut sc);
        let rep_bounded = validate_json_bytes(&doc, parity_src, &opts_nodes, &mut sc);
        assert!(rep_unbounded.valid && rep_bounded.valid);
        assert_eq!(rep_unbounded.stats.skipped_subtrees, 1);
        assert_eq!(
            rep_bounded.stats.skipped_subtrees,
            rep_unbounded.stats.skipped_subtrees
        );
        assert_eq!(
            rep_bounded.stats.steps,
            rep_unbounded.stats.steps,
            "skipped property under max_nodes must not consume extra steps for {}",
            core::str::from_utf8(parity_src).unwrap()
        );
    }
}

#[test]
fn tape_val_eval_obj_post_truncation_guards() {
    struct ObjGuardCase {
        name: &'static str,
        schema: &'static [u8],
        src: &'static [u8],
        max_depth: usize,
        max_steps: usize,
    }
    let cases = [
        ObjGuardCase {
            name: "properties-then-dependentSchemas",
            schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#,
            src: br#"{"a":{"b":{}}}"#,
            max_depth: 1,
            max_steps: 2,
        },
        ObjGuardCase {
            name: "additionalProperties-then-dependentSchemas",
            schema: br#"{"type":"object","additionalProperties":{"type":"object","properties":{"b":{"type":"object"}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#,
            src: br#"{"a":{"b":{}}}"#,
            max_depth: 1,
            max_steps: 2,
        },
        ObjGuardCase {
            name: "properties-then-unevaluatedProperties",
            schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"unevaluatedProperties":false}"#,
            src: br#"{"u":1,"a":{"b":{}}}"#,
            max_depth: 1,
            max_steps: 2,
        },
        ObjGuardCase {
            name: "dependentSchemas-then-unevaluatedProperties",
            schema: br#"{"type":"object","properties":{"a":{"type":"integer"}},"dependentSchemas":{"a":{"type":"object","properties":{"x":{"type":"object"}}}},"unevaluatedProperties":false}"#,
            src: br#"{"u":1,"a":1,"x":{}}"#,
            max_depth: 1,
            max_steps: 3,
        },
        ObjGuardCase {
            name: "propertyNames-then-properties",
            schema: br#"{"type":"object","propertyNames":{"not":{"type":"number"}},"properties":{"a":{"type":"integer"}}}"#,
            src: br#"{"a":"wrong"}"#,
            max_depth: 1,
            max_steps: 2,
        },
        ObjGuardCase {
            name: "properties-then-patternProperties",
            schema: br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"patternProperties":{"^a":{"type":"integer"}}}"#,
            src: br#"{"a":{"b":{}}}"#,
            max_depth: 1,
            max_steps: 2,
        },
        ObjGuardCase {
            name: "patternProperties-then-patternProperties",
            schema: br#"{"type":"object","patternProperties":{"^a":{"type":"object","properties":{"b":{"type":"object"}}},"a$":{"type":"integer"}}}"#,
            src: br#"{"a":{"b":{}}}"#,
            max_depth: 1,
            max_steps: 2,
        },
    ];

    let mut sc = ValidateScratch::new();
    for ObjGuardCase {
        name,
        schema,
        src,
        max_depth,
        max_steps,
    } in cases
    {
        let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
        let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();

        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_tape_node(&doc, doc.root, &tape, 0, &opts, &mut sc, 0, "", None);
            assert!(
                !rep.valid && rep.truncated,
                "{name}/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.len(),
                1,
                "{name}/{expected_rule} must not emit extra errors after truncation: {rep:?}"
            );
            assert_eq!(
                rep.details[0].rule_id, expected_rule,
                "{name}/{expected_rule}: {rep:?}"
            );
        }
    }
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd_union_truncation_propagates_max_depth_and_max_steps() {
    let mut sc = ValidateScratch::new();
    let xml = br#"<v>42</v>"#;

    // 1. Direct <xs:union> hitting max_depth and max_steps.
    let xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="v">
        <xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType>
      </xs:element>
    </xs:schema>"#;
    let doc =
        crate::ops::schema::load_xsd_schema(xsd, &SchemaLoadOptions::default(), &EmptyResolver)
            .unwrap();
    assert!(validate_xml_bytes(&doc, xml, &ValidateOptions::default(), &mut sc).valid);

    for (expected_rule, opts) in [
        (
            "max-depth",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_steps: 3,
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_xml_bytes(&doc, xml, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated,
            "direct union/{expected_rule} should truncate: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "direct union/{expected_rule}: {rep:?}"
        );
    }

    // 2. Nested <xs:union> inside <xs:union> hitting max_depth and max_steps (exercises `ps == true`).
    let nested_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:simpleType name="Inner">
        <xs:union memberTypes="xs:integer xs:boolean"/>
      </xs:simpleType>
      <xs:element name="v">
        <xs:simpleType><xs:union memberTypes="Inner xs:date"/></xs:simpleType>
      </xs:element>
    </xs:schema>"#;
    let nested_doc = crate::ops::schema::load_xsd_schema(
        nested_xsd,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert!(validate_xml_bytes(&nested_doc, xml, &ValidateOptions::default(), &mut sc).valid);
    let nested_bad = validate_xml_bytes(
        &nested_doc,
        br#"<v>nope</v>"#,
        &ValidateOptions::default(),
        &mut sc,
    );
    assert!(
        !nested_bad.valid && !nested_bad.truncated,
        "nested union mismatch: {nested_bad:?}"
    );
    assert_eq!(
        nested_bad
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["xsd-union"],
        "nested union mismatch: {nested_bad:?}"
    );

    for (expected_rule, opts) in [
        (
            "max-depth",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 2,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_steps: 4,
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_xml_bytes(&nested_doc, xml, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated,
            "nested union/{expected_rule} should truncate: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "nested union/{expected_rule}: {rep:?}"
        );
    }

    // 3. CancelToken firing inside direct and nested <xs:union>.
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            let cur = self.left.load(Ordering::Relaxed);
            if cur == 0 {
                true
            } else {
                self.left.fetch_sub(1, Ordering::Relaxed);
                false
            }
        }
    }
    let cancel_opts = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        ..ValidateOptions::default()
    };
    for (name, target_doc, checks_before_cancel, min_steps) in [
        ("direct-union", &doc, 4usize, 3usize),
        ("nested-union", &nested_doc, 5usize, 4usize),
    ] {
        let tok = CancelAfter {
            left: AtomicUsize::new(checks_before_cancel),
        };
        let rep =
            validate_xml_bytes_with_cancel(target_doc, xml, &cancel_opts, &mut sc, Some(&tok));
        assert!(
            !rep.valid && rep.truncated && rep.cancelled,
            "{name} cancel should mark cancelled+truncated: {rep:?}"
        );
        assert!(
            rep.details.is_empty(),
            "{name} cancel must not emit xsd-union or spurious errors: {rep:?}"
        );
        assert!(
            rep.stats.steps >= min_steps,
            "{name} cancel must fire inside union evaluation: {rep:?}"
        );
    }

    // 4. <xs:restriction base="U"><xs:pattern .../></xs:restriction> where U hits max-depth /
    //    max-steps must NOT continue to emit a spurious "pattern" error.
    let rest_union_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:simpleType name="U">
        <xs:union memberTypes="xs:integer xs:boolean"/>
      </xs:simpleType>
      <xs:element name="v">
        <xs:simpleType>
          <xs:restriction base="U">
            <xs:pattern value="[a-z]+"/>
          </xs:restriction>
        </xs:simpleType>
      </xs:element>
    </xs:schema>"#;
    let rest_union_doc = crate::ops::schema::load_xsd_schema(
        rest_union_xsd,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rest_union_baseline =
        validate_xml_bytes(&rest_union_doc, xml, &ValidateOptions::default(), &mut sc);
    assert_eq!(
        rest_union_baseline
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["pattern"],
        "baseline restriction over union should fail pattern: {rest_union_baseline:?}"
    );
    for (expected_rule, opts) in [
        (
            "max-depth",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 2,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_steps: 4,
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_xml_bytes(&rest_union_doc, xml, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated,
            "restriction-over-union/{expected_rule} should truncate: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "restriction-over-union/{expected_rule} must not emit pattern: {rep:?}"
        );
    }

    // 5. <xs:list itemType="xs:integer"/> on `<v>1 2 3</v>` hitting max-depth emits only 1
    //    "max-depth" finding (not 3), and restriction-over-list skips facets after truncation.
    let list_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="v">
        <xs:simpleType><xs:list itemType="xs:integer"/></xs:simpleType>
      </xs:element>
    </xs:schema>"#;
    let list_doc = crate::ops::schema::load_xsd_schema(
        list_xsd,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let list_xml = br#"<v>1 2 3</v>"#;
    assert!(validate_xml_bytes(&list_doc, list_xml, &ValidateOptions::default(), &mut sc).valid);
    for (expected_rule, opts) in [
        (
            "max-depth",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_steps: 4,
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_xml_bytes(&list_doc, list_xml, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated,
            "list/{expected_rule} should truncate: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "list/{expected_rule} must stop after first truncated item: {rep:?}"
        );
    }

    let rest_list_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:simpleType name="IntList">
        <xs:list itemType="xs:integer"/>
      </xs:simpleType>
      <xs:element name="v">
        <xs:simpleType>
          <xs:restriction base="IntList">
            <xs:minLength value="10"/>
          </xs:restriction>
        </xs:simpleType>
      </xs:element>
    </xs:schema>"#;
    let rest_list_doc = crate::ops::schema::load_xsd_schema(
        rest_list_xsd,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rest_list_base = validate_xml_bytes(
        &rest_list_doc,
        list_xml,
        &ValidateOptions::default(),
        &mut sc,
    );
    assert_eq!(
        rest_list_base
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["minLength"],
        "baseline restricted list should fail minLength: {rest_list_base:?}"
    );
    let rest_list_depth = validate_xml_bytes(
        &rest_list_doc,
        list_xml,
        &ValidateOptions {
            fail_fast: false,
            max_errors: 64,
            max_depth: 2,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rest_list_depth.valid && rest_list_depth.truncated,
        "restricted list should truncate: {rest_list_depth:?}"
    );
    assert_eq!(
        rest_list_depth
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["max-depth"],
        "restricted list must not emit minLength after max-depth: {rest_list_depth:?}"
    );

    // 6. Multi-attribute and multi-child (<xs:sequence> and <xs:all>) XSD truncation stops
    //    early on `at_limit()` without emitting trailing attr/required/content errors.
    let attrs_xsd = br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="item">
        <xs:complexType>
          <xs:simpleContent>
            <xs:extension base="xs:integer">
              <xs:attribute name="a" type="xs:integer"/>
              <xs:attribute name="b" type="xs:integer"/>
              <xs:attribute name="c" type="xs:string" use="required"/>
            </xs:extension>
          </xs:simpleContent>
        </xs:complexType>
      </xs:element>
    </xs:schema>"#;
    let attrs_doc = crate::ops::schema::load_xsd_schema(
        attrs_xsd,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let attrs_xml = br#"<item a="1" b="bad">notint</item>"#;
    let attrs_base =
        validate_xml_bytes(&attrs_doc, attrs_xml, &ValidateOptions::default(), &mut sc);
    assert!(
        attrs_base.details.len() >= 3,
        "baseline multi-attr XML should emit attr + required + content errors: {attrs_base:?}"
    );
    for (expected_rule, opts) in [
        (
            "max-depth",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_depth: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                fail_fast: false,
                max_errors: 64,
                max_steps: 2,
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_xml_bytes(&attrs_doc, attrs_xml, &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated,
            "multi-attr/{expected_rule} should truncate: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "multi-attr/{expected_rule} must bail before sibling/required attrs and content: {rep:?}"
        );
    }

    for (kind, group_open, group_close) in [
        ("sequence", "<xs:sequence>", "</xs:sequence>"),
        ("all", "<xs:all>", "</xs:all>"),
    ] {
        let children_xsd = format!(
            r#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
              <xs:simpleType name="U">
                <xs:union memberTypes="xs:integer xs:boolean"/>
              </xs:simpleType>
              <xs:element name="root">
                <xs:complexType>
                  {group_open}
                    <xs:element name="a" type="U"/>
                    <xs:element name="b" type="xs:integer"/>
                    <xs:element name="c" type="xs:string"/>
                  {group_close}
                </xs:complexType>
              </xs:element>
            </xs:schema>"#
        );
        let children_doc = crate::ops::schema::load_xsd_schema(
            children_xsd.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap();
        let children_xml = br#"<root><a>42</a><b>oops</b></root>"#;
        let children_base = validate_xml_bytes(
            &children_doc,
            children_xml,
            &ValidateOptions::default(),
            &mut sc,
        );
        assert!(
            children_base.details.len() >= 2,
            "baseline {kind} should fail child b and missing child c: {children_base:?}"
        );
        for (expected_rule, opts) in [
            (
                "max-depth",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_depth: 3,
                    ..ValidateOptions::default()
                },
            ),
            (
                "max-steps",
                ValidateOptions {
                    fail_fast: false,
                    max_errors: 64,
                    max_steps: 5,
                    ..ValidateOptions::default()
                },
            ),
        ] {
            let rep = validate_xml_bytes(&children_doc, children_xml, &opts, &mut sc);
            assert!(
                !rep.valid && rep.truncated,
                "multi-child {kind}/{expected_rule} should truncate: {rep:?}"
            );
            assert_eq!(
                rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
                vec![expected_rule],
                "multi-child {kind}/{expected_rule} must bail before child b and missing c: {rep:?}"
            );
        }
    }
}

#[test]
fn t1_sink_spool_cancel_aborts_immediately() {
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
        calls: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed);
            let cur = self.left.load(Ordering::Relaxed);
            if cur == 0 {
                true
            } else {
                self.left.fetch_sub(1, Ordering::Relaxed);
                false
            }
        }
    }

    let schema = br#"{"type":"object","properties":{"a":{"anyOf":[{"type":"array","items":{"type":"integer"}},{"type":"string"}]},"b":{"type":"integer"}}}"#;
    let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let mut sc = ValidateScratch::new();
    let opts = ValidateOptions::default();

    // 1. Cancel fires on a scalar inside a spooled Tier 2 array property.
    let scalar_arr = br#"{"a":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16],"b":1}"#;
    let tok_scalar = CancelAfter {
        left: AtomicUsize::new(4),
        calls: AtomicUsize::new(0),
    };
    let rep_scalar =
        validate_json_bytes_with_cancel(&doc, scalar_arr, &opts, &mut sc, Some(&tok_scalar));
    assert!(
        !rep_scalar.valid && rep_scalar.truncated && rep_scalar.cancelled,
        "scalar inside spooled array must cancel: {rep_scalar:?}"
    );
    assert!(rep_scalar.details.is_empty(), "{rep_scalar:?}");
    assert_eq!(
        rep_scalar.stats.spooled_subtrees, 0,
        "abort inside StreamFrame::Spool must happen before spool(): {rep_scalar:?}"
    );
    assert_eq!(
        tok_scalar.calls.load(Ordering::Relaxed),
        5,
        "must abort immediately on first element inside spooled array"
    );

    // 2. Cancel fires on a nested container open inside a spooled Tier 2 array property.
    let nested_arr = br#"{"a":[[[[[[[[1]]]]]]]],"b":1}"#;
    let tok_open = CancelAfter {
        left: AtomicUsize::new(4),
        calls: AtomicUsize::new(0),
    };
    let rep_open =
        validate_json_bytes_with_cancel(&doc, nested_arr, &opts, &mut sc, Some(&tok_open));
    assert!(
        !rep_open.valid && rep_open.truncated && rep_open.cancelled,
        "nested open inside spooled array must cancel: {rep_open:?}"
    );
    assert!(rep_open.details.is_empty(), "{rep_open:?}");
    assert_eq!(
        rep_open.stats.spooled_subtrees, 0,
        "abort inside StreamFrame::Spool on_open must happen before spool(): {rep_open:?}"
    );
    assert_eq!(
        tok_open.calls.load(Ordering::Relaxed),
        5,
        "must abort immediately on nested container open inside spooled array"
    );
}

#[test]
fn t1_sink_unique_items_skipped_at_limit_and_truncates_scratch() {
    let mut sc = ValidateScratch::new();

    // 1. Large scalar array (>16 elements) violating both maxItems and uniqueItems.
    let scalar_schema = br#"{"type":"array","maxItems":17,"uniqueItems":true}"#;
    let scalar_doc =
        load_json_schema(scalar_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let scalar_src = br#"[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]"#;
    let base_scalar = validate_json_bytes(
        &scalar_doc,
        scalar_src,
        &ValidateOptions::default(),
        &mut sc,
    );
    assert_eq!(
        base_scalar
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["maxItems", "uniqueItems"],
        "baseline large array should report both maxItems and uniqueItems: {base_scalar:?}"
    );
    let ff_scalar = validate_json_bytes(
        &scalar_doc,
        scalar_src,
        &ValidateOptions::fail_fast(),
        &mut sc,
    );
    assert!(!ff_scalar.valid && ff_scalar.truncated, "{ff_scalar:?}");
    assert_eq!(
        ff_scalar
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["maxItems"],
        "fail_fast must skip uniqueItems after maxItems: {ff_scalar:?}"
    );
    assert!(
        sc.unique_elems.is_empty(),
        "scratch.unique_elems must stay clean after fail_fast"
    );

    // 2. Container-element array violating both maxItems and uniqueItems.
    let cont_schema = br#"{"type":"array","maxItems":2,"uniqueItems":true}"#;
    let cont_doc =
        load_json_schema(cont_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let cont_src = br#"[{"a":1},{"a":1},{"a":2}]"#;
    let base_cont = validate_json_bytes(&cont_doc, cont_src, &ValidateOptions::default(), &mut sc);
    assert_eq!(
        base_cont
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["maxItems", "uniqueItems"],
        "baseline container array should report both maxItems and uniqueItems: {base_cont:?}"
    );
    let ff_cont = validate_json_bytes(&cont_doc, cont_src, &ValidateOptions::fail_fast(), &mut sc);
    assert!(!ff_cont.valid && ff_cont.truncated, "{ff_cont:?}");
    assert_eq!(
        ff_cont
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["maxItems"],
        "fail_fast must skip container uniqueItems after maxItems: {ff_cont:?}"
    );
    assert!(
        sc.unique_elems.is_empty(),
        "scratch.unique_elems must stay clean after container fail_fast"
    );

    // 3. Direct T1Sink check verifying on_close itself truncates scratch.unique_elems back to
    //    uq.base when skipping finish_unique_large_or_container at_limit().
    let nested_schema = br#"{"type":"array","uniqueItems":true,"prefixItems":[{"type":"integer"},{"type":"integer"},{"type":"array","maxItems":17,"uniqueItems":true}]}"#;
    let nested_doc =
        load_json_schema(nested_schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let nested_src = br#"[100,200,[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]]"#;
    let ff = ValidateOptions::fail_fast();
    sc.unique_elems.clear();
    let mut sink = T1Sink {
        doc: &nested_doc,
        root: nested_doc.root,
        src: nested_src,
        opts: &ff,
        scratch: &mut sc,
        cancel: None,
        diag: Diag::new(&ff, "json"),
        frames: Vec::new(),
        stats: ValidationStats::default(),
        nodes: 0,
        tier: ExecTier::Tier1Stream,
        root_pending: true,
    };
    let err = json::parse_with_options(nested_src, &mut sink, ParseOptions::default())
        .expect_err("inner maxItems under fail_fast must abort sink");
    assert_eq!(err.kind, ParseErrorKind::SinkAborted);
    assert_eq!(
        sink.scratch.unique_elems.len(),
        2,
        "inner on_close must truncate unique_elems back to outer uq.base (2)"
    );
    assert_eq!(
        sink.diag
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["maxItems"]
    );
}

#[test]
fn t1_sink_spool_subtracts_frame_depth() {
    let src = br#"{"x":1}"#;
    let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();
    let mut sc = ValidateScratch::new();

    // Scalar at nesting depth 1 with 3 combinator layers exceeds max_depth = 3 (1 + 3 = 4 > 3).
    for (name, schema) in [
        (
            "3x-not",
            br#"{"type":"object","properties":{"x":{"not":{"not":{"not":{"type":"string"}}}}}}"#
                .as_slice(),
        ),
        (
            "3x-anyOf",
            br#"{"type":"object","properties":{"x":{"anyOf":[{"anyOf":[{"anyOf":[{"type":"integer"},{"type":"boolean"}]},{"type":"string"}]},{"type":"array"}]}}}"#
                .as_slice(),
        ),
    ] {
        let doc =
            load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();

        let opts_3 = ValidateOptions {
            max_depth: 3,
            ..ValidateOptions::default()
        };
        let rep_json_3 = validate_json_bytes(&doc, src, &opts_3, &mut sc);
        assert!(
            !rep_json_3.valid && rep_json_3.truncated,
            "{name}: spooled scalar at depth 1 + 3 combinators must hit max_depth=3: {rep_json_3:?}"
        );
        assert_eq!(
            rep_json_3.stats.spooled_subtrees, 1,
            "{name}: eval_scalar_node depth bailout should fall back to T1Sink::spool: {rep_json_3:?}"
        );
        assert_eq!(
            rep_json_3
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "{name}: {rep_json_3:?}"
        );

        let rep_tape_3 = validate_tape(&doc, &tape, &opts_3, &mut sc);
        assert!(
            !rep_tape_3.valid && rep_tape_3.truncated,
            "{name}: validate_tape parity at max_depth=3: {rep_tape_3:?}"
        );
        assert_eq!(
            rep_tape_3
                .details
                .iter()
                .map(|d| d.rule_id)
                .collect::<Vec<_>>(),
            vec!["max-depth"],
            "{name}: {rep_tape_3:?}"
        );

        // At max_depth = 4 both Tier 1 and Tier 2 accept the scalar.
        let opts_4 = ValidateOptions {
            max_depth: 4,
            ..ValidateOptions::default()
        };
        let rep_json_4 = validate_json_bytes(&doc, src, &opts_4, &mut sc);
        assert!(
            rep_json_4.valid && !rep_json_4.truncated,
            "{name}: {rep_json_4:?}"
        );
        let rep_tape_4 = validate_tape(&doc, &tape, &opts_4, &mut sc);
        assert!(
            rep_tape_4.valid && !rep_tape_4.truncated,
            "{name}: {rep_tape_4:?}"
        );
    }
}

#[test]
fn t1_sink_try_eval_scalar_combinator_restores_steps_on_spool_fallback() {
    let schema = br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"not":{"not":{"type":"integer"}}}]}}}"#;
    let src = br#"{"x":1}"#;
    let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let tape = crate::formats::json::build_with_options(src, ParseOptions::default()).unwrap();
    let opts = ValidateOptions {
        max_depth: 2,
        max_steps: 7,
        ..ValidateOptions::default()
    };
    let mut sc = ValidateScratch::new();

    let rep_json = validate_json_bytes(&doc, src, &opts, &mut sc);
    assert!(
        !rep_json.valid && rep_json.truncated,
        "expected max-depth failure: {rep_json:?}"
    );
    assert_eq!(
        rep_json.stats.spooled_subtrees, 1,
        "expected fallback to spool: {rep_json:?}"
    );
    assert_eq!(
        rep_json
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["max-depth"],
        "steps consumed before fallback must not trigger max-steps: {rep_json:?}"
    );

    let rep_tape = validate_tape(&doc, &tape, &opts, &mut sc);
    assert!(
        !rep_tape.valid && rep_tape.truncated,
        "expected validate_tape parity: {rep_tape:?}"
    );
    assert_eq!(
        rep_tape
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["max-depth"],
        "validate_tape parity: {rep_tape:?}"
    );
}

#[test]
fn t1_sink_spool_exits_early_when_cancelled() {
    struct AlwaysCancel;
    impl CancelToken for AlwaysCancel {
        fn is_cancelled(&self) -> bool {
            true
        }
    }

    let schema =
        br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"type":"integer"}]}}}"#;
    let doc = load_json_schema(schema, &SchemaLoadOptions::default(), &EmptyResolver).unwrap();
    let src = br#"{"x":1}"#;
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();
    let tok = AlwaysCancel;
    let mut sink = T1Sink {
        doc: &doc,
        root: doc.root,
        src,
        opts: &opts,
        scratch: &mut sc,
        cancel: Some(&tok),
        diag: Diag::new(&opts, "json"),
        frames: Vec::new(),
        stats: ValidationStats::default(),
        nodes: 0,
        tier: ExecTier::Tier1Stream,
        root_pending: true,
    };
    sink.spool(5, 6, doc.root);
    assert!(sink.diag.cancelled);
    assert!(sink.diag.truncated);
    assert_eq!(sink.stats.spooled_subtrees, 0);
    assert!(sink.diag.details.is_empty());
}

#[test]
fn t1_sink_cancel_precedes_count_only_max_depth_and_node_limit() {
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
        calls: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed);
            #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
            self.left
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                .is_err()
        }
    }

    let mut sc = ValidateScratch::new();

    // 1. StreamFrame::CountOnly at exact max_depth boundary: cancellation wins over max-depth.
    // Drive T1Sink directly with ParseOptions::default() so the parser does not short-circuit
    // before T1Sink::on_open reaches its StreamFrame::CountOnly depth guard.
    let obj_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let deep_skip = br#"{"skip":[[1]]}"#;
    let depth_opts = ValidateOptions {
        max_depth: 2,
        max_nodes: Some(100),
        ..ValidateOptions::default()
    };
    {
        let mut base_sink = T1Sink {
            doc: &obj_doc,
            root: obj_doc.root,
            src: deep_skip,
            opts: &depth_opts,
            scratch: &mut sc,
            cancel: None,
            diag: Diag::new(&depth_opts, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: true,
        };
        let err = json::parse_with_options(deep_skip, &mut base_sink, ParseOptions::default())
            .expect_err("baseline CountOnly depth overflow must abort sink");
        assert_eq!(err.kind, ParseErrorKind::SinkAborted);
        assert!(!base_sink.diag.cancelled && base_sink.diag.truncated);
        assert_eq!(
            base_sink.diag.details.first().map(|d| d.rule_id),
            Some("max-depth")
        );
    }
    // Calls: root `{` step (1), outer `[` step -> pushes CountOnly(1) (2),
    // inner `[` CountOnly cancel check (3) -> cancels before max-depth fires!
    let tok_depth = CancelAfter {
        left: AtomicUsize::new(2),
        calls: AtomicUsize::new(0),
    };
    {
        let mut cancel_sink = T1Sink {
            doc: &obj_doc,
            root: obj_doc.root,
            src: deep_skip,
            opts: &depth_opts,
            scratch: &mut sc,
            cancel: Some(&tok_depth),
            diag: Diag::new(&depth_opts, "json"),
            frames: Vec::new(),
            stats: ValidationStats::default(),
            nodes: 0,
            tier: ExecTier::Tier1Stream,
            root_pending: true,
        };
        let err = json::parse_with_options(deep_skip, &mut cancel_sink, ParseOptions::default())
            .expect_err("CountOnly cancel must abort sink");
        assert_eq!(err.kind, ParseErrorKind::SinkAborted);
        assert!(
            cancel_sink.diag.cancelled && cancel_sink.diag.truncated,
            "cancel must take precedence over CountOnly max-depth"
        );
        assert!(cancel_sink.diag.details.is_empty());
        assert_eq!(tok_depth.calls.load(Ordering::Relaxed), 3);
    }

    // 2. node_limit_overflow on exact max-nodes boundary: cancellation wins over max-nodes.
    let arr_doc = load_json_schema(
        br#"{"type":"array"}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let nodes_opts = ValidateOptions {
        max_nodes: Some(2),
        ..ValidateOptions::default()
    };
    let baseline_nodes = validate_json_bytes(&arr_doc, br#"[1,2]"#, &nodes_opts, &mut sc);
    assert_eq!(
        baseline_nodes.details.first().map(|d| d.rule_id),
        Some("max-nodes"),
        "baseline node overflow should emit max-nodes: {baseline_nodes:?}"
    );
    // Calls: entry (1), root `[` step (2), scalar `1` CountOnly (3), scalar `2` node_limit_overflow (4).
    let tok_nodes = CancelAfter {
        left: AtomicUsize::new(3),
        calls: AtomicUsize::new(0),
    };
    let rep_nodes = validate_json_bytes_with_cancel(
        &arr_doc,
        br#"[1,2]"#,
        &nodes_opts,
        &mut sc,
        Some(&tok_nodes),
    );
    assert!(
        !rep_nodes.valid && rep_nodes.truncated && rep_nodes.cancelled,
        "cancel must take precedence over max-nodes on boundary node: {rep_nodes:?}"
    );
    assert!(rep_nodes.details.is_empty(), "{rep_nodes:?}");
    assert_eq!(tok_nodes.calls.load(Ordering::Relaxed), 4);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_named_with_cancel_stops_mid_batch() {
    use crate::model::columnar::{BufferBackingList, StringView};
    use core::sync::atomic::{AtomicUsize, Ordering};
    struct CancelAfter {
        left: AtomicUsize,
        calls: AtomicUsize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed);
            #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
            self.left
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                .is_err()
        }
    }

    let batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2, 3, 4, 5, 6]),
        )],
        6,
        0,
    );
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();

    // 1. Pre-cancelled token aborts immediately.
    let fast_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer","minimum":1}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let tok_pre = CancelAfter {
        left: AtomicUsize::new(0),
        calls: AtomicUsize::new(0),
    };
    let rep_pre =
        validate_batch_named_with_cancel(&fast_doc, &batch, &["a"], &opts, &mut sc, Some(&tok_pre));
    assert!(
        !rep_pre.valid && rep_pre.truncated && rep_pre.cancelled && rep_pre.details.is_empty(),
        "pre-cancelled batch must return cancelled report: {rep_pre:?}"
    );

    // 2. Mid-batch cancellation on `for_rows` + `eval_row` path (patternProperties bypasses fast_obj).
    let row_doc = load_json_schema(
        br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    // Allow entry (1) + row 0 checks, then trip before later rows finish.
    let tok_row = CancelAfter {
        left: AtomicUsize::new(4),
        calls: AtomicUsize::new(0),
    };
    let rep_row =
        validate_batch_named_with_cancel(&row_doc, &batch, &["a"], &opts, &mut sc, Some(&tok_row));
    assert!(
        !rep_row.valid && rep_row.truncated && rep_row.cancelled,
        "mid-batch row cancellation must propagate: {rep_row:?}"
    );
    assert!(
        rep_row.details.len() < 6,
        "must stop before validating all 6 failing rows: {rep_row:?}"
    );
    assert!(
        rep_row.stats.rows_validated < 6,
        "cancelled batch must not report all rows validated: {rep_row:?}"
    );

    // 3. Mid-batch cancellation inside `fast_obj` per-row StringView validation.
    let str_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":"string","minLength":5}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let str_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::try_new_inline(b"a").unwrap(),
                    StringView::try_new_inline(b"b").unwrap(),
                    StringView::try_new_inline(b"c").unwrap(),
                    StringView::try_new_inline(b"d").unwrap(),
                ],
                buffers: BufferBackingList::Empty,
            },
        )],
        4,
        0,
    );
    // Entry (1) + fast_obj col check (2) + row 0 (3) + row 1 (4) -> cancel on row 2 (5).
    let tok_fast = CancelAfter {
        left: AtomicUsize::new(4),
        calls: AtomicUsize::new(0),
    };
    let rep_fast = validate_batch_named_with_cancel(
        &str_doc,
        &str_batch,
        &["s"],
        &opts,
        &mut sc,
        Some(&tok_fast),
    );
    assert!(
        !rep_fast.valid && rep_fast.truncated && rep_fast.cancelled,
        "mid-batch fast_obj cancellation must propagate: {rep_fast:?}"
    );
    assert_eq!(
        rep_fast.details.len(),
        2,
        "expected exactly 2 rows validated before row 2 cancel: {rep_fast:?}"
    );
    assert_eq!(
        rep_fast.stats.rows_validated, 0,
        "cancelled fast_obj must not report full batch.len() as rows_validated: {rep_fast:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_outlier_fail_fast_stops_before_regular_rows_on_pattern_props() {
    use crate::model::columnar::BufferBacking;

    let doc = load_json_schema(
        br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let raw0 = br#"{"a":"bad"}"#;
    let mut sc = ValidateScratch::new();
    let ff = ValidateOptions::fail_fast();

    // Single-row outlier baseline to confirm exact step count without row 1.
    let mut single = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0]),
        )],
        1,
        0,
    );
    single.mark_outlier(0);
    single.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));
    let single_rep = validate_batch_named(&doc, &single, &["a"], &ff, &mut sc);
    assert!(
        !single_rep.valid && single_rep.truncated && single_rep.details.len() == 1,
        "{single_rep:?}"
    );

    // Two-row batch: row 0 is failing outlier, row 1 is failing regular row.
    let mut batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0, 1]),
        )],
        2,
        0,
    );
    batch.mark_outlier(0);
    batch.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));

    let rep = validate_batch_named(&doc, &batch, &["a"], &ff, &mut sc);
    assert!(!rep.valid && rep.truncated && !rep.cancelled, "{rep:?}");
    assert_eq!(rep.details.len(), 1, "{rep:?}");
    assert_eq!(rep.details[0].instance_path, "/0/a", "{rep:?}");
    assert_eq!(
        rep.stats.rows_validated, 1,
        "fail_fast after outlier row 0 must not validate regular row 1: {rep:?}"
    );
    assert_eq!(
        rep.stats.steps, single_rep.stats.steps,
        "row 1 must consume zero validation steps after outlier fail_fast: {rep:?}"
    );

    // Direct guard check on BatchCtx::for_rows when diag.at_limit() is already true.
    let mut diag = Diag::new(&ff, "columnar");
    diag.err_row(0, Some("a"), "type", Id::NONE);
    assert!(diag.at_limit());
    let mut ctx = BatchCtx {
        doc: &doc,
        opts: &ff,
        cancel: None,
        raw_len: 2,
        sel: None,
        sel_mask: None,
        outliers: None,
        diag,
        stats: ValidationStats::default(),
        tier: ExecTier::Tier2TapeVec,
    };
    let mut visited = 0usize;
    ctx.for_rows(|_, _| visited += 1);
    assert_eq!(
        visited, 0,
        "for_rows must break before invoking closure at_limit()"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_const_and_dict_preserve_opts_and_propagate_limit_truncation() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();

    // 1. assert_format override preserved on Constant and Dictionary columns.
    let fmt_doc = load_json_schema(
        br#"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"email":{"type":"string","format":"email"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let const_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("not-an-email")),
                len: 3,
            },
        )],
        3,
        0,
    );
    let dv = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::try_new_inline(b"a@b.co").unwrap(),
                StringView::try_new_inline(b"not-email").unwrap(),
            ],
            buffers: BufferBackingList::Empty,
        },
    );
    let dict_batch = VectorBatch::dense(
        vec![ColumnVector::wrap_dictionary(vec![0, 1, 0], &dv)],
        3,
        0,
    );

    let no_fmt = ValidateOptions {
        assert_format: Some(false),
        ..ValidateOptions::default()
    };
    let with_fmt = ValidateOptions {
        assert_format: Some(true),
        ..ValidateOptions::default()
    };
    assert!(validate_batch_named(&fmt_doc, &const_batch, &["email"], &no_fmt, &mut sc).valid);
    let rep_const_fmt =
        validate_batch_named(&fmt_doc, &const_batch, &["email"], &with_fmt, &mut sc);
    assert!(
        !rep_const_fmt.valid && !rep_const_fmt.truncated && rep_const_fmt.details.len() == 3,
        "assert_format=true must reject Constant column without truncating: {rep_const_fmt:?}"
    );
    assert!(validate_batch_named(&fmt_doc, &dict_batch, &["email"], &no_fmt, &mut sc).valid);
    let rep_dict_fmt = validate_batch_named(&fmt_doc, &dict_batch, &["email"], &with_fmt, &mut sc);
    assert!(
        !rep_dict_fmt.valid && !rep_dict_fmt.truncated && rep_dict_fmt.details.len() == 1,
        "assert_format=true must reject Dictionary entry without truncating: {rep_dict_fmt:?}"
    );

    // 2. max_steps / max_depth / max_nodes limits propagate truncated=true (not "constraint").
    let deep_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let deep_const = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            ColumnData::Constant {
                value: ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(3),
                ]),
                len: 2,
            },
        )],
        2,
        0,
    );
    for (expected_rule, opts) in [
        (
            "max-steps",
            ValidateOptions {
                max_steps: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-depth",
            ValidateOptions {
                max_depth: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-nodes",
            ValidateOptions {
                max_nodes: Some(2),
                ..ValidateOptions::default()
            },
        ),
    ] {
        let rep = validate_batch_named(&deep_doc, &deep_const, &["x"], &opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated && !rep.cancelled,
            "{expected_rule} on Constant column must truncate cleanly: {rep:?}"
        );
        assert_eq!(
            rep.details.iter().map(|d| d.rule_id).collect::<Vec<_>>(),
            vec![expected_rule],
            "{expected_rule} must not misreport constraint: {rep:?}"
        );
    }

    let dict_deep_opts = ValidateOptions {
        max_depth: 1,
        ..ValidateOptions::default()
    };
    let dict_deep_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"not":{"not":{"type":"string"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep_dict_depth = validate_batch_named(
        &dict_deep_doc,
        &dict_batch,
        &["s"],
        &dict_deep_opts,
        &mut sc,
    );
    assert!(
        !rep_dict_depth.valid && rep_dict_depth.truncated && !rep_dict_depth.cancelled,
        "max-depth on Dictionary column must truncate cleanly: {rep_dict_depth:?}"
    );
    assert_eq!(
        rep_dict_depth
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        vec!["max-depth"],
        "max-depth on Dictionary column must not misreport constraint: {rep_dict_depth:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_dictionary_skips_unreferenced_entries_reports_provenance_and_null_type() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();

    // Value table of nested lists: code 0 = `[]` (safe), code 1 = `[[1, 2, 3]]` (hits limits).
    let inner_ints = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
    let inner_lists = ColumnVector::new(
        LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 3],
            values: alloc::boxed::Box::new(inner_ints),
        },
    );
    let dict_vals = ColumnVector::new(
        LogicalType::List(alloc::boxed::Box::new(LogicalType::List(
            alloc::boxed::Box::new(LogicalType::Int64),
        ))),
        ColumnData::List {
            offsets: vec![0, 0, 1],
            values: alloc::boxed::Box::new(inner_lists),
        },
    );
    let list_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"array","items":{"type":"array","items":{"type":"integer"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();

    let limit_cases = [
        (
            "max-depth",
            ValidateOptions {
                max_depth: 1,
                ..ValidateOptions::default()
            },
        ),
        (
            "max-nodes",
            ValidateOptions {
                max_nodes: Some(2),
                ..ValidateOptions::default()
            },
        ),
        (
            "max-steps",
            ValidateOptions {
                max_steps: 2,
                ..ValidateOptions::default()
            },
        ),
    ];

    // 1a. Unreferenced code 1 (`keys = [0, 0]`) must never trigger any limit.
    let unref_batch = VectorBatch::dense(
        vec![ColumnVector::wrap_dictionary(vec![0, 0], &dict_vals)],
        2,
        0,
    );
    for (label, opts) in &limit_cases {
        let rep = validate_batch_named(&list_doc, &unref_batch, &["x"], opts, &mut sc);
        assert!(
            rep.valid && !rep.truncated && rep.details.is_empty(),
            "unreferenced dict code must not trigger {label}: {rep:?}"
        );
    }

    // 1b. Code 1 present in row 1, but excluded by `batch.sel = Some(vec![0])`.
    let mut sel_skip_batch = VectorBatch::dense(
        vec![ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals)],
        2,
        0,
    );
    sel_skip_batch.sel = Some(vec![0]);
    for (label, opts) in &limit_cases {
        let rep = validate_batch_named(&list_doc, &sel_skip_batch, &["x"], opts, &mut sc);
        assert!(
            rep.valid && !rep.truncated && rep.details.is_empty(),
            "unselected dict code must not trigger {label}: {rep:?}"
        );
    }

    // 2. Referenced code 1 at row 1 emits exact `"/1/x"` provenance and accumulates steps.
    let ref_batch = VectorBatch::dense(
        vec![ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals)],
        2,
        0,
    );
    for (expected_rule, opts) in &limit_cases {
        let rep = validate_batch_named(&list_doc, &ref_batch, &["x"], opts, &mut sc);
        assert!(
            !rep.valid && rep.truncated && !rep.cancelled,
            "referenced dict code must truncate on {expected_rule}: {rep:?}"
        );
        assert_eq!(rep.details.len(), 1, "{rep:?}");
        assert_eq!(rep.details[0].rule_id, *expected_rule, "{rep:?}");
        assert!(
            rep.details[0].instance_path.starts_with("/1/x"),
            "expected /1/x provenance for {expected_rule}, got {:?}",
            rep.details[0].instance_path
        );
        if *expected_rule == "max-steps" {
            assert!(
                rep.stats.steps > opts.max_steps,
                "Dictionary CellEval::Limit must accumulate rep.stats.steps: {rep:?}"
            );
        }
    }

    // 2b. Selection `[2]` referencing code 1 reports `"/2/x"` provenance.
    let mut sel_ref_batch = VectorBatch::dense(
        vec![ColumnVector::wrap_dictionary(vec![0, 0, 1], &dict_vals)],
        3,
        0,
    );
    sel_ref_batch.sel = Some(vec![2]);
    let rep_sel2 = validate_batch_named(
        &list_doc,
        &sel_ref_batch,
        &["x"],
        &limit_cases[1].1,
        &mut sc,
    );
    assert!(
        !rep_sel2.valid
            && rep_sel2.truncated
            && rep_sel2.details.len() == 1
            && rep_sel2.details[0].rule_id == "max-nodes"
            && rep_sel2.details[0].instance_path == "/2/x",
        "expected /2/x provenance for selected dict code: {rep_sel2:?}"
    );

    // 3. Small-Dictionary value-table null emits "type" (not "constraint") when !null_ok,
    //    passes when null_ok, and does not error when unreferenced.
    let mut str_vals = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::try_new_inline(b"ok").unwrap(),
                StringView::try_new_inline(b"").unwrap(),
                StringView::try_new_inline(b"x").unwrap(),
            ],
            buffers: BufferBackingList::Empty,
        },
    );
    let mut vbm = ValidityBitmap::all_valid(3);
    vbm.set_null(1);
    str_vals.set_validity_and_absent(Some(vbm), None);

    let str_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":"string","minLength":2}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut dcol_null = ColumnVector::wrap_dictionary(vec![0, 1, 2], &str_vals);
    // Clear lifted outer validity so null lives strictly in `values` (un-lifted Arrow dict).
    *dcol_null.data_and_arrow_validity_mut().1 = None;
    assert!(dcol_null.validity().is_none());
    let rep_null = validate_batch_named(
        &str_doc,
        &VectorBatch::dense(vec![dcol_null], 3, 0),
        &["s"],
        &ValidateOptions::default(),
        &mut sc,
    );
    assert!(!rep_null.valid && !rep_null.truncated, "{rep_null:?}");
    let pairs: Vec<(&str, &str)> = rep_null
        .details
        .iter()
        .map(|d| (d.instance_path.as_str(), d.rule_id))
        .collect();
    assert_eq!(
        pairs,
        vec![("/1/s", "type"), ("/2/s", "constraint")],
        "small-Dictionary null must emit type and failing non-null must emit constraint"
    );

    let nullable_str_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":["string","null"],"minLength":2}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut dcol_null_ok = ColumnVector::wrap_dictionary(vec![0, 1], &str_vals);
    *dcol_null_ok.data_and_arrow_validity_mut().1 = None;
    let rep_null_ok = validate_batch_named(
        &nullable_str_doc,
        &VectorBatch::dense(vec![dcol_null_ok], 2, 0),
        &["s"],
        &ValidateOptions::default(),
        &mut sc,
    );
    assert!(
        rep_null_ok.valid,
        "nullable dict value must pass: {rep_null_ok:?}"
    );

    let mut dcol_unref_null = ColumnVector::wrap_dictionary(vec![0, 0], &str_vals);
    *dcol_unref_null.data_and_arrow_validity_mut().1 = None;
    let rep_unref_null = validate_batch_named(
        &str_doc,
        &VectorBatch::dense(vec![dcol_unref_null], 2, 0),
        &["s"],
        &ValidateOptions::default(),
        &mut sc,
    );
    assert!(
        rep_unref_null.valid,
        "unreferenced null dict code must not fail: {rep_unref_null:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_constant_respects_absent_validity_sel_outliers_and_null_type() {
    use crate::model::columnar::BufferBacking;
    let mut sc = ValidateScratch::new();
    let def = ValidateOptions::default();

    let int_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();

    // 1a. Row 0 absent, row 1 invalid Constant(0) -> error ONLY on /1/a.
    let mut abs0 = ValidityBitmap::all_null(2);
    abs0.set_valid(0);
    let col_abs0 = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(0),
            len: 2,
        },
        None,
        Some(alloc::boxed::Box::new(abs0)),
    );
    let rep_abs0 = validate_batch_named(
        &int_doc,
        &VectorBatch::dense(vec![col_abs0], 2, 0),
        &["a"],
        &def,
        &mut sc,
    );
    assert!(!rep_abs0.valid && !rep_abs0.truncated, "{rep_abs0:?}");
    assert_eq!(
        rep_abs0
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/1/a", "constraint")]
    );
    assert!(
        rep_abs0.stats.steps >= 1,
        "Constant must accumulate steps: {rep_abs0:?}"
    );

    // 1b. Row 0 invalid Constant(0), row 1 absent -> error ONLY on /0/a.
    let mut abs1 = ValidityBitmap::all_null(2);
    abs1.set_valid(1);
    let col_abs1 = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(0),
            len: 2,
        },
        None,
        Some(alloc::boxed::Box::new(abs1)),
    );
    let rep_abs1 = validate_batch_named(
        &int_doc,
        &VectorBatch::dense(vec![col_abs1], 2, 0),
        &["a"],
        &def,
        &mut sc,
    );
    assert_eq!(
        rep_abs1
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0/a", "constraint")]
    );

    // 1c. Row 0 invalid Constant(0), row 1 null (validity=false) -> /0/a constraint, /1/a type (no duplicate).
    let mut val1_null = ValidityBitmap::all_valid(2);
    val1_null.set_null(1);
    let col_val1_null = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(0),
            len: 2,
        },
        Some(val1_null),
        None,
    );
    let rep_val1_null = validate_batch_named(
        &int_doc,
        &VectorBatch::dense(vec![col_val1_null], 2, 0),
        &["a"],
        &def,
        &mut sc,
    );
    let mut got: Vec<(&str, &str)> = rep_val1_null
        .details
        .iter()
        .map(|d| (d.instance_path.as_str(), d.rule_id))
        .collect();
    got.sort_unstable();
    assert_eq!(
        got,
        vec![("/0/a", "constraint"), ("/1/a", "type")],
        "null row in Constant must emit type once and never duplicate constraint: {rep_val1_null:?}"
    );

    // 2. Empty `sel`, sel-only-absent, and all-outlier batch must NOT call eval_cell_ok (no max-nodes).
    let list_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"array"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let big_const_col = || {
        ColumnVector::new(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            ColumnData::Constant {
                value: ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(3),
                ]),
                len: 2,
            },
        )
    };
    let nodes_opts = ValidateOptions {
        max_nodes: Some(2),
        ..ValidateOptions::default()
    };

    // 2a. Empty selection.
    let mut empty_sel_batch = VectorBatch::dense(vec![big_const_col()], 2, 0);
    empty_sel_batch.sel = Some(Vec::new());
    let rep_empty_sel =
        validate_batch_named(&list_doc, &empty_sel_batch, &["x"], &nodes_opts, &mut sc);
    assert!(
        rep_empty_sel.valid && !rep_empty_sel.truncated,
        "empty sel must not trigger Constant max-nodes: {rep_empty_sel:?}"
    );

    // 2b. Selection containing only an absent row + direct BatchCtx::validate_col empty sel check.
    let mut abs_row0 = ValidityBitmap::all_null(2);
    abs_row0.set_valid(0);
    let col_abs_row0 = ColumnVector::with_validity_and_absent(
        LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
        ColumnData::Constant {
            value: ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
                ScalarValue::Int64(3),
            ]),
            len: 2,
        },
        None,
        Some(alloc::boxed::Box::new(abs_row0)),
    );
    let mut sel_abs_batch = VectorBatch::dense(vec![col_abs_row0.clone()], 2, 0);
    sel_abs_batch.sel = Some(vec![0]);
    let rep_sel_abs = validate_batch_named(&list_doc, &sel_abs_batch, &["x"], &nodes_opts, &mut sc);
    assert!(
        rep_sel_abs.valid && !rep_sel_abs.truncated,
        "sel pointing only at absent Constant row must not trigger max-nodes: {rep_sel_abs:?}"
    );

    // 2c. Selecting row 1 (non-absent) triggers max-nodes with exact `"/1/x"` provenance.
    let mut sel_active1 = VectorBatch::dense(vec![col_abs_row0], 2, 0);
    sel_active1.sel = Some(vec![1]);
    let rep_lim1 = validate_batch_named(&list_doc, &sel_active1, &["x"], &nodes_opts, &mut sc);
    assert!(
        !rep_lim1.valid
            && rep_lim1.truncated
            && rep_lim1.details.len() == 1
            && rep_lim1.details[0].rule_id == "max-nodes"
            && rep_lim1.details[0].instance_path == "/1/x",
        "Constant CellEval::Limit must report /1/x provenance: {rep_lim1:?}"
    );

    // 2d. All-outlier batch: outliers pass with tiny JSON; Constant column must be skipped.
    let raw_ok = br#"{"x":[]}"#;
    let mut all_out_batch = VectorBatch::dense(vec![big_const_col()], 2, 0);
    for r in 0..2 {
        all_out_batch.mark_outlier(r);
        all_out_batch.record_outlier_bytes(r as u32, raw_ok, BufferBacking::Borrowed(raw_ok));
    }
    let rep_all_out = validate_batch_named(
        &list_doc,
        &all_out_batch,
        &["x"],
        &ValidateOptions {
            max_nodes: Some(3),
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_all_out.valid && !rep_all_out.truncated,
        "all-outlier batch must skip Constant eval_cell_ok: {rep_all_out:?}"
    );

    // 3. Constant(Null) emits "type" (not "constraint"), respects absent/sel, avoids double-report with validity.
    let mut abs_null0 = ValidityBitmap::all_null(3);
    abs_null0.set_valid(0);
    let mut extra_vbm = ValidityBitmap::all_valid(3);
    extra_vbm.set_null(1);
    let col_const_null = ColumnVector::with_validity_and_absent(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 3,
        },
        Some(extra_vbm),
        Some(alloc::boxed::Box::new(abs_null0)),
    );
    let mut null_batch = VectorBatch::dense(vec![col_const_null.clone()], 3, 0);
    null_batch.sel = Some(vec![0, 1, 2]);
    let rep_cnull = validate_batch_named(&int_doc, &null_batch, &["a"], &def, &mut sc);
    assert_eq!(
        rep_cnull
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/1/a", "type"), ("/2/a", "type")],
        "Constant(Null) must emit type once per non-absent active row: {rep_cnull:?}"
    );

    let nullable_int_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":["integer","null"]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep_cnull_ok = validate_batch_named(
        &nullable_int_doc,
        &VectorBatch::dense(vec![col_const_null], 3, 0),
        &["a"],
        &def,
        &mut sc,
    );
    assert!(
        rep_cnull_ok.valid,
        "Constant(Null) with nullable schema must pass: {rep_cnull_ok:?}"
    );

    // Also test un-normalized Constant(Null) with validity == None -> still emits "type".
    let mut col_cnull_novbm = ColumnVector::new(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 2,
        },
    );
    *col_cnull_novbm.data_and_arrow_validity_mut().1 = None;
    assert!(col_cnull_novbm.validity().is_none());
    let rep_cnull_novbm = validate_batch_named(
        &int_doc,
        &VectorBatch::dense(vec![col_cnull_novbm], 2, 0),
        &["a"],
        &def,
        &mut sc,
    );
    assert_eq!(
        rep_cnull_novbm
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0/a", "type"), ("/1/a", "type")],
        "Constant(Null) with validity=None must still emit type: {rep_cnull_novbm:?}"
    );

    // 4. Per-row fallback in validate_col accumulates rep.stats.steps.
    let fallback_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"not":{"not":{"type":"integer"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let flat_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2]),
        )],
        2,
        0,
    );
    let rep_fb = validate_batch_named(&fallback_doc, &flat_batch, &["a"], &def, &mut sc);
    assert!(rep_fb.valid, "{rep_fb:?}");
    // Each row runs >= 3 inner tape steps (not -> not -> integer).
    assert!(
        rep_fb.stats.steps >= 6,
        "per-row fallback must accumulate rep.stats.steps (got {}): {rep_fb:?}",
        rep_fb.stats.steps
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_fast_obj_rows_validated_respects_truncation() {
    let mut sc = ValidateScratch::new();
    let int_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let failing_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2, 3, 4]),
        )],
        4,
        0,
    );

    // 1. fail_fast truncation must not overwrite rows_validated with batch.len().
    let rep_ff = validate_batch_named(
        &int_doc,
        &failing_batch,
        &["a"],
        &ValidateOptions::fail_fast(),
        &mut sc,
    );
    assert!(
        !rep_ff.valid && rep_ff.truncated && !rep_ff.cancelled && rep_ff.details.len() == 1,
        "{rep_ff:?}"
    );
    assert!(
        rep_ff.stats.rows_validated < failing_batch.len(),
        "fail_fast truncated fast_obj must not report full batch.len(): {rep_ff:?}"
    );

    // 2. max_nodes truncation in fast_obj must not overwrite rows_validated with batch.len().
    let list_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"array"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let const_list_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            ColumnData::Constant {
                value: ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(3),
                ]),
                len: 3,
            },
        )],
        3,
        0,
    );
    let rep_nodes = validate_batch_named(
        &list_doc,
        &const_list_batch,
        &["x"],
        &ValidateOptions {
            max_nodes: Some(2),
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_nodes.valid
            && rep_nodes.truncated
            && rep_nodes.details.len() == 1
            && rep_nodes.details[0].rule_id == "max-nodes",
        "{rep_nodes:?}"
    );
    assert!(
        rep_nodes.stats.rows_validated < const_list_batch.len(),
        "max-nodes truncated fast_obj must not report full batch.len(): {rep_nodes:?}"
    );

    // 3. Non-truncated fast_obj completion still reports full batch.len().
    let rep_full = validate_batch_named(
        &int_doc,
        &failing_batch,
        &["a"],
        &ValidateOptions::default(),
        &mut sc,
    );
    assert!(!rep_full.valid && !rep_full.truncated, "{rep_full:?}");
    assert_eq!(rep_full.stats.rows_validated, failing_batch.len());
}

#[test]
fn t1_sink_finish_unique_checks_cancel_and_truncates_scratch() {
    struct AlwaysCancel;
    impl CancelToken for AlwaysCancel {
        fn is_cancelled(&self) -> bool {
            true
        }
    }
    let doc = load_json_schema(
        br#"{"type":"array","uniqueItems":true}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let src = br#"[{"a":1},{"a":1}]"#;
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();
    sc.unique_elems.push(UniqueElem {
        hash: 1,
        lo: 0,
        len: 1,
        kind: TapeKind::Number,
        flags: 0,
    });
    sc.unique_elems.push(UniqueElem {
        hash: 2,
        lo: 1,
        len: 1,
        kind: TapeKind::Number,
        flags: 0,
    });
    let tok = AlwaysCancel;
    let mut sink = T1Sink {
        doc: &doc,
        root: doc.root,
        src,
        opts: &opts,
        scratch: &mut sc,
        cancel: Some(&tok),
        diag: Diag::new(&opts, "json"),
        frames: Vec::new(),
        stats: ValidationStats::default(),
        nodes: 0,
        tier: ExecTier::Tier1Stream,
        root_pending: false,
    };
    sink.finish_unique_large_or_container(
        doc.root,
        UniqueArrState {
            base: 1,
            arr_start: 0,
            has_container: true,
            dup_found: false,
        },
        src.len() - 1,
    );
    assert!(sink.diag.cancelled && sink.diag.truncated);
    assert!(sink.diag.details.is_empty());
    assert_eq!(
        sink.scratch.unique_elems.len(),
        1,
        "finish_unique_large_or_container must truncate unique_elems back to uq.base on cancel"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_combinator_and_dynamic_nulls_across_column_encodings() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();
    let def = ValidateOptions::default();

    let not_null_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"type":"null"}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let any_of_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"integer"},{"type":"string"}]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let all_of_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"}]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let unfused_all_of_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"},{"not":{"const":99}}]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let deep_not_null_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"null"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let allow_null_anyof_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"null"},{"type":"integer"},{"type":"string"}]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let dyn_ref_doc = load_json_schema(
        br##"{"$defs":{"n":{"$dynamicAnchor":"n","type":"integer"}},"type":"object","properties":{"x":{"$dynamicRef":"#n"}}}"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();

    // Build 5 column encodings where row 0 is absent, row 1 is explicit null, and row 2 is valid (1 or "ok")
    // or (for Constant(Null)) row 1 & 2 are explicit null.
    let mut abs0 = ValidityBitmap::all_null(2);
    abs0.set_valid(0);
    let const_null_col = ColumnVector::with_validity_and_absent(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 2,
        },
        None,
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let mut flat_vbm = ValidityBitmap::all_valid(2);
    flat_vbm.set_null(1);
    let flat_i64_col = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![7, 0]),
        Some(flat_vbm.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let sv_col = ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::try_new_inline(b"ok").unwrap(),
                StringView::try_new_inline(b"").unwrap(),
            ],
            buffers: BufferBackingList::Empty,
        },
        Some(flat_vbm.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let dict_nonnull_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 9]));
    let mut dict_lifted_null = ColumnVector::wrap_dictionary(vec![0, 1], &dict_nonnull_vals);
    dict_lifted_null.set_validity_and_absent(
        Some(flat_vbm.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let mut dict_val_table = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 0]));
    dict_val_table.set_validity_and_absent(Some(flat_vbm), None);
    let mut dict_val_null = ColumnVector::wrap_dictionary(vec![0, 1], &dict_val_table);
    *dict_val_null.data_and_arrow_validity_mut().1 = None;
    dict_val_null.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs0)));

    let cols: [(&str, ColumnVector<'_>, bool); 5] = [
        ("Constant(Null)", const_null_col, true),
        ("Dictionary(lifted-null)", dict_lifted_null, true),
        ("Dictionary(value-null)", dict_val_null, true),
        ("FlatI64", flat_i64_col, true),
        ("StringView", sv_col, false),
    ];

    for (label, col, int_ok) in &cols {
        let batch = VectorBatch::dense(vec![col.clone()], 2, 0);

        for (sname, doc, expected_rule) in [
            ("not-null", &not_null_doc, "not"),
            ("anyOf-int-str", &any_of_doc, "anyOf"),
            ("allOf-int", &all_of_doc, "type"),
            ("unfused-allOf-int", &unfused_all_of_doc, "type"),
            ("dynRef-int", &dyn_ref_doc, "type"),
        ] {
            if !int_ok && matches!(sname, "allOf-int" | "unfused-allOf-int" | "dynRef-int") {
                continue;
            }
            let rep = validate_batch_named(doc, &batch, &["x"], &def, &mut sc);
            assert!(
                !rep.valid && !rep.truncated,
                "{label} / {sname} must reject explicit null without truncating: {rep:?}"
            );
            assert_eq!(
                rep.details
                    .iter()
                    .map(|d| (d.instance_path.as_str(), d.rule_id))
                    .collect::<Vec<_>>(),
                vec![("/1/x", expected_rule)],
                "{label} / {sname} unexpected details: {rep:?}"
            );
        }

        // Combinator accepting null must pass and account steps.
        if *int_ok {
            let rep_ok = validate_batch_named(&allow_null_anyof_doc, &batch, &["x"], &def, &mut sc);
            assert!(
                rep_ok.valid && rep_ok.stats.steps >= 2,
                "{label} / anyOf-null-int must pass and account steps: {rep_ok:?}"
            );
        }

        // `{"not":{"not":{"type":"null"}}}` with `max_depth: 1` must hit max-depth at `/1/x`.
        let depth_opts = ValidateOptions {
            max_depth: 1,
            ..ValidateOptions::default()
        };
        let rep_depth =
            validate_batch_named(&deep_not_null_doc, &batch, &["x"], &depth_opts, &mut sc);
        assert!(
            !rep_depth.valid
                && rep_depth.truncated
                && !rep_depth.cancelled
                && rep_depth.details.len() == 1
                && rep_depth.details[0].rule_id == "max-depth"
                && rep_depth.details[0].instance_path == "/1/x",
            "{label} / deep not-not-null with max_depth=1 must truncate at /1/x: {rep_depth:?}"
        );
    }

    // Row-order & fail_fast: row 0 failing non-null precedes row 1 null hitting max-depth.
    let cond_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"if":{"type":"null"},"then":{"not":{"not":{"type":"null"}}},"else":{"type":"string"}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut v1_null = ValidityBitmap::all_valid(2);
    v1_null.set_null(1);
    let flat_mixed = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![42, 0]),
        Some(v1_null.clone()),
        None,
    );
    let const_mixed = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(42),
            len: 2,
        },
        Some(v1_null),
        None,
    );
    for (label, col) in [("FlatI64", flat_mixed), ("Constant", const_mixed)] {
        let b = VectorBatch::dense(vec![col], 2, 0);
        let ff_depth = ValidateOptions {
            fail_fast: true,
            max_errors: 1,
            max_depth: 1,
            ..ValidateOptions::default()
        };
        let rep_ff = validate_batch_named(&cond_doc, &b, &["x"], &ff_depth, &mut sc);
        assert!(
            !rep_ff.valid
                && rep_ff.truncated
                && rep_ff.details.len() == 1
                && rep_ff.details[0].instance_path == "/0/x"
                && rep_ff.details[0].rule_id != "max-depth",
            "{label} fail_fast must report row 0 failure before row 1 null max-depth: {rep_ff:?}"
        );

        let full_depth = ValidateOptions {
            max_depth: 1,
            ..ValidateOptions::default()
        };
        let rep_all = validate_batch_named(&cond_doc, &b, &["x"], &full_depth, &mut sc);
        assert!(
            !rep_all.valid && rep_all.truncated && rep_all.details.len() == 2,
            "{label} !fail_fast must report /0/x then /1/x max-depth: {rep_all:?}"
        );
        assert_eq!(rep_all.details[0].instance_path, "/0/x");
        assert_eq!(rep_all.details[1].instance_path, "/1/x");
        assert_eq!(rep_all.details[1].rule_id, "max-depth");
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_enforces_cumulative_max_steps_across_all_column_paths() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();
    let step_opts = ValidateOptions {
        max_steps: 3,
        ..ValidateOptions::default()
    };

    // 1. 10-row Dictionary column with 10 distinct strings under max_steps = 3.
    let str_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let views: Vec<StringView> = (0..10)
        .map(|i| {
            let s = format!("str{i}");
            StringView::try_new_inline(s.as_bytes()).unwrap()
        })
        .collect();
    let dict_vals = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: views.clone(),
            buffers: BufferBackingList::Empty,
        },
    );
    let dict_col = ColumnVector::wrap_dictionary((0..10u32).collect(), &dict_vals);
    let rep_dict = validate_batch_named(
        &str_doc,
        &VectorBatch::dense(vec![dict_col], 10, 0),
        &["s"],
        &step_opts,
        &mut sc,
    );
    assert!(
        !rep_dict.valid
            && rep_dict.truncated
            && !rep_dict.cancelled
            && rep_dict.details.iter().any(|d| d.rule_id == "max-steps"),
        "10-distinct Dictionary under max_steps=3 must fail with max-steps: {rep_dict:?}"
    );

    // 2. String fast-path (`StringView` + `NodeKind::String`) under max_steps = 3.
    let sv_col = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: BufferBackingList::Empty,
        },
    );
    let rep_sv = validate_batch_named(
        &str_doc,
        &VectorBatch::dense(vec![sv_col], 10, 0),
        &["s"],
        &step_opts,
        &mut sc,
    );
    assert!(
        !rep_sv.valid
            && rep_sv.truncated
            && !rep_sv.cancelled
            && rep_sv.details.len() == 1
            && rep_sv.details[0].rule_id == "max-steps"
            && rep_sv.details[0].instance_path == "/3/s",
        "String fast-path under max_steps=3 must fail with max-steps at /3/s: {rep_sv:?}"
    );

    // 3. Constant column cumulative max_steps across four columns (1 step per column > 3).
    let four_const_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mk_const = |v: i64| {
        ColumnVector::new(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(v),
                len: 4,
            },
        )
    };
    let rep_const = validate_batch_named(
        &four_const_doc,
        &VectorBatch::dense(
            vec![mk_const(1), mk_const(2), mk_const(3), mk_const(4)],
            4,
            0,
        ),
        &["a", "b", "c", "d"],
        &step_opts,
        &mut sc,
    );
    assert!(
        !rep_const.valid
            && rep_const.truncated
            && !rep_const.cancelled
            && rep_const.details.len() == 1
            && rep_const.details[0].rule_id == "max-steps"
            && rep_const.details[0].instance_path == "/0/d",
        "Constant columns exceeding cumulative max_steps=3 must fail with max-steps at /0/d: {rep_const:?}"
    );

    // 4. General `for_rows` fallback (combinator on FlatI64) under max_steps = 3.
    let comb_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let flat_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..10).collect()));
    let rep_rows = validate_batch_named(
        &comb_doc,
        &VectorBatch::dense(vec![flat_col], 10, 0),
        &["x"],
        &step_opts,
        &mut sc,
    );
    assert!(
        !rep_rows.valid
            && rep_rows.truncated
            && !rep_rows.cancelled
            && rep_rows.details.iter().any(|d| d.rule_id == "max-steps"),
        "for_rows fallback under max_steps=3 must fail with max-steps: {rep_rows:?}"
    );

    // 5. Row-wise `eval_row` fallback (`patternProperties`) under cumulative max_steps = 3.
    let pat_doc = load_json_schema(
        br#"{"type":"object","patternProperties":{"^x$":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let pat_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..10).collect()));
    let rep_pat = validate_batch_named(
        &pat_doc,
        &VectorBatch::dense(vec![pat_col], 10, 0),
        &["x"],
        &step_opts,
        &mut sc,
    );
    assert!(
        !rep_pat.valid
            && rep_pat.truncated
            && !rep_pat.cancelled
            && rep_pat.details.iter().any(|d| d.rule_id == "max-steps"),
        "eval_row fallback under cumulative max_steps=3 must fail with max-steps: {rep_pat:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_dict_pushdown_fail_fast_and_row_order_before_limit() {
    let mut sc = ValidateScratch::new();
    let doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let dict_vals = ColumnVector::try_from_scalars(
        LogicalType::Variant,
        &[
            ScalarValue::Int64(1),
            ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
                ScalarValue::Int64(3),
            ]),
        ],
    )
    .unwrap();
    let dict_col = ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals);
    let batch = VectorBatch::dense(vec![dict_col], 2, 0);

    // 1. fail_fast = true, max_errors = 1, max_nodes = Some(2):
    //    must stop after row 0 fails at `/0/x` without hitting max-nodes on code 1.
    let ff_opts = ValidateOptions {
        fail_fast: true,
        max_errors: 1,
        max_nodes: Some(2),
        ..ValidateOptions::default()
    };
    let rep_ff = validate_batch_named(&doc, &batch, &["x"], &ff_opts, &mut sc);
    assert!(
        !rep_ff.valid && rep_ff.truncated && !rep_ff.cancelled,
        "{rep_ff:?}"
    );
    assert_eq!(
        rep_ff
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0/x", "constraint")],
        "fail_fast must report /0/x instead of later code's max-nodes: {rep_ff:?}"
    );

    // 2. fail_fast = false, max_nodes = Some(2):
    //    `/0/x` failure must be emitted before `/1/x` max-nodes.
    let all_opts = ValidateOptions {
        max_nodes: Some(2),
        ..ValidateOptions::default()
    };
    let rep_all = validate_batch_named(&doc, &batch, &["x"], &all_opts, &mut sc);
    assert!(
        !rep_all.valid && rep_all.truncated && !rep_all.cancelled,
        "{rep_all:?}"
    );
    assert_eq!(
        rep_all
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0/x", "constraint"), ("/1/x", "max-nodes")],
        "!fail_fast must emit /0/x before /1/x max-nodes: {rep_all:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_type_guards_string_fast_path_and_root_object_bypass() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();
    let def = ValidateOptions::default();

    // 1. NodeKind::String fast path must respect `!node.types.contains(SchemaType::STRING)`.
    let str_on_int_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":"integer","minLength":1}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let sv_col = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::try_new_inline(b"abc").unwrap(),
                StringView::try_new_inline(b"xyz").unwrap(),
            ],
            buffers: BufferBackingList::Empty,
        },
    );
    let rep_sv = validate_batch_named(
        &str_on_int_doc,
        &VectorBatch::dense(vec![sv_col], 2, 0),
        &["s"],
        &def,
        &mut sc,
    );
    assert!(!rep_sv.valid && !rep_sv.truncated, "{rep_sv:?}");
    assert_eq!(
        rep_sv
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0/s", "type"), ("/1/s", "type")],
        "StringView against {{type:integer,minLength:1}} must fail with type: {rep_sv:?}"
    );

    // 2. Root NodeKind::Object with `!rnode.types.contains(SchemaType::OBJECT)` must not
    //    enter fast_obj and bypass the root `"type": "string"` check.
    let root_str_doc = load_json_schema(
        br#"{"type":"string","properties":{"id":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let id_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2]));
    let rep_root = validate_batch_named(
        &root_str_doc,
        &VectorBatch::dense(vec![id_col.clone()], 2, 0),
        &["id"],
        &def,
        &mut sc,
    );
    assert!(!rep_root.valid && !rep_root.truncated, "{rep_root:?}");
    assert_eq!(
        rep_root
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0", "type"), ("/1", "type")],
        "Root {{type:string,properties:...}} on named object rows must fail with type: {rep_root:?}"
    );

    // 2b. Root NodeKind::AllOf([Object(!OBJECT), OpaqueCheck]) must also not bypass root type.
    let mut allof_doc = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
    let obj_id = allof_doc
        .push_obj(SchemaType::STRING, ObjectSpec::default())
        .unwrap();
    let sql_sym = allof_doc.intern("id > 0");
    let opaque_id = allof_doc
        .push_node(SchemaNode::new(
            NodeKind::OpaqueCheck,
            SchemaType::ANY_JSON,
            sql_sym.0,
            0,
        ))
        .unwrap();
    allof_doc.root = allof_doc
        .push_list_node(NodeKind::AllOf, SchemaType::ANY_JSON, &[obj_id, opaque_id])
        .unwrap();
    allof_doc.compile().unwrap();
    let rep_allof = validate_batch_named(
        &allof_doc,
        &VectorBatch::dense(vec![id_col], 2, 0),
        &["id"],
        &def,
        &mut sc,
    );
    assert!(!rep_allof.valid && !rep_allof.truncated, "{rep_allof:?}");
    assert_eq!(
        rep_allof
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/0", "type"), ("/1", "type")],
        "Root AllOf([Object(!OBJECT), OpaqueCheck]) must fail with type: {rep_allof:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_step_budget_exact_boundaries_and_passing_fast_paths() {
    use crate::model::columnar::{BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();
    let one_step = ValidateOptions {
        max_steps: 1,
        ..ValidateOptions::default()
    };

    // 1. Exact `max_steps == 1` boundary succeeds for 1-row Constant, Dictionary, and for_rows.
    let int_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let const_1 = ColumnVector::new(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(42),
            len: 1,
        },
    );
    let rep_c1 = validate_batch_named(
        &int_doc,
        &VectorBatch::dense(vec![const_1], 1, 0),
        &["x"],
        &one_step,
        &mut sc,
    );
    assert!(
        rep_c1.valid && !rep_c1.truncated && rep_c1.stats.steps == 1,
        "1-row Constant with max_steps=1 must pass in 1 step: {rep_c1:?}"
    );

    let str_doc = load_json_schema(
        br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let dict_vals = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![StringView::try_new_inline(b"ok").unwrap()],
            buffers: BufferBackingList::Empty,
        },
    );
    let dict_1 = ColumnVector::wrap_dictionary(vec![0u32], &dict_vals);
    let rep_d1 = validate_batch_named(
        &str_doc,
        &VectorBatch::dense(vec![dict_1], 1, 0),
        &["s"],
        &one_step,
        &mut sc,
    );
    assert!(
        rep_d1.valid && !rep_d1.truncated && rep_d1.stats.steps == 1,
        "1-row Dictionary with max_steps=1 must pass in 1 step: {rep_d1:?}"
    );

    let const_leaf_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"const":42}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let flat_1 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42]));
    let rep_f1 = validate_batch_named(
        &const_leaf_doc,
        &VectorBatch::dense(vec![flat_1], 1, 0),
        &["x"],
        &one_step,
        &mut sc,
    );
    assert!(
        rep_f1.valid && !rep_f1.truncated && rep_f1.stats.steps == 1,
        "1-row for_rows with max_steps=1 must pass in 1 step: {rep_f1:?}"
    );

    let flat_2 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42, 42]));
    let rep_f2 = validate_batch_named(
        &const_leaf_doc,
        &VectorBatch::dense(vec![flat_2], 2, 0),
        &["x"],
        &one_step,
        &mut sc,
    );
    assert!(
        !rep_f2.valid
            && rep_f2.truncated
            && rep_f2.details.len() == 1
            && rep_f2.details[0].rule_id == "max-steps"
            && rep_f2.details[0].instance_path == "/1/x",
        "2-row for_rows with max_steps=1 must truncate at /1/x: {rep_f2:?}"
    );

    // 2. pushdown_num passing FlatI64 batch charges 1 step per non-empty 64-row word.
    let num_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"integer","minimum":0}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let batch_256 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64((0..256).collect()),
        )],
        256,
        0,
    );
    let rep_num_0 = validate_batch_named(
        &num_doc,
        &batch_256,
        &["x"],
        &ValidateOptions {
            max_steps: 0,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_num_0.valid
            && rep_num_0.truncated
            && rep_num_0.details.len() == 1
            && rep_num_0.details[0].rule_id == "max-steps"
            && rep_num_0.details[0].instance_path == "/0/x",
        "pushdown_num with max_steps=0 must fail with max-steps at /0/x: {rep_num_0:?}"
    );
    let rep_num_3 = validate_batch_named(
        &num_doc,
        &batch_256,
        &["x"],
        &ValidateOptions {
            max_steps: 3,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_num_3.valid
            && rep_num_3.truncated
            && rep_num_3.details.len() == 1
            && rep_num_3.details[0].rule_id == "max-steps"
            && rep_num_3.details[0].instance_path == "/192/x",
        "256-row pushdown_num with max_steps=3 must fail at word 3 (/192/x): {rep_num_3:?}"
    );
    let rep_num_4 = validate_batch_named(
        &num_doc,
        &batch_256,
        &["x"],
        &ValidateOptions {
            max_steps: 4,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_num_4.valid && !rep_num_4.truncated && rep_num_4.stats.steps == 4,
        "256-row pushdown_num with max_steps=4 must pass in 4 steps: {rep_num_4:?}"
    );

    // 3. TypeGuard fast path charges 1 step per column.
    let four_tg_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mk_flat = || ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
    let tg_batch = VectorBatch::dense(vec![mk_flat(), mk_flat(), mk_flat(), mk_flat()], 3, 0);
    let rep_tg_0 = validate_batch_named(
        &four_tg_doc,
        &tg_batch,
        &["a", "b", "c", "d"],
        &ValidateOptions {
            max_steps: 0,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_tg_0.valid
            && rep_tg_0.truncated
            && rep_tg_0.details.len() == 1
            && rep_tg_0.details[0].rule_id == "max-steps"
            && rep_tg_0.details[0].instance_path == "/0/a",
        "TypeGuard with max_steps=0 must fail at /0/a: {rep_tg_0:?}"
    );
    let rep_tg_3 = validate_batch_named(
        &four_tg_doc,
        &tg_batch,
        &["a", "b", "c", "d"],
        &ValidateOptions {
            max_steps: 3,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_tg_3.valid
            && rep_tg_3.truncated
            && rep_tg_3.details.len() == 1
            && rep_tg_3.details[0].rule_id == "max-steps"
            && rep_tg_3.details[0].instance_path == "/0/d",
        "4 TypeGuard columns with max_steps=3 must fail at /0/d: {rep_tg_3:?}"
    );
    let rep_tg_4 = validate_batch_named(
        &four_tg_doc,
        &tg_batch,
        &["a", "b", "c", "d"],
        &ValidateOptions {
            max_steps: 4,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_tg_4.valid && !rep_tg_4.truncated && rep_tg_4.stats.steps == 4,
        "4 TypeGuard columns with max_steps=4 must pass in 4 steps: {rep_tg_4:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_const_enum_null_rule_and_cross_resource_static_ref_dyn_scope() {
    let mut sc = ValidateScratch::new();
    let def = ValidateOptions::default();

    // 1. Explicit null against `{"const": 42}` and `{"enum": [1, 2]}` reports "const" / "enum"
    //    (and `{"type": "integer", "const": 42}` reports "type") across Constant, Dict, Flat.
    let const_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"const":42}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let enum_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"enum":[1,2]}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let typed_const_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"integer","const":42}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();

    let mut v_null1 = ValidityBitmap::all_valid(2);
    v_null1.set_null(1);
    let flat_col = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![1, 0]),
        Some(v_null1.clone()),
        None,
    );
    let const_null = ColumnVector::new(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 1,
        },
    );
    let dict_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42]));
    let mut dict_col = ColumnVector::wrap_dictionary(vec![0, 0], &dict_vals);
    dict_col.set_validity_and_absent(Some(v_null1), None);

    for (label, doc, expected_rule) in [
        ("const", &const_doc, "const"),
        ("enum", &enum_doc, "enum"),
        ("typed-const", &typed_const_doc, "type"),
    ] {
        let rep_c = validate_batch_named(
            doc,
            &VectorBatch::dense(vec![const_null.clone()], 1, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert_eq!(
            rep_c
                .details
                .iter()
                .map(|d| (d.instance_path.as_str(), d.rule_id))
                .collect::<Vec<_>>(),
            vec![("/0/x", expected_rule)],
            "Constant(Null) / {label}: {rep_c:?}"
        );

        let rep_d = validate_batch_named(
            doc,
            &VectorBatch::dense(vec![dict_col.clone()], 2, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert!(
            rep_d
                .details
                .iter()
                .any(|d| d.instance_path == "/1/x" && d.rule_id == expected_rule),
            "Dictionary null / {label}: {rep_d:?}"
        );

        let rep_f = validate_batch_named(
            doc,
            &VectorBatch::dense(vec![flat_col.clone()], 2, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert!(
            rep_f
                .details
                .iter()
                .any(|d| d.instance_path == "/1/x" && d.rule_id == expected_rule),
            "FlatI64 null / {label}: {rep_f:?}"
        );
    }

    // 2. Cross-resource `$ref` into `$dynamicRef` preserves dynamic scope in validate_col
    //    (both `eval_cell` on non-null and `eval_null_cell` on explicit null).
    let mut resolver = MapResolver::new();
    resolver.insert(
        "https://example.com/leaf",
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/leaf",
            "$defs": { "base": { "$dynamicAnchor": "meta", "type": "string" } },
            "$dynamicRef": "#meta"
        }"##
        .to_vec(),
    );
    resolver.insert(
        "https://example.com/mid",
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/mid",
            "$defs": { "override": { "$dynamicAnchor": "meta", "type": ["integer", "null"] } },
            "$ref": "https://example.com/leaf"
        }"##
        .to_vec(),
    );
    let dyn_doc = load_json_schema(
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/root",
            "type": "object",
            "properties": { "x": { "$ref": "https://example.com/mid" } }
        }"##,
        &SchemaLoadOptions::default(),
        &resolver,
    )
    .unwrap();

    let mut v_null = ValidityBitmap::all_valid(2);
    v_null.set_null(1);
    let dyn_flat = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![7, 0]),
        Some(v_null.clone()),
        None,
    );
    let dyn_const = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(7),
            len: 2,
        },
        Some(v_null.clone()),
        None,
    );
    let dyn_dict_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7]));
    let mut dyn_dict = ColumnVector::wrap_dictionary(vec![0, 0], &dyn_dict_vals);
    dyn_dict.set_validity_and_absent(Some(v_null), None);

    for (label, col) in [
        ("FlatI64", dyn_flat),
        ("Constant", dyn_const),
        ("Dictionary", dyn_dict),
    ] {
        let rep = validate_batch_named(
            &dyn_doc,
            &VectorBatch::dense(vec![col], 2, 0),
            &["x"],
            &def,
            &mut sc,
        );
        assert!(
            rep.valid && !rep.truncated,
            "{label} must inherit mid resource's $dynamicAnchor override [integer, null]: {rep:?}"
        );
    }

    // Strings must be rejected because `mid` overrode `#meta` from `string` to `[integer, null]`.
    let bad_str = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::Constant {
            value: ScalarValue::Utf8("nope".into()),
            len: 1,
        },
    );
    let rep_bad = validate_batch_named(
        &dyn_doc,
        &VectorBatch::dense(vec![bad_str], 1, 0),
        &["x"],
        &def,
        &mut sc,
    );
    assert!(
        !rep_bad.valid && !rep_bad.truncated,
        "string must be rejected under mid resource's $dynamicAnchor override: {rep_bad:?}"
    );

    // 3. NodeKind::OpaqueCheck returns early without touching row JSON, and NodeKind::False
    //    skips unlifted Dictionary absent/OOB entries while rejecting explicit nulls.
    let mut opaque_doc = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
    let x_sym = opaque_doc.intern("x");
    let sql_sym = opaque_doc.intern("x > 0");
    let opaque_id = opaque_doc
        .push_node(SchemaNode::new(
            NodeKind::OpaqueCheck,
            SchemaType::ANY_JSON,
            sql_sym.0,
            0,
        ))
        .unwrap();
    let mut obj_spec = ObjectSpec::default();
    obj_spec.props.push(super::super::ir::PropEntry {
        name: x_sym,
        schema: opaque_id,
    });
    opaque_doc.root = opaque_doc.push_obj(SchemaType::OBJECT, obj_spec).unwrap();
    opaque_doc.compile().unwrap();
    let rep_opaque = validate_batch_named(
        &opaque_doc,
        &VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2]),
            )],
            2,
            0,
        ),
        &["x"],
        &ValidateOptions {
            max_steps: 0,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_opaque.valid && rep_opaque.stats.steps == 0,
        "OpaqueCheck must return early like True: {rep_opaque:?}"
    );

    let false_doc = load_json_schema(
        br#"{"type":"object","properties":{"x":false}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let clean_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2]));
    let mut unlifted_dict = ColumnVector::wrap_dictionary(vec![0, 99, 1, 0], &clean_vals);
    let mut outer_vbm = ValidityBitmap::all_valid(4);
    outer_vbm.set_null(3);
    let (data_mut, val_mut) = unlifted_dict.data_and_arrow_validity_mut();
    *val_mut = Some(outer_vbm);
    if let ColumnData::Dictionary { values, .. } = data_mut {
        alloc::sync::Arc::make_mut(values).set_absent(0);
    }
    let rep_false = validate_batch_named(
        &false_doc,
        &VectorBatch::dense(vec![unlifted_dict], 4, 0),
        &["x"],
        &def,
        &mut sc,
    );
    assert_eq!(
        rep_false
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/2/x", "false"), ("/3/x", "false")],
        "NodeKind::False must skip absent/OOB unlifted dict entries and fail active/null rows: {rep_false:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_dynamic_scope_typeguard_absent_and_error_budget() {
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    let mut sc = ValidateScratch::new();
    let def = ValidateOptions::default();

    // 1. Draft 2020-12 cross-resource root `$ref` overriding `$dynamicAnchor: "meta"`
    //    must bypass fast-object dispatch so the root dynamic scope reaches `leaf`.
    let mut resolver = MapResolver::new();
    resolver.insert(
        "https://example.com/leaf",
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/leaf",
            "$defs": { "base": { "$dynamicAnchor": "meta", "type": "string" } },
            "$dynamicRef": "#meta"
        }"##
        .to_vec(),
    );
    resolver.insert(
        "https://example.com/mid",
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/mid",
            "$defs": { "override": { "$dynamicAnchor": "meta", "type": "integer" } },
            "type": "object",
            "properties": { "x": { "$ref": "https://example.com/leaf" } }
        }"##
        .to_vec(),
    );
    let root_ref_doc = load_json_schema(
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/root",
            "$ref": "https://example.com/mid"
        }"##,
        &SchemaLoadOptions::default(),
        &resolver,
    )
    .unwrap();

    let bad_col = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::Constant {
            value: ScalarValue::Utf8("oops".into()),
            len: 1,
        },
    );
    let bad_batch = VectorBatch::dense(vec![bad_col], 1, 0);
    let rep_bad_b = validate_batch_named(&root_ref_doc, &bad_batch, &["x"], &def, &mut sc);
    let rep_bad_j = validate_json_bytes(&root_ref_doc, br#"{"x":"oops"}"#, &def, &mut sc);
    assert!(
        !rep_bad_b.valid && !rep_bad_b.truncated && rep_bad_b.valid == rep_bad_j.valid,
        "root $ref dynamic scope must reject string: batch={rep_bad_b:?}, json={rep_bad_j:?}"
    );

    let ok_col = ColumnVector::new(
        LogicalType::Int64,
        ColumnData::Constant {
            value: ScalarValue::Int64(42),
            len: 1,
        },
    );
    let ok_batch = VectorBatch::dense(vec![ok_col], 1, 0);
    let rep_ok_b = validate_batch_named(&root_ref_doc, &ok_batch, &["x"], &def, &mut sc);
    let rep_ok_j = validate_json_bytes(&root_ref_doc, br#"{"x":42}"#, &def, &mut sc);
    assert!(
        rep_ok_b.valid && !rep_ok_b.truncated && rep_ok_b.valid == rep_ok_j.valid,
        "root $ref dynamic scope must accept integer: batch={rep_ok_b:?}, json={rep_ok_j:?}"
    );

    // 2. TypeGuard active-row check:
    //    (a) 1-row valid outlier with max_steps = 2 stays valid and untruncated.
    let int_obj_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let raw_valid = br#"{"a":1}"#;
    let outlier_steps = validate_json_bytes(&int_obj_doc, raw_valid, &def, &mut sc)
        .stats
        .steps;
    let mut out1 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0]),
        )],
        1,
        0,
    );
    out1.mark_outlier(0);
    out1.record_outlier_bytes(0, raw_valid, BufferBacking::Borrowed(raw_valid));
    let rep_out1 = validate_batch_named(
        &int_obj_doc,
        &out1,
        &["a"],
        &ValidateOptions {
            max_steps: outlier_steps,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_out1.valid && !rep_out1.truncated && rep_out1.stats.steps == outlier_steps,
        "1-row valid outlier must not charge TypeGuard step: {rep_out1:?}"
    );

    //    (b) 2-row batch where row 0 is an outlier/absent and row 1 is active attributes
    //        max-steps to "/1/a", not "/0/a".
    let mut out2 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0, 5]),
        )],
        2,
        0,
    );
    out2.mark_outlier(0);
    out2.record_outlier_bytes(0, raw_valid, BufferBacking::Borrowed(raw_valid));
    let rep_out2 = validate_batch_named(
        &int_obj_doc,
        &out2,
        &["a"],
        &ValidateOptions {
            max_steps: outlier_steps,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_out2.valid && rep_out2.truncated,
        "2-row outlier+active batch at exact outlier step budget must truncate on row 1: {rep_out2:?}"
    );
    assert_eq!(
        rep_out2
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/1/a", "max-steps")],
        "TypeGuard max-steps must attribute error to /1/a, not /0/a: {rep_out2:?}"
    );

    let mut abs0_bm = ValidityBitmap::all_null(2);
    abs0_bm.set_valid(0);
    let mut vbm0_null = ValidityBitmap::all_valid(2);
    vbm0_null.set_null(0);
    let abs0_col = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![0, 5]),
        Some(vbm0_null),
        Some(alloc::boxed::Box::new(abs0_bm)),
    );
    let rep_abs0 = validate_batch_named(
        &int_obj_doc,
        &VectorBatch::dense(vec![abs0_col], 2, 0),
        &["a"],
        &ValidateOptions {
            max_steps: 0,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert_eq!(
        rep_abs0
            .details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect::<Vec<_>>(),
        vec![("/1/a", "max-steps")],
        "TypeGuard max-steps must skip absent row 0 and attribute to /1/a: {rep_abs0:?}"
    );

    // 3. All-absent Flat/StringView column must skip null bitmap pass and charge no steps.
    let ab_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"string"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let all_abs_bm = ValidityBitmap::all_valid(1);
    let all_null_bm = ValidityBitmap::all_null(1);
    let col_a = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1]));
    let col_b = ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![StringView::try_new_inline(b"").unwrap()],
            buffers: BufferBackingList::Empty,
        },
        Some(all_null_bm),
        Some(alloc::boxed::Box::new(all_abs_bm)),
    );
    let rep_abs_sv = validate_batch_named(
        &ab_doc,
        &VectorBatch::dense(vec![col_a, col_b], 1, 0),
        &["a", "b"],
        &ValidateOptions {
            max_steps: 1,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        rep_abs_sv.valid && !rep_abs_sv.truncated,
        "all-absent StringView column must not invoke emit_words or charge steps: {rep_abs_sv:?}"
    );

    // 4. Dictionary pushdown with fail_fast: false, max_errors: 1, max_steps: 2 stops after
    //    first bad distinct code without truncating on remaining bad codes.
    let dict_doc = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let bad_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
    let bad_dict = ColumnVector::wrap_dictionary(vec![0, 1, 2], &bad_vals);
    let rep_dict = validate_batch_named(
        &dict_doc,
        &VectorBatch::dense(vec![bad_dict], 3, 0),
        &["a"],
        &ValidateOptions {
            fail_fast: false,
            max_errors: 1,
            max_steps: 2,
            ..ValidateOptions::default()
        },
        &mut sc,
    );
    assert!(
        !rep_dict.valid && !rep_dict.truncated,
        "dict pushdown must stop after first error when remaining max_errors <= 1: {rep_dict:?}"
    );

    // 5. `fast_obj` propagates `max_tier_used` from delegated `eval_cell`/`eval_null_cell`.
    let tier_doc = load_json_schema(
        br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": "https://example.com/tier",
            "$defs": { "n": { "$dynamicAnchor": "n", "type": "integer" } },
            "type": "object",
            "properties": { "x": { "$dynamicRef": "#n" } }
        }"##,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let tier_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7]));
    let rep_tier = validate_batch_named(
        &tier_doc,
        &VectorBatch::dense(vec![tier_col], 1, 0),
        &["x"],
        &def,
        &mut sc,
    );
    assert!(
        rep_tier.valid && rep_tier.max_tier_used == ExecTier::Tier3Dynamic,
        "fast_obj must propagate Tier3Dynamic from eval_cell: {rep_tier:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn type_guard_explicit_null_with_max_steps_1_does_not_double_charge() {
    let doc = load_json_schema(
        br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let mut sc = ValidateScratch::default();
    let opts = ValidateOptions {
        max_steps: 1,
        ..ValidateOptions::default()
    };

    // 1-row explicit null (flat column): charged once in null pass, not again in TypeGuard.
    let mut bm = ValidityBitmap::all_valid(1);
    bm.set_null(0);
    let null_col =
        ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vec![0]), Some(bm));
    let rep = validate_batch_named(
        &doc,
        &VectorBatch::dense(vec![null_col], 1, 0),
        &["x"],
        &opts,
        &mut sc,
    );
    assert!(!rep.valid, "explicit null must fail integer TypeGuard");
    assert!(
        !rep.truncated && !rep.details.iter().any(|d| d.rule_id == "max-steps"),
        "1-row explicit null with max_steps=1 must not emit trailing max-steps: {rep:?}"
    );

    // 1-row explicit null via Dictionary column: same single charge.
    let mut dbm = ValidityBitmap::all_valid(1);
    dbm.set_null(0);
    let dvals =
        ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vec![0]), Some(dbm));
    let dcol = ColumnVector::wrap_dictionary(vec![0], &dvals);
    let drep = validate_batch_named(
        &doc,
        &VectorBatch::dense(vec![dcol], 1, 0),
        &["x"],
        &opts,
        &mut sc,
    );
    assert!(!drep.valid, "dictionary null must fail integer TypeGuard");
    assert!(
        !drep.truncated && !drep.details.iter().any(|d| d.rule_id == "max-steps"),
        "1-row dict null with max_steps=1 must not emit trailing max-steps: {drep:?}"
    );

    // Large dictionary (> MAX_DICT_PUSH) with null at index 0: exercises TypeGuard dict branch.
    let n = MAX_DICT_PUSH + 1;
    let mut ldbm = ValidityBitmap::all_valid(n);
    ldbm.set_null(0);
    let ldvals = ColumnVector::with_validity(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![0; n]),
        Some(ldbm),
    );
    let ldcol = ColumnVector::wrap_dictionary(vec![0], &ldvals);
    let ldrep = validate_batch_named(
        &doc,
        &VectorBatch::dense(vec![ldcol], 1, 0),
        &["x"],
        &opts,
        &mut sc,
    );
    assert!(
        !ldrep.valid,
        "large dictionary null must fail integer TypeGuard"
    );
    assert!(
        !ldrep.truncated && !ldrep.details.iter().any(|d| d.rule_id == "max-steps"),
        "1-row large dict null with max_steps=1 must not emit trailing max-steps: {ldrep:?}"
    );
}
