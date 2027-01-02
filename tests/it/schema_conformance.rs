//! End-to-end integration conformance tests for the Schema Engine (`ops::schema`) and CLI
//! (`stury check --schema`, `stury schema <infer|impact|migrate|codegen>`).

use std::fs;
use std::path::PathBuf;

use crate::common::cli::{
    cli_err, cli_err_code, cli_exit_cases, cli_expect, cli_expect_raw, cli_json, cli_json_expect,
    cli_ok, cli_ok_contains, cli_ok_raw, json_field as jget,
};
use crate::common::mocks::TempDir;

use stury::formats::json;
use stury::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, StringView, VectorBatch,
};
use stury::ops::schema::codegen::{self, CodegenOptions, CodegenTarget, PythonStyle};
use stury::ops::schema::{
    CompatMode, CompatVerdict, EmptyResolver, ExecTier, InferOptions, MapResolver, SchemaDialect,
    SchemaDoc, SchemaError, SchemaInferrer, SchemaLoadOptions, SubsumptionOptions,
    SubsumptionVerdict, ValidateOptions, ValidateScratch, analyze_impact, is_subschema,
    load_schema, parse_ddl_tables, plan_migration, validate_batch_named, validate_json_bytes,
    validate_tape, validate_xml_bytes,
};

fn jstr<'a>(v: &'a ScalarValue, key: &str) -> &'a str {
    let ScalarValue::Utf8(s) = jget(v, key) else {
        panic!("expected string for '{key}', got {:?}", jget(v, key));
    };
    s.as_str()
}

fn jbool(v: &ScalarValue, key: &str) -> bool {
    let ScalarValue::Bool(b) = jget(v, key) else {
        panic!("expected bool for '{key}', got {:?}", jget(v, key));
    };
    *b
}

fn ju64(v: &ScalarValue, key: &str) -> u64 {
    match jget(v, key) {
        ScalarValue::Int64(n) => u64::try_from(*n).expect("non-negative int"),
        ScalarValue::UInt64(n) => *n,
        other => panic!("expected integer for '{key}', got {other:?}"),
    }
}

fn jlist<'a>(v: &'a ScalarValue, key: &str) -> &'a [ScalarValue] {
    let ScalarValue::List(xs) = jget(v, key) else {
        panic!("expected array for '{key}', got {:?}", jget(v, key));
    };
    xs.as_slice()
}

