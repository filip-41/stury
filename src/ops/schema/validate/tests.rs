use super::*;
use crate::ops::schema::test_util as tu;
use crate::ops::schema::{MapResolver, SchemaLoadOptions};

fn mk_t1_sink<'a>(
    doc: &'a SchemaDoc,
    src: &'a [u8],
    opts: &'a ValidateOptions,
    scratch: &'a mut ValidateScratch,
    cancel: Option<&'a dyn CancelToken>,
    tier: ExecTier,
) -> T1Sink<'a> {
    T1Sink {
        doc,
        root: doc.root,
        src,
        opts,
        scratch,
        cancel,
        diag: Diag::new(opts, "json"),
        frames: Vec::new(),
        stats: ValidationStats::default(),
        nodes: 0,
        tier,
        root_pending: false,
    }
}

#[cfg(feature = "__columnar")]
fn vbm_set_valid(len: usize, bits: &[usize]) -> ValidityBitmap {
    let mut b = ValidityBitmap::all_null(len);
    for &i in bits {
        b.set_valid(i);
    }
    b
}
#[cfg(feature = "__columnar")]
fn vbm_set_null(len: usize, bits: &[usize]) -> ValidityBitmap {
    let mut b = ValidityBitmap::all_valid(len);
    for &i in bits {
        b.set_null(i);
    }
    b
}

fn assert_trunc(rep: &ValidationReport, rule: &str, msg: &str) {
    assert!(!rep.valid && rep.truncated, "{msg}: {rep:?}");
    assert_eq!(tu::rules(rep), [rule], "{msg}: {rep:?}");
}

fn check_tape_node(
    doc: &SchemaDoc,
    tape: &TreeTape<'_>,
    opts: &ValidateOptions,
    cancel: Option<&dyn CancelToken>,
) -> ValidationReport {
    validate_tape_node(
        doc,
        doc.root,
        tape,
        0,
        opts,
        &mut ValidateScratch::new(),
        0,
        "",
        cancel,
    )
}

#[cfg(feature = "__columnar")]
fn col_const_list(vals: &[i64], len: usize) -> ColumnVector<'static> {
    tu::col_const(
        LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
        ScalarValue::List(vals.iter().copied().map(ScalarValue::Int64).collect()),
        len,
    )
}

#[test]
fn tier1_streaming_validates_skips_and_fails_fast() {
    let doc = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":1,"maximum":1000},"name":{"type":"string","minLength":2,"maxLength":10,"pattern":"^[a-z]+$"},"meta":{"type":"object"}}}"##);
    let rep = tu::check_json(
        &doc,
        br#"{"id":42,"name":"alice","meta":{"deep":[1,2,3]},"extra":{"a":1}}"#,
    );
    assert!(
        rep.valid
            && rep.max_tier_used == ExecTier::Tier1Stream
            && rep.result.findings.is_empty()
            && rep.stats.skipped_subtrees >= 2
    );
    let rep_all = tu::check_json(&doc, br#"{"id":0,"name":"A"}"#);
    assert!(!rep_all.valid && rep_all.result.error_count >= 3);
    let rep_ff = tu::check_json_opts(
        &doc,
        br#"{"id":0,"name":"A"}"#,
        &ValidateOptions::fail_fast(),
    );
    assert!(!rep_ff.valid && rep_ff.result.error_count == 1 && rep_ff.truncated);
}

#[test]
fn draft04_lex_int_vs_draft07_math_int_and_decimal128_multiple_of() {
    let d04 =
        tu::json_doc(br#"{"$schema":"http://json-schema.org/draft-04/schema#","type":"integer"}"#);
    let d07 =
        tu::json_doc(br#"{"$schema":"http://json-schema.org/draft-07/schema#","type":"integer"}"#);
    assert!(tu::check_json(&d04, b"1").valid && !tu::check_json(&d04, b"1.0").valid);
    assert!(tu::check_json(&d07, b"1.0").valid && !tu::check_json(&d07, b"1.5").valid);
    let mult = tu::json_doc(br#"{"type":"number","multipleOf":0.1}"#);
    assert!(tu::check_json(&mult, b"0.3").valid && !tu::check_json(&mult, b"0.35").valid);
}

#[test]
fn unicode_char_length_and_formats() {
    let schema = tu::json_doc(br#"{"type":"string","minLength":2,"maxLength":2}"#);
    assert!(tu::check_json(&schema, "\"🦀🔥\"".as_bytes()).valid);
    assert!(!tu::check_json(&schema, "\"🦀\"".as_bytes()).valid);
    let opts = SchemaLoadOptions {
        assert_format: Some(true),
        ..SchemaLoadOptions::default()
    };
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
        let sc = tu::json_doc_opts(
            format!(r#"{{"type":"string","format":"{fmt}"}}"#).as_bytes(),
            &opts,
        );
        assert!(
            tu::check_json(&sc, format!("\"{good}\"").as_bytes()).valid,
            "{fmt}:{good}"
        );
        assert!(
            !tu::check_json(&sc, format!("\"{bad}\"").as_bytes()).valid,
            "{fmt}:{bad}"
        );
    }
}

#[test]
fn tier2_combinators_unique_items_contains_and_dependencies() {
    let doc = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"kind":{"enum":["a","b"]},"vals":{"type":"array","uniqueItems":true,"contains":{"type":"integer","minimum":10},"minContains":1,"maxContains":2},"x":{"oneOf":[{"type":"integer","multipleOf":2},{"type":"integer","multipleOf":3}]}},"dependentRequired":{"card":["cvv"]},"if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["x"]},"else":{"not":{"required":["x"]}}}"##);
    assert!(tu::check_json(&doc, br#"{"kind":"a","x":4,"vals":[1,10,12]}"#).valid);
    for bad in [
        br#"{"kind":"a","x":6}"#.as_slice(),
        br#"{"kind":"b","vals":[1,1.0,10]}"#,
        br#"{"kind":"b","vals":[10,11,12]}"#,
        br#"{"kind":"b","card":"4111"}"#,
    ] {
        assert!(!tu::check_json(&doc, bad).valid);
    }
}

#[test]
fn tier1_streams_dep_required_property_names_and_contains_edge_cases() {
    let d6 = tu::json_doc(br##"{"$schema":"http://json-schema.org/draft-06/schema#","type":"object","required":["id"],"propertyNames":{"minLength":2,"maxLength":8},"properties":{"id":{"type":"integer"},"tags":{"type":"array","minItems":1,"contains":{"type":"string","minLength":3},"items":{"type":"string"}}},"dependencies":{"status":["ok"]}}"##);
    let ok = tu::check_json(
        &d6,
        br#"{"id":1,"status":200,"ok":true,"tags":["abc","z"]}"#,
    );
    assert!(ok.valid && ok.stats.spooled_subtrees == 0);
    let bad_pn = tu::check_json(&d6, br#"{"id":1,"x":2}"#);
    assert!(!bad_pn.valid && bad_pn.details[0].instance_path == "/x");
    assert!(tu::check_json(&d6, br#"{"id":1,"a\u00e9":2}"#).valid);
    assert!(!tu::check_json(&d6, br#"{"id":1,"status":200}"#).valid);
    assert!(!tu::check_json(&d6, br#"{"id":1,"tags":["a","bb"]}"#).valid);

    let obj_c = tu::json_doc(
        br#"{"type":"array","contains":{"type":"object"},"minContains":1,"maxContains":1}"#,
    );
    assert!(
        tu::check_json(&obj_c, br#"[1,{},"x"]"#).valid
            && !tu::check_json(&obj_c, br#"[{},{}]"#).valid
    );
    let zero_c = tu::json_doc(
        br#"{"type":"array","contains":{"type":"integer"},"minContains":0,"maxContains":0}"#,
    );
    assert!(
        tu::check_json(&zero_c, br#"["a",true]"#).valid
            && !tu::check_json(&zero_c, br#"["a",1]"#).valid
    );

    let reqs = (0..66)
        .map(|i| format!("\"k{i}\""))
        .collect::<Vec<_>>()
        .join(",");
    let big = tu::json_doc(format!(r#"{{"type":"object","required":[{reqs}],"dependentRequired":{{"trig":["k65","extra"]}}}}"#).as_bytes());
    let mut fields: Vec<String> = (0..66).map(|i| format!("\"k{i}\":1")).collect();
    fields.push("\"trig\":1".into());
    assert!(!tu::check_json(&big, format!("{{{}}}", fields.join(",")).as_bytes()).valid);
    fields.push("\"extra\":1".into());
    let r = tu::check_json(&big, format!("{{{}}}", fields.join(",")).as_bytes());
    assert!(r.valid && r.stats.spooled_subtrees == 0);
}

#[test]
fn tier3_dynamic_ref_bookending_and_unevaluated_cousin_isolation() {
    let mut resolver = MapResolver::new();
    resolver.insert("https://example.com/tree", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/tree","$dynamicAnchor":"node","type":"object","properties":{"data":true,"children":{"type":"array","items":{"$dynamicRef":"#node"}}}}"##.to_vec());
    let doc = tu::json_doc_res(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/strict-tree","$dynamicAnchor":"node","$ref":"https://example.com/tree","unevaluatedProperties":false}"##, &resolver);
    let r1 = tu::check_json(&doc, br#"{"data":1,"children":[{"data":2,"children":[]}]}"#);
    assert!(r1.valid && r1.max_tier_used == ExecTier::Tier3Dynamic);
    assert!(!tu::check_json(&doc, br#"{"data":1,"children":[{"data":2,"typo":true}]}"#).valid);

    let cousin = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":{"type":"integer"}}},{"unevaluatedProperties":false}]}"##);
    assert!(!tu::check_json(&cousin, br#"{"a":1}"#).valid);

    let c2020 = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","prefixItems":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##);
    assert!(
        tu::check_json(&c2020, br#"["a",42]"#).valid
            && !tu::check_json(&c2020, br#"["a",42,true]"#).valid
    );
    let c2019 = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2019-09/schema","items":[{"type":"string"}],"contains":{"type":"integer"},"unevaluatedItems":false}"##);
    assert!(!tu::check_json(&c2019, br#"["a",42]"#).valid);
}

#[test]
fn tier1_localized_subtree_spooling_and_schema_false_annotation_discard() {
    let schema = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","required":["id","payload"],"properties":{"id":{"type":"integer"},"payload":{"oneOf":[{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}},{"type":"object","required":["b"],"properties":{"b":{"type":"string"}}}]}}}"##);
    let ok = tu::check_json(&schema, br#"{"id":1,"payload":{"a":7}}"#);
    assert!(ok.valid && ok.stats.spooled_subtrees == 1);
    let bad = tu::check_json(&schema, br#"{"id":1,"payload":{"a":7,"b":"x"}}"#);
    assert!(
        !bad.valid
            && bad.details[0].instance_path == "/payload"
            && bad.details[0].rule_id == "oneOf"
    );

    let discard = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","anyOf":[{"properties":{"foo":{"type":"string"}},"required":["missing_req"]},{"properties":{"bar":{"type":"integer"}}}],"unevaluatedProperties":false}"##);
    assert!(
        !tu::check_json(&discard, br#"{"foo":"hi","bar":1}"#).valid
            && tu::check_json(&discard, br#"{"bar":1}"#).valid
    );

    let mut res = MapResolver::new();
    res.insert("https://example.com/inner", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/inner","$defs":{"t":{"$anchor":"x","type":"string"}},"$dynamicRef":"#x"}"##.to_vec());
    let outer = tu::json_doc_res(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/outer","$defs":{"override":{"$dynamicAnchor":"x","type":"integer"}},"$ref":"https://example.com/inner"}"##, &res);
    assert!(tu::check_json(&outer, br#""ok""#).valid && !tu::check_json(&outer, b"123").valid);

    let trunc = tu::check_json_opts(
        &schema,
        br#"{"id":1,"payload":{"a":7}}"#,
        &tu::opts_steps(1),
    );
    assert!(!trunc.valid && trunc.truncated);
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd10_validates_namespaces_counting_automaton_facets_and_xsi_nil() {
    let doc = tu::xsd_doc(br#"<?xml version="1.0"?><xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:ord" xmlns:t="urn:ord" elementFormDefault="qualified"><xs:simpleType name="Code"><xs:restriction base="xs:token"><xs:pattern value="[A-Z]{2}-[0-9]{2}"/></xs:restriction></xs:simpleType><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="item" type="t:Code" minOccurs="2" maxOccurs="3"/><xs:element name="note" type="xs:string" minOccurs="0" nillable="true"/></xs:sequence><xs:attribute name="id" type="xs:positiveInteger" use="required"/></xs:complexType></xs:element></xs:schema>"#);
    assert!(tu::check_xml(&doc, br#"<o:order xmlns:o="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="7"><o:item> AB-12 </o:item><o:item>CD-34</o:item><o:note xsi:nil="true"/></o:order>"#).valid);
    for bad in [
        br#"<order xmlns="urn:ord" id="7"><item>AB-12</item></order>"#.as_slice(),
        br#"<order xmlns="urn:ord" id="0"><item>AB-12</item><item>CD-34</item></order>"#,
        br#"<order xmlns="urn:ord" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="1"><item>AB-12</item><item>CD-34</item><note xsi:nil="true">nope</note></order>"#,
    ] {
        assert!(!tu::check_xml(&doc, bad).valid);
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn vector_batch_pushdown_matches_tape_with_dict_bounds_and_dep_required() {
    let doc = tu::ddl_doc(
        "CREATE TABLE t (id BIGINT NOT NULL CHECK (id >= 1 AND id <= 100), status VARCHAR(16) NOT NULL CHECK (status IN ('open','closed')))",
    );
    let dv = tu::col_sv(&["open", "closed", "bad"]);
    let batch = VectorBatch::dense(
        vec![
            tu::col_i64(vec![1, 50, 10, 200]),
            ColumnVector::wrap_dictionary(vec![0, 1, 2, 0], &dv),
        ],
        4,
        0,
    );
    let rep = tu::check_batch_def(&doc, &batch, &["id", "status"]);
    assert!(!rep.valid && rep.stats.rows_validated == 4 && rep.result.error_count == 2);

    let dep_doc = tu::json_doc(br#"{"type":"object","dependentRequired":{"card":["cvv"]}}"#);
    let (mut card, mut cvv) = (tu::col_i64(vec![1, 2, 3]), tu::col_i64(vec![111, 222, 333]));
    cvv.set_validity_and_absent(None, Some(alloc::boxed::Box::new(vbm_set_valid(3, &[1]))));
    card.set_absent(2);
    let dep_rep = tu::check_batch_def(
        &dep_doc,
        &VectorBatch::dense(vec![card, cvv], 3, 0),
        &["card", "cvv"],
    );
    assert!(
        !dep_rep.valid
            && dep_rep.result.error_count == 1
            && tu::path_rules(&dep_rep) == vec![("/1", "dependentRequired")]
    );
}

#[test]
fn base64_numeric_cousin_isolation_spool_and_format_edges() {
    let mut s = ValidateScratch::new();
    let def = ValidateOptions::default();
    assert_eq!(
        (
            decoded_b64_len(b"="),
            decoded_b64_len(b"=="),
            decoded_b64_len(b"==="),
            decoded_b64_len(b"YQ==")
        ),
        (None, None, None, Some(1))
    );

    let tape_big = json::build(b"1e100", crate::formats::json::ParseOptions::default()).unwrap();
    for sch in [
        r#"{"type":"number","maximum":10}"#,
        r#"{"const":1}"#,
        r#"{"enum":[1,2]}"#,
    ] {
        let doc = tu::json_doc(sch.as_bytes());
        assert!(
            !tu::check_json(&doc, b"1e100").valid && !tu::check_tape(&doc, &tape_big).valid,
            "sch={sch}"
        );
    }

    assert!(!tu::check_json(&tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$defs":{"has_a":{"properties":{"a":true}}},"allOf":[{"$ref":"#/$defs/has_a"},{"unevaluatedProperties":false}]}"##), br#"{"a":1}"#).valid);
    assert!(!tu::check_json(&tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"unevaluatedProperties":false},{"anyOf":[{"properties":{"a":true}}]}]}"##), br#"{"a":1}"#).valid);

    let dual = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":[{"properties":{"a":true}}],"unevaluatedProperties":false,"unevaluatedItems":false}"##);
    assert!(
        tu::check_json(&dual, br#"{"a":1}"#).valid
            && !tu::check_json(&dual, br#"{"a":1,"b":2}"#).valid
            && !tu::check_json(&dual, br#"[1]"#).valid
    );

    let rep = tu::check_json(&tu::json_doc(br#"{"type":"object","properties":{"a~b/c":{"type":"array","items":{"type":"integer"}}}}"#), br#"{"a~b/c":[1,"bad"]}"#);
    assert!(!rep.valid && rep.details[0].instance_path == "/a~0b~1c/1");

    let sp_doc = tu::json_doc(br#"{"oneOf":[{"type":"integer"},{"type":"string"}]}"#);
    for (s0, s1) in [(10, 20), (0, 4)] {
        let mut sink = mk_t1_sink(&sp_doc, b"{bad", &def, &mut s, None, ExecTier::Tier1Stream);
        sink.spool(s0, s1, sp_doc.root);
        let r = sink.diag.finish(sink.tier, sink.stats);
        assert!(!r.valid && r.truncated);
    }

    let deep_tape =
        json::build(b"[[[[1]]]]", crate::formats::json::ParseOptions::default()).unwrap();
    let dc_rep = validate_tape(
        &tu::json_doc(br#"{"const":[[[[1]]]]}"#),
        &deep_tape,
        &tu::opts_depth(2),
        &mut s,
        None,
    );
    assert!(!dc_rep.valid && dc_rep.truncated);

    for (fmt, val, xsd, exp) in [
        (StringFormat::Time, "12:00:00z", true, false),
        (StringFormat::Time, "12:00:00+14:01", true, false),
        (StringFormat::Time, "12:00:00+14:00", true, true),
        (StringFormat::Time, "23:59:60Z", true, false),
        (StringFormat::Date, "0000-01-01", true, false),
        (StringFormat::Date, "10000-01-01", true, true),
        (StringFormat::Date, "00001-01-01", true, false),
        (StringFormat::Uri, "https://a.com#a#b", false, false),
        (StringFormat::Uri, "https://a.com/[bad]", false, false),
        (StringFormat::Uri, "https://[::1]:8080/ok", false, true),
        (StringFormat::Iri, "https://a.com/\u{0085}", false, false),
    ] {
        assert_eq!(validate_format(fmt, val, xsd), exp, "{fmt:?}:{val}");
    }
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd10_list_facets_int_float_lex_global_any_and_steps() {
    let x_list = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:simpleType><xs:restriction base="xs:NMTOKENS"><xs:maxLength value="2"/></xs:restriction></xs:simpleType></xs:element></xs:schema>"#);
    assert!(
        !tu::check_xml(&x_list, b"<r></r>").valid
            && tu::check_xml(&x_list, b"<r>a b</r>").valid
            && !tu::check_xml(&x_list, b"<r>a b c</r>").valid
    );

    let x_int = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:integer"/></xs:schema>"#);
    assert!(
        tu::check_xml(&x_int, b"<r>-42</r>").valid
            && !tu::check_xml(&x_int, b"<r>1.0</r>").valid
            && !tu::check_xml(&x_int, b"<r>1e2</r>").valid
    );

    let x_dbl = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:double"/></xs:schema>"#);
    for ok in ["INF", "-INF", "NaN", "1.5e-2"] {
        assert!(
            tu::check_xml(&x_dbl, format!("<r>{ok}</r>").as_bytes()).valid,
            "{ok}"
        );
    }
    for bad in ["inf", "infinity", "nan", "+INF", "-NaN"] {
        assert!(
            !tu::check_xml(&x_dbl, format!("<r>{bad}</r>").as_bytes()).valid,
            "{bad}"
        );
    }

    let x_any = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:any processContents="strict"/></xs:sequence></xs:complexType></xs:element><xs:element name="other"><xs:complexType><xs:sequence><xs:element name="localOnly" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>"#);
    assert!(!tu::check_xml(&x_any, b"<r><localOnly>hi</localOnly></r>").valid);
    assert!(tu::check_xml(&x_any, b"<r><other><localOnly>hi</localOnly></other></r>").valid);

    let rep = tu::check_xml_opts(&x_list, b"<r>a b c d e f</r>", &tu::opts_steps(4));
    assert!(!rep.valid && rep.truncated);
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_absent_f64_trailing_extra_sel_and_pushdowns() {
    let mut s = ValidateScratch::new();
    let def = ValidateOptions::default();
    let opt_doc =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"integer","minimum":10}}}"#);
    let mut x = tu::col_i64(vec![15, 0, 20]);
    x.set_validity_and_absent(None, Some(alloc::boxed::Box::new(vbm_set_valid(3, &[1]))));
    assert!(tu::check_batch_def(&opt_doc, &tu::batch_one(x, 3), &["x"]).valid);

    let f64_doc = tu::json_doc(
        br#"{"type":"object","properties":{"v":{"type":"number","minimum":9007199254740993}}}"#,
    );
    let frep = tu::check_batch_def(
        &f64_doc,
        &tu::batch_one(tu::col_f64(vec![9007199254740992.0, 9007199254740994.0]), 2),
        &["v"],
    );
    assert!(!frep.valid && frep.result.error_count == 1 && frep.details[0].instance_path == "/0/v");

    let mut tcol = tu::col_i64(vec![1, 5]);
    tcol.set_validity_and_absent(Some(vbm_set_null(128, &[70])), None);
    let trep = tu::check_batch_def(&opt_doc, &tu::batch_one(tcol, 2), &["x"]);
    assert!(!trep.valid && trep.result.error_count == 2);

    let closed = tu::json_doc(
        br#"{"type":"object","properties":{"a":{"type":"integer"}},"additionalProperties":false}"#,
    );
    let b_extra = VectorBatch::dense(vec![tu::col_i64(vec![1]), tu::col_i64(vec![2])], 1, 0);
    assert!(!validate_batch_impl(&closed, &b_extra, None, &def, &mut s, None).valid);

    let p_doc = tu::json_doc(br#"{"type":"object","properties":{"u":{"type":"integer","minimum":10,"multipleOf":5},"d":{"type":"number","minimum":1.5},"s":{"type":"string","minLength":3}}}"#);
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
            tu::col_sv(&["abc", "x", "xyz"]),
        ],
        3,
        0,
    );
    batch.sel = Some(vec![0, 2]);
    assert!(tu::check_batch_def(&p_doc, &batch, &["u", "d", "s"]).valid);
    batch.sel = Some(vec![1]);
    let bad_sel = tu::check_batch_def(&p_doc, &batch, &["u", "d", "s"]);
    assert!(!bad_sel.valid && bad_sel.result.error_count == 3);

    #[cfg(not(miri))]
    {
        let n = MAX_DICT_PUSH + 2;
        let mut dv = tu::col_i64(vec![1; n]);
        dv.set_validity_and_absent(Some(vbm_set_null(n, &[n - 1])), None);
        let dcol = ColumnVector::wrap_dictionary(vec![0, (n - 1) as u32], &dv);
        let int_doc = tu::json_doc(br#"{"type":"object","properties":{"k":{"type":"integer"}}}"#);
        let drep = tu::check_batch_def(&int_doc, &tu::batch_one(dcol, 2), &["k"]);
        assert!(
            !drep.valid && drep.result.error_count == 1 && drep.details[0].instance_path == "/1/k"
        );
    }
}

#[test]
fn scalar_combinator_step_overflow_allof_rollback_and_unique_items_depth() {
    let mut s = ValidateScratch::default();
    for sch in [
        br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#.as_slice(),
        br#"{"type":"object","properties":{"x":{"if":{"type":"string"},"then":{"minLength":99}}}}"#,
    ] {
        let doc = tu::json_doc(sch);
        for limit in [1usize, 2, 3] {
            let rep = tu::check_json_opts(&doc, br#"{"x":"hello"}"#, &tu::opts_steps(limit));
            assert!(
                !rep.valid && rep.result.error_count >= 1,
                "limit={limit}: {rep:?}"
            );
        }
    }

    let allof_doc = tu::json_doc(br##"{"$defs":{"r1":{"$ref":"#/$defs/r2"},"r2":{"$ref":"#/$defs/r3"},"r3":{"$ref":"#/$defs/r4"},"r4":{"type":"integer"}},"type":"object","properties":{"x":{"allOf":[{"type":"integer","minimum":10},{"$ref":"#/$defs/r1"}]}}}"##);
    let allof_opts = ValidateOptions {
        max_depth: 3,
        max_errors: 16,
        ..ValidateOptions::default()
    };
    let allof_rep = tu::check_json_opts(&allof_doc, br#"{"x":5}"#, &allof_opts);
    assert!(
        !allof_rep.valid
            && allof_rep
                .details
                .iter()
                .filter(|d| d.rule_id == "minimum")
                .count()
                == 1,
        "{allof_rep:?}"
    );

    let uq_doc = tu::json_doc(br#"{"type":"array","uniqueItems":true}"#);
    let (uq_src, uq_opts) = (br#"[[[1]],[[1]]]"#.as_slice(), tu::opts_depth(2));
    let mut sink = mk_t1_sink(
        &uq_doc,
        uq_src,
        &uq_opts,
        &mut s,
        None,
        ExecTier::Tier2TapeVec,
    );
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
        "{uq_rep:?}"
    );
}

#[test]
fn cancel_token_aborts_tier1_and_tier2_without_inverting_silent_probes() {
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();
    let assert_c = |r: &ValidationReport| assert!(r.cancelled && r.truncated && !r.valid, "{r:?}");

    assert_c(&tu::check_json_cancel(
        &tu::json_doc(br#"{"not":{"type":"string"}}"#),
        br#""hello""#,
        &opts,
        &tu::AlwaysCancel,
    ));
    assert_c(&tu::check_json_cancel(
        &tu::json_doc(br#"{"type":"object","unevaluatedProperties":false}"#),
        br#"{not valid json"#,
        &opts,
        &tu::AlwaysCancel,
    ));

    let t2_doc = tu::json_doc(br#"{"allOf":[{"not":{"type":"integer"}},{"if":{"type":"array"},"then":{"contains":{"type":"integer"}},"else":{"type":"null"}},{"anyOf":[{"type":"array"},{"type":"string"}]},{"oneOf":[{"type":"array"},{"type":"object"}]}]}"#);
    let rep2 = validate_tape(
        &t2_doc,
        &json::build(br#"[1,2]"#, crate::formats::json::ParseOptions::default()).unwrap(),
        &opts,
        &mut sc,
        Some(&tu::AlwaysCancel),
    );
    assert_c(&rep2);
    let mut parent = Diag::new(&opts, "json");
    parent.merge(rep2, None);
    assert_c(&parent.finish(ExecTier::Tier2TapeVec, ValidationStats::default()));

    #[cfg(feature = "fmt-xml")]
    {
        let xdoc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType></xs:element></xs:schema>"#);
        assert_c(&tu::check_xml_cancel(
            &xdoc,
            br#"<v>42</v>"#,
            &opts,
            &tu::AlwaysCancel,
        ));
        assert_c(&tu::check_xml_cancel(
            &xdoc,
            br#"<unclosed"#,
            &opts,
            &tu::AlwaysCancel,
        ));
    }
}

#[test]
fn max_nodes_enforced_on_json_and_tape() {
    let doc = tu::json_doc(br#"{"type":"array"}"#);
    let doc_t2 = tu::json_doc(br#"{"allOf":[{"type":"array"},{"not":{"type":"string"}}]}"#);
    let doc_obj = tu::json_doc(br#"{"type":"object","properties":{"a":true}}"#);
    let (tight, cap50) = (tu::opts_nodes(3), tu::opts_nodes(50));
    let mut sc = ValidateScratch::new();

    let mut big = Vec::with_capacity(100_002);
    big.push(b'[');
    for i in 0..50_000 {
        if i > 0 {
            big.push(b',');
        }
        big.push(b'0');
    }
    big.push(b']');
    let mut big_obj = Vec::with_capacity(big.len() + 6);
    big_obj.extend_from_slice(br#"{"a":"#);
    big_obj.extend_from_slice(&big);
    big_obj.push(b'}');

    for (rep, tier) in [
        (
            tu::check_json_opts(&doc, br#"[1,2,3,4]"#, &tight),
            Some(ExecTier::Tier1Stream),
        ),
        (
            tu::check_json_opts(&doc, &big, &cap50),
            Some(ExecTier::Tier1Stream),
        ),
        (
            tu::check_json_opts(&doc_t2, br#"[1,2,3,4]"#, &tight),
            Some(ExecTier::Tier2TapeVec),
        ),
        (
            tu::check_json_opts(&doc_t2, &big, &cap50),
            Some(ExecTier::Tier2TapeVec),
        ),
        (tu::check_json_opts(&doc_obj, &big_obj, &cap50), None),
        (
            validate_tape(
                &doc,
                &json::build(
                    br#"[1,2,3,4]"#,
                    crate::formats::json::ParseOptions::default(),
                )
                .unwrap(),
                &tight,
                &mut sc,
                None,
            ),
            Some(ExecTier::Tier2TapeVec),
        ),
    ] {
        assert!(
            !rep.valid
                && rep.truncated
                && rep.details.first().map(|d| d.rule_id) == Some("max-nodes"),
            "{rep:?}"
        );
        if let Some(t) = tier {
            assert_eq!(rep.max_tier_used, t);
        }
    }
    assert!(tu::check_json_opts(&doc, br#"[1]"#, &tight).valid);
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xml_depth_and_node_limits_distinguished() {
    let xdoc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="a"><xs:complexType><xs:sequence><xs:element name="b"><xs:complexType><xs:sequence><xs:element name="c" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:sequence></xs:complexType></xs:element></xs:schema>"#);
    let xml = b"<a><b><c/></b></a>";
    for max_nodes in [Some(100), None] {
        let mut opts = ValidateOptions::default().with_max_nodes(max_nodes);
        opts.max_depth = 2;
        let rep = tu::check_xml_opts(&xdoc, xml, &opts);
        assert_trunc(&rep, "max-depth", "xml depth");
        assert_eq!(rep.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep.result.findings[0].loc.as_ref().map(|l| l.offset),
            Some(6)
        );
    }
    for (src, cap, off) in [
        (xml.as_slice(), 2usize, 0usize),
        (xml.as_slice(), 3, 3),
        (b"<a/>".as_slice(), 2, 0),
    ] {
        let rep = tu::check_xml_opts(&xdoc, src, &tu::opts_nodes(cap));
        assert_trunc(&rep, "max-nodes", "xml nodes");
        assert_eq!(rep.max_tier_used, ExecTier::Tier2TapeVec);
        assert_eq!(
            rep.result.findings[0].loc.as_ref().map(|l| l.offset),
            Some(off)
        );
    }
}

#[test]
fn t1_sink_stops_immediately_after_spool_truncation() {
    let doc = tu::json_doc(
        br#"{"type":"object","properties":{"a":{"not":{"type":"null"}},"b":{"type":"integer"}}}"#,
    );
    let doc_allof = tu::json_doc(br#"{"type":"object","properties":{"a":{"allOf":[{"type":"object"}]},"b":{"type":"integer"}}}"#);
    let src = br#"{"a":{"x":[1,2,3]},"b":"wrong"}"#;
    let opts_nodes = tu::opts_nodes(3);
    assert!(!opts_nodes.fail_fast && opts_nodes.max_errors == 64);
    assert_trunc(
        &tu::check_json_opts(&doc, src, &opts_nodes),
        "max-nodes",
        "spool nodes",
    );
    assert_trunc(
        &tu::check_json_opts(&doc, src, &tu::opts_depth(2)),
        "max-depth",
        "spool depth",
    );
    assert_trunc(
        &tu::check_json_opts(&doc_allof, src, &tu::opts_steps(4)),
        "max-steps",
        "spool steps",
    );

    let doc2 = tu::json_doc(br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#);
    let src2 = br#"{"keep":1,"skip_scalar":"x","skip_obj":{"k":2}}"#;
    let (r_unb, r_bnd) = (
        tu::check_json(&doc2, src2),
        tu::check_json_opts(&doc2, src2, &tu::opts_nodes(100)),
    );
    assert!(
        r_unb.valid
            && r_bnd.valid
            && r_unb.stats.skipped_subtrees == 2
            && r_bnd.stats.skipped_subtrees == 2
    );
}

#[test]
fn tape_val_eval_silent_propagates_max_steps_and_max_depth() {
    for &(name, schema, src) in &[
        (
            "not-depth",
            br#"{"not":{"type":"object"}}"#.as_slice(),
            br#"{"x":1}"#.as_slice(),
        ),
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
    ] {
        let doc = tu::json_doc(schema);
        let tape = json::build(src, ParseOptions::default()).unwrap();
        assert_trunc(
            &check_tape_node(&doc, &tape, &tu::opts_depth(0), None),
            "max-depth",
            name,
        );
        assert_trunc(
            &check_tape_node(&doc, &tape, &tu::opts_steps(1), None),
            "max-steps",
            name,
        );
    }

    let src = br#"{"a":{"x":1},"b":"wrong"}"#;
    let def = ValidateOptions::default();
    for &(name, schema, rule, md, ms) in &[
        ("not-spool-depth", br#"{"type":"object","properties":{"a":{"not":{"type":"object","properties":{"x":{"not":{"type":"string"}}}}},"b":{"type":"integer"}}}"#.as_slice(), "max-depth", 2, def.max_steps),
        ("not-spool-steps", br#"{"type":"object","properties":{"a":{"not":{"type":"object"}},"b":{"type":"integer"}}}"#, "max-steps", def.max_depth, 2),
        ("if-spool-depth", br#"{"type":"object","properties":{"a":{"if":{"type":"object","properties":{"x":{"not":{"type":"string"}}}},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#, "max-depth", 2, def.max_steps),
        ("if-spool-steps", br#"{"type":"object","properties":{"a":{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"object"}},"b":{"type":"integer"}}}"#, "max-steps", def.max_depth, 2),
        ("oneOf-spool-depth", br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object","properties":{"x":{"not":{"type":"string"}}}},{"type":"integer"}]},"b":{"type":"integer"}}}"#, "max-depth", 2, def.max_steps),
        ("oneOf-spool-steps", br#"{"type":"object","properties":{"a":{"oneOf":[{"type":"object"},{"type":"integer"}]},"b":{"type":"integer"}}}"#, "max-steps", def.max_depth, 2),
    ] {
        let opts = ValidateOptions { max_depth: md, max_steps: ms, ..def.clone() };
        assert_trunc(&tu::check_json_opts(&tu::json_doc(schema), src, &opts), rule, name);
    }
}

#[test]
fn tape_val_eval_silent_fails_fast_when_already_truncated() {
    let opts_d = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        max_depth: 1,
        ..ValidateOptions::default()
    };
    let opts_s = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        max_steps: 2,
        ..ValidateOptions::default()
    };
    for &(name, schema, src) in &[
        ("allOf-if", br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"if":{"type":"object"},"then":{"type":"string"},"else":{"type":"null"}}]}"#.as_slice(), br#"{"x":{}}"#.as_slice()),
        ("allOf-anyOf", br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"anyOf":[{"type":"string"},{"type":"integer"}]}]}"#, br#"{"x":{}}"#),
        ("allOf-oneOf", br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"oneOf":[{"type":"string"},{"type":"integer"}]}]}"#, br#"{"x":{}}"#),
        ("allOf-not", br#"{"allOf":[{"type":"object","properties":{"x":{"type":"object"}}},{"not":{"type":"object"}}]}"#, br#"{"x":{}}"#),
        ("items-contains", br#"{"type":"array","items":{"type":"object","properties":{"x":{"type":"object"}}},"contains":{"type":"string"},"unevaluatedItems":false}"#, br#"[{"x":{}}]"#),
        ("contains-unique-uneval", br#"{"type":"array","contains":{"type":"object","properties":{"x":{"type":"object"}}},"uniqueItems":true,"unevaluatedItems":false}"#, br#"[{"x":{}},{"x":{}}]"#),
    ] {
        let doc = tu::json_doc(schema);
        let tape = json::build(src, ParseOptions::default()).unwrap();
        assert_trunc(&check_tape_node(&doc, &tape, &opts_d, None), "max-depth", name);
        assert_trunc(&check_tape_node(&doc, &tape, &opts_s, None), "max-steps", name);
    }

    let uq_doc = tu::json_doc(br#"{"type":"array","uniqueItems":true,"unevaluatedItems":false}"#);
    let uq_tape = json::build(br#"[[1],[2]]"#, ParseOptions::default()).unwrap();
    let uq_opts = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        max_depth: 1,
        max_steps: 1,
        ..ValidateOptions::default()
    };
    assert_trunc(
        &check_tape_node(&uq_doc, &uq_tape, &uq_opts, None),
        "max-depth",
        "uniqueItems",
    );

    let simple_doc = tu::json_doc(br#"{"type":"object"}"#);
    let simple_tape = json::build(br#"{}"#, ParseOptions::default()).unwrap();
    let opts = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        ..ValidateOptions::default()
    };
    let mut sc = ValidateScratch::new();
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
        assert_eq!(
            tv.eval_silent(simple_doc.root, 0, 0, &mut Ann::default()),
            Err(())
        );
        assert!(
            tv.stats.steps == 0
                && tv.diag.silent_failed == silent_mode
                && tv.diag.details.is_empty()
        );
    }
}

#[test]
fn nested_eval_silent_propagates_depth_steps_and_cancel() {
    for &(name, schema, src, md, ms) in &[
        ("not-in-not", br#"{"not":{"not":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#.as_slice(), br#"{"x":1}"#.as_slice(), 2usize, 3usize),
        ("oneOf-in-anyOf", br#"{"anyOf":[{"oneOf":[{"type":"object","properties":{"x":{"type":"integer"}}},{"type":"string"}]},{"type":"null"}]}"#, br#"{"x":1}"#, 2, 3),
        ("contains-in-not", br#"{"not":{"type":"array","contains":{"type":"object","properties":{"x":{"type":"integer"}}}}}"#, br#"[{"x":1}]"#, 2, 3),
    ] {
        let doc = tu::json_doc(schema);
        let tape = json::build(src, ParseOptions::default()).unwrap();
        let base = ValidateOptions { fail_fast: false, max_errors: 64, ..ValidateOptions::default() };
        assert_trunc(&check_tape_node(&doc, &tape, &ValidateOptions { max_depth: md, ..base.clone() }, None), "max-depth", name);
        assert_trunc(&check_tape_node(&doc, &tape, &ValidateOptions { max_steps: ms, ..base.clone() }, None), "max-steps", name);
        let rep_c = check_tape_node(&doc, &tape, &base, Some(&tu::CancelAfter::new(2)));
        assert!(!rep_c.valid && rep_c.truncated && rep_c.cancelled, "{name} cancel: {rep_c:?}");
    }
}

#[test]
fn t1_sink_count_only_depth_cancel_and_skipped_parity() {
    let doc = tu::json_doc(br#"{"type":"object","properties":{"keep":{"type":"integer"}}}"#);
    let deep_src = br#"{"a":[[[1]]]}"#;
    let opts_nodes = tu::opts_nodes(100);
    assert_trunc(
        &tu::check_json_opts(
            &doc,
            deep_src,
            &ValidateOptions {
                max_depth: 2,
                ..opts_nodes.clone()
            },
        ),
        "max-depth",
        "count-only depth",
    );
    let rep_c = tu::check_json_cancel(&doc, deep_src, &opts_nodes, &tu::CancelAfter::new(2));
    assert!(
        !rep_c.valid && rep_c.truncated && rep_c.cancelled,
        "{rep_c:?}"
    );
    for src in [br#"{"a":[1,2]}"#.as_slice(), br#"{"a":1}"#.as_slice()] {
        let (u, b) = (
            tu::check_json(&doc, src),
            tu::check_json_opts(&doc, src, &opts_nodes),
        );
        assert!(
            u.valid
                && b.valid
                && u.stats.skipped_subtrees == 1
                && b.stats.skipped_subtrees == 1
                && b.stats.steps == u.stats.steps
        );
    }
}

#[test]
fn tape_val_eval_obj_post_truncation_guards() {
    let base = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        ..ValidateOptions::default()
    };
    for &(name, schema, src, md, ms) in &[
        ("properties-then-dependentSchemas", br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#.as_slice(), br#"{"a":{"b":{}}}"#.as_slice(), 1usize, 2usize),
        ("additionalProperties-then-dependentSchemas", br#"{"type":"object","additionalProperties":{"type":"object","properties":{"b":{"type":"object"}}},"dependentSchemas":{"a":{"required":["missing"]}}}"#, br#"{"a":{"b":{}}}"#, 1, 2),
        ("properties-then-unevaluatedProperties", br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"unevaluatedProperties":false}"#, br#"{"u":1,"a":{"b":{}}}"#, 1, 2),
        ("dependentSchemas-then-unevaluatedProperties", br#"{"type":"object","properties":{"a":{"type":"integer"}},"dependentSchemas":{"a":{"type":"object","properties":{"x":{"type":"object"}}}},"unevaluatedProperties":false}"#, br#"{"u":1,"a":1,"x":{}}"#, 1, 3),
        ("propertyNames-then-properties", br#"{"type":"object","propertyNames":{"not":{"type":"number"}},"properties":{"a":{"type":"integer"}}}"#, br#"{"a":"wrong"}"#, 1, 2),
        ("properties-then-patternProperties", br#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"object"}}}},"patternProperties":{"^a":{"type":"integer"}}}"#, br#"{"a":{"b":{}}}"#, 1, 2),
        ("patternProperties-then-patternProperties", br#"{"type":"object","patternProperties":{"^a":{"type":"object","properties":{"b":{"type":"object"}}},"a$":{"type":"integer"}}}"#, br#"{"a":{"b":{}}}"#, 1, 2),
    ] {
        let doc = tu::json_doc(schema);
        let tape = json::build(src, ParseOptions::default()).unwrap();
        assert_trunc(&check_tape_node(&doc, &tape, &ValidateOptions { max_depth: md, ..base.clone() }, None), "max-depth", name);
        assert_trunc(&check_tape_node(&doc, &tape, &ValidateOptions { max_steps: ms, ..base.clone() }, None), "max-steps", name);
    }
}

#[cfg(feature = "fmt-xml")]
#[test]
fn xsd_union_truncation_propagates_max_depth_and_max_steps() {
    let base = ValidateOptions {
        fail_fast: false,
        max_errors: 64,
        ..ValidateOptions::default()
    };
    let chk_ds = |doc: &SchemaDoc, xml: &[u8], md: usize, ms: Option<usize>, label: &str| {
        assert_trunc(
            &tu::check_xml_opts(
                doc,
                xml,
                &ValidateOptions {
                    max_depth: md,
                    ..base.clone()
                },
            ),
            "max-depth",
            label,
        );
        if let Some(ms) = ms {
            assert_trunc(
                &tu::check_xml_opts(
                    doc,
                    xml,
                    &ValidateOptions {
                        max_steps: ms,
                        ..base.clone()
                    },
                ),
                "max-steps",
                label,
            );
        }
    };
    let xml = br#"<v>42</v>"#;

    let doc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType></xs:element></xs:schema>"#);
    assert!(tu::check_xml(&doc, xml).valid);
    chk_ds(&doc, xml, 1, Some(3), "direct union");

    let nested_doc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="Inner"><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType><xs:element name="v"><xs:simpleType><xs:union memberTypes="Inner xs:date"/></xs:simpleType></xs:element></xs:schema>"#);
    assert!(tu::check_xml(&nested_doc, xml).valid);
    let nested_bad = tu::check_xml(&nested_doc, br#"<v>nope</v>"#);
    assert!(!nested_bad.valid && !nested_bad.truncated && tu::rules(&nested_bad) == ["xsd-union"]);
    chk_ds(&nested_doc, xml, 2, Some(4), "nested union");

    for (name, target_doc, checks, min_steps) in [
        ("direct-union", &doc, 4usize, 3usize),
        ("nested-union", &nested_doc, 5, 4),
    ] {
        let rep = tu::check_xml_cancel(target_doc, xml, &base, &tu::CancelAfter::new(checks));
        assert!(
            !rep.valid
                && rep.truncated
                && rep.cancelled
                && rep.details.is_empty()
                && rep.stats.steps >= min_steps,
            "{name}: {rep:?}"
        );
    }

    let rest_u = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="U"><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType><xs:element name="v"><xs:simpleType><xs:restriction base="U"><xs:pattern value="[a-z]+"/></xs:restriction></xs:simpleType></xs:element></xs:schema>"#);
    assert_eq!(tu::rules(&tu::check_xml(&rest_u, xml)), ["pattern"]);
    chk_ds(&rest_u, xml, 2, Some(4), "restriction-over-union");

    let list_xml = br#"<v>1 2 3</v>"#;
    let list_doc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:list itemType="xs:integer"/></xs:simpleType></xs:element></xs:schema>"#);
    assert!(tu::check_xml(&list_doc, list_xml).valid);
    chk_ds(&list_doc, list_xml, 1, Some(4), "list");

    let rest_l = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="IntList"><xs:list itemType="xs:integer"/></xs:simpleType><xs:element name="v"><xs:simpleType><xs:restriction base="IntList"><xs:minLength value="10"/></xs:restriction></xs:simpleType></xs:element></xs:schema>"#);
    assert_eq!(tu::rules(&tu::check_xml(&rest_l, list_xml)), ["minLength"]);
    chk_ds(&rest_l, list_xml, 2, None, "restricted list");

    let attrs_doc = tu::xsd_doc(br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="item"><xs:complexType><xs:simpleContent><xs:extension base="xs:integer"><xs:attribute name="a" type="xs:integer"/><xs:attribute name="b" type="xs:integer"/><xs:attribute name="c" type="xs:string" use="required"/></xs:extension></xs:simpleContent></xs:complexType></xs:element></xs:schema>"#);
    let attrs_xml = br#"<item a="1" b="bad">notint</item>"#;
    assert!(tu::check_xml(&attrs_doc, attrs_xml).details.len() >= 3);
    chk_ds(&attrs_doc, attrs_xml, 1, Some(2), "multi-attr");

    let children_xml = br#"<root><a>42</a><b>oops</b></root>"#;
    for (kind, open, close) in [
        ("sequence", "<xs:sequence>", "</xs:sequence>"),
        ("all", "<xs:all>", "</xs:all>"),
    ] {
        let xsd = format!(
            r#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="U"><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType><xs:element name="root"><xs:complexType>{open}<xs:element name="a" type="U"/><xs:element name="b" type="xs:integer"/><xs:element name="c" type="xs:string"/>{close}</xs:complexType></xs:element></xs:schema>"#
        );
        let cdoc = tu::xsd_doc(xsd.as_bytes());
        assert!(tu::check_xml(&cdoc, children_xml).details.len() >= 2);
        chk_ds(&cdoc, children_xml, 3, Some(5), kind);
    }
}

#[test]
fn t1_sink_spool_cancel_aborts_immediately() {
    let doc = tu::json_doc(br#"{"type":"object","properties":{"a":{"anyOf":[{"type":"array","items":{"type":"integer"}},{"type":"string"}]},"b":{"type":"integer"}}}"#);
    let opts = ValidateOptions::default();
    for src in [
        br#"{"a":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16],"b":1}"#.as_slice(),
        br#"{"a":[[[[[[[[1]]]]]]]],"b":1}"#.as_slice(),
    ] {
        let tok = tu::CancelAfter::new(4);
        let rep = tu::check_json_cancel(&doc, src, &opts, &tok);
        assert!(
            !rep.valid
                && rep.truncated
                && rep.cancelled
                && rep.details.is_empty()
                && rep.stats.spooled_subtrees == 0
                && tok.calls() == 5,
            "{rep:?}"
        );
    }
}

#[test]
fn t1_sink_unique_items_skipped_at_limit_and_truncates_scratch() {
    let mut sc = ValidateScratch::new();
    for (schema, src) in [
        (
            br#"{"type":"array","maxItems":17,"uniqueItems":true}"#.as_slice(),
            br#"[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]"#.as_slice(),
        ),
        (
            br#"{"type":"array","maxItems":2,"uniqueItems":true}"#,
            br#"[{"a":1},{"a":1},{"a":2}]"#,
        ),
    ] {
        let doc = tu::json_doc(schema);
        assert_eq!(
            tu::rules(&validate_json_bytes(
                &doc,
                src,
                &ValidateOptions::default(),
                &mut sc,
                None,
            )),
            ["maxItems", "uniqueItems"]
        );
        let ff = validate_json_bytes(&doc, src, &ValidateOptions::fail_fast(), &mut sc, None);
        assert_trunc(&ff, "maxItems", "uniqueItems fail_fast");
        assert!(sc.unique_elems.is_empty());
    }

    let nested_doc = tu::json_doc(br#"{"type":"array","uniqueItems":true,"prefixItems":[{"type":"integer"},{"type":"integer"},{"type":"array","maxItems":17,"uniqueItems":true}]}"#);
    let nested_src = br#"[100,200,[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0]]"#;
    let ff = ValidateOptions::fail_fast();
    sc.unique_elems.clear();
    let mut sink = mk_t1_sink(
        &nested_doc,
        nested_src,
        &ff,
        &mut sc,
        None,
        ExecTier::Tier1Stream,
    );
    sink.root_pending = true;
    let err = json::parse(nested_src, &mut sink, ParseOptions::default()).unwrap_err();
    assert_eq!(err.kind, ParseErrorKind::SinkAborted);
    assert_eq!(sink.scratch.unique_elems.len(), 2);
    assert_eq!(
        sink.diag
            .details
            .iter()
            .map(|d| d.rule_id)
            .collect::<Vec<_>>(),
        ["maxItems"]
    );
}

#[test]
fn t1_sink_spool_subtracts_frame_depth() {
    let src = br#"{"x":1}"#;
    let tape = json::build(src, ParseOptions::default()).unwrap();
    let mut sc = ValidateScratch::new();
    for (name, schema) in [
        ("3x-not", br#"{"type":"object","properties":{"x":{"not":{"not":{"not":{"type":"string"}}}}}}"#.as_slice()),
        ("3x-anyOf", br#"{"type":"object","properties":{"x":{"anyOf":[{"anyOf":[{"anyOf":[{"type":"integer"},{"type":"boolean"}]},{"type":"string"}]},{"type":"array"}]}}}"#),
    ] {
        let doc = tu::json_doc(schema);
        let (o3, o4) = (tu::opts_depth(3), tu::opts_depth(4));
        let rj3 = tu::check_json_opts(&doc, src, &o3);
        assert_trunc(&rj3, "max-depth", name);
        assert_eq!(rj3.stats.spooled_subtrees, 1, "{name}");
        assert_trunc(&validate_tape(&doc, &tape, &o3, &mut sc, None), "max-depth", name);
        let rj4 = tu::check_json_opts(&doc, src, &o4);
        let rt4 = validate_tape(&doc, &tape, &o4, &mut sc, None);
        assert!(rj4.valid && !rj4.truncated && rt4.valid && !rt4.truncated, "{name}");
    }
}

#[test]
fn t1_sink_try_eval_scalar_combinator_restores_steps_on_spool_fallback() {
    let doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"not":{"not":{"type":"integer"}}}]}}}"#);
    let src = br#"{"x":1}"#;
    let opts = ValidateOptions {
        max_depth: 2,
        max_steps: 7,
        ..ValidateOptions::default()
    };
    let rj = tu::check_json_opts(&doc, src, &opts);
    assert_trunc(&rj, "max-depth", "spool fallback");
    assert_eq!(rj.stats.spooled_subtrees, 1);
    let rt = validate_tape(
        &doc,
        &json::build(src, ParseOptions::default()).unwrap(),
        &opts,
        &mut ValidateScratch::new(),
        None,
    );
    assert_trunc(&rt, "max-depth", "tape parity");
}

#[test]
fn t1_sink_spool_exits_early_when_cancelled() {
    let doc = tu::json_doc(
        br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"type":"integer"}]}}}"#,
    );
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();
    let mut sink = mk_t1_sink(
        &doc,
        br#"{"x":1}"#,
        &opts,
        &mut sc,
        Some(&tu::AlwaysCancel),
        ExecTier::Tier1Stream,
    );
    sink.root_pending = true;
    sink.spool(5, 6, doc.root);
    assert!(
        sink.diag.cancelled
            && sink.diag.truncated
            && sink.stats.spooled_subtrees == 0
            && sink.diag.details.is_empty()
    );
}

#[test]
fn t1_sink_cancel_precedes_count_only_max_depth_and_node_limit() {
    let mut sc = ValidateScratch::new();
    let obj_doc = tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#);
    let deep_skip = br#"{"skip":[[1]]}"#;
    let depth_opts = ValidateOptions {
        max_depth: 2,
        max_nodes: Some(100),
        ..ValidateOptions::default()
    };

    let mut base = mk_t1_sink(
        &obj_doc,
        deep_skip,
        &depth_opts,
        &mut sc,
        None,
        ExecTier::Tier1Stream,
    );
    base.root_pending = true;
    assert_eq!(
        json::parse(deep_skip, &mut base, ParseOptions::default())
            .unwrap_err()
            .kind,
        ParseErrorKind::SinkAborted
    );
    assert!(
        !base.diag.cancelled
            && base.diag.truncated
            && base.diag.details.first().map(|d| d.rule_id) == Some("max-depth")
    );

    let tok_d = tu::CancelAfter::new(2);
    let mut csink = mk_t1_sink(
        &obj_doc,
        deep_skip,
        &depth_opts,
        &mut sc,
        Some(&tok_d),
        ExecTier::Tier1Stream,
    );
    csink.root_pending = true;
    assert_eq!(
        json::parse(deep_skip, &mut csink, ParseOptions::default())
            .unwrap_err()
            .kind,
        ParseErrorKind::SinkAborted
    );
    assert!(
        csink.diag.cancelled
            && csink.diag.truncated
            && csink.diag.details.is_empty()
            && tok_d.calls() == 3
    );

    let arr_doc = tu::json_doc(br#"{"type":"array"}"#);
    let nodes_opts = tu::opts_nodes(2);
    assert_eq!(
        tu::check_json_opts(&arr_doc, br#"[1,2]"#, &nodes_opts)
            .details
            .first()
            .map(|d| d.rule_id),
        Some("max-nodes")
    );
    let tok_n = tu::CancelAfter::new(3);
    let rep_n = tu::check_json_cancel(&arr_doc, br#"[1,2]"#, &nodes_opts, &tok_n);
    assert!(
        !rep_n.valid
            && rep_n.truncated
            && rep_n.cancelled
            && rep_n.details.is_empty()
            && tok_n.calls() == 4,
        "{rep_n:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_named_with_cancel_stops_mid_batch() {
    let batch = tu::batch_one(tu::col_i64(vec![1, 2, 3, 4, 5, 6]), 6);
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();

    let fast_doc =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer","minimum":1}}}"#);
    let rep_pre = validate_batch_named(
        &fast_doc,
        &batch,
        &["a"],
        &opts,
        &mut sc,
        Some(&tu::CancelAfter::new(0)),
    );
    assert!(
        !rep_pre.valid && rep_pre.truncated && rep_pre.cancelled && rep_pre.details.is_empty(),
        "{rep_pre:?}"
    );

    let row_doc = tu::json_doc(
        br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
    );
    let rep_row = validate_batch_named(
        &row_doc,
        &batch,
        &["a"],
        &opts,
        &mut sc,
        Some(&tu::CancelAfter::new(4)),
    );
    assert!(
        !rep_row.valid
            && rep_row.truncated
            && rep_row.cancelled
            && rep_row.details.len() < 6
            && rep_row.stats.rows_validated < 6,
        "{rep_row:?}"
    );

    let str_doc =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"type":"string","minLength":5}}}"#);
    let str_batch = tu::batch_one(tu::col_sv(&["a", "b", "c", "d"]), 4);
    let rep_fast = validate_batch_named(
        &str_doc,
        &str_batch,
        &["s"],
        &opts,
        &mut sc,
        Some(&tu::CancelAfter::new(4)),
    );
    assert!(
        !rep_fast.valid
            && rep_fast.truncated
            && rep_fast.cancelled
            && rep_fast.details.len() == 2
            && rep_fast.stats.rows_validated == 0,
        "{rep_fast:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_outlier_fail_fast_stops_before_regular_rows_on_pattern_props() {
    use crate::model::columnar::BufferBacking;
    let doc = tu::json_doc(
        br#"{"type":"object","patternProperties":{"^a$":{"type":"integer","minimum":10}}}"#,
    );
    let raw0 = br#"{"a":"bad"}"#;
    let ff = ValidateOptions::fail_fast();

    let mut single = tu::batch_one(tu::col_i64(vec![0]), 1);
    single.mark_outlier(0);
    single.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));
    let single_rep = tu::check_batch(&doc, &single, &["a"], &ff);
    assert!(!single_rep.valid && single_rep.truncated && single_rep.details.len() == 1);

    let mut batch = tu::batch_one(tu::col_i64(vec![0, 1]), 2);
    batch.mark_outlier(0);
    batch.record_outlier_bytes(0, raw0, BufferBacking::Borrowed(raw0));
    let rep = tu::check_batch(&doc, &batch, &["a"], &ff);
    assert!(
        !rep.valid
            && rep.truncated
            && !rep.cancelled
            && rep.details.len() == 1
            && rep.details[0].instance_path == "/0/a"
            && rep.stats.rows_validated == 1
            && rep.stats.steps == single_rep.stats.steps,
        "{rep:?}"
    );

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
    assert_eq!(visited, 0);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_const_and_dict_preserve_opts_and_propagate_limit_truncation() {
    let fmt_doc = tu::json_doc(br#"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"email":{"type":"string","format":"email"}}}"#);
    let const_batch = tu::batch_one(
        tu::col_const(
            LogicalType::Utf8,
            ScalarValue::Utf8(String::from("not-an-email")),
            3,
        ),
        3,
    );
    let dv = tu::col_sv(&["a@b.co", "not-email"]);
    let dict_batch = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 1, 0], &dv), 3);
    let no_fmt = ValidateOptions {
        assert_format: Some(false),
        ..ValidateOptions::default()
    };
    let with_fmt = ValidateOptions {
        assert_format: Some(true),
        ..ValidateOptions::default()
    };

    assert!(tu::check_batch(&fmt_doc, &const_batch, &["email"], &no_fmt).valid);
    let rcf = tu::check_batch(&fmt_doc, &const_batch, &["email"], &with_fmt);
    assert!(!rcf.valid && !rcf.truncated && rcf.details.len() == 3);
    assert!(tu::check_batch(&fmt_doc, &dict_batch, &["email"], &no_fmt).valid);
    let rdf = tu::check_batch(&fmt_doc, &dict_batch, &["email"], &with_fmt);
    assert!(!rdf.valid && !rdf.truncated && rdf.details.len() == 1);

    let deep_doc =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#);
    let deep_const = tu::batch_one(col_const_list(&[1, 2, 3], 2), 2);
    for (rule, opts) in [
        ("max-steps", tu::opts_steps(1)),
        ("max-depth", tu::opts_depth(1)),
        ("max-nodes", tu::opts_nodes(2)),
    ] {
        let rep = tu::check_batch(&deep_doc, &deep_const, &["x"], &opts);
        assert_trunc(&rep, rule, "const limit");
        assert!(!rep.cancelled);
    }

    let dict_deep_doc =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"not":{"not":{"type":"string"}}}}}"#);
    let rep_dd = tu::check_batch(&dict_deep_doc, &dict_batch, &["s"], &tu::opts_depth(1));
    assert_trunc(&rep_dd, "max-depth", "dict depth");
    assert!(!rep_dd.cancelled);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_dictionary_skips_unreferenced_entries_reports_provenance_and_null_type() {
    let inner_lists = ColumnVector::new(
        LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 3],
            values: alloc::boxed::Box::new(tu::col_i64(vec![1, 2, 3])),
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
    let list_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"array","items":{"type":"array","items":{"type":"integer"}}}}}"#);
    let limits = [
        ("max-depth", tu::opts_depth(1)),
        ("max-nodes", tu::opts_nodes(2)),
        ("max-steps", tu::opts_steps(2)),
    ];

    let unref = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 0], &dict_vals), 2);
    let mut sel_skip = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals), 2);
    sel_skip.sel = Some(vec![0]);
    for b in [&unref, &sel_skip] {
        for (lbl, opts) in &limits {
            let rep = tu::check_batch(&list_doc, b, &["x"], opts);
            assert!(
                rep.valid && !rep.truncated && rep.details.is_empty(),
                "{lbl}: {rep:?}"
            );
        }
    }

    let ref_b = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 1], &dict_vals), 2);
    for (rule, opts) in &limits {
        let rep = tu::check_batch(&list_doc, &ref_b, &["x"], opts);
        assert_trunc(&rep, rule, "referenced dict");
        assert!(!rep.cancelled && rep.details[0].instance_path.starts_with("/1/x"));
        if *rule == "max-steps" {
            assert!(rep.stats.steps > opts.max_steps);
        }
    }

    let mut sel_ref = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 0, 1], &dict_vals), 3);
    sel_ref.sel = Some(vec![2]);
    let r2 = tu::check_batch(&list_doc, &sel_ref, &["x"], &limits[1].1);
    assert_trunc(&r2, "max-nodes", "sel=[2]");
    assert_eq!(r2.details[0].instance_path, "/2/x");

    let mut str_vals = tu::col_sv(&["ok", "", "x"]);
    str_vals.set_validity_and_absent(Some(vbm_set_null(3, &[1])), None);
    let str_doc =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"type":"string","minLength":2}}}"#);
    let nullable_doc = tu::json_doc(
        br#"{"type":"object","properties":{"s":{"type":["string","null"],"minLength":2}}}"#,
    );
    let unlifted = |keys: Vec<u32>| {
        let mut c = ColumnVector::wrap_dictionary(keys, &str_vals);
        *c.data_and_arrow_validity_mut().1 = None;
        assert!(c.validity().is_none());
        c
    };
    let rep_null =
        tu::check_batch_def(&str_doc, &tu::batch_one(unlifted(vec![0, 1, 2]), 3), &["s"]);
    assert!(
        !rep_null.valid
            && !rep_null.truncated
            && tu::path_rules(&rep_null) == [("/1/s", "type"), ("/2/s", "constraint")]
    );
    assert!(
        tu::check_batch_def(
            &nullable_doc,
            &tu::batch_one(unlifted(vec![0, 1]), 2),
            &["s"]
        )
        .valid
    );
    assert!(tu::check_batch_def(&str_doc, &tu::batch_one(unlifted(vec![0, 0]), 2), &["s"]).valid);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_constant_respects_absent_validity_sel_outliers_and_null_type() {
    use crate::model::columnar::BufferBacking;
    let int_doc =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#);
    let mk_c0 = |v: Option<ValidityBitmap>, a: Option<ValidityBitmap>| {
        ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(0),
                len: 2,
            },
            v,
            a.map(alloc::boxed::Box::new),
        )
    };

    let rep_abs0 = tu::check_batch_def(
        &int_doc,
        &tu::batch_one(mk_c0(None, Some(vbm_set_valid(2, &[0]))), 2),
        &["a"],
    );
    assert!(
        !rep_abs0.valid
            && !rep_abs0.truncated
            && tu::path_rules(&rep_abs0) == [("/1/a", "constraint")]
            && rep_abs0.stats.steps >= 1
    );
    let rep_abs1 = tu::check_batch_def(
        &int_doc,
        &tu::batch_one(mk_c0(None, Some(vbm_set_valid(2, &[1]))), 2),
        &["a"],
    );
    assert_eq!(tu::path_rules(&rep_abs1), [("/0/a", "constraint")]);
    let rep_v1 = tu::check_batch_def(
        &int_doc,
        &tu::batch_one(mk_c0(Some(vbm_set_null(2, &[1])), None), 2),
        &["a"],
    );
    let mut got = tu::path_rules(&rep_v1);
    got.sort_unstable();
    assert_eq!(got, [("/0/a", "constraint"), ("/1/a", "type")]);

    let list_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"array"}}}"#);
    let nodes2 = tu::opts_nodes(2);
    let mut empty_sel = tu::batch_one(col_const_list(&[1, 2, 3], 2), 2);
    empty_sel.sel = Some(Vec::new());
    let r_es = tu::check_batch(&list_doc, &empty_sel, &["x"], &nodes2);
    assert!(r_es.valid && !r_es.truncated);

    let mut col_abs_l = col_const_list(&[1, 2, 3], 2);
    col_abs_l.set_validity_and_absent(None, Some(alloc::boxed::Box::new(vbm_set_valid(2, &[0]))));
    let mut sel_abs = tu::batch_one(col_abs_l.clone(), 2);
    sel_abs.sel = Some(vec![0]);
    let r_sa = tu::check_batch(&list_doc, &sel_abs, &["x"], &nodes2);
    assert!(r_sa.valid && !r_sa.truncated);

    let mut sel_act = tu::batch_one(col_abs_l, 2);
    sel_act.sel = Some(vec![1]);
    let r_lim = tu::check_batch(&list_doc, &sel_act, &["x"], &nodes2);
    assert_trunc(&r_lim, "max-nodes", "const limit");
    assert_eq!(r_lim.details[0].instance_path, "/1/x");

    let raw_ok = br#"{"x":[]}"#;
    let mut all_out = tu::batch_one(col_const_list(&[1, 2, 3], 2), 2);
    for r in 0..2 {
        all_out.mark_outlier(r);
        all_out.record_outlier_bytes(r as u32, raw_ok, BufferBacking::Borrowed(raw_ok));
    }
    let r_ao = tu::check_batch(&list_doc, &all_out, &["x"], &tu::opts_nodes(3));
    assert!(r_ao.valid && !r_ao.truncated);

    let col_cn = ColumnVector::with_validity_and_absent(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 3,
        },
        Some(vbm_set_null(3, &[1])),
        Some(alloc::boxed::Box::new(vbm_set_valid(3, &[0]))),
    );
    let mut nb = tu::batch_one(col_cn.clone(), 3);
    nb.sel = Some(vec![0, 1, 2]);
    assert_eq!(
        tu::path_rules(&tu::check_batch_def(&int_doc, &nb, &["a"])),
        [("/1/a", "type"), ("/2/a", "type")]
    );
    let nullable_int =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"type":["integer","null"]}}}"#);
    assert!(tu::check_batch_def(&nullable_int, &tu::batch_one(col_cn, 3), &["a"]).valid);

    let mut cn_novbm = tu::col_const(LogicalType::Null, ScalarValue::Null, 2);
    *cn_novbm.data_and_arrow_validity_mut().1 = None;
    assert!(cn_novbm.validity().is_none());
    assert_eq!(
        tu::path_rules(&tu::check_batch_def(
            &int_doc,
            &tu::batch_one(cn_novbm, 2),
            &["a"]
        )),
        [("/0/a", "type"), ("/1/a", "type")]
    );

    let fb_doc =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"not":{"not":{"type":"integer"}}}}}"#);
    let r_fb = tu::check_batch_def(&fb_doc, &tu::batch_one(tu::col_i64(vec![1, 2]), 2), &["a"]);
    assert!(r_fb.valid && r_fb.stats.steps >= 6);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_fast_obj_rows_validated_respects_truncation() {
    let int_doc =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#);
    let failing = tu::batch_one(tu::col_i64(vec![1, 2, 3, 4]), 4);
    let rep_ff = tu::check_batch(&int_doc, &failing, &["a"], &ValidateOptions::fail_fast());
    assert!(
        !rep_ff.valid
            && rep_ff.truncated
            && !rep_ff.cancelled
            && rep_ff.details.len() == 1
            && rep_ff.stats.rows_validated < 4
    );

    let list_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"array"}}}"#);
    let cl_batch = tu::batch_one(col_const_list(&[1, 2, 3], 3), 3);
    let rep_n = tu::check_batch(&list_doc, &cl_batch, &["x"], &tu::opts_nodes(2));
    assert_trunc(&rep_n, "max-nodes", "fast_obj nodes");
    assert!(rep_n.stats.rows_validated < 3);

    let rep_full = tu::check_batch_def(&int_doc, &failing, &["a"]);
    assert!(!rep_full.valid && !rep_full.truncated && rep_full.stats.rows_validated == 4);
}

#[test]
fn t1_sink_finish_unique_checks_cancel_and_truncates_scratch() {
    let doc = tu::json_doc(br#"{"type":"array","uniqueItems":true}"#);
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
    let mut sink = mk_t1_sink(
        &doc,
        src,
        &opts,
        &mut sc,
        Some(&tu::AlwaysCancel),
        ExecTier::Tier1Stream,
    );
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
    assert!(
        sink.diag.cancelled
            && sink.diag.truncated
            && sink.diag.details.is_empty()
            && sink.scratch.unique_elems.len() == 1
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_combinator_and_dynamic_nulls_across_column_encodings() {
    let not_null = tu::json_doc(br#"{"type":"object","properties":{"x":{"not":{"type":"null"}}}}"#);
    let any_of = tu::json_doc(
        br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"integer"},{"type":"string"}]}}}"#,
    );
    let all_of =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"}]}}}"#);
    let unfused = tu::json_doc(br#"{"type":"object","properties":{"x":{"allOf":[{"type":"integer"},{"not":{"const":99}}]}}}"#);
    let deep_nn =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"null"}}}}}"#);
    let allow_null = tu::json_doc(br#"{"type":"object","properties":{"x":{"anyOf":[{"type":"null"},{"type":"integer"},{"type":"string"}]}}}"#);
    let dyn_ref = tu::json_doc(br##"{"$defs":{"n":{"$dynamicAnchor":"n","type":"integer"}},"type":"object","properties":{"x":{"$dynamicRef":"#n"}}}"##);

    let abs0 = vbm_set_valid(2, &[0]);
    let v1n = vbm_set_null(2, &[1]);
    let mut const_null = tu::col_const(LogicalType::Null, ScalarValue::Null, 2);
    const_null.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs0.clone())));
    let mut flat_i64 = tu::col_i64(vec![7, 0]);
    flat_i64.set_validity_and_absent(
        Some(v1n.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );
    let mut sv_col = tu::col_sv(&["ok", ""]);
    sv_col.set_validity_and_absent(
        Some(v1n.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let mut dict_lifted = ColumnVector::wrap_dictionary(vec![0, 1], &tu::col_i64(vec![7, 9]));
    dict_lifted.set_validity_and_absent(
        Some(v1n.clone()),
        Some(alloc::boxed::Box::new(abs0.clone())),
    );

    let mut dv_tbl = tu::col_i64(vec![7, 0]);
    dv_tbl.set_validity_and_absent(Some(v1n), None);
    let mut dict_val = ColumnVector::wrap_dictionary(vec![0, 1], &dv_tbl);
    *dict_val.data_and_arrow_validity_mut().1 = None;
    dict_val.set_validity_and_absent(None, Some(alloc::boxed::Box::new(abs0)));

    for (label, col, int_ok) in [
        ("Constant(Null)", const_null, true),
        ("Dictionary(lifted-null)", dict_lifted, true),
        ("Dictionary(value-null)", dict_val, true),
        ("FlatI64", flat_i64, true),
        ("StringView", sv_col, false),
    ] {
        let batch = tu::batch_one(col, 2);
        for (sname, doc, exp) in [
            ("not-null", &not_null, "not"),
            ("anyOf-int-str", &any_of, "anyOf"),
            ("allOf-int", &all_of, "type"),
            ("unfused-allOf-int", &unfused, "type"),
            ("dynRef-int", &dyn_ref, "type"),
        ] {
            if !int_ok && matches!(sname, "allOf-int" | "unfused-allOf-int" | "dynRef-int") {
                continue;
            }
            let rep = tu::check_batch_def(doc, &batch, &["x"]);
            assert!(
                !rep.valid && !rep.truncated && tu::path_rules(&rep) == [("/1/x", exp)],
                "{label}/{sname}: {rep:?}"
            );
        }
        if int_ok {
            let rok = tu::check_batch_def(&allow_null, &batch, &["x"]);
            assert!(rok.valid && rok.stats.steps >= 2, "{label}: {rok:?}");
        }
        let rd = tu::check_batch(&deep_nn, &batch, &["x"], &tu::opts_depth(1));
        assert_trunc(&rd, "max-depth", label);
        assert!(!rd.cancelled && rd.details[0].instance_path == "/1/x");
    }

    let cond_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"if":{"type":"null"},"then":{"not":{"not":{"type":"null"}}},"else":{"type":"string"}}}}"#);
    let mut flat_mix = tu::col_i64(vec![42, 0]);
    flat_mix.set_validity_and_absent(Some(vbm_set_null(2, &[1])), None);
    let mut const_mix = tu::col_const(LogicalType::Int64, ScalarValue::Int64(42), 2);
    const_mix.set_validity_and_absent(Some(vbm_set_null(2, &[1])), None);
    let ff_d = ValidateOptions {
        fail_fast: true,
        max_errors: 1,
        max_depth: 1,
        ..ValidateOptions::default()
    };
    for col in [flat_mix, const_mix] {
        let b = tu::batch_one(col, 2);
        let rff = tu::check_batch(&cond_doc, &b, &["x"], &ff_d);
        assert!(
            !rff.valid
                && rff.truncated
                && rff.details.len() == 1
                && rff.details[0].instance_path == "/0/x"
                && rff.details[0].rule_id != "max-depth"
        );
        let rall = tu::check_batch(&cond_doc, &b, &["x"], &tu::opts_depth(1));
        assert!(
            !rall.valid
                && rall.truncated
                && rall.details.len() == 2
                && rall.details[0].instance_path == "/0/x"
                && rall.details[1].instance_path == "/1/x"
                && rall.details[1].rule_id == "max-depth"
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_enforces_cumulative_max_steps_across_all_column_paths() {
    let step3 = tu::opts_steps(3);
    let str_doc =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#);
    let strs: Vec<String> = (0..10).map(|i| format!("str{i}")).collect();
    let refs: Vec<&str> = strs.iter().map(String::as_str).collect();
    let sv_col = tu::col_sv(&refs);
    let dict_col = ColumnVector::wrap_dictionary((0..10u32).collect(), &sv_col);

    let r_dict = tu::check_batch(&str_doc, &tu::batch_one(dict_col, 10), &["s"], &step3);
    assert!(
        !r_dict.valid
            && r_dict.truncated
            && !r_dict.cancelled
            && tu::rules(&r_dict).contains(&"max-steps")
    );
    let r_sv = tu::check_batch(&str_doc, &tu::batch_one(sv_col, 10), &["s"], &step3);
    assert_trunc(&r_sv, "max-steps", "sv steps");
    assert!(!r_sv.cancelled && r_sv.details[0].instance_path == "/3/s");

    let four_doc = tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#);
    let c = |v: i64| tu::col_const(LogicalType::Int64, ScalarValue::Int64(v), 4);
    let r_const = tu::check_batch(
        &four_doc,
        &VectorBatch::dense(vec![c(1), c(2), c(3), c(4)], 4, 0),
        &["a", "b", "c", "d"],
        &step3,
    );
    assert_trunc(&r_const, "max-steps", "const steps");
    assert!(!r_const.cancelled && r_const.details[0].instance_path == "/0/d");

    for schema in [
        br#"{"type":"object","properties":{"x":{"not":{"type":"string"}}}}"#.as_slice(),
        br#"{"type":"object","patternProperties":{"^x$":{"type":"integer"}}}"#,
    ] {
        let rep = tu::check_batch(
            &tu::json_doc(schema),
            &tu::batch_one(tu::col_i64((0..10).collect()), 10),
            &["x"],
            &step3,
        );
        assert!(
            !rep.valid && rep.truncated && !rep.cancelled && tu::rules(&rep).contains(&"max-steps")
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_dict_pushdown_fail_fast_and_row_order_before_limit() {
    let doc =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"not":{"not":{"type":"array"}}}}}"#);
    let dv = ColumnVector::try_from_scalars(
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
    let batch = tu::batch_one(ColumnVector::wrap_dictionary(vec![0, 1], &dv), 2);

    let r_ff = tu::check_batch(
        &doc,
        &batch,
        &["x"],
        &ValidateOptions {
            fail_fast: true,
            max_errors: 1,
            max_nodes: Some(2),
            ..ValidateOptions::default()
        },
    );
    assert!(
        !r_ff.valid
            && r_ff.truncated
            && !r_ff.cancelled
            && tu::path_rules(&r_ff) == [("/0/x", "constraint")]
    );
    let r_all = tu::check_batch(&doc, &batch, &["x"], &tu::opts_nodes(2));
    assert!(
        !r_all.valid
            && r_all.truncated
            && !r_all.cancelled
            && tu::path_rules(&r_all) == [("/0/x", "constraint"), ("/1/x", "max-nodes")]
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_batch_type_guards_string_fast_path_and_root_object_bypass() {
    let str_on_int =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"type":"integer","minLength":1}}}"#);
    let r_sv = tu::check_batch_def(
        &str_on_int,
        &tu::batch_one(tu::col_sv(&["abc", "xyz"]), 2),
        &["s"],
    );
    assert!(
        !r_sv.valid
            && !r_sv.truncated
            && tu::path_rules(&r_sv) == [("/0/s", "type"), ("/1/s", "type")]
    );

    let root_str = tu::json_doc(br#"{"type":"string","properties":{"id":{"type":"integer"}}}"#);
    let id_b = tu::batch_one(tu::col_i64(vec![1, 2]), 2);
    let r_root = tu::check_batch_def(&root_str, &id_b, &["id"]);
    assert!(
        !r_root.valid
            && !r_root.truncated
            && tu::path_rules(&r_root) == [("/0", "type"), ("/1", "type")]
    );

    let mut allof = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
    let obj_id = allof
        .push_obj(SchemaType::STRING, ObjectSpec::default())
        .unwrap();
    let sql_sym = allof.intern("id > 0");
    let op_id = allof
        .push_node(SchemaNode::new(
            NodeKind::OpaqueCheck,
            SchemaType::ANY_JSON,
            sql_sym.0,
            0,
        ))
        .unwrap();
    allof.root = allof
        .push_list_node(NodeKind::AllOf, SchemaType::ANY_JSON, &[obj_id, op_id])
        .unwrap();
    allof.compile().unwrap();
    let r_ao = tu::check_batch_def(&allof, &id_b, &["id"]);
    assert!(
        !r_ao.valid && !r_ao.truncated && tu::path_rules(&r_ao) == [("/0", "type"), ("/1", "type")]
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_step_budget_exact_boundaries_and_passing_fast_paths() {
    let s1 = tu::opts_steps(1);
    let int_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#);
    let r_c1 = tu::check_batch(
        &int_doc,
        &tu::batch_one(
            tu::col_const(LogicalType::Int64, ScalarValue::Int64(42), 1),
            1,
        ),
        &["x"],
        &s1,
    );
    assert!(r_c1.valid && !r_c1.truncated && r_c1.stats.steps == 1);

    let str_doc =
        tu::json_doc(br#"{"type":"object","properties":{"s":{"type":"string","minLength":1}}}"#);
    let r_d1 = tu::check_batch(
        &str_doc,
        &tu::batch_one(
            ColumnVector::wrap_dictionary(vec![0u32], &tu::col_sv(&["ok"])),
            1,
        ),
        &["s"],
        &s1,
    );
    assert!(r_d1.valid && !r_d1.truncated && r_d1.stats.steps == 1);

    let const_doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"const":42}}}"#);
    let r_f1 = tu::check_batch(
        &const_doc,
        &tu::batch_one(tu::col_i64(vec![42]), 1),
        &["x"],
        &s1,
    );
    assert!(r_f1.valid && !r_f1.truncated && r_f1.stats.steps == 1);
    let r_f2 = tu::check_batch(
        &const_doc,
        &tu::batch_one(tu::col_i64(vec![42, 42]), 2),
        &["x"],
        &s1,
    );
    assert_trunc(&r_f2, "max-steps", "for_rows 2");
    assert_eq!(r_f2.details[0].instance_path, "/1/x");

    let num_doc =
        tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"integer","minimum":0}}}"#);
    let b256 = tu::batch_one(tu::col_i64((0..256).collect()), 256);
    for (ms, path) in [(0usize, "/0/x"), (3, "/192/x")] {
        let rep = tu::check_batch(&num_doc, &b256, &["x"], &tu::opts_steps(ms));
        assert_trunc(&rep, "max-steps", "pushdown_num");
        assert_eq!(rep.details[0].instance_path, path);
    }
    let rn4 = tu::check_batch(&num_doc, &b256, &["x"], &tu::opts_steps(4));
    assert!(rn4.valid && !rn4.truncated && rn4.stats.steps == 4);

    let four_tg = tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"integer"},"c":{"type":"integer"},"d":{"type":"integer"}}}"#);
    let mf = || tu::col_i64(vec![1, 2, 3]);
    let tg_b = VectorBatch::dense(vec![mf(), mf(), mf(), mf()], 3, 0);
    for (ms, path) in [(0usize, "/0/a"), (3, "/0/d")] {
        let rep = tu::check_batch(&four_tg, &tg_b, &["a", "b", "c", "d"], &tu::opts_steps(ms));
        assert_trunc(&rep, "max-steps", "typeguard");
        assert_eq!(rep.details[0].instance_path, path);
    }
    let rt4 = tu::check_batch(&four_tg, &tg_b, &["a", "b", "c", "d"], &tu::opts_steps(4));
    assert!(rt4.valid && !rt4.truncated && rt4.stats.steps == 4);
}

#[cfg(feature = "__columnar")]
#[test]
fn validate_col_const_enum_null_rule_and_cross_resource_static_ref_dyn_scope() {
    let v1n = vbm_set_null(2, &[1]);
    let mut flat = tu::col_i64(vec![1, 0]);
    flat.set_validity_and_absent(Some(v1n.clone()), None);
    let const_null = tu::col_const(LogicalType::Null, ScalarValue::Null, 1);
    let mut dict = ColumnVector::wrap_dictionary(vec![0, 0], &tu::col_i64(vec![42]));
    dict.set_validity_and_absent(Some(v1n.clone()), None);

    for (sch, rule) in [
        (
            br#"{"type":"object","properties":{"x":{"const":42}}}"#.as_slice(),
            "const",
        ),
        (
            br#"{"type":"object","properties":{"x":{"enum":[1,2]}}}"#,
            "enum",
        ),
        (
            br#"{"type":"object","properties":{"x":{"type":"integer","const":42}}}"#,
            "type",
        ),
    ] {
        let doc = tu::json_doc(sch);
        assert_eq!(
            tu::path_rules(&tu::check_batch_def(
                &doc,
                &tu::batch_one(const_null.clone(), 1),
                &["x"]
            )),
            [("/0/x", rule)]
        );
        assert!(
            tu::path_rules(&tu::check_batch_def(
                &doc,
                &tu::batch_one(dict.clone(), 2),
                &["x"]
            ))
            .contains(&("/1/x", rule))
        );
        assert!(
            tu::path_rules(&tu::check_batch_def(
                &doc,
                &tu::batch_one(flat.clone(), 2),
                &["x"]
            ))
            .contains(&("/1/x", rule))
        );
    }

    let mut res = MapResolver::new();
    res.insert("https://example.com/leaf", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/leaf","$defs":{"base":{"$dynamicAnchor":"meta","type":"string"}},"$dynamicRef":"#meta"}"##.to_vec());
    res.insert("https://example.com/mid", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/mid","$defs":{"override":{"$dynamicAnchor":"meta","type":["integer","null"]}},"$ref":"https://example.com/leaf"}"##.to_vec());
    let dyn_doc = tu::json_doc_res(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/root","type":"object","properties":{"x":{"$ref":"https://example.com/mid"}}}"##, &res);

    let mut d_flat = tu::col_i64(vec![7, 0]);
    d_flat.set_validity_and_absent(Some(v1n.clone()), None);
    let mut d_const = tu::col_const(LogicalType::Int64, ScalarValue::Int64(7), 2);
    d_const.set_validity_and_absent(Some(v1n.clone()), None);
    let mut d_dict = ColumnVector::wrap_dictionary(vec![0, 0], &tu::col_i64(vec![7]));
    d_dict.set_validity_and_absent(Some(v1n), None);
    for col in [d_flat, d_const, d_dict] {
        let rep = tu::check_batch_def(&dyn_doc, &tu::batch_one(col, 2), &["x"]);
        assert!(rep.valid && !rep.truncated, "{rep:?}");
    }
    let r_bad = tu::check_batch_def(
        &dyn_doc,
        &tu::batch_one(
            tu::col_const(LogicalType::Utf8, ScalarValue::Utf8("nope".into()), 1),
            1,
        ),
        &["x"],
    );
    assert!(!r_bad.valid && !r_bad.truncated);

    let mut op_doc = SchemaDoc::new(super::super::SchemaDialect::JsonDraft202012);
    let (x_sym, sql_sym) = (op_doc.intern("x"), op_doc.intern("x > 0"));
    let op_id = op_doc
        .push_node(SchemaNode::new(
            NodeKind::OpaqueCheck,
            SchemaType::ANY_JSON,
            sql_sym.0,
            0,
        ))
        .unwrap();
    let mut spec = ObjectSpec::default();
    spec.props.push(super::super::ir::PropEntry {
        name: x_sym,
        schema: op_id,
    });
    op_doc.root = op_doc.push_obj(SchemaType::OBJECT, spec).unwrap();
    op_doc.compile().unwrap();
    let r_op = tu::check_batch(
        &op_doc,
        &tu::batch_one(tu::col_i64(vec![1, 2]), 2),
        &["x"],
        &tu::opts_steps(0),
    );
    assert!(r_op.valid && r_op.stats.steps == 0);

    let false_doc = tu::json_doc(br#"{"type":"object","properties":{"x":false}}"#);
    let mut ud = ColumnVector::wrap_dictionary(vec![0, 99, 1, 0], &tu::col_i64(vec![1, 2]));
    let (data_mut, val_mut) = ud.data_and_arrow_validity_mut();
    *val_mut = Some(vbm_set_null(4, &[3]));
    if let ColumnData::Dictionary { values, .. } = data_mut {
        alloc::sync::Arc::make_mut(values).set_absent(0);
    }
    assert_eq!(
        tu::path_rules(&tu::check_batch_def(
            &false_doc,
            &tu::batch_one(ud, 4),
            &["x"]
        )),
        [("/2/x", "false"), ("/3/x", "false")]
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_dynamic_scope_typeguard_absent_and_error_budget() {
    use crate::model::columnar::BufferBacking;
    let mut res = MapResolver::new();
    res.insert("https://example.com/leaf", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/leaf","$defs":{"base":{"$dynamicAnchor":"meta","type":"string"}},"$dynamicRef":"#meta"}"##.to_vec());
    res.insert("https://example.com/mid", br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/mid","$defs":{"override":{"$dynamicAnchor":"meta","type":"integer"}},"type":"object","properties":{"x":{"$ref":"https://example.com/leaf"}}}"##.to_vec());
    let root_ref = tu::json_doc_res(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/root","$ref":"https://example.com/mid"}"##, &res);

    let r_bb = tu::check_batch_def(
        &root_ref,
        &tu::batch_one(
            tu::col_const(LogicalType::Utf8, ScalarValue::Utf8("oops".into()), 1),
            1,
        ),
        &["x"],
    );
    assert!(
        !r_bb.valid
            && !r_bb.truncated
            && r_bb.valid == tu::check_json(&root_ref, br#"{"x":"oops"}"#).valid
    );
    let r_ob = tu::check_batch_def(
        &root_ref,
        &tu::batch_one(
            tu::col_const(LogicalType::Int64, ScalarValue::Int64(42), 1),
            1,
        ),
        &["x"],
    );
    assert!(
        r_ob.valid
            && !r_ob.truncated
            && r_ob.valid == tu::check_json(&root_ref, br#"{"x":42}"#).valid
    );

    let int_doc = tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#);
    let raw_ok = br#"{"a":1}"#;
    let out_steps = tu::check_json(&int_doc, raw_ok).stats.steps;
    let mut out1 = tu::batch_one(tu::col_i64(vec![0]), 1);
    out1.mark_outlier(0);
    out1.record_outlier_bytes(0, raw_ok, BufferBacking::Borrowed(raw_ok));
    let r_o1 = tu::check_batch(&int_doc, &out1, &["a"], &tu::opts_steps(out_steps));
    assert!(r_o1.valid && !r_o1.truncated && r_o1.stats.steps == out_steps);

    let mut out2 = tu::batch_one(tu::col_i64(vec![0, 5]), 2);
    out2.mark_outlier(0);
    out2.record_outlier_bytes(0, raw_ok, BufferBacking::Borrowed(raw_ok));
    let r_o2 = tu::check_batch(&int_doc, &out2, &["a"], &tu::opts_steps(out_steps));
    assert!(!r_o2.valid && r_o2.truncated && tu::path_rules(&r_o2) == [("/1/a", "max-steps")]);

    let mut abs0 = tu::col_i64(vec![0, 5]);
    abs0.set_validity_and_absent(
        Some(vbm_set_null(2, &[0])),
        Some(alloc::boxed::Box::new(vbm_set_valid(2, &[0]))),
    );
    assert_eq!(
        tu::path_rules(&tu::check_batch(
            &int_doc,
            &tu::batch_one(abs0, 2),
            &["a"],
            &tu::opts_steps(0)
        )),
        [("/1/a", "max-steps")]
    );

    let ab_doc = tu::json_doc(
        br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"string"}}}"#,
    );
    let mut col_b = tu::col_sv(&[""]);
    col_b.set_validity_and_absent(
        Some(ValidityBitmap::all_null(1)),
        Some(alloc::boxed::Box::new(ValidityBitmap::all_valid(1))),
    );
    let r_abs_sv = tu::check_batch(
        &ab_doc,
        &VectorBatch::dense(vec![tu::col_i64(vec![1]), col_b], 1, 0),
        &["a", "b"],
        &tu::opts_steps(1),
    );
    assert!(r_abs_sv.valid && !r_abs_sv.truncated);

    let dict_doc =
        tu::json_doc(br#"{"type":"object","properties":{"a":{"type":"integer","minimum":10}}}"#);
    let bad_dict = ColumnVector::wrap_dictionary(vec![0, 1, 2], &tu::col_i64(vec![1, 2, 3]));
    let r_dict = tu::check_batch(
        &dict_doc,
        &tu::batch_one(bad_dict, 3),
        &["a"],
        &ValidateOptions {
            fail_fast: false,
            max_errors: 1,
            max_steps: 2,
            ..ValidateOptions::default()
        },
    );
    assert!(!r_dict.valid && !r_dict.truncated);

    let tier_doc = tu::json_doc(br##"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/tier","$defs":{"n":{"$dynamicAnchor":"n","type":"integer"}},"type":"object","properties":{"x":{"$dynamicRef":"#n"}}}"##);
    let r_tier = tu::check_batch_def(&tier_doc, &tu::batch_one(tu::col_i64(vec![7]), 1), &["x"]);
    assert!(r_tier.valid && r_tier.max_tier_used == ExecTier::Tier3Dynamic);
}

#[cfg(feature = "__columnar")]
#[test]
fn type_guard_explicit_null_with_max_steps_1_does_not_double_charge() {
    let doc = tu::json_doc(br#"{"type":"object","properties":{"x":{"type":"integer"}}}"#);
    let opts = tu::opts_steps(1);
    let mk_null_i64 = |n: usize| {
        ColumnVector::with_validity(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0; n]),
            Some(vbm_set_null(n, &[0])),
        )
    };
    let cols = [
        mk_null_i64(1),
        ColumnVector::wrap_dictionary(vec![0], &mk_null_i64(1)),
        ColumnVector::wrap_dictionary(vec![0], &mk_null_i64(MAX_DICT_PUSH + 1)),
    ];
    for col in cols {
        let rep = tu::check_batch(&doc, &tu::batch_one(col, 1), &["x"], &opts);
        assert!(
            !rep.valid && !rep.truncated && !tu::rules(&rep).contains(&"max-steps"),
            "{rep:?}"
        );
    }
}