fn load_js(src: &[u8]) -> SchemaDoc {
    load_schema(
        src,
        SchemaDialect::JsonDraft202012,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load json schema")
}

fn check_js(doc: &SchemaDoc, input: &[u8]) -> bool {
    let mut sc = ValidateScratch::new();
    validate_json_bytes(doc, input, &ValidateOptions::default(), &mut sc, None).valid
}

fn impact_backward(old: &SchemaDoc, new: &SchemaDoc) -> stury::ops::schema::ImpactReport {
    analyze_impact(
        old,
        new,
        CompatMode::Backward,
        &SubsumptionOptions::default(),
    )
}

fn assert_breaking_rule(old: &[u8], new: &[u8], rule: &str, witness: Option<&str>) {
    let rep = impact_backward(&load_js(old), &load_js(new));
    assert_eq!(
        rep.findings.len(),
        1,
        "expected 1 finding for {rule}: {rep:?}"
    );
    let SubsumptionVerdict::No(ce) = &rep.findings[0].verdict else {
        panic!("expected breaking {rule} tightening");
    };
    assert_eq!(ce.violated_rule, rule);
    if let Some(w) = witness {
        assert_eq!(ce.witness_json, w);
    }
}

fn assert_subschema_no_verified(s1: &SchemaDoc, s2: &SchemaDoc, is_xml: bool) {
    let v = is_subschema(s1, s2, &SubsumptionOptions::default());
    let SubsumptionVerdict::No(ce) = v else {
        panic!("expected SubsumptionVerdict::No, got {v:?}");
    };
    let mut sc = ValidateScratch::new();
    let opts = ValidateOptions::default();
    if is_xml {
        assert!(
            validate_xml_bytes(s1, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid,
            "0%-FP violated: witness rejected by s1: {ce:?}"
        );
        assert!(
            !validate_xml_bytes(s2, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid,
            "0%-FP violated: witness accepted by s2: {ce:?}"
        );
    } else {
        assert!(
            validate_json_bytes(s1, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid,
            "0%-FP violated: witness rejected by s1: {ce:?}"
        );
        assert!(
            !validate_json_bytes(s2, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid,
            "0%-FP violated: witness accepted by s2: {ce:?}"
        );
    }
}

#[test]
fn json_schema_drafts_04_07_201909_202012() {
    // Draft-04 boolean exclusiveMinimum + id
    let d04 = load_js(
        br##"{
            "$schema": "http://json-schema.org/draft-04/schema#",
            "type": "number",
            "minimum": 10,
            "exclusiveMinimum": true
        }"##,
    );
    assert_eq!(d04.dialect, SchemaDialect::JsonDraft04);
    assert!(!check_js(&d04, b"10"));
    assert!(check_js(&d04, b"10.5"));

    // Draft-06 $id + numeric exclusiveMinimum + contains + propertyNames + const + format annotation-only
    let d06 = load_js(
        br##"{
            "$schema": "http://json-schema.org/draft-06/schema#",
            "$id": "https://example.test/d6.json",
            "type": "object",
            "properties": {
                "score": { "type": "integer", "exclusiveMinimum": 0 },
                "ver": { "const": 6 },
                "tags": { "type": "array", "contains": { "type": "string" } },
                "email": { "type": "string", "format": "email" }
            },
            "propertyNames": { "minLength": 2 },
            "dependencies": { "score": ["ver"] }
        }"##,
    );
    assert_eq!(d06.dialect, SchemaDialect::JsonDraft06);
    assert!(check_js(
        &d06,
        br#"{"score":1.0,"ver":6,"tags":[1,"ok"],"email":"not-an-email"}"#
    ));
    assert!(!check_js(&d06, br#"{"score":0,"ver":6}"#));
    assert!(!check_js(&d06, br#"{"score":5}"#));
    assert!(!check_js(&d06, br#"{"x":1}"#));
    assert!(!check_js(&d06, br#"{"tags":[1,2]}"#));

    // Draft-07 if/then/else + definitions + format
    let d07 = load_js(
        br##"{
            "$schema": "http://json-schema.org/draft-07/schema#",
            "type": "object",
            "properties": {
                "kind": { "type": "string" },
                "value": {}
            },
            "if": { "properties": { "kind": { "const": "num" } }, "required": ["kind"] },
            "then": { "properties": { "value": { "type": "integer", "minimum": 0 } }, "required": ["value"] },
            "else": { "properties": { "value": { "type": "string", "minLength": 1 } } }
        }"##,
    );
    assert_eq!(d07.dialect, SchemaDialect::JsonDraft07);
    assert!(check_js(&d07, br#"{"kind":"num","value":42}"#));
    assert!(!check_js(&d07, br#"{"kind":"num","value":-1}"#));
    assert!(check_js(&d07, br#"{"kind":"txt","value":"ok"}"#));
    assert!(!check_js(&d07, br#"{"kind":"txt","value":""}"#));

    // Draft 2019-09 unevaluatedProperties + $defs
    let d19 = load_js(
        br##"{
            "$schema": "https://json-schema.org/draft/2019-09/schema",
            "$defs": { "base": { "properties": { "id": { "type": "integer" } }, "required": ["id"] } },
            "allOf": [{ "$ref": "#/$defs/base" }],
            "properties": { "name": { "type": "string" } },
            "unevaluatedProperties": false
        }"##,
    );
    assert_eq!(d19.dialect, SchemaDialect::JsonDraft201909);
    assert!(check_js(&d19, br#"{"id":1,"name":"ada"}"#));
    assert!(!check_js(&d19, br#"{"id":1,"extra":true}"#));

    // Draft 2020-12 prefixItems + items + $dynamicRef + external MapResolver
    let mut resolver = MapResolver::new();
    resolver.insert(
        "https://example.test/common.json",
        br#"{"$id":"https://example.test/common.json","type":"string","minLength":2}"#.to_vec(),
    );
    let d20 = load_schema(
        br#"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
                "pair": { "type": "array", "prefixItems": [{ "$ref": "https://example.test/common.json" }, { "type": "integer" }], "items": false }
            },
            "required": ["pair"]
        }"#,
        SchemaDialect::JsonDraft202012,
        &SchemaLoadOptions::default(),
        &resolver,
    )
    .expect("load 2020-12 with resolver");
    assert_eq!(d20.dialect, SchemaDialect::JsonDraft202012);
    assert!(check_js(&d20, br#"{"pair":["hi",7]}"#));
    assert!(!check_js(&d20, br#"{"pair":["x",7]}"#));
    assert!(!check_js(&d20, br#"{"pair":["hi",7,9]}"#));
}

#[test]
fn sql_ddl_and_xsd_10_conformance() {
    let sql = "
        CREATE TABLE users (
            id BIGINT NOT NULL,
            name VARCHAR(16) NOT NULL,
            age INT CHECK (age >= 0 AND age <= 150)
        );
        ALTER TABLE users ADD COLUMN active BOOLEAN NOT NULL;
    ";
    let ddl = load_schema(
        sql.as_bytes(),
        SchemaDialect::SqlDdl,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load ddl");
    assert_eq!(ddl.dialect, SchemaDialect::SqlDdl);
    assert!(check_js(
        &ddl,
        br#"{"id":1,"name":"ada","age":30,"active":true}"#
    ));
    assert!(!check_js(
        &ddl,
        br#"{"id":1,"name":"ada","age":200,"active":true}"#
    ));
    assert!(!check_js(&ddl, br#"{"id":1,"name":"ada"}"#));
    assert_eq!(parse_ddl_tables(sql).unwrap().len(), 1);

    let xsd = br#"
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
            <xs:element name="order">
                <xs:complexType>
                    <xs:sequence>
                        <xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="2"/>
                        <xs:element name="qty" type="xs:integer"/>
                    </xs:sequence>
                    <xs:attribute name="id" type="xs:integer" use="required"/>
                </xs:complexType>
            </xs:element>
        </xs:schema>
    "#;
    let xdoc = load_schema(
        xsd,
        SchemaDialect::Xsd10,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert_eq!(xdoc.dialect, SchemaDialect::Xsd10);
    let mut sc = ValidateScratch::new();
    let opts = ValidateOptions::default();
    assert!(
        validate_xml_bytes(
            &xdoc,
            br#"<order id="7"><item>book</item><qty>3</qty></order>"#,
            &opts,
            &mut sc,
            None,
        )
        .valid
    );
    assert!(
        !validate_xml_bytes(
            &xdoc,
            br#"<order><item>book</item><qty>3</qty></order>"#,
            &opts,
            &mut sc,
            None,
        )
        .valid
    );
    assert!(
        !validate_xml_bytes(
            &xdoc,
            br#"<order id="7"><item>a</item><item>b</item><item>c</item><qty>3</qty></order>"#,
            &opts,
            &mut sc,
            None,
        )
        .valid
    );

    // XSD 1.1 xs:assert must be rejected explicitly.
    let xsd11 = br#"
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
            <xs:element name="x">
                <xs:complexType>
                    <xs:sequence/>
                    <xs:assert test="@a &gt; 0"/>
                </xs:complexType>
            </xs:element>
        </xs:schema>
    "#;
    assert!(matches!(
        load_schema(
            xsd11,
            SchemaDialect::Xsd10,
            &SchemaLoadOptions::default(),
            &EmptyResolver
        ),
        Err(SchemaError::UnsupportedDialectFeature { .. })
    ));
}

#[test]
fn tier1_tier2_tier3_and_columnar_batch_parity() {
    let schemas: &[(&[u8], &[&[u8]])] = &[
        // Tier 1 pure streaming schema
        (
            br#"{
                "type": "object",
                "properties": {
                    "id": { "type": "integer", "minimum": 1, "maximum": 100 },
                    "code": { "type": "string", "pattern": "^[A-Z]{2}[0-9]+$" },
                    "tags": { "type": "array", "items": { "type": "string", "minLength": 1 } }
                },
                "required": ["id", "code"],
                "additionalProperties": false
            }"#,
            &[
                br#"{"id":10,"code":"AB12","tags":["x","y"]}"#,
                br#"{"id":0,"code":"AB12"}"#,
                br#"{"id":10,"code":"ab12"}"#,
                br#"{"id":10,"code":"AB12","extra":1}"#,
                br#"{"id":10,"code":"AB12","tags":[""]}"#,
            ],
        ),
        // Tier 2 schema (uniqueItems / oneOf)
        (
            br#"{
                "oneOf": [
                    { "type": "object", "properties": { "a": { "type": "integer" } }, "required": ["a"], "additionalProperties": false },
                    { "type": "object", "properties": { "b": { "type": "string" } }, "required": ["b"], "additionalProperties": false }
                ]
            }"#,
            &[
                br#"{"a":1}"#,
                br#"{"b":"hi"}"#,
                br#"{"a":1,"b":"hi"}"#,
                br#"{}"#,
            ],
        ),
        // Tier 3 schema (unevaluatedProperties)
        (
            br#"{
                "$schema": "https://json-schema.org/draft/2020-12/schema",
                "allOf": [{ "properties": { "x": { "type": "integer" } }, "required": ["x"] }],
                "unevaluatedProperties": false
            }"#,
            &[br#"{"x":1}"#, br#"{"x":1,"y":2}"#, br#"{}"#],
        ),
    ];

    let mut sc = ValidateScratch::new();
    let opts = ValidateOptions::default();
    for (si, (raw_schema, samples)) in schemas.iter().enumerate() {
        let doc = load_js(raw_schema);
        if si == 0 {
            assert_eq!(doc.node(doc.root).unwrap().tier, ExecTier::Tier1Stream);
        }
        for sample in *samples {
            let r_bytes = validate_json_bytes(&doc, sample, &opts, &mut sc, None);
            let tape = json::build(sample, stury::formats::json::ParseOptions::default())
                .expect("build json tape");
            let r_tape = validate_tape(&doc, &tape, &opts, &mut sc, None);
            assert_eq!(
                r_bytes.valid,
                r_tape.valid,
                "schema {si} parity mismatch for {}",
                String::from_utf8_lossy(sample)
            );
        }
    }

    // Columnar validate_batch_named == validate_tape parity
    let col_schema = load_js(
        br#"{
            "type": "object",
            "properties": {
                "score": { "type": "integer", "minimum": 0, "maximum": 100 },
                "label": { "type": "string", "minLength": 2 }
            },
            "required": ["score", "label"]
        }"#,
    );
    let make_batch = |scores: Vec<i64>, labels: &[&str]| {
        let mut b =
            VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Utf8], scores.len());
        b.columns[0] = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(scores));
        let views = labels
            .iter()
            .map(|s| StringView::new_inline(s.as_bytes()))
            .collect();
        b.columns[1] = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views,
                buffers: BufferBackingList::Empty,
            },
        );
        b.raw_len = labels.len();
        b
    };

    let good_batch = make_batch(vec![10, 50, 100], &["ok", "yes", "great"]);
    assert!(
        validate_batch_named(
            &col_schema,
            &good_batch,
            &["score", "label"],
            &opts,
            &mut sc,
            None,
        )
        .valid
    );
    for (s, l) in [(10, "ok"), (50, "yes"), (100, "great")] {
        let j = format!(r#"{{"score":{s},"label":"{l}"}}"#);
        let t = json::build(j.as_bytes(), stury::formats::json::ParseOptions::default()).unwrap();
        assert!(validate_tape(&col_schema, &t, &opts, &mut sc, None).valid);
    }

    let bad_batch = make_batch(vec![10, 150, 20], &["ok", "yes", "x"]);
    assert!(
        !validate_batch_named(
            &col_schema,
            &bad_batch,
            &["score", "label"],
            &opts,
            &mut sc,
            None
        )
        .valid
    );
    let bad_tape = json::build(
        br#"{"score":150,"label":"yes"}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    assert!(!validate_tape(&col_schema, &bad_tape, &opts, &mut sc, None).valid);
}

#[test]
fn subsumption_zero_fp_witness_verification_across_domains() {
    let sub_opts = SubsumptionOptions::default();

    // Numeric bounds + multipleOf
    let n1 = load_js(br#"{"type":"integer","minimum":0,"maximum":20,"multipleOf":4}"#);
    let n2 = load_js(br#"{"type":"integer","minimum":0,"maximum":20,"multipleOf":2}"#);
    assert_eq!(is_subschema(&n1, &n2, &sub_opts), SubsumptionVerdict::Yes);
    assert_subschema_no_verified(&n2, &n1, false);

    // Regex containment
    let r1 = load_js(br#"{"type":"string","pattern":"^[a-z]+$"}"#);
    let r2 = load_js(br#"{"type":"string","pattern":"^[a-z0-9]+$"}"#);
    assert_eq!(is_subschema(&r1, &r2, &sub_opts), SubsumptionVerdict::Yes);
    assert_subschema_no_verified(&r2, &r1, false);

    // Object properties & required
    let o1 = load_js(br#"{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"],"additionalProperties":false}"#);
    let o2 = load_js(br#"{"type":"object","properties":{"a":{"type":"number"},"b":{"type":"string"}},"required":["a"]}"#);
    assert_eq!(is_subschema(&o1, &o2, &sub_opts), SubsumptionVerdict::Yes);
    assert_subschema_no_verified(&o2, &o1, false);

    // Array items & bounds
    let a1 = load_js(
        br#"{"type":"array","items":{"type":"integer","minimum":1},"minItems":2,"maxItems":4}"#,
    );
    let a2 = load_js(br#"{"type":"array","items":{"type":"number"},"minItems":1}"#);
    assert_eq!(is_subschema(&a1, &a2, &sub_opts), SubsumptionVerdict::Yes);
    assert_subschema_no_verified(&a2, &a1, false);

    // Recursive $ref schemas
    let rec1 = load_js(
        br##"{
            "$defs": { "node": { "type":"object", "properties": { "v":{"type":"integer"}, "next":{"$ref":"#/$defs/node"} }, "required":["v"], "additionalProperties":false } },
            "$ref": "#/$defs/node"
        }"##,
    );
    let rec2 = load_js(
        br##"{
            "$defs": { "node": { "type":"object", "properties": { "v":{"type":"number"}, "next":{"$ref":"#/$defs/node"} }, "required":["v"] } },
            "$ref": "#/$defs/node"
        }"##,
    );
    assert_eq!(
        is_subschema(&rec1, &rec2, &sub_opts),
        SubsumptionVerdict::Yes
    );
    assert_subschema_no_verified(&rec2, &rec1, false);

    // XSD 1.0 content model subsumption (CountingAutomaton)
    let x1 = load_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="doc"><xs:complexType><xs:sequence><xs:element name="a" type="xs:int" minOccurs="2" maxOccurs="3"/></xs:sequence></xs:complexType></xs:element></xs:schema>"#,
        SchemaDialect::Xsd10,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let x2 = load_schema(
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="doc"><xs:complexType><xs:sequence><xs:element name="a" type="xs:int" minOccurs="1" maxOccurs="5"/></xs:sequence></xs:complexType></xs:element></xs:schema>"#,
        SchemaDialect::Xsd10,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert_eq!(is_subschema(&x1, &x2, &sub_opts), SubsumptionVerdict::Yes);
    let xv = is_subschema(&x2, &x1, &sub_opts);
    assert!(!xv.is_yes(), "x2 is not a subschema of x1");
    if let SubsumptionVerdict::No(ce) = xv {
        let mut sc = ValidateScratch::new();
        let opts = ValidateOptions::default();
        assert!(validate_xml_bytes(&x2, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid);
        assert!(!validate_xml_bytes(&x1, ce.witness_json.as_bytes(), &opts, &mut sc, None).valid);
    }
}

#[test]
fn impact_analysis_and_phased_migration_planning() {
    let old_js = br#"{
        "title": "accounts",
        "type": "object",
        "properties": {
            "id": { "type": "integer" },
            "email": { "type": "string" }
        },
        "required": ["id"],
        "additionalProperties": false
    }"#;
    let compat_js = br#"{
        "title": "accounts",
        "type": "object",
        "properties": {
            "id": { "type": "integer" },
            "email": { "type": "string" },
            "nickname": { "type": "string" }
        },
        "required": ["id"],
        "additionalProperties": false
    }"#;
    let breaking_js = br#"{
        "title": "accounts",
        "type": "object",
        "properties": {
            "id": { "type": "integer" },
            "email": { "type": "string" },
            "org_id": { "type": "integer" }
        },
        "required": ["id", "org_id"]
    }"#;

    let rep_ok = impact_backward(&load_js(old_js), &load_js(compat_js));
    assert_eq!(rep_ok.verdict, CompatVerdict::Compatible);
    assert!(
        rep_ok
            .migration
            .safe_ddl
            .iter()
            .any(|s| s.contains("ADD COLUMN \"nickname\"") || s.contains("ADD COLUMN nickname")),
        "safe_ddl={:?}",
        rep_ok.migration.safe_ddl
    );

    let rep_brk = impact_backward(&load_js(old_js), &load_js(breaking_js));
    assert_eq!(rep_brk.verdict, CompatVerdict::Breaking);
    assert!(rep_brk.migration.requires_data_scan);
    assert!(!rep_brk.migration.phases.is_empty());

    let d_old = load_js(old_js);
    let d_new = load_js(breaking_js);
    let direct = analyze_impact(
        &d_old,
        &d_new,
        CompatMode::Full,
        &SubsumptionOptions::default(),
    );
    assert_eq!(direct.verdict, CompatVerdict::Breaking);
    let plan = plan_migration(&d_old, &d_new, &direct);
    assert!(plan.requires_data_scan);
}

#[test]
fn infer_one_pass_and_two_pass_guarantee_100_percent_validation() {
    let ndjson = concat!(
        r#"{"id":1,"status":"open","date":"2024-02-30","meta":{"k1":1,"k2":2}}"#,
        "\n",
        r#"{"id":2,"status":"closed","date":"2024-02-30","meta":{"k3":3,"k4":4}}"#,
        "\n",
        r#"{"id":3,"status":"open","date":"2024-05-01","meta":{"k5":5,"k6":6}}"#,
        "\n",
        r#"{"id":4,"status":"pending","date":"2024-05-02","meta":{"k7":7,"k8":8}}"#,
        "\n",
        r#"{"id":5,"status":"open","date":"2024-05-03","extra":true}"#,
        "\n",
    );
    let vopts = ValidateOptions::default();
    let doc2 = {
        let mut inf = SchemaInferrer::new(InferOptions::default());
        let lines: Vec<&[u8]> = ndjson.lines().map(str::as_bytes).collect();
        for &l in &lines {
            inf.observe_json(l).unwrap();
        }
        inf.finish_two_pass_json(&lines, &vopts)
            .expect("two-pass ndjson infer")
    };
    let mut sc = ValidateScratch::new();
    for line in ndjson.lines() {
        let rep = validate_json_bytes(&doc2, line.as_bytes(), &vopts, &mut sc, None);
        assert!(
            rep.valid,
            "2-pass record failed validation: {line} -> {:?}",
            rep.details
        );
    }

    // Single JSON two-pass + SchemaInferrer::finish_two_pass_json
    let single = br#"{"when":"2024-02-30","score":42,"tags":["a","b"]}"#;
    let sdoc = {
        let mut inf = SchemaInferrer::new(InferOptions::default());
        inf.observe_json(single).unwrap();
        inf.finish_two_pass_json(&[single], &vopts).unwrap()
    };
    assert!(validate_json_bytes(&sdoc, single, &vopts, &mut sc, None).valid);

    let recs: &[&[u8]] = &[
        br#"{"kind":"a","v":1}"#,
        br#"{"kind":"a","v":2}"#,
        br#"{"kind":"b","w":"x"}"#,
        br#"{"kind":"b","w":"y"}"#,
        br#"{"kind":"a","v":3,"extra":"surprise"}"#,
    ];
    let mut inf = SchemaInferrer::new(InferOptions::default());
    for r in recs {
        inf.observe_json(r).unwrap();
    }
    let two = inf.finish_two_pass_json(recs, &vopts).unwrap();
    for r in recs {
        assert!(
            validate_json_bytes(&two, r, &vopts, &mut sc, None).valid,
            "finish_two_pass_json failed for {}",
            String::from_utf8_lossy(r)
        );
    }

    // 1-pass convenience
    assert!({
        let mut inf = SchemaInferrer::new(InferOptions::default());
        inf.observe_json(br#"{"ok":true}"#).unwrap();
        inf.finish().unwrap().compiled
    });
}

#[test]
fn codegen_all_five_targets_and_recursive_cycle_boxing() {
    let rec_schema = load_js(
        br##"{
            "title": "TreeNode",
            "type": "object",
            "properties": {
                "label": { "type": "string" },
                "count": { "type": "integer" },
                "next": { "$ref": "#" }
            },
            "required": ["label"]
        }"##,
    );

    let mut opts = CodegenOptions::default();
    opts.root_name = "TreeNode".into();
    opts.rust_serde = true;

    let rust = codegen::emit(&rec_schema, CodegenTarget::Rust, &opts).unwrap();
    assert!(rust.contains("pub struct TreeNode"), "{rust}");
    assert!(
        rust.contains("Box<TreeNode>"),
        "cycle must be boxed: {rust}"
    );
    assert!(rust.contains("Serialize"), "{rust}");

    let ts = codegen::emit(&rec_schema, CodegenTarget::TypeScript, &opts).unwrap();
    assert!(ts.contains("export interface TreeNode"), "{ts}");

    let py_dc = codegen::emit(&rec_schema, CodegenTarget::Python, &opts).unwrap();
    assert!(py_dc.contains("@dataclass"), "{py_dc}");
    assert!(py_dc.contains("class TreeNode"), "{py_dc}");

    opts.python_style = PythonStyle::TypedDict;
    let py_td = codegen::emit(&rec_schema, CodegenTarget::Python, &opts).unwrap();
    assert!(py_td.contains("TypedDict"), "{py_td}");

    let sql = codegen::emit(&rec_schema, CodegenTarget::SqlDdl, &opts).unwrap();
    assert!(sql.contains("CREATE TABLE"), "{sql}");

    let js_out = codegen::emit(&rec_schema, CodegenTarget::JsonSchema202012, &opts).unwrap();
    let reparsed = load_js(js_out.as_bytes());
    assert!(check_js(&reparsed, br#"{"label":"root","count":1}"#));
}

#[test]
fn cli_check_schema_and_schema_subcommands_smoke() {
    let dir = TempDir::new("cli");
    let sp = dir.write_s(
        "user.schema.json",
        br#"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
                "id": { "type": "integer", "minimum": 1 },
                "name": { "type": "string", "minLength": 1 }
            },
            "required": ["id", "name"],
            "additionalProperties": false
        }"#,
    );
    let schema_v2_ok = dir.write_s(
        "user_v2_ok.schema.json",
        br#"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
                "id": { "type": "integer", "minimum": 1 },
                "name": { "type": "string", "minLength": 1 },
                "nick": { "type": "string" }
            },
            "required": ["id", "name"]
        }"#,
    );
    let schema_v2_brk = dir.write_s(
        "user_v2_brk.schema.json",
        br#"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
                "id": { "type": "integer", "minimum": 100 },
                "name": { "type": "string", "minLength": 1 },
                "org_id": { "type": "integer" }
            },
            "required": ["id", "name", "org_id"]
        }"#,
    );
    let gj = dir.write_s("good.json", br#"{"id":1,"name":"ada"}"#);
    let bad_json = dir.write_s("bad.json", br#"{"id":0,"name":""}"#);
    let gnd = dir.write_s(
        "good.ndjson",
        b"{\"id\":1,\"name\":\"a\"}\n{\"id\":2,\"name\":\"b\"}\n",
    );
    let bad_ndjson = dir.write_s(
        "bad.ndjson",
        b"{\"id\":1,\"name\":\"a\"}\n{\"id\":-5,\"name\":\"b\"}\n",
    );
    let good_yaml = dir.write_s("good.yaml", b"id: 7\nname: grace\n");
    let good_csv = dir.write_s("good.csv", b"id,name\n1,ada\n2,bob\n");
    let xsd = dir.write_s(
        "note.xsd",
        br#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="note" type="xs:string"/></xs:schema>"#,
    );
    let good_xml = dir.write_s("note.xml", b"<note>hello</note>");
    let ddl = dir.write_s(
        "t.sql",
        b"CREATE TABLE t (id BIGINT NOT NULL, name TEXT NOT NULL);",
    );
    let bad_schema = dir.write_s("broken.schema.json", b"{not valid json");

    // help schema & help validate
    cli_ok_contains(&["help", "schema"], None, &["stury schema"]);
    cli_ok_contains(&["help", "validate"], None, &["--schema"]);

    // validate --schema across JSON, NDJSON, YAML, CSV, XML, SQL DDL
    cli_exit_cases(&[
        (&["validate", "--schema", &sp, &gj], None, 0),
        (&["validate", "--schema", &sp, &gnd], None, 0),
        (&["validate", "--schema", &sp, &good_yaml], None, 0),
        (&["validate", "--schema", &sp, &good_csv], None, 0),
        (&["validate", "--schema", &xsd, &good_xml], None, 0),
        (&["validate", "--schema", &ddl, &gj], None, 0),
        (&["validate", "--schema", &bad_schema, &gj], None, 2),
    ]);

    // validation failures -> exit 1 (text & json)
    assert!(!cli_err_code(&["validate", "--schema", &sp, &bad_json], None, 1).is_empty());

    let fail_val = cli_json_expect(
        &["validate", "--schema", &sp, "--to", "json", &bad_ndjson],
        None,
        1,
    );
    assert!(!jbool(&fail_val, "valid"));
    assert_eq!(ju64(&fail_val, "files_checked"), 1);
    assert!(ju64(&fail_val, "error_count") >= 1);
    let fail_errs = jlist(&fail_val, "errors");
    assert_eq!(ju64(&fail_errs[0], "record"), 2);

    // schema infer (--two-pass, --dialect, --out)
    let inferred_s = dir.path_s("out.schema.json");
    cli_exit_cases(&[
        (
            &[
                "schema",
                "infer",
                "--two-pass",
                "--dialect",
                "json-schema",
                "-o",
                &inferred_s,
                &gnd,
            ],
            None,
            0,
        ),
        (&["validate", "--schema", &inferred_s, &gnd], None, 0),
    ]);
    cli_ok_contains(
        &["schema", "infer", "--dialect", "sql-ddl", &gnd],
        None,
        &["CREATE TABLE"],
    );

    // schema impact (compatible -> 0, breaking -> 1, --format json)
    cli_ok_raw(
        &["schema", "impact", &sp, &schema_v2_ok, "--mode", "backward"],
        None,
    );

    let imp_val = cli_json_expect(
        &[
            "schema",
            "impact",
            &sp,
            &schema_v2_brk,
            "--mode",
            "backward",
            "--to",
            "json",
        ],
        None,
        1,
    );
    assert_eq!(jstr(&imp_val, "mode"), "backward");
    assert_eq!(jstr(&imp_val, "verdict"), "breaking");
    assert!(jbool(&imp_val, "requires_data_scan"));
    assert!(!jlist(&imp_val, "findings").is_empty());

    // schema migrate (--table + text/--to json)
    cli_ok_contains(
        &["schema", "migrate", &sp, &schema_v2_brk, "--table", "users"],
        None,
        &["users"],
    );
    let mig_val = cli_json(
        &[
            "schema",
            "migrate",
            &sp,
            &schema_v2_ok,
            "--table",
            "users",
            "--to",
            "json",
        ],
        None,
    );
    assert_eq!(jstr(&mig_val, "verdict"), "compatible");
    assert!(!jbool(&mig_val, "requires_data_scan"));
    let safe_ddl = jlist(&mig_val, "safe_ddl");
    assert!(
        safe_ddl.iter().any(|v| {
            matches!(v, ScalarValue::Utf8(s) if s.contains("ADD COLUMN \"nick\"") || s.contains("ADD COLUMN nick"))
        }),
        "safe_ddl={safe_ddl:?}"
    );

    // schema codegen (all 5 targets)
    cli_ok_contains(
        &[
            "schema", "codegen", &sp, "--target", "rust", "--name", "User", "--serde",
        ],
        None,
        &["pub struct User", "Serialize"],
    );
    cli_ok_contains(
        &[
            "schema",
            "codegen",
            &sp,
            "--target",
            "typescript",
            "--name",
            "User",
        ],
        None,
        &["interface User"],
    );
    cli_ok_contains(
        &[
            "schema",
            "codegen",
            &sp,
            "--target",
            "python",
            "--name",
            "User",
            "--python-style",
            "typeddict",
        ],
        None,
        &["TypedDict"],
    );
    cli_ok_contains(
        &[
            "schema", "codegen", &sp, "--target", "sql", "--name", "User",
        ],
        None,
        &["CREATE TABLE"],
    );

    let cg_val = cli_json(&["schema", "codegen", &sp, "--target", "json-schema"], None);
    assert!(jstr(&cg_val, "$schema").contains("json-schema.org"));
}

#[test]
fn cli_fs_resolver_external_ref_and_security_guards() {
    let root = TempDir::new("fsres");

    let outside = root.write("outside.json", br#"{"type":"string"}"#);
    root.write("schemas/common.json", br#"{"type":"integer","minimum":10}"#);
    root.write(
        "schemas/sub/leaf.json",
        br#"{"type":"string","minLength":3}"#,
    );
    let valid_ref_s = root.write_s(
        "schemas/main.schema.json",
        br#"{
            "type": "object",
            "properties": {
                "n": { "$ref": "common.json" },
                "s": { "$ref": "sub/leaf.json" }
            },
            "required": ["n", "s"]
        }"#,
    );

    let good_s = root.write_s("good.json", br#"{"n":15,"s":"abc"}"#);
    let bad_s = root.write_s("bad.json", br#"{"n":5,"s":"ab"}"#);

    cli_ok_raw(&["validate", "--schema", &valid_ref_s, &good_s], None);
    let bad_val = cli_json_expect(
        &["validate", "--schema", &valid_ref_s, "--to", "json", &bad_s],
        None,
        1,
    );
    assert!(!jbool(&bad_val, "valid"));
    assert_eq!(ju64(&bad_val, "error_count"), 2);

    // Reject file:// URI, ../ traversal, and absolute path $ref.
    let file_uri_s = root.write_s(
        "schemas/file_uri.schema.json",
        br#"{"$ref":"file:///etc/passwd"}"#,
    );
    let trav_s = root.write_s("schemas/trav.schema.json", br#"{"$ref":"../outside.json"}"#);
    let abs_ref = format!(r#"{{"$ref":"{}"}}"#, outside.to_str().unwrap());
    let abs_s = root.write_s("schemas/abs.schema.json", abs_ref.as_bytes());
    cli_exit_cases(&[
        (&["validate", "--schema", &file_uri_s, &good_s], None, 2),
        (&["validate", "--schema", &trav_s, &good_s], None, 2),
        (&["validate", "--schema", &abs_s, &good_s], None, 2),
    ]);

    // Reject symlink escaping schema directory
    #[cfg(unix)]
    {
        let escape_link = root.path("schemas/escape.json");
        std::os::unix::fs::symlink(&outside, &escape_link).expect("create symlink");
        let sym_s = root.write_s("schemas/sym.schema.json", br#"{"$ref":"escape.json"}"#);
        cli_expect_raw(&["validate", "--schema", &sym_s, &good_s], None, 2);
    }

    // Cumulative resolved bytes capped by --max-memory across multiple $refs
    let pad = " ".repeat(200);
    let p1 = format!(r#"{{"type":"integer","description":"{pad}"}}"#);
    let p2 = format!(r#"{{"type":"string","description":"{pad}"}}"#);
    root.write("schemas/big1.json", p1.as_bytes());
    root.write("schemas/big2.json", p2.as_bytes());
    let multi_ref_s = root.write_s(
        "schemas/multi_ref.schema.json",
        br#"{"type":"object","properties":{"a":{"$ref":"big1.json"},"b":{"$ref":"big2.json"}}}"#,
    );
    // Each ref file is ~235 bytes; cap of 350 allows schema + first ref, rejects cumulative second ref.
    cli_expect_raw(
        &[
            "validate",
            "--schema",
            &multi_ref_s,
            "--max-memory",
            "350",
            &good_s,
        ],
        None,
        2,
    );
}

#[test]
fn cli_schema_load_bounds_and_dialect_detection() {
    let dir = TempDir::new("bounds");
    let js = dir.write_s(
        "s.schema.json",
        br#"{"type":"object","properties":{"a":{"type":"integer"},"b":{"type":"string"}},"required":["a","b"]}"#,
    );
    let ddl = dir.write_s(
        "t.sql",
        b"CREATE TABLE t (id BIGINT NOT NULL, name TEXT NOT NULL, score INT NOT NULL);",
    );
    let good = dir.write_s(
        "good.json",
        br#"{"a":1,"b":"ok","id":1,"name":"x","score":2}"#,
    );
    // detect_dialect: multi-byte UTF-8 straddling byte 16 + tab/newline whitespace on extensionless DDL
    let utf8_ddl = dir.write_s(
        "ddl_noext_comment",
        "-- hello world ééé\nCREATE\tTABLE items (id BIGINT NOT NULL);\n".as_bytes(),
    );
    let nl_ddl = dir.write_s(
        "ddl_noext_nl",
        b"CREATE\nTABLE items (id BIGINT NOT NULL);\n",
    );
    let item = dir.write_s("item.json", br#"{"id":42}"#);

    cli_exit_cases(&[
        // Bounded schema file read enforces --max-memory
        (
            &["validate", "--schema", &js, "--max-memory", "16", &good],
            None,
            5,
        ),
        // --max-nodes wired to both JSON Schema and SQL DDL loaders
        (
            &["validate", "--schema", &js, "--max-nodes", "1", &good],
            None,
            2,
        ),
        (
            &["validate", "--schema", &ddl, "--max-nodes", "1", &good],
            None,
            2,
        ),
        (&["validate", "--schema", &utf8_ddl, &item], None, 0),
        (&["validate", "--schema", &nl_ddl, &item], None, 0),
    ]);
}

#[test]
fn cli_check_schema_piped_stdin_multifile_syntax_and_precedence() {
    let dir = TempDir::new("check_ext");
    let sp = dir.write_s(
        "s.schema.json",
        br#"{
            "type": "object",
            "properties": {
                "id": { "type": "integer", "minimum": 1 },
                "name": { "type": "string" }
            },
            "required": ["id", "name"]
        }"#,
    );
    let good = dir.write_s("good.json", br#"{"id":1,"name":"ada"}"#);
    let bad = dir.write_s("bad.json", br#"{"id":0,"name":"ada"}"#);

    // Piped stdin: valid and invalid
    cli_ok_raw(
        &["validate", "--schema", &sp],
        Some(br#"{"id":2,"name":"grace"}"#),
    );
    let sb_val = cli_json_expect(
        &["validate", "--schema", &sp, "--to", "json"],
        Some(br#"{"id":-1,"name":"grace"}"#),
        1,
    );
    assert!(!jbool(&sb_val, "valid"));
    assert_eq!(jstr(&jlist(&sb_val, "errors")[0], "file"), "<stdin>");

    // Multi-file validate --schema
    let mv = cli_json_expect(
        &["validate", "--schema", &sp, "--to", "json", &good, &bad],
        None,
        1,
    );
    assert!(!jbool(&mv, "valid"));
    assert_eq!(ju64(&mv, "files_checked"), 2);
    assert_eq!(ju64(&mv, "error_count"), 1);
    assert!(jstr(&jlist(&mv, "errors")[0], "file").ends_with("bad.json"));

    // Corrupt YAML, TOML, and CSV normalize to exit 1 + valid JSON syntax finding
    let bad_yaml = dir.write_s("bad.yaml", b"id: [unclosed\n");
    let bad_toml = dir.write_s("bad.toml", b"id = [unclosed\n");
    let bad_csv = dir.write_s("bad.csv", b"id,name\n\"unclosed,val\n");
    for corrupt in [&bad_yaml, &bad_toml, &bad_csv] {
        let v = cli_json_expect(
            &["validate", "--schema", &sp, "--to", "json", corrupt],
            None,
            1,
        );
        assert!(!jbool(&v, "valid"));
        let errs = jlist(&v, "errors");
        assert!(!errs.is_empty());
        assert_eq!(jstr(&errs[0], "rule"), "syntax");
    }

    // -n / --null-input rejected cleanly with exit 2 (never hangs)
    cli_exit_cases(&[
        (&["validate", "--schema", &sp, "-n"], None, 2),
        (&["validate", "--schema", &sp, "--null-input"], None, 2),
    ]);
}

#[test]
fn cli_schema_infer_two_pass_bounds_stdin_and_formats() {
    let dir = TempDir::new("infer_ext");

    // Piped stdin with --two-pass
    let stdin_schema_val = cli_json(
        &["schema", "infer", "--two-pass"],
        Some(br#"{"id":1,"tag":"ok"}"#),
    );
    assert!(jstr(&stdin_schema_val, "$schema").contains("json-schema.org"));

    // Non-JSON --two-pass (YAML and CSV)
    let yaml_f = dir.write_s("data.yaml", b"id: 1\nname: ada\n");
    let csv_f = dir.write_s("data.csv", b"id,name\n1,ada\n2,bob\n");
    let yaml_schema = dir.path_s("yaml.schema.json");
    let csv_schema = dir.path_s("csv.schema.json");
    // Corrupt YAML fails instead of silently swallowing errors
    let bad_yaml = dir.write_s("corrupt.yaml", b"id: [unclosed\n");
    // Cumulative --max-memory enforced across NDJSON lines in --two-pass mode
    let mut nd = String::new();
    for i in 0..20 {
        nd.push_str(&format!(r#"{{"id":{i},"payload":"0123456789abcdef"}}"#));
        nd.push('\n');
    }
    let nd_f = dir.write_s("many.ndjson", nd.as_bytes());
    // Each line is ~40 bytes, total ~800 bytes -> cap 150 must fail cumulatively.
    cli_exit_cases(&[
        (
            &[
                "schema",
                "infer",
                "--two-pass",
                "--max-depth",
                "32",
                "--max-steps",
                "50000",
                "-o",
                &yaml_schema,
                &yaml_f,
            ],
            None,
            0,
        ),
        (&["validate", "--schema", &yaml_schema, &yaml_f], None, 0),
        (
            &["schema", "infer", "--two-pass", "-o", &csv_schema, &csv_f],
            None,
            0,
        ),
        (&["validate", "--schema", &csv_schema, &csv_f], None, 0),
        (&["schema", "infer", "--two-pass", &bad_yaml], None, 5),
        (
            &[
                "schema",
                "infer",
                "--two-pass",
                "--max-memory",
                "150",
                &nd_f,
            ],
            None,
            5,
        ),
    ]);
}

#[test]
fn cli_schema_impact_cross_dir_refs_modes_and_migrate() {
    let dir = TempDir::new("impact_ext");
    let main_ref =
        br#"{"type":"object","properties":{"n":{"$ref":"common.json"}},"required":["n"]}"#;
    let v1_a = dir.write_s("v1/a.json", main_ref);
    dir.write("v1/common.json", br#"{"type":"integer","minimum":10}"#);
    let v2_ok_a = dir.write_s("v2_ok/a.json", main_ref);
    dir.write("v2_ok/common.json", br#"{"type":"integer","minimum":1}"#);
    let v2_brk_a = dir.write_s("v2_brk/a.json", main_ref);
    dir.write("v2_brk/common.json", br#"{"type":"integer","minimum":100}"#);

    // Cross-directory relative $ref: v1 -> v2_ok is backward compatible
    let ok_val = cli_json(
        &[
            "schema", "impact", &v1_a, &v2_ok_a, "--mode", "backward", "--to", "json",
        ],
        None,
    );
    assert_eq!(jstr(&ok_val, "verdict"), "compatible");

    // Cross-directory relative $ref: v1 -> v2_brk is breaking (would wrongly pass if resolved against v1)
    let brk_val = cli_json_expect(
        &[
            "schema", "impact", &v1_a, &v2_brk_a, "--mode", "backward", "--to", "json",
        ],
        None,
        1,
    );
    assert_eq!(jstr(&brk_val, "verdict"), "breaking");
    assert!(!jlist(&brk_val, "findings").is_empty());

    // --mode forward (v1 -> v2_brk is forward-compatible because L(v2_brk) ⊆ L(v1); v1 -> v2_ok is breaking)
    let fwd_ok_v = cli_json(
        &[
            "schema", "impact", &v1_a, &v2_brk_a, "--mode", "forward", "--to", "json",
        ],
        None,
    );
    assert_eq!(jstr(&fwd_ok_v, "mode"), "forward");
    assert_eq!(jstr(&fwd_ok_v, "verdict"), "compatible");

    assert_eq!(
        jstr(
            &cli_json_expect(
                &[
                    "schema", "impact", &v1_a, &v2_ok_a, "--mode", "forward", "--to", "json",
                ],
                None,
                1
            ),
            "verdict"
        ),
        "breaking"
    );

    // --mode full (both directions checked)
    let full_v = cli_json_expect(
        &[
            "schema", "impact", &v1_a, &v2_ok_a, "--mode", "full", "--to", "json",
        ],
        None,
        1,
    );
    assert_eq!(jstr(&full_v, "mode"), "full");
    assert_eq!(jstr(&full_v, "verdict"), "breaking");

    // migrate breaking JSON phases & no-op text output
    let old_m = dir.write_s(
        "old_m.json",
        br#"{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]}"#,
    );
    let new_m = dir.write_s(
        "new_m.json",
        br#"{"type":"object","properties":{"id":{"type":"integer"},"org":{"type":"integer"}},"required":["id","org"]}"#,
    );
    let mv = cli_json(
        &[
            "schema", "migrate", &old_m, &new_m, "--table", "items", "--to", "json",
        ],
        None,
    );
    assert_eq!(jstr(&mv, "verdict"), "breaking");
    assert!(jbool(&mv, "requires_data_scan"));
    let phases = jlist(&mv, "phases");
    assert!(!phases.is_empty());
    assert_eq!(ju64(&phases[0], "phase"), 1);
    assert!(!jlist(&phases[0], "sql").is_empty());

    assert_eq!(
        cli_ok(&["schema", "migrate", &old_m, &old_m], None),
        "-- No migration statements required.\n"
    );
}

#[test]
fn cli_schema_invalid_flags_arity_and_help() {
    let dir = TempDir::new("flags");
    let sp = dir.write_s("s.json", br#"{"type":"object"}"#);

    // Per-subcommand invalid flags and arity errors all exit 2
    cli_exit_cases(&[
        (
            &["schema", "migrate", &sp, &sp, "--mode", "forward"],
            None,
            2,
        ),
        (&["schema", "infer", &sp, "--mode", "backward"], None, 2),
        (&["schema", "infer", &sp, "--target", "rust"], None, 2),
        (&["schema", "infer", &sp, "--serde"], None, 2),
        (&["schema", "infer", &sp, "--format", "json"], None, 2),
        (&["schema", "impact", &sp, &sp, "--two-pass"], None, 2),
        (
            &["schema", "impact", &sp, &sp, "--dialect", "sql-ddl"],
            None,
            2,
        ),
        (&["schema", "impact", &sp, &sp, "--table", "t"], None, 2),
        (&["schema", "impact", &sp, &sp, "--name", "N"], None, 2),
        (&["schema", "impact", &sp, &sp, "--serde"], None, 2),
        (
            &[
                "schema", "codegen", &sp, "--target", "rust", "--format", "json",
            ],
            None,
            2,
        ),
        (
            &[
                "schema", "codegen", &sp, "--target", "rust", "--mode", "backward",
            ],
            None,
            2,
        ),
        (
            &["schema", "codegen", &sp, "--target", "rust", "--two-pass"],
            None,
            2,
        ),
        (&["schema", "impact", &sp], None, 2),
        (&["schema", "migrate", &sp], None, 2),
        (&["schema", "codegen"], None, 2),
        (
            &["schema", "codegen", &sp, &sp, "--target", "rust"],
            None,
            2,
        ),
        (&["schema", "codegen", &sp], None, 2),
    ]);

    // Help text accuracy
    cli_ok_contains(
        &["help", "schema"],
        None,
        &["--serde", "-o", "--table", "--max-nodes", "migrate", "5"],
    );
    cli_ok_contains(
        &["help", "validate"],
        None,
        &["--max-nodes", "--schema", "EXIT CODES"],
    );
}

#[test]
fn json_schema_test_suite_conformance() {
    use std::borrow::Cow;
    use std::path::Path;
    use stury::ops::schema::SchemaResolver;

    struct SuiteResolver {
        remotes_root: PathBuf,
        meta_root: PathBuf,
    }

    impl SchemaResolver for SuiteResolver {
        fn resolve(&self, uri: &str) -> Option<Cow<'_, [u8]>> {
            let trimmed = uri.split('#').next().unwrap_or(uri);
            if let Some(rel) = trimmed.strip_prefix("http://localhost:1234/") {
                if rel.is_empty() || rel.starts_with('/') || rel.contains("..") {
                    return None;
                }
                let p = self.remotes_root.join(rel);
                return fs::read(p).ok().map(Cow::Owned);
            }
            let rest = trimmed
                .strip_prefix("https://json-schema.org/")
                .or_else(|| trimmed.strip_prefix("http://json-schema.org/"))?;
            let rel_path = match rest {
                "draft-04/schema" => "draft4/schema.json".to_owned(),
                "draft-06/schema" => "draft6/schema.json".to_owned(),
                "draft-07/schema" => "draft7/schema.json".to_owned(),
                "draft/2019-09/schema" => "draft2019-09/schema.json".to_owned(),
                "draft/2020-12/schema" => "draft2020-12/schema.json".to_owned(),
                _ if rest.starts_with("draft/2019-09/meta/") => {
                    let name = rest.strip_prefix("draft/2019-09/meta/").unwrap();
                    format!("draft2019-09/meta/{name}.json")
                }
                _ if rest.starts_with("draft/2020-12/meta/") => {
                    let name = rest.strip_prefix("draft/2020-12/meta/").unwrap();
                    format!("draft2020-12/meta/{name}.json")
                }
                _ => return None,
            };
            fs::read(self.meta_root.join(rel_path)).ok().map(Cow::Owned)
        }
    }

    fn collect_json_files(dir: &Path, out: &mut Vec<PathBuf>) {
        let mut entries: Vec<_> = fs::read_dir(dir)
            .expect("read schema suite dir")
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for p in entries {
            if p.is_dir() {
                collect_json_files(&p, out);
            } else if p.extension().and_then(|e| e.to_str()) == Some("json") {
                out.push(p);
            }
        }
    }

    fn slice_subnode_json<'a>(
        raw: &'a [u8],
        tape: &stury::model::TreeTape<'_>,
        idx: usize,
    ) -> &'a [u8] {
        let n = tape.nodes()[idx];
        match n.kind() {
            Some(stury::model::NodeKind::Null) => b"null",
            Some(stury::model::NodeKind::True) => b"true",
            Some(stury::model::NodeKind::False) => b"false",
            Some(stury::model::NodeKind::String) => {
                let start = (n.lo() as usize) - 1;
                let end = (n.lo() as usize) + (n.n() as usize) + 1;
                &raw[start..end]
            }
            Some(stury::model::NodeKind::Number) => {
                let start = n.lo() as usize;
                let end = start + (n.n() as usize);
                &raw[start..end]
            }
            Some(stury::model::NodeKind::Object | stury::model::NodeKind::Array) => {
                let start = n.lo() as usize;
                let mut vs = stury::model::ValidateSink;
                let opts = json::ParseOptions {
                    allow_trailing: true,
                    ..json::ParseOptions::default()
                };
                let len = json::parse(&raw[start..], &mut vs, opts).expect("slice container value")
                    as usize;
                &raw[start..start + len]
            }
            other => panic!("unexpected JSON node kind {other:?}"),
        }
    }

    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    let suite_root = manifest.join("tests/fixtures/JSON-Schema-Test-Suite/tests");
    let resolver = SuiteResolver {
        remotes_root: manifest.join("tests/fixtures/JSON-Schema-Test-Suite/remotes"),
        meta_root: manifest.join("tests/fixtures/schema-meta"),
    };
    assert!(suite_root.exists(), "missing JSON-Schema-Test-Suite");

    // Official JSON-Schema-Test-Suite measured conformance across ALL 5 drafts (100.0% required = 4,941 / 4,941):
    //   draft4:       required  616/ 616 (100.0%), optional  95/102, format 288/294
    //   draft6:       required  839/ 839 (100.0%), optional 101/108, format 392/417
    //   draft7:       required  927/ 927 (100.0%), optional 109/120, format 721/830
    //   draft2019-09: required 1259/1259 (100.0%), optional 139/160, format 798/910
    //   draft2020-12: required 1300/1300 (100.0%), optional 143/164, format 798/910
    let drafts = [
        (
            "draft4",
            SchemaDialect::JsonDraft04,
            616usize,
            616usize,
            95usize,
            288usize,
        ),
        ("draft6", SchemaDialect::JsonDraft06, 839, 839, 101, 392),
        ("draft7", SchemaDialect::JsonDraft07, 927, 927, 109, 721),
        (
            "draft2019-09",
            SchemaDialect::JsonDraft201909,
            1259,
            1259,
            139,
            798,
        ),
        (
            "draft2020-12",
            SchemaDialect::JsonDraft202012,
            1300,
            1300,
            143,
            798,
        ),
    ];

    let mut sc = ValidateScratch::new();
    let vopts = ValidateOptions::default();

    for (dir_name, dialect, min_req_pass, expected_req_total, min_opt_pass, min_fmt_pass) in drafts
    {
        let draft_dir = suite_root.join(dir_name);
        let mut files = Vec::new();
        collect_json_files(&draft_dir, &mut files);
        assert!(!files.is_empty(), "empty draft dir {dir_name}");

        let (mut req_pass, mut req_total, mut req_compile_err) = (0usize, 0usize, 0usize);
        let (mut opt_pass, mut opt_total, mut opt_compile_err) = (0usize, 0usize, 0usize);
        let (mut fmt_pass, mut fmt_total, mut fmt_compile_err) = (0usize, 0usize, 0usize);
        let mut req_failures = Vec::new();

        for fpath in &files {
            let rel = fpath
                .strip_prefix(&draft_dir)
                .unwrap()
                .to_string_lossy()
                .replace('\\', "/");
            let is_fmt = rel.starts_with("optional/format/");
            let is_opt = rel.starts_with("optional/") && !is_fmt;

            let raw = fs::read(fpath).expect("read test file");
            let tape = json::build(&raw, stury::formats::json::ParseOptions::default())
                .expect("parse test suite JSON");
            let nodes = tape.nodes();
            // Root is an array of test-group objects.
            let mut gi = 1usize;
            while gi < nodes.len() {
                let g_end = tape.next_sibling(gi);
                let mut schema_idx = None;
                let mut tests_idx = None;
                let mut group_desc = String::new();
                let mut fi = gi + 1;
                while fi < g_end {
                    let key_bytes = tape.raw_bytes(nodes[fi]).unwrap_or(b"");
                    let val_idx = fi + 1;
                    match key_bytes {
                        b"schema" => schema_idx = Some(val_idx),
                        b"tests" => tests_idx = Some(val_idx),
                        b"description" => {
                            if let Some(b) = tape.raw_bytes(nodes[val_idx]) {
                                group_desc = String::from_utf8_lossy(b).into_owned();
                            }
                        }
                        _ => {}
                    }
                    fi = tape.next_sibling(val_idx);
                }

                let (Some(s_idx), Some(t_idx)) = (schema_idx, tests_idx) else {
                    gi = g_end;
                    continue;
                };
                let schema_bytes = slice_subnode_json(&raw, &tape, s_idx);
                #[allow(clippy::field_reassign_with_default)]
                let load_opts = {
                    let mut opts = SchemaLoadOptions::default();
                    opts.dialect = Some(dialect);
                    opts.assert_format = if is_fmt { Some(true) } else { None };
                    opts
                };
                let loaded = load_schema(schema_bytes, dialect, &load_opts, &resolver);

                let t_end = tape.next_sibling(t_idx);
                let mut ti = t_idx + 1;
                let mut group_cases = 0usize;
                while ti < t_end {
                    let c_end = tape.next_sibling(ti);
                    let mut data_idx = None;
                    let mut valid_expected = None;
                    let mut case_desc = String::new();
                    let mut cfi = ti + 1;
                    while cfi < c_end {
                        let k = tape.raw_bytes(nodes[cfi]).unwrap_or(b"");
                        let vi = cfi + 1;
                        match k {
                            b"data" => data_idx = Some(vi),
                            b"valid" => {
                                valid_expected = match nodes[vi].kind() {
                                    Some(stury::model::NodeKind::True) => Some(true),
                                    Some(stury::model::NodeKind::False) => Some(false),
                                    _ => None,
                                };
                            }
                            b"description" => {
                                if let Some(b) = tape.raw_bytes(nodes[vi]) {
                                    case_desc = String::from_utf8_lossy(b).into_owned();
                                }
                            }
                            _ => {}
                        }
                        cfi = tape.next_sibling(vi);
                    }

                    if let (Some(d_idx), Some(expected)) = (data_idx, valid_expected) {
                        group_cases += 1;
                        let (pass_cnt, tot_cnt) = if is_fmt {
                            (&mut fmt_pass, &mut fmt_total)
                        } else if is_opt {
                            (&mut opt_pass, &mut opt_total)
                        } else {
                            (&mut req_pass, &mut req_total)
                        };
                        *tot_cnt += 1;
                        if let Ok(ref doc) = loaded {
                            let data_bytes = slice_subnode_json(&raw, &tape, d_idx);
                            let res = validate_json_bytes(doc, data_bytes, &vopts, &mut sc, None);
                            if res.valid == expected {
                                *pass_cnt += 1;
                            } else if !is_opt && !is_fmt && req_failures.len() < 40 {
                                req_failures.push(format!(
                                    "{dir_name}/{rel} :: {group_desc} :: {case_desc} (expected={expected}, got={})",
                                    res.valid
                                ));
                            }
                        }
                    }
                    ti = c_end;
                }
                if let Err(err) = loaded {
                    if is_fmt {
                        fmt_compile_err += group_cases;
                    } else if is_opt {
                        opt_compile_err += group_cases;
                    } else {
                        req_compile_err += group_cases;
                        if req_failures.len() < 40 {
                            req_failures.push(format!(
                                "{dir_name}/{rel} :: {group_desc} :: COMPILE_ERR({err})"
                            ));
                        }
                    }
                }
                gi = g_end;
            }
        }
        assert_eq!(
            req_total, expected_req_total,
            "[{dir_name}] unexpected required case count"
        );
        assert_eq!(
            req_compile_err,
            0,
            "[{dir_name}] required schemas failed to compile:\n  {}",
            req_failures.join("\n  ")
        );
        assert!(
            req_pass >= min_req_pass,
            "[{dir_name}] required conformance regression: {req_pass}/{req_total} < {min_req_pass}:\n  {}",
            req_failures.join("\n  ")
        );
        assert!(
            opt_pass >= min_opt_pass,
            "[{dir_name}] optional conformance regression: {opt_pass}/{opt_total} < {min_opt_pass} (compile_err={opt_compile_err})"
        );
        assert!(
            fmt_pass >= min_fmt_pass,
            "[{dir_name}] format conformance regression: {fmt_pass}/{fmt_total} < {min_fmt_pass} (compile_err={fmt_compile_err})"
        );
    }
}

#[test]
fn schema_impact_numeric_rule_labels_and_codegen_hygiene() {
    use stury::ops::schema::codegen::{self, CodegenOptions, CodegenTarget};

    // 1. Integer minimum/maximum/multipleOf tightening reports exact rule name.
    assert_breaking_rule(
        br#"{"type":"object","properties":{"id":{"type":"integer","minimum":0}}}"#,
        br#"{"type":"object","properties":{"id":{"type":"integer","minimum":1}}}"#,
        "minimum",
        Some("0"),
    );
    assert_breaking_rule(
        br#"{"type":"object","properties":{"id":{"type":"integer","maximum":10}}}"#,
        br#"{"type":"object","properties":{"id":{"type":"integer","maximum":5}}}"#,
        "maximum",
        None,
    );
    assert_breaking_rule(
        br#"{"type":"object","properties":{"n":{"type":"integer","multipleOf":2}}}"#,
        br#"{"type":"object","properties":{"n":{"type":"integer","multipleOf":4}}}"#,
        "multipleOf",
        None,
    );

    // 2. Rust codegen omits unused std/alloc imports on simple structs.
    let simple = load_js(br#"{"type":"object","properties":{"id":{"type":"integer"},"ok":{"type":"boolean"}},"required":["id","ok"],"additionalProperties":false}"#);
    let rs_std = codegen::emit(&simple, CodegenTarget::Rust, &CodegenOptions::default()).unwrap();
    assert!(
        !rs_std.contains("BTreeMap"),
        "unexpected unused BTreeMap import:\n{rs_std}"
    );

    let mut nostd_opts = CodegenOptions::default();
    nostd_opts.rust_no_std = true;
    nostd_opts.rust_serde = false;
    let rs_nostd = codegen::emit(&simple, CodegenTarget::Rust, &nostd_opts).unwrap();
    assert!(
        !rs_nostd.contains("extern crate alloc")
            && !rs_nostd.contains("alloc::boxed::Box")
            && !rs_nostd.contains("alloc::collections::BTreeMap")
            && !rs_nostd.contains("alloc::vec::Vec"),
        "unexpected unused alloc imports:\n{rs_nostd}"
    );

    // 3. TypeScript codegen widens index signature over fixed and optional fields to avoid TS2411.
    let open = load_js(
        br#"{"type":"object","properties":{"id":{"type":"integer"},"tag":{"type":"string"}},"required":["id"],"additionalProperties":{"type":"string"}}"#,
    );
    let ts = codegen::emit(&open, CodegenTarget::TypeScript, &CodegenOptions::default()).unwrap();
    assert!(
        ts.contains("[key: string]: string | number | undefined;"),
        "expected TS2411-safe index signature:\n{ts}"
    );
}

#[test]
fn proto_and_avro_schema_doc_impact_and_convert_roundtrips() {
    // 1. Protobuf schema impact: narrowing int64 -> int32 and removing enum symbol produce counterexamples.
    let old_proto = br#"
        syntax = "proto2";
        enum Status {
            OK = 0;
            PENDING = 1;
            CANCELLED = 2;
        }
        message Order {
            required int64 id = 1;
            optional int64 count = 2;
            optional Status status = 3;
        }
    "#;
    let new_proto_breaking = br#"
        syntax = "proto2";
        enum Status {
            OK = 0;
            PENDING = 1;
        }
        message Order {
            required int64 id = 1;
            optional int32 count = 2;
            optional Status status = 3;
            required string currency = 4;
        }
    "#;
    let old_pdoc = load_schema(
        old_proto,
        SchemaDialect::Proto,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load old proto");
    let new_pdoc = load_schema(
        new_proto_breaking,
        SchemaDialect::Proto,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load new proto");
    assert_eq!(old_pdoc.dialect, SchemaDialect::Proto);
    let rep_p = impact_backward(&old_pdoc, &new_pdoc);
    assert_eq!(rep_p.verdict, CompatVerdict::Breaking, "{rep_p:?}");
    assert!(
        rep_p
            .findings
            .iter()
            .any(|f| matches!(f.verdict, SubsumptionVerdict::No(_))),
        "expected counterexample witness for breaking proto change: {rep_p:?}"
    );

    // Compatible proto evolution: adding optional field & widening int32 -> int64.
    let p_v1 = load_schema(
        br#"syntax = "proto3"; message M { int32 n = 1; }"#,
        SchemaDialect::Proto,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let p_v2 = load_schema(
        br#"syntax = "proto3"; message M { int64 n = 1; string extra = 2; }"#,
        SchemaDialect::Proto,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let rep_p_ok = impact_backward(&p_v1, &p_v2);
    assert_eq!(rep_p_ok.verdict, CompatVerdict::Compatible, "{rep_p_ok:?}");

    // 2. Avro schema impact: adding field without default is breaking; with default is compatible.
    let avro_v1 = br#"{
        "type": "record",
        "name": "User",
        "fields": [
            {"name": "id", "type": "long"},
            {"name": "name", "type": "string"}
        ]
    }"#;
    let avro_v2_compat = br#"{
        "type": "record",
        "name": "User",
        "fields": [
            {"name": "id", "type": "long"},
            {"name": "name", "type": "string"},
            {"name": "bio", "type": ["null", "string"], "default": null}
        ]
    }"#;
    let avro_v2_break = br#"{
        "type": "record",
        "name": "User",
        "fields": [
            {"name": "id", "type": "int"},
            {"name": "name", "type": "string"},
            {"name": "email", "type": "string"}
        ]
    }"#;
    let a1 = load_schema(
        avro_v1,
        SchemaDialect::Avro,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load avro v1");
    let a2_ok = load_schema(
        avro_v2_compat,
        SchemaDialect::Avro,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let a2_bad = load_schema(
        avro_v2_break,
        SchemaDialect::Avro,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    assert_eq!(a1.dialect, SchemaDialect::Avro);
    assert_eq!(
        impact_backward(&a1, &a2_ok).verdict,
        CompatVerdict::Compatible
    );
    let rep_a_bad = impact_backward(&a1, &a2_bad);
    assert_eq!(rep_a_bad.verdict, CompatVerdict::Breaking, "{rep_a_bad:?}");
    assert!(
        rep_a_bad
            .findings
            .iter()
            .any(|f| matches!(f.verdict, SubsumptionVerdict::No(_))),
        "expected counterexample witness for breaking avro change: {rep_a_bad:?}"
    );

    // 3. Cross-dialect conversion round-trips: JSON Schema <-> SQL DDL <-> Protobuf <-> Avro.
    let seed_json = load_js(
        br#"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": "Account",
            "type": "object",
            "required": ["id", "email", "active"],
            "properties": {
                "id": {"type": "integer"},
                "email": {"type": "string"},
                "active": {"type": "boolean"},
                "balance": {"type": "number"},
                "tags": {"type": "array", "items": {"type": "string"}}
            }
        }"#,
    );
    let mut cg_opts = CodegenOptions::default();
    cg_opts.root_name = String::from("Account");
    let as_proto = codegen::emit(&seed_json, CodegenTarget::Proto, &cg_opts).unwrap();
    let from_proto = load_schema(
        as_proto.as_bytes(),
        SchemaDialect::Proto,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("reload proto");
    let as_avro = codegen::emit(&from_proto, CodegenTarget::Avro, &cg_opts).unwrap();
    let from_avro = load_schema(
        as_avro.as_bytes(),
        SchemaDialect::Avro,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("reload avro");
    let as_sql = codegen::emit(&from_avro, CodegenTarget::SqlDdl, &cg_opts).unwrap();
    let from_sql = load_schema(
        as_sql.as_bytes(),
        SchemaDialect::SqlDdl,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("reload sql ddl");
    let back_to_json = codegen::emit(&from_sql, CodegenTarget::JsonSchema202012, &cg_opts).unwrap();
    let reloaded_json = load_js(back_to_json.as_bytes());

    let sample =
        br#"{"id":7,"email":"ada@example.com","active":true,"balance":42.5,"tags":["vip"]}"#;
    let mut sc = ValidateScratch::new();
    for (label, doc) in [
        ("proto", &from_proto),
        ("avro", &from_avro),
        ("sql", &from_sql),
        ("json", &reloaded_json),
    ] {
        let r = validate_json_bytes(doc, sample, &ValidateOptions::default(), &mut sc, None);
        assert!(r.valid, "sample should validate against {label}: {r:?}");
    }
}

#[test]
fn cli_proto_avro_check_impact_synth_and_convert() {
    let dir = TempDir::new("proto-avro-cli");
    let pv1 = dir.write_s(
        "user_v1.proto",
        r#"
syntax = "proto2";
enum Role {
  MEMBER = 0;
  ADMIN = 1;
}
message User {
  required int64 id = 1;
  required string name = 2;
  optional Role role = 3;
  repeated string tags = 4;
}
"#,
    );
    let pv2 = dir.write_s(
        "user_v2.proto",
        r#"
syntax = "proto2";
enum Role {
  MEMBER = 0;
}
message User {
  required int32 id = 1;
  required string name = 2;
  optional Role role = 3;
  repeated string tags = 4;
}
"#,
    );
    let av1 = dir.write_s(
        "event_v1.avsc",
        r#"{
  "type": "record",
  "name": "Event",
  "fields": [
    {"name": "id", "type": "long"},
    {"name": "kind", "type": {"type": "enum", "name": "Kind", "symbols": ["CLICK", "VIEW"]}},
    {"name": "note", "type": ["null", "string"], "default": null}
  ]
}"#,
    );
    let av2 = dir.write_s(
        "event_v2.avsc",
        r#"{
  "type": "record",
  "name": "Event",
  "fields": [
    {"name": "id", "type": "int"},
    {"name": "kind", "type": {"type": "enum", "name": "Kind", "symbols": ["CLICK"]}},
    {"name": "source", "type": "string"}
  ]
}"#,
    );
    let vu = dir.write_s(
        "user_ok.json",
        r#"{"id":1,"name":"Ada","role":"ADMIN","tags":["eng"]}"#,
    );
    let bu = dir.write_s(
        "user_bad.json",
        r#"{"id":"oops","name":"Ada","role":"BOGUS"}"#,
    );
    let ve = dir.write_s("event_ok.json", r#"{"id":10,"kind":"CLICK","note":null}"#);
    let be = dir.write_s("event_bad.json", r#"{"id":10,"kind":"NOPE"}"#);

    // 1. `stury validate --schema foo.proto` and `foo.avsc`
    cli_exit_cases(&[
        (&["validate", "--schema", &pv1, &vu], None, 0),
        (&["validate", "--schema", &pv1, &bu], None, 1),
        (&["validate", "--schema", &av1, &ve], None, 0),
        (&["validate", "--schema", &av1, &be], None, 1),
    ]);

    // 2. `stury schema impact` for `.proto` and `.avsc` with JSON counterexamples
    for (label, old_s, new_s) in [("proto", &pv1, &pv2), ("avro", &av1, &av2)] {
        let (out, _) = cli_expect(&["schema", "impact", "--to", "json", old_s, new_s], None, 1);
        assert!(
            out.contains("\"verdict\":\"breaking\"") && out.contains("\"witness\":"),
            "{label} impact output: {out}"
        );
    }

    // 3. `stury synth --schema` for `.proto` and `.avsc`, verified by `stury validate --schema`
    for (label, schema, out_name) in [
        (".proto", &pv1, "synth_users.ndjson"),
        (".avsc", &av1, "synth_events.ndjson"),
    ] {
        let out_p = dir.path_s(out_name);
        cli_ok(
            &[
                "synth", "--rows", "5", "--seed", "42", "--schema", schema, "-o", &out_p,
            ],
            None,
        );
        cli_ok_raw(&["validate", "--schema", schema, &out_p], None);
        assert!(dir.path(out_name).exists(), "synth rows from {label}");
    }

    // 4. `stury schema convert` round-trips:
    //    (a) Rich Proto (with enum + repeated) -> Avro -> JSON Schema -> Proto
    let (rich_avro, rich_json, rich_proto) = (
        dir.path_s("rich.avsc"),
        dir.path_s("rich.schema.json"),
        dir.path_s("rich.proto"),
    );
    cli_ok(
        &[
            "schema",
            "convert",
            &pv1,
            "--to",
            "avro",
            "--name",
            "UserAccount",
            "-o",
            &rich_avro,
        ],
        None,
    );
    assert!(
        fs::read_to_string(&rich_avro)
            .unwrap()
            .contains("\"name\": \"UserAccount\"")
    );
    cli_ok(
        &[
            "schema",
            "convert",
            &rich_avro,
            "--to",
            "json-schema",
            "-o",
            &rich_json,
        ],
        None,
    );
    assert!(
        fs::read_to_string(&rich_json)
            .unwrap()
            .contains("https://json-schema.org/draft/2020-12/schema")
    );
    cli_ok(
        &[
            "schema",
            "convert",
            &rich_json,
            "--to",
            "proto",
            "--name",
            "UserAccount",
            "-o",
            &rich_proto,
        ],
        None,
    );
    let final_rich_proto = fs::read_to_string(&rich_proto).unwrap();
    assert!(
        final_rich_proto.contains("syntax = \"proto3\";")
            && final_rich_proto.contains("message UserAccount {")
            && final_rich_proto.contains("repeated string tags ="),
        "converted proto: {final_rich_proto}"
    );
    cli_ok_raw(&["validate", "--schema", &rich_proto, &vu], None);

    //    (b) 4-way relational round-trip: Avro -> SQL DDL -> JSON Schema -> Proto -> Avro
    let (cvt_sql, cvt_json, cvt_proto, cvt_avro2) = (
        dir.path_s("cvt.sql"),
        dir.path_s("cvt.schema.json"),
        dir.path_s("cvt.proto"),
        dir.path_s("cvt2.avsc"),
    );
    cli_exit_cases(&[
        (
            &[
                "schema", "convert", &av1, "--to", "sql-ddl", "--table", "events", "-o", &cvt_sql,
            ],
            None,
            0,
        ),
        (
            &[
                "schema",
                "convert",
                &cvt_sql,
                "--to",
                "json-schema",
                "-o",
                &cvt_json,
            ],
            None,
            0,
        ),
        (
            &[
                "schema", "convert", &cvt_json, "--to", "proto", "--name", "Event", "-o",
                &cvt_proto,
            ],
            None,
            0,
        ),
        (
            &[
                "schema", "convert", &cvt_proto, "--to", "avro", "--name", "Event", "-o",
                &cvt_avro2,
            ],
            None,
            0,
        ),
    ]);
    assert!(
        fs::read_to_string(&cvt_sql)
            .unwrap()
            .contains("CREATE TABLE events")
    );
    cli_ok_raw(&["validate", "--schema", &cvt_avro2, &ve], None);

    //    (c) Order-independent `--to` placed before `schema convert`
    for (to, input, needle) in [
        ("avro", &pv1, "\"type\": \"record\""),
        (
            "json-schema",
            &pv1,
            "https://json-schema.org/draft/2020-12/schema",
        ),
        ("proto", &av1, "syntax = \"proto3\";"),
    ] {
        cli_ok_contains(&["--to", to, "schema", "convert", input], None, &[needle]);
    }
    let (_, pre_bad_err) = cli_err(&["--to", "yaml", "schema", "convert", &pv1], None);
    assert!(pre_bad_err.contains("unsupported schema convert target"));

    for (name, expected) in [
        ("json-schema", Some(SchemaDialect::JsonDraft202012)),
        ("json-draft-2020-12", Some(SchemaDialect::JsonDraft202012)),
        ("sql-ddl", Some(SchemaDialect::SqlDdl)),
        ("xsd", Some(SchemaDialect::Xsd10)),
        ("dtd", Some(SchemaDialect::XmlDtd)),
        ("PROTO", Some(SchemaDialect::Proto)),
        ("avro", Some(SchemaDialect::Avro)),
        ("json", None),
        ("ddl", None),
        ("avsc", None),
        ("unknown", None),
    ] {
        assert_eq!(SchemaDialect::from_name(name), expected);
    }
}
