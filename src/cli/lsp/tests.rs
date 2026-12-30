//! Comprehensive unit tests for `stury lsp` (completions, hover, lossless code actions,
//! go-to-definition, rename, UTF-16 positions, and bounded malformed-doc behavior).

#![forbid(unsafe_code)]

use stury::formats::dispatch::ReadOptions;
use stury::formats::json as fjson;
use stury::model::SourceError;
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::FormatId as F;
use stury::ops::schema::{
    EmptyResolver, SchemaDialect, SchemaDoc, SchemaLoadOptions, ValidateOptions, ValidateScratch,
};

use super::code_actions::{
    coerce_unambiguous_scalar, find_trailing_comma, find_unquoted_or_single_quoted_key,
};
use super::completion_hover::find_node_at_offset;
use super::schema_ctx::{extract_local_schema_path, uri_to_local_path};
use super::{DocEntry, LineIndex, LspState, MAX_CANCELLED_IDS, PosEncoding};
use crate::cli::args::CliOptions;
use crate::cli::diag::EXIT_OK;
use crate::cli::input::{s_obj, sf, ss};
use crate::cli::jsonrpc::{s_get, s_str, s_usize};

fn load_test_schema(json: &str) -> SchemaDoc {
    crate::cli::schema::load_schema_bytes(
        json.as_bytes(),
        SchemaDialect::JsonDraft202012,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("valid test schema")
}

fn parse_resp(raw: &str) -> SV {
    let tape =
        fjson::build_with_options(raw.as_bytes(), fjson::ParseOptions::default()).expect("json");
    tape.to_scalar(0)
}

fn pos_params(uri: &str, line: i64, ch: i64) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf(
            "position",
            s_obj(vec![
                sf("line", SV::Int64(line)),
                sf("character", SV::Int64(ch)),
            ]),
        ),
    ])
}

fn rename_params(uri: &str, line: i64, ch: i64, new_name: &str) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf(
            "position",
            s_obj(vec![
                sf("line", SV::Int64(line)),
                sf("character", SV::Int64(ch)),
            ]),
        ),
        ss("newName", new_name),
    ])
}

fn code_action_params(uri: &str, sl: i64, sc: i64, el: i64, ec: i64) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf(
            "range",
            s_obj(vec![
                sf(
                    "start",
                    s_obj(vec![
                        sf("line", SV::Int64(sl)),
                        sf("character", SV::Int64(sc)),
                    ]),
                ),
                sf(
                    "end",
                    s_obj(vec![
                        sf("line", SV::Int64(el)),
                        sf("character", SV::Int64(ec)),
                    ]),
                ),
            ]),
        ),
        sf("context", s_obj(vec![sf("diagnostics", SV::List(vec![]))])),
    ])
}

/// Applies LSP `TextEdit[]` (in reverse offset order) to `text`, verifying UTF-16 positions.
fn apply_lsp_edits(text: &str, edits: &[SV], enc: PosEncoding) -> String {
    let idx = LineIndex::new(text);
    let mut byte_edits: Vec<(usize, usize, String)> = edits
        .iter()
        .map(|e| {
            let r = s_get(e, "range").expect("range");
            let sp = s_get(r, "start").expect("start");
            let ep = s_get(r, "end").expect("end");
            let s = idx
                .to_byte_offset(
                    text,
                    s_usize(sp, "line").unwrap(),
                    s_usize(sp, "character").unwrap(),
                    enc,
                )
                .unwrap();
            let en = idx
                .to_byte_offset(
                    text,
                    s_usize(ep, "line").unwrap(),
                    s_usize(ep, "character").unwrap(),
                    enc,
                )
                .unwrap();
            let nt = s_str(e, "newText").unwrap().to_owned();
            (s, en, nt)
        })
        .collect();
    byte_edits.sort_by(|a, b| b.0.cmp(&a.0).then(b.1.cmp(&a.1)));
    let mut out = text.to_owned();
    for (s, e, nt) in byte_edits {
        out.replace_range(s..e, &nt);
    }
    out
}

fn new_state_with_doc(uri: &str, fmt: F, text: &str, schema: Option<SchemaDoc>) -> LspState {
    let o = CliOptions {
        lsp_no_formatting: false,
        ..CliOptions::default()
    };
    let mut st = LspState::new(&o, schema, None);
    st.docs.insert(
        uri.to_owned(),
        DocEntry::new(fmt, 1, text.to_owned(), false),
    );
    st
}

// ============================================================================
// Baseline regression tests (preserved from original lsp.rs)
// ============================================================================

#[test]
fn line_index_handles_crlf_lf_standalone_cr_and_surrogates() {
    let text = "a😀b\rc\r\nd\n";
    let idx = LineIndex::new(text);
    // Line 0: "a😀b" (UTF-16: a=0, 😀=1..3, b=3, end=4)
    assert_eq!(idx.to_byte_offset(text, 0, 0, PosEncoding::Utf16), Ok(0));
    assert_eq!(idx.to_byte_offset(text, 0, 1, PosEncoding::Utf16), Ok(1));
    assert_eq!(idx.to_byte_offset(text, 0, 2, PosEncoding::Utf16), Err(())); // mid-surrogate
    assert_eq!(idx.to_byte_offset(text, 0, 3, PosEncoding::Utf16), Ok(5));
    assert_eq!(idx.to_byte_offset(text, 0, 4, PosEncoding::Utf16), Ok(6));
    // Standalone \r moves to line 1 ("c").
    assert_eq!(idx.to_byte_offset(text, 1, 0, PosEncoding::Utf16), Ok(7));
    // \r\n moves to line 2 ("d").
    assert_eq!(idx.to_byte_offset(text, 2, 0, PosEncoding::Utf16), Ok(10));
    // \n moves to line 3 ("").
    assert_eq!(idx.to_byte_offset(text, 3, 0, PosEncoding::Utf16), Ok(12));
    // Reverse mapping.
    assert_eq!(idx.to_position(text, 5, PosEncoding::Utf16), (0, 3));
    assert_eq!(idx.to_position(text, 10, PosEncoding::Utf16), (2, 0));
}

#[test]
fn strict_json_single_span_fixes() {
    let trailing = "{\"a\": 1,}";
    assert_eq!(find_trailing_comma(trailing), Some(7));

    let unq = "{foo: 1}";
    assert_eq!(
        find_unquoted_or_single_quoted_key(unq),
        Some((1, 4, "\"foo\"".into()))
    );

    let sq = "{'bar': 2}";
    assert_eq!(
        find_unquoted_or_single_quoted_key(sq),
        Some((1, 6, "\"bar\"".into()))
    );

    // Text inside double-quoted strings must never be treated as a key.
    let in_str = r#"{"msg": "{foo: 1}, 'bar': 2, \"baz\": 3"}"#;
    assert_eq!(find_unquoted_or_single_quoted_key(in_str), None);

    // Single-quoted array element must not be treated as an object key.
    assert_eq!(find_unquoted_or_single_quoted_key("[1, 'foo']"), None);
    assert_eq!(
        find_unquoted_or_single_quoted_key("{\"a\": [1, 'foo'], 'b': 2}"),
        Some((18, 21, "\"b\"".into()))
    );

    // Single-quoted escape rewriting and multiline colon spacing.
    assert_eq!(
        find_unquoted_or_single_quoted_key("{'a\\'b': 1}"),
        Some((1, 7, "\"a'b\"".into()))
    );
    assert_eq!(
        find_unquoted_or_single_quoted_key("{'a\"b': 1}"),
        Some((1, 6, "\"a\\\"b\"".into()))
    );
    assert_eq!(
        find_unquoted_or_single_quoted_key(r#"{'a\"b': 1}"#),
        Some((1, 7, r#""a\"b""#.into()))
    );
    assert_eq!(
        find_unquoted_or_single_quoted_key(r#"{'a\\b': 1}"#),
        Some((1, 7, r#""a\\b""#.into()))
    );
    assert_eq!(
        find_unquoted_or_single_quoted_key("{'foo'\n  : 1}"),
        Some((1, 6, "\"foo\"".into()))
    );
    assert_eq!(
        find_unquoted_or_single_quoted_key("{foo\r\n: 1}"),
        Some((1, 4, "\"foo\"".into()))
    );
}

#[test]
fn cancelled_ids_fifo_capped_and_sort_keys_skips_duplicates() {
    let o = CliOptions {
        lsp_no_formatting: true,
        ..CliOptions::default()
    };
    let mut st = LspState::new(&o, None, None);
    for i in 0..(MAX_CANCELLED_IDS + 5) {
        st.insert_cancelled_id(format!("i:{i}"));
    }
    assert_eq!(st.cancelled_ids.len(), MAX_CANCELLED_IDS);
    assert!(!st.remove_cancelled_id("i:0"));
    assert!(!st.remove_cancelled_id("i:4"));
    assert!(st.remove_cancelled_id("i:5"));
    assert!(st.remove_cancelled_id(&format!("i:{}", MAX_CANCELLED_IDS + 4)));

    // Duplicate keys (including escaped equivalents) disable sortKeys rather than dropping entries.
    let sort_result = |src: &str| -> Option<String> {
        let mut s = new_state_with_doc("file:///s.json", F::Json, src, None);
        let resp = parse_resp(&s.handle_code_action(
            SV::Int64(1),
            Some(&code_action_params("file:///s.json", 0, 0, 0, 0)),
        ));
        let SV::List(acts) = s_get(&resp, "result")? else {
            return None;
        };
        let act = acts
            .iter()
            .find(|a| s_str(a, "title") == Some("Sort object keys"))?;
        let SV::List(edits) = s_get(s_get(s_get(act, "edit")?, "changes")?, "file:///s.json")?
        else {
            return None;
        };
        Some(apply_lsp_edits(src, edits, PosEncoding::Utf16))
    };

    assert_eq!(sort_result(r#"{"b":1,"a":2,"b":3}"#), None);
    assert_eq!(sort_result(r#"{"\u0061":1,"a":2}"#), None);

    // Preserves exact raw number text (e.g. 1e400 and > u64::MAX).
    let sorted_big =
        sort_result(r#"{"z":1e400,"a":999999999999999999999999999999,"m":1.00}"#).expect("sorted");
    assert!(
        sorted_big.contains("999999999999999999999999999999")
            && sorted_big.contains("1.00")
            && sorted_big.contains("1e400"),
        "{sorted_big}"
    );
    assert!(
        sorted_big.find("\"a\"").unwrap() < sorted_big.find("\"m\"").unwrap()
            && sorted_big.find("\"m\"").unwrap() < sorted_big.find("\"z\"").unwrap(),
        "{sorted_big}"
    );

    // Already-sorted pretty-printed JSON and arrays without objects do NOT trigger sortKeys.
    assert_eq!(sort_result("{\n  \"a\": 1,\n  \"b\": 2\n}"), None);
    assert_eq!(sort_result("[3, 1, 2]"), None);

    // Post-shutdown notifications (other than exit) are ignored.
    st.shutdown_received = true;
    let mut sink = Vec::new();
    st.handle_notification(
        "$/cancelRequest",
        Some(&s_obj(vec![sf("id", SV::Int64(99999))])),
        &mut sink,
    );
    assert!(!st.remove_cancelled_id("i:99999"));
    st.handle_notification("exit", None, &mut sink);
    assert_eq!(st.exit_code, Some(EXIT_OK));
}

#[test]
fn find_node_at_offset_skips_inline_typed_arena_and_zero_len_nodes() {
    let tape = fjson::build_with_options(br#"{"a":123,"b":"hi"}"#, fjson::ParseOptions::default())
        .unwrap();
    let res = find_node_at_offset(&tape, 6);
    assert!(res.is_some());
    let src = b"k: 'hello\\nworld'\n";
    if let Ok(yt) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
        src,
        F::Yaml,
        &ReadOptions::default(),
        |t, _| Ok(find_node_at_offset(t, 0).map(|(_, _, k, _)| k)),
    ) {
        assert!(yt.is_some());
    }
    if let Ok(cbor_hit) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
        b"\xa1\x61a\xf6",
        F::Cbor,
        &ReadOptions::default(),
        |t, _| Ok(find_node_at_offset(t, 0)),
    ) {
        assert_eq!(cbor_hit, Some((0, ".".into(), "object", None)));
    }
    let root_str = fjson::build_with_options(br#""hi""#, fjson::ParseOptions::default()).unwrap();
    assert_eq!(
        find_node_at_offset(&root_str, 0),
        Some((0, ".".into(), "string", None))
    );
    if let Ok(cbor_null) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
        b"\xf6",
        F::Cbor,
        &ReadOptions::default(),
        |t, _| Ok(find_node_at_offset(t, 0)),
    ) {
        assert_eq!(cbor_null, Some((0, ".".into(), "null", None)));
    }
}

#[test]
fn missing_method_with_id_returns_invalid_request() {
    let o = CliOptions {
        lsp_no_formatting: true,
        ..CliOptions::default()
    };
    let mut st = LspState::new(&o, None, None);
    let mut out = Vec::new();
    st.handle_message(br#"{"jsonrpc":"2.0","id":7}"#, &mut out);
    let s = String::from_utf8(out).unwrap();
    assert!(s.contains("-32600"), "{s}");
    assert!(s.contains("Missing method"), "{s}");
}

#[test]
fn completion_escapes_json_keys_and_leaves_yaml_raw() {
    let o = CliOptions {
        lsp_no_formatting: true,
        ..CliOptions::default()
    };
    let mut st = LspState::new(&o, None, None);
    st.docs.insert(
        "file:///a.json".into(),
        DocEntry::new(F::Json, 1, r#"{"a\"b": 1}"#.into(), false),
    );
    st.docs.insert(
        "file:///a.yaml".into(),
        DocEntry::new(F::Yaml, 1, "foo: 1\n".into(), false),
    );
    let j_resp = st.handle_completion(SV::Int64(1), Some(&pos_params("file:///a.json", 0, 0)));
    assert!(j_resp.contains(r#""insertText":"\"a\\\"b\"""#), "{j_resp}");
    let y_resp = st.handle_completion(SV::Int64(2), Some(&pos_params("file:///a.yaml", 0, 0)));
    assert!(y_resp.contains(r#""insertText":"foo""#), "{y_resp}");
}

#[test]
fn non_json_schema_validation_does_not_fallback_to_json() {
    let doc = load_test_schema(r#"{"type":"object"}"#);
    let opts = ValidateOptions::default();
    let mut sc = ValidateScratch::new();
    let rep = crate::cli::schema::validate_doc_bytes(
        &doc,
        F::Toml,
        br#"not = valid = toml"#,
        &opts,
        &ReadOptions::default(),
        &mut sc,
        None,
    );
    assert!(!rep.valid);
    assert_eq!(rep.details.first().map(|d| d.rule_id), Some("syntax"));
    assert!(rep.result.findings[0].message.contains("toml"));
}

// ============================================================================
// Deliverable 1: Schema-backed Completions & Hover across formats
// ============================================================================

const CONFIG_SCHEMA: &str = r#"{
    "type": "object",
    "title": "Service Config",
    "description": "Root service configuration",
    "required": ["host", "port"],
    "additionalProperties": false,
    "properties": {
        "host": {
            "type": "string",
            "minLength": 1,
            "pattern": "^[a-z0-9.-]+$",
            "default": "127.0.0.1",
            "description": "Bind hostname"
        },
        "port": {
            "type": "integer",
            "minimum": 1,
            "maximum": 65535,
            "default": 8080,
            "description": "TCP listening port"
        },
        "tls": {
            "type": "boolean",
            "default": false,
            "description": "Enable TLS termination"
        },
        "mode": {
            "type": "string",
            "enum": ["dev", "staging", "prod"],
            "default": "dev",
            "description": "Deployment environment"
        },
        "version": {
            "const": "v2",
            "description": "Fixed schema version"
        },
        "server": {
            "type": "object",
            "required": ["workers"],
            "properties": {
                "workers": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 128,
                    "default": 4,
                    "description": "Worker thread count"
                },
                "level": {
                    "type": "string",
                    "enum": ["debug", "info", "warn", "error"],
                    "description": "Log verbosity"
                }
            }
        }
    }
}"#;

#[test]
fn initialize_advertises_universal_lsp_capabilities() {
    let o = CliOptions::default();
    let mut st = LspState::new(&o, None, None);
    let resp = parse_resp(&st.handle_initialize(SV::Int64(1), None));
    let caps = s_get(s_get(&resp, "result").unwrap(), "capabilities").unwrap();
    assert_eq!(s_get(caps, "hoverProvider"), Some(&SV::Bool(true)));
    assert_eq!(s_get(caps, "codeActionProvider"), Some(&SV::Bool(true)));
    assert_eq!(s_get(caps, "definitionProvider"), Some(&SV::Bool(true)));
    let rename_cap = s_get(caps, "renameProvider").expect("renameProvider");
    assert_eq!(s_get(rename_cap, "prepareProvider"), Some(&SV::Bool(true)));
    let comp_cap = s_get(caps, "completionProvider").expect("completionProvider");
    assert!(matches!(s_get(comp_cap, "triggerCharacters"), Some(SV::List(xs)) if !xs.is_empty()));
}

#[test]
fn schema_completions_keys_enums_const_default_booleans_across_formats() {
    // 1. YAML incomplete line key completion inside nested `server:` object + enum value completion.
    let yaml_doc = "host: localhost\nmode: \nserver:\n  \n";
    let mut st_yaml = new_state_with_doc(
        "file:///cfg.yaml",
        F::Yaml,
        yaml_doc,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    // Line 1 col 6: after `mode: ` -> enum values ("dev", "staging", "prod")
    let enum_resp = parse_resp(
        &st_yaml.handle_completion(SV::Int64(1), Some(&pos_params("file:///cfg.yaml", 1, 6))),
    );
    let SV::List(enum_items) = s_get(&enum_resp, "result").unwrap() else {
        panic!("expected list");
    };
    let enum_inserts: Vec<&str> = enum_items
        .iter()
        .filter_map(|it| s_str(it, "insertText"))
        .collect();
    assert!(enum_inserts.contains(&"dev"), "{enum_inserts:?}");
    assert!(enum_inserts.contains(&"staging"), "{enum_inserts:?}");
    assert!(enum_inserts.contains(&"prod"), "{enum_inserts:?}");

    // Line 3 col 2: indented under `server:` -> `workers` (required) and `level` (optional)
    let nested_resp = parse_resp(
        &st_yaml.handle_completion(SV::Int64(2), Some(&pos_params("file:///cfg.yaml", 3, 2))),
    );
    let SV::List(nested_items) = s_get(&nested_resp, "result").unwrap() else {
        panic!("expected list");
    };
    let workers = nested_items
        .iter()
        .find(|it| s_str(it, "label") == Some("workers"))
        .expect("workers completion");
    assert_eq!(s_str(workers, "insertText"), Some("workers: "));
    assert!(
        s_str(workers, "detail").unwrap().contains("integer")
            && s_str(workers, "detail").unwrap().contains("required"),
        "{workers:?}"
    );
    let doc_md = s_get(workers, "documentation")
        .and_then(|d| s_str(d, "value"))
        .unwrap_or("");
    assert!(doc_md.contains("Worker thread count"), "{doc_md}");

    // 2. JSON boolean & const value completions + partial key completions.
    let json_doc = "{\n  \"tls\": ,\n  \"version\": \n}";
    let mut st_json = new_state_with_doc(
        "file:///cfg.jsonc",
        F::Jsonc,
        json_doc,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    let bool_resp = parse_resp(
        &st_json.handle_completion(SV::Int64(3), Some(&pos_params("file:///cfg.jsonc", 1, 9))),
    );
    let SV::List(bool_items) = s_get(&bool_resp, "result").unwrap() else {
        panic!("expected list");
    };
    let bool_inserts: Vec<&str> = bool_items
        .iter()
        .filter_map(|it| s_str(it, "insertText"))
        .collect();
    assert!(
        bool_inserts.contains(&"true") && bool_inserts.contains(&"false"),
        "{bool_inserts:?}"
    );

    let const_resp = parse_resp(
        &st_json.handle_completion(SV::Int64(4), Some(&pos_params("file:///cfg.jsonc", 2, 13))),
    );
    let SV::List(const_items) = s_get(&const_resp, "result").unwrap() else {
        panic!("expected list");
    };
    assert!(
        const_items
            .iter()
            .any(|it| s_str(it, "insertText") == Some("\"v2\"")
                && s_str(it, "detail") == Some("const")),
        "{const_items:?}"
    );

    // 3. TOML section-aware property & enum completion on partial line.
    let toml_doc = "[server]\nlevel = \n";
    let mut st_toml = new_state_with_doc(
        "file:///cfg.toml",
        F::Toml,
        toml_doc,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    let toml_val_resp = parse_resp(
        &st_toml.handle_completion(SV::Int64(5), Some(&pos_params("file:///cfg.toml", 1, 8))),
    );
    let SV::List(toml_items) = s_get(&toml_val_resp, "result").unwrap() else {
        panic!("expected list");
    };
    assert!(
        toml_items
            .iter()
            .any(|it| s_str(it, "insertText") == Some("\"info\"")),
        "{toml_items:?}"
    );

    let toml_key_doc = "[server]\n";
    let mut st_toml_k = new_state_with_doc(
        "file:///cfg2.toml",
        F::Toml,
        toml_key_doc,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    let toml_k_resp = parse_resp(
        &st_toml_k.handle_completion(SV::Int64(6), Some(&pos_params("file:///cfg2.toml", 1, 0))),
    );
    let SV::List(toml_k_items) = s_get(&toml_k_resp, "result").unwrap() else {
        panic!("expected list");
    };
    assert!(
        toml_k_items
            .iter()
            .any(|it| s_str(it, "label") == Some("workers")
                && s_str(it, "insertText") == Some("workers = ")),
        "{toml_k_items:?}"
    );
}

#[test]
fn schema_hover_renders_rich_markdown_across_formats() {
    let yaml = "# service\nhost: api.local\nport: 8080\nserver:\n  workers: 4\n";
    let mut st = new_state_with_doc(
        "file:///svc.yaml",
        F::Yaml,
        yaml,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    // Hover on `port` (line 2, col 1)
    let resp =
        parse_resp(&st.handle_hover(SV::Int64(1), Some(&pos_params("file:///svc.yaml", 2, 1))));
    let md = s_get(s_get(&resp, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .expect("hover markdown");
    assert!(md.contains(".port"), "{md}");
    assert!(md.contains("integer"), "{md}");
    assert!(md.contains("required"), "{md}");
    assert!(md.contains("minimum") && md.contains("maximum"), "{md}");
    assert!(md.contains("8080"), "{md}");
    assert!(md.contains("TCP listening port"), "{md}");

    // Hover on nested `workers` in TOML with UTF-16 emoji on preceding line!
    let toml = "# 🚀 server\n[server]\nworkers = 4\n";
    let mut st_t = new_state_with_doc(
        "file:///svc.toml",
        F::Toml,
        toml,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    let resp_t =
        parse_resp(&st_t.handle_hover(SV::Int64(2), Some(&pos_params("file:///svc.toml", 2, 2))));
    let md_t = s_get(s_get(&resp_t, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .expect("toml hover");
    assert!(
        md_t.contains(".server.workers")
            && md_t.contains("Worker thread count")
            && md_t.contains("required"),
        "{md_t}"
    );
}

// ============================================================================
// Deliverable 2: Lossless EditSession Code Actions (preserving comments!)
// ============================================================================

#[test]
fn lossless_code_actions_preserve_comments_yaml_jsonc_toml() {
    let schema = load_test_schema(CONFIG_SCHEMA);

    // 1. YAML: missing required `port`, string-coercible `tls: "true"`, unknown `extra: 1`,
    //    AND unsorted keys — with comments throughout!
    let yaml = "# top banner comment\nhost: localhost # inline host comment\ntls: \"true\" # inline tls\nextra: 99\n";
    let mut st = new_state_with_doc("file:///app.yaml", F::Yaml, yaml, Some(schema.clone()));
    let resp = parse_resp(&st.handle_code_action(
        SV::Int64(1),
        Some(&code_action_params("file:///app.yaml", 0, 0, 4, 0)),
    ));
    let SV::List(actions) = s_get(&resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let titles: Vec<&str> = actions.iter().filter_map(|a| s_str(a, "title")).collect();
    assert!(
        titles
            .iter()
            .any(|t| t.contains("Add missing required property 'port'")),
        "missing add-required action: {titles:?}"
    );
    assert!(
        titles
            .iter()
            .any(|t| t.contains("Coerce '.tls' to boolean")),
        "missing coerce action: {titles:?}"
    );
    assert!(
        titles
            .iter()
            .any(|t| t.contains("Remove disallowed property 'extra'")),
        "missing remove-unknown action: {titles:?}"
    );
    assert!(
        titles.iter().any(|t| t.contains("Sort object keys")),
        "missing sort-keys action: {titles:?}"
    );

    let apply_action = |title_sub: &str| -> String {
        let act = actions
            .iter()
            .find(|a| s_str(a, "title").is_some_and(|t| t.contains(title_sub)))
            .unwrap_or_else(|| panic!("action '{title_sub}' not found in {titles:?}"));
        let changes = s_get(s_get(act, "edit").unwrap(), "changes").unwrap();
        let SV::List(edits) = s_get(changes, "file:///app.yaml").unwrap() else {
            panic!("expected edits");
        };
        apply_lsp_edits(yaml, edits, PosEncoding::Utf16)
    };

    // Apply add-required -> uses default `8080` and keeps ALL comments intact!
    let added = apply_action("Add missing required property 'port'");
    assert!(added.contains("port: 8080"), "{added}");
    assert!(added.contains("# top banner comment"), "{added}");
    assert!(added.contains("# inline host comment"), "{added}");
    assert!(added.contains("# inline tls"), "{added}");

    // Apply coerce -> `"true"` becomes `true` and keeps ALL comments intact!
    let coerced = apply_action("Coerce '.tls' to boolean");
    assert!(coerced.contains("tls: true # inline tls"), "{coerced}");
    assert!(coerced.contains("# top banner comment"), "{coerced}");
    assert!(coerced.contains("# inline host comment"), "{coerced}");

    // Apply remove unknown -> removes `extra: 99` and keeps ALL comments intact!
    let removed = apply_action("Remove disallowed property 'extra'");
    assert!(!removed.contains("extra"), "{removed}");
    assert!(removed.contains("# top banner comment"), "{removed}");
    assert!(removed.contains("# inline host comment"), "{removed}");

    // Apply sort keys -> sorts `extra`, `host`, `tls` while keeping ALL comments intact!
    let sorted = apply_action("Sort object keys");
    let pos_extra = sorted.find("extra:").unwrap();
    let pos_host = sorted.find("host:").unwrap();
    let pos_tls = sorted.find("tls:").unwrap();
    assert!(pos_extra < pos_host && pos_host < pos_tls, "{sorted}");
    assert!(sorted.contains("# top banner comment"), "{sorted}");
    assert!(sorted.contains("# inline host comment"), "{sorted}");
    assert!(sorted.contains("# inline tls"), "{sorted}");

    // 2. JSONC: coerce `"42"` -> `42` and flow <-> block reflow preserving comments!
    let jsonc = "// header comment\n{\n  \"host\": \"example.com\",\n  \"port\": \"42\" // port comment\n}\n";
    let mut st_jc = new_state_with_doc("file:///c.jsonc", F::Jsonc, jsonc, Some(schema));
    let jc_resp = parse_resp(&st_jc.handle_code_action(
        SV::Int64(2),
        Some(&code_action_params("file:///c.jsonc", 3, 2, 3, 14)),
    ));
    let SV::List(jc_actions) = s_get(&jc_resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let coerce_act = jc_actions
        .iter()
        .find(|a| s_str(a, "title").is_some_and(|t| t.contains("Coerce '.port' to integer")))
        .expect("coerce port action");
    let SV::List(jc_edits) = s_get(
        s_get(s_get(coerce_act, "edit").unwrap(), "changes").unwrap(),
        "file:///c.jsonc",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let coerced_jc = apply_lsp_edits(jsonc, jc_edits, PosEncoding::Utf16);
    assert!(
        coerced_jc.contains("\"port\": 42 // port comment"),
        "{coerced_jc}"
    );
    assert!(coerced_jc.contains("// header comment"), "{coerced_jc}");

    // 3. Flow -> Block reflow on flow JSON & YAML.
    let flow_yaml = "items: {z: 1, a: 2}\n";
    let mut st_fl = new_state_with_doc("file:///fl.yaml", F::Yaml, flow_yaml, None);
    let fl_resp = parse_resp(&st_fl.handle_code_action(
        SV::Int64(3),
        Some(&code_action_params("file:///fl.yaml", 0, 8, 0, 12)),
    ));
    let SV::List(fl_actions) = s_get(&fl_resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let reflow_act = fl_actions
        .iter()
        .find(|a| s_str(a, "title") == Some("Convert flow to block style"))
        .expect("flow to block action");
    let SV::List(fl_edits) = s_get(
        s_get(s_get(reflow_act, "edit").unwrap(), "changes").unwrap(),
        "file:///fl.yaml",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let reflowed = apply_lsp_edits(flow_yaml, fl_edits, PosEncoding::Utf16);
    assert!(
        reflowed.contains('\n') && !reflowed.contains('{'),
        "{reflowed}"
    );
}

// ============================================================================
// Deliverable 3: CST-aware Go-to-Definition & Rename (YAML, JSON, XML, HCL)
// ============================================================================

#[test]
fn yaml_anchor_alias_definition_and_rename() {
    let yaml = "# shared defaults\ndefaults: &base\n  timeout: 30\nservices:\n  api: *base\n  worker: *base\n";
    let mut st = new_state_with_doc("file:///deploy.yaml", F::Yaml, yaml, None);

    // Go-to-definition from `*base` on line 4 col 8 -> jumps to `&base` on line 1.
    let def_resp = parse_resp(
        &st.handle_definition(SV::Int64(1), Some(&pos_params("file:///deploy.yaml", 4, 8))),
    );
    let def_loc = s_get(&def_resp, "result").expect("location");
    let def_start = s_get(s_get(def_loc, "range").unwrap(), "start").unwrap();
    assert_eq!(s_usize(def_start, "line"), Some(1));
    assert_eq!(s_usize(def_start, "character"), Some(10));

    // prepareRename on `*base` returns placeholder `"base"`.
    let prep_resp = parse_resp(
        &st.handle_prepare_rename(SV::Int64(2), Some(&pos_params("file:///deploy.yaml", 4, 8))),
    );
    assert_eq!(
        s_str(s_get(&prep_resp, "result").unwrap(), "placeholder"),
        Some("base")
    );

    // Rename `base` -> `common` updates `&base` and BOTH `*base` aliases, keeping comments!
    let ren_resp = parse_resp(&st.handle_rename(
        SV::Int64(3),
        Some(&rename_params("file:///deploy.yaml", 4, 8, "common")),
    ));
    let SV::List(edits) = s_get(
        s_get(s_get(&ren_resp, "result").unwrap(), "changes").unwrap(),
        "file:///deploy.yaml",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    assert_eq!(edits.len(), 3, "expected 1 anchor + 2 aliases: {edits:?}");
    let renamed = apply_lsp_edits(yaml, edits, PosEncoding::Utf16);
    assert_eq!(
        renamed,
        "# shared defaults\ndefaults: &common\n  timeout: 30\nservices:\n  api: *common\n  worker: *common\n"
    );
}

#[test]
fn json_schema_ref_defs_and_anchor_definition_and_rename() {
    let schema_doc = "{\n  \"$defs\": {\n    \"User\": { \"type\": \"object\" },\n    \"Tag\": { \"$anchor\": \"tagNode\", \"type\": \"string\" }\n  },\n  \"properties\": {\n    \"owner\": { \"$ref\": \"#/$defs/User\" },\n    \"reviewer\": { \"$ref\": \"#/$defs/User\" },\n    \"label\": { \"$ref\": \"#tagNode\" }\n  }\n}\n";
    let mut st = new_state_with_doc("file:///s.schema.json", F::Json, schema_doc, None);

    // 1. Go-to-definition from `"#/$defs/User"` (line 6, col 26) -> `"User"` on line 2.
    let def_resp = parse_resp(&st.handle_definition(
        SV::Int64(1),
        Some(&pos_params("file:///s.schema.json", 6, 26)),
    ));
    let def_line = s_usize(
        s_get(
            s_get(s_get(&def_resp, "result").unwrap(), "range").unwrap(),
            "start",
        )
        .unwrap(),
        "line",
    );
    assert_eq!(def_line, Some(2));

    // 2. Rename `User` -> `Account` updates `$defs.User` AND both `$ref`s!
    let ren_resp = parse_resp(&st.handle_rename(
        SV::Int64(2),
        Some(&rename_params("file:///s.schema.json", 6, 26, "Account")),
    ));
    let SV::List(edits) = s_get(
        s_get(s_get(&ren_resp, "result").unwrap(), "changes").unwrap(),
        "file:///s.schema.json",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let renamed = apply_lsp_edits(schema_doc, edits, PosEncoding::Utf16);
    assert!(
        renamed.contains("\"Account\": { \"type\": \"object\" }"),
        "{renamed}"
    );
    assert_eq!(
        renamed.matches("\"#/$defs/Account\"").count(),
        2,
        "{renamed}"
    );
    assert!(!renamed.contains("User"), "{renamed}");

    // 3. Go-to-definition & rename for `$anchor` (`#tagNode` -> `#labelTag`).
    let anc_def = parse_resp(&st.handle_definition(
        SV::Int64(3),
        Some(&pos_params("file:///s.schema.json", 8, 25)),
    ));
    let anc_line = s_usize(
        s_get(
            s_get(s_get(&anc_def, "result").unwrap(), "range").unwrap(),
            "start",
        )
        .unwrap(),
        "line",
    );
    assert_eq!(anc_line, Some(3));

    let anc_ren = parse_resp(&st.handle_rename(
        SV::Int64(4),
        Some(&rename_params("file:///s.schema.json", 8, 25, "labelTag")),
    ));
    let SV::List(anc_edits) = s_get(
        s_get(s_get(&anc_ren, "result").unwrap(), "changes").unwrap(),
        "file:///s.schema.json",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let anc_renamed = apply_lsp_edits(schema_doc, anc_edits, PosEncoding::Utf16);
    assert!(
        anc_renamed.contains("\"$anchor\": \"labelTag\""),
        "{anc_renamed}"
    );
    assert!(
        anc_renamed.contains("\"$ref\": \"#labelTag\""),
        "{anc_renamed}"
    );
}

#[test]
fn xml_id_and_idref_definition_and_rename() {
    let xml = "<doc>\n  <section xml:id=\"sec-1\">Intro</section>\n  <ref idref=\"sec-1\"/>\n  <link href=\"#sec-1\"/>\n</doc>\n";
    let mut st = new_state_with_doc("file:///book.xml", F::Xml, xml, None);

    // Go-to-definition from `href="#sec-1"` (line 3, col 16) -> `xml:id="sec-1"` on line 1.
    let def_resp = parse_resp(
        &st.handle_definition(SV::Int64(1), Some(&pos_params("file:///book.xml", 3, 16))),
    );
    let def_line = s_usize(
        s_get(
            s_get(s_get(&def_resp, "result").unwrap(), "range").unwrap(),
            "start",
        )
        .unwrap(),
        "line",
    );
    assert_eq!(def_line, Some(1));

    // Rename `sec-1` -> `intro` updates `xml:id`, `idref`, and `href="#..."`!
    let ren_resp = parse_resp(&st.handle_rename(
        SV::Int64(2),
        Some(&rename_params("file:///book.xml", 2, 16, "intro")),
    ));
    let SV::List(edits) = s_get(
        s_get(s_get(&ren_resp, "result").unwrap(), "changes").unwrap(),
        "file:///book.xml",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    assert_eq!(edits.len(), 3, "{edits:?}");
    let renamed = apply_lsp_edits(xml, edits, PosEncoding::Utf16);
    assert_eq!(
        renamed,
        "<doc>\n  <section xml:id=\"intro\">Intro</section>\n  <ref idref=\"intro\"/>\n  <link href=\"#intro\"/>\n</doc>\n"
    );
}

#[test]
fn hcl_locals_definition_and_rename() {
    let hcl = "# terraform config\nlocals {\n  env_name = \"prod\"\n}\n\nresource \"null_resource\" \"app\" {\n  tag = local.env_name\n  msg = \"deploy-${local.env_name}\"\n}\n";
    let mut st = new_state_with_doc("file:///main.tf", F::Hcl, hcl, None);

    // Go-to-definition from `local.env_name` (line 6, col 16) -> `env_name` on line 2.
    let def_resp = parse_resp(
        &st.handle_definition(SV::Int64(1), Some(&pos_params("file:///main.tf", 6, 16))),
    );
    let def_line = s_usize(
        s_get(
            s_get(s_get(&def_resp, "result").unwrap(), "range").unwrap(),
            "start",
        )
        .unwrap(),
        "line",
    );
    assert_eq!(def_line, Some(2));

    // prepareRename returns placeholder `"env_name"`.
    let prep = parse_resp(
        &st.handle_prepare_rename(SV::Int64(2), Some(&pos_params("file:///main.tf", 6, 16))),
    );
    assert_eq!(
        s_str(s_get(&prep, "result").unwrap(), "placeholder"),
        Some("env_name")
    );

    // Rename `env_name` -> `stage` updates definition, direct expr, AND `${...}` interpolation!
    let ren = parse_resp(&st.handle_rename(
        SV::Int64(3),
        Some(&rename_params("file:///main.tf", 2, 4, "stage")),
    ));
    let SV::List(edits) = s_get(
        s_get(s_get(&ren, "result").unwrap(), "changes").unwrap(),
        "file:///main.tf",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    assert_eq!(edits.len(), 3, "{edits:?}");
    let renamed = apply_lsp_edits(hcl, edits, PosEncoding::Utf16);
    assert!(renamed.contains("stage = \"prod\""), "{renamed}");
    assert!(renamed.contains("tag = local.stage"), "{renamed}");
    assert!(
        renamed.contains("msg = \"deploy-${local.stage}\""),
        "{renamed}"
    );
    assert!(renamed.contains("# terraform config"), "{renamed}");
}

#[test]
fn malformed_and_oversized_docs_handled_safely() {
    let mut st = new_state_with_doc(
        "file:///broken.yaml",
        F::Yaml,
        "a: [1, 2\nb: {unclosed\n",
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    // Must not panic on malformed docs for any provider.
    let _ = st.handle_completion(SV::Int64(1), Some(&pos_params("file:///broken.yaml", 1, 2)));
    let _ = st.handle_hover(SV::Int64(2), Some(&pos_params("file:///broken.yaml", 1, 2)));
    let _ = st.handle_code_action(
        SV::Int64(3),
        Some(&code_action_params("file:///broken.yaml", 0, 0, 1, 5)),
    );
    let _ = st.handle_definition(SV::Int64(4), Some(&pos_params("file:///broken.yaml", 0, 0)));
    let _ = st.handle_rename(
        SV::Int64(5),
        Some(&rename_params("file:///broken.yaml", 0, 0, "x")),
    );

    // Oversized document returns empty/null immediately.
    st.docs.insert(
        "file:///huge.json".into(),
        DocEntry::new(F::Json, 1, String::new(), true),
    );
    let h =
        parse_resp(&st.handle_hover(SV::Int64(6), Some(&pos_params("file:///huge.json", 0, 0))));
    assert_eq!(s_get(&h, "result"), Some(&SV::Null));
}

#[test]
fn universal_formats_completions_and_hover_hcl_ini_dotenv_properties_lua_textproto_json5() {
    let schema = load_test_schema(CONFIG_SCHEMA);

    // 1. HCL hover & completion
    let hcl = "host = \"localhost\"\nport = 8080\nmode = \n";
    let mut st_hcl = new_state_with_doc("file:///c.hcl", F::Hcl, hcl, Some(schema.clone()));
    let hcl_hover =
        parse_resp(&st_hcl.handle_hover(SV::Int64(1), Some(&pos_params("file:///c.hcl", 1, 2))));
    let hcl_md = s_get(s_get(&hcl_hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .unwrap_or("");
    assert!(
        hcl_md.contains(".port") && hcl_md.contains("TCP listening port"),
        "{hcl_md}"
    );
    let hcl_comp = parse_resp(
        &st_hcl.handle_completion(SV::Int64(2), Some(&pos_params("file:///c.hcl", 2, 7))),
    );
    assert!(format!("{hcl_comp:?}").contains("staging"), "{hcl_comp:?}");

    // 2. INI section completion & hover
    let ini = "[server]\nworkers = 4\nlevel = \n";
    let mut st_ini = new_state_with_doc("file:///c.ini", F::Ini, ini, Some(schema.clone()));
    let ini_comp = parse_resp(
        &st_ini.handle_completion(SV::Int64(3), Some(&pos_params("file:///c.ini", 2, 8))),
    );
    assert!(format!("{ini_comp:?}").contains("warn"), "{ini_comp:?}");

    // 3. Dotenv & Properties completions
    let env_doc = "host=127.0.0.1\nmode=\n";
    let mut st_env = new_state_with_doc("file:///a.env", F::Dotenv, env_doc, Some(schema.clone()));
    let env_comp = parse_resp(
        &st_env.handle_completion(SV::Int64(4), Some(&pos_params("file:///a.env", 1, 5))),
    );
    assert!(format!("{env_comp:?}").contains("prod"), "{env_comp:?}");

    let prop_doc = "port=8080\ntls=\n";
    let mut st_prop = new_state_with_doc(
        "file:///a.properties",
        F::Properties,
        prop_doc,
        Some(schema.clone()),
    );
    let prop_comp = parse_resp(&st_prop.handle_completion(
        SV::Int64(5),
        Some(&pos_params("file:///a.properties", 1, 4)),
    ));
    assert!(format!("{prop_comp:?}").contains("true"), "{prop_comp:?}");

    // 4. Lua hover
    let lua_doc = "return {\n  host = \"api.local\",\n  port = 9000,\n}\n";
    let mut st_lua = new_state_with_doc("file:///c.lua", F::Lua, lua_doc, Some(schema.clone()));
    let lua_hover =
        parse_resp(&st_lua.handle_hover(SV::Int64(6), Some(&pos_params("file:///c.lua", 2, 4))));
    let lua_md = s_get(s_get(&lua_hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .unwrap_or("");
    assert!(
        lua_md.contains(".port") && lua_md.contains("integer"),
        "{lua_md}"
    );

    // 5. Textproto hover & completion
    let tp_doc = "host: \"api.local\"\nport: 8080\n";
    let mut st_tp = new_state_with_doc(
        "file:///c.textproto",
        F::Textproto,
        tp_doc,
        Some(schema.clone()),
    );
    let tp_hover = parse_resp(
        &st_tp.handle_hover(SV::Int64(7), Some(&pos_params("file:///c.textproto", 0, 2))),
    );
    let tp_md = s_get(s_get(&tp_hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .unwrap_or("");
    assert!(
        tp_md.contains(".host") && tp_md.contains("Bind hostname"),
        "{tp_md}"
    );

    // 6. JSON5 hover with comments & unquoted keys
    let j5_doc = "{\n  // comment\n  host: 'api.local',\n  port: 443,\n}\n";
    let mut st_j5 = new_state_with_doc("file:///c.json5", F::Json5, j5_doc, Some(schema));
    let j5_hover =
        parse_resp(&st_j5.handle_hover(SV::Int64(8), Some(&pos_params("file:///c.json5", 3, 4))));
    let j5_md = s_get(s_get(&j5_hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .unwrap_or("");
    assert!(
        j5_md.contains(".port") && j5_md.contains("TCP listening port"),
        "{j5_md}"
    );
}

#[test]
fn toml_lossless_code_actions_and_block_to_flow_reflow_preserve_comments() {
    let schema = load_test_schema(CONFIG_SCHEMA);
    let toml = "# toml header\nhost = \"127.0.0.1\" # keep host comment\nport = \"8080\" # keep port comment\nunknown_k = 1\n";
    let mut st = new_state_with_doc("file:///cfg.toml", F::Toml, toml, Some(schema));
    let resp = parse_resp(&st.handle_code_action(
        SV::Int64(1),
        Some(&code_action_params("file:///cfg.toml", 0, 0, 4, 0)),
    ));
    let SV::List(actions) = s_get(&resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let apply_toml = |needle: &str| -> String {
        let act = actions
            .iter()
            .find(|a| s_str(a, "title").is_some_and(|t| t.contains(needle)))
            .unwrap_or_else(|| panic!("missing '{needle}' in {actions:?}"));
        let SV::List(edits) = s_get(
            s_get(s_get(act, "edit").unwrap(), "changes").unwrap(),
            "file:///cfg.toml",
        )
        .unwrap() else {
            panic!("expected edits");
        };
        apply_lsp_edits(toml, edits, PosEncoding::Utf16)
    };

    let coerced = apply_toml("Coerce '.port' to integer");
    assert!(
        coerced.contains("port = 8080 # keep port comment"),
        "{coerced}"
    );
    assert!(coerced.contains("# toml header"), "{coerced}");
    assert!(coerced.contains("# keep host comment"), "{coerced}");

    let removed = apply_toml("Remove disallowed property 'unknown_k'");
    assert!(!removed.contains("unknown_k"), "{removed}");
    assert!(removed.contains("# toml header"), "{removed}");
    assert!(removed.contains("# keep host comment"), "{removed}");

    // Block -> Flow reflow on multiline JSON object.
    let block_json = "{\n  \"a\": 1,\n  \"b\": 2\n}\n";
    let mut st_b = new_state_with_doc("file:///b.json", F::Json, block_json, None);
    let b_resp = parse_resp(&st_b.handle_code_action(
        SV::Int64(2),
        Some(&code_action_params("file:///b.json", 0, 0, 3, 1)),
    ));
    let SV::List(b_actions) = s_get(&b_resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let b2f = b_actions
        .iter()
        .find(|a| s_str(a, "title") == Some("Convert block to flow style"))
        .expect("block to flow action");
    let SV::List(b_edits) = s_get(
        s_get(s_get(b2f, "edit").unwrap(), "changes").unwrap(),
        "file:///b.json",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let flowed = apply_lsp_edits(block_json, b_edits, PosEncoding::Utf16);
    assert_eq!(flowed.trim(), "{\"a\": 1, \"b\": 2}");
}

#[test]
fn utf16_surrogate_same_line_rename_and_offline_schema_guard() {
    // Emoji `🚀` is 4 UTF-8 bytes / 2 UTF-16 code units before `*a` on the same line!
    let yaml = "def: &a 1\nmsg: \"🚀\" # note\nref: \"🚀\" # pad\nitems: [\"🚀\", *a]\n";
    let mut st = new_state_with_doc("file:///u16.yaml", F::Yaml, yaml, None);
    // Line 3: `items: ["🚀", *a]`
    // UTF-16 indices: i(0)t(1)e(2)m(3)s(4):(5) (6)[(7)"(8)🚀(9,10)"(11),(12) (13)*(14)a(15)](16)
    let def = parse_resp(
        &st.handle_definition(SV::Int64(1), Some(&pos_params("file:///u16.yaml", 3, 14))),
    );
    let def_line = s_usize(
        s_get(
            s_get(s_get(&def, "result").unwrap(), "range").unwrap(),
            "start",
        )
        .unwrap(),
        "line",
    );
    assert_eq!(def_line, Some(0));

    let ren = parse_resp(&st.handle_rename(
        SV::Int64(2),
        Some(&rename_params("file:///u16.yaml", 3, 15, "alpha")),
    ));
    let SV::List(edits) = s_get(
        s_get(s_get(&ren, "result").unwrap(), "changes").unwrap(),
        "file:///u16.yaml",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let updated = apply_lsp_edits(yaml, edits, PosEncoding::Utf16);
    assert!(updated.contains("def: &alpha 1"), "{updated}");
    assert!(updated.contains("items: [\"🚀\", *alpha]"), "{updated}");

    // Remote `$schema` URLs must NEVER be loaded (strictly offline).
    assert_eq!(
        extract_local_schema_path(
            "file:///tmp/x.json",
            r#"{"$schema": "https://json-schema.org/draft/2020-12/schema"}"#,
            F::Json,
            &[],
        ),
        None
    );

    // JSONC Draft-07 `definitions` rename preserves comments.
    let jc = "// draft-07 schema\n{\n  \"definitions\": {\n    \"Item\": { \"type\": \"string\" } // def\n  },\n  \"items\": { \"$ref\": \"#/definitions/Item\" }\n}\n";
    let mut st_jc = new_state_with_doc("file:///d7.jsonc", F::Jsonc, jc, None);
    let jc_ren = parse_resp(&st_jc.handle_rename(
        SV::Int64(3),
        Some(&rename_params("file:///d7.jsonc", 5, 36, "Entry")),
    ));
    let SV::List(jc_edits) = s_get(
        s_get(s_get(&jc_ren, "result").unwrap(), "changes").unwrap(),
        "file:///d7.jsonc",
    )
    .unwrap() else {
        panic!("expected edits");
    };
    let jc_out = apply_lsp_edits(jc, jc_edits, PosEncoding::Utf16);
    assert!(
        jc_out.contains("\"Entry\": { \"type\": \"string\" } // def"),
        "{jc_out}"
    );
    assert!(
        jc_out.contains("\"$ref\": \"#/definitions/Entry\""),
        "{jc_out}"
    );
    assert!(jc_out.contains("// draft-07 schema"), "{jc_out}");
}

// ============================================================================
// Phase B Review Fix Regression Tests
// ============================================================================

#[test]
fn schema_jail_blocks_traversal_absolute_escaping_uri_and_symlinks() {
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!("stury_lsp_jail_{}_{nanos}", std::process::id()));
    let ws = base.join("ws");
    let sub = ws.join("sub");
    let schemas = ws.join("schemas");
    let outside = base.join("outside.schema.json");
    fs::create_dir_all(&sub).unwrap();
    fs::create_dir_all(&schemas).unwrap();
    let valid_schema = r#"{"type":"object","properties":{"x":{"type":"integer"}}}"#;
    let in_ws_schema = schemas.join("ok.schema.json");
    fs::write(&in_ws_schema, valid_schema).unwrap();
    fs::write(&outside, valid_schema).unwrap();

    let doc_path = sub.join("cfg.json");
    let doc_uri = format!("file://{}", doc_path.display());
    let ws_roots = vec![ws.clone()];

    // 1. Traversal escaping workspace root (`../../../../etc/hosts` and `../../outside.schema.json`) MUST be blocked.
    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "../../../../etc/hosts"}"#,
            F::Json,
            &ws_roots,
        ),
        None
    );
    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "../../outside.schema.json"}"#,
            F::Json,
            &ws_roots,
        ),
        None
    );

    // 2. Absolute filesystem path (`/abs/path.json` and real existing absolute path) MUST be blocked.
    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "/abs/path.json"}"#,
            F::Json,
            &ws_roots
        ),
        None
    );
    let abs_ref = format!(r#"{{"$schema": "{}"}}"#, outside.display());
    assert_eq!(
        extract_local_schema_path(&doc_uri, &abs_ref, F::Json, &ws_roots),
        None
    );
    let abs_in_ws_ref = format!(r#"{{"$schema": "{}"}}"#, in_ws_schema.display());
    assert_eq!(
        extract_local_schema_path(&doc_uri, &abs_in_ws_ref, F::Json, &ws_roots),
        None
    );

    // 3. `file://` URI escaping workspace root MUST be blocked.
    let esc_uri_ref = format!(r#"{{"$schema": "file://{}"}}"#, outside.display());
    assert_eq!(
        extract_local_schema_path(&doc_uri, &esc_uri_ref, F::Json, &ws_roots),
        None
    );

    // 4. Symlink inside workspace pointing outside MUST be blocked.
    #[cfg(unix)]
    {
        let link = schemas.join("escape_link.json");
        std::os::unix::fs::symlink(&outside, &link).unwrap();
        assert_eq!(
            extract_local_schema_path(
                &doc_uri,
                r#"{"$schema": "../schemas/escape_link.json"}"#,
                F::Json,
                &ws_roots,
            ),
            None
        );
    }

    // 5. Legitimate relative `$schema` inside workspace root IS allowed.
    let ok = extract_local_schema_path(
        &doc_uri,
        r#"{"$schema": "../schemas/ok.schema.json"}"#,
        F::Json,
        &ws_roots,
    );
    assert_eq!(ok, Some(fs::canonicalize(&in_ws_schema).unwrap()));

    // 6. Without workspace root, fallback jail is doc's parent dir -> `../schemas/ok.schema.json` blocked!
    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "../schemas/ok.schema.json"}"#,
            F::Json,
            &[],
        ),
        None
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn uri_to_local_path_decodes_utf8_percent_encoding() {
    let p = uri_to_local_path("file:///tmp/caf%C3%A9/a%20b.json").expect("utf8 path");
    assert_eq!(p.to_str(), Some("/tmp/café/a b.json"));
    // Invalid UTF-8 byte sequence and NUL bytes must be rejected.
    assert_eq!(uri_to_local_path("file:///tmp/%FF%FE.json"), None);
    assert_eq!(uri_to_local_path("file:///tmp/a%00b.json"), None);
}

#[test]
fn doubly_recursive_schema_hover_and_completion_return_instantly() {
    let recursive_schema = r##"{
        "$defs": {
            "Node": {
                "type": "object",
                "description": "Binary tree node",
                "properties": {
                    "val": { "type": "integer", "description": "Node value" },
                    "left": { "$ref": "#/$defs/Node" },
                    "right": { "$ref": "#/$defs/Node" }
                }
            }
        },
        "$ref": "#/$defs/Node"
    }"##;
    let doc = "{\n  \"val\": 1,\n  \"left\": {\n    \"val\": 2\n  }\n}\n";
    let mut st = new_state_with_doc(
        "file:///tree.json",
        F::Json,
        doc,
        Some(load_test_schema(recursive_schema)),
    );

    let start = std::time::Instant::now();
    let hover =
        parse_resp(&st.handle_hover(SV::Int64(1), Some(&pos_params("file:///tree.json", 1, 4))));
    let md = s_get(s_get(&hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .expect("hover markdown");
    assert!(md.contains("Node value") && md.contains("integer"), "{md}");

    let comp = parse_resp(
        &st.handle_completion(SV::Int64(2), Some(&pos_params("file:///tree.json", 2, 11))),
    );
    let SV::List(items) = s_get(&comp, "result").unwrap() else {
        panic!("expected completion list");
    };
    assert!(
        items.iter().any(|it| s_str(it, "label") == Some("left"))
            && items.iter().any(|it| s_str(it, "label") == Some("right")),
        "{items:?}"
    );
    assert!(
        start.elapsed() < std::time::Duration::from_secs(2),
        "doubly-recursive schema took {:?}",
        start.elapsed()
    );
}

#[test]
fn coercion_strict_rfc8259_and_sibling_missing_required_dedup() {
    let int_ty = vec!["integer".to_owned()];
    let num_ty = vec!["number".to_owned()];
    let bool_ty = vec!["boolean".to_owned()];
    let null_ty = vec!["null".to_owned()];

    // Strict rejections: leading zeros, '+', whitespace, '.5', '1.', precision-losing floats, 2^63 float.
    for bad_int in ["0123", "-0123", "+42", " 42 ", "42 ", ".5", "1.", "1.0", ""] {
        assert!(
            coerce_unambiguous_scalar(&SV::Utf8(bad_int.into()), &int_ty).is_none(),
            "should reject int '{bad_int}'"
        );
    }
    for bad_num in [
        "0123",
        "+1.5",
        " 1.5 ",
        ".5",
        "1.",
        "9007199254740993.0",
        "1.234567890123456789012",
        "1e-400",
        "1e400",
    ] {
        assert!(
            coerce_unambiguous_scalar(&SV::Utf8(bad_num.into()), &num_ty).is_none(),
            "should reject num '{bad_num}'"
        );
    }
    assert!(coerce_unambiguous_scalar(&SV::Utf8(" true ".into()), &bool_ty).is_none());
    assert!(coerce_unambiguous_scalar(&SV::Utf8(" null ".into()), &null_ty).is_none());
    // 2^63 (9223372036854775808.0) overflows i64 and must be rejected!
    assert!(
        coerce_unambiguous_scalar(&SV::Float64(9_223_372_036_854_775_808.0), &int_ty).is_none()
    );

    // Strict acceptances:
    assert!(coerce_unambiguous_scalar(&SV::Utf8("0".into()), &int_ty).is_some());
    assert!(coerce_unambiguous_scalar(&SV::Utf8("-42".into()), &int_ty).is_some());
    assert!(coerce_unambiguous_scalar(&SV::Utf8("3.14".into()), &num_ty).is_some());
    assert!(coerce_unambiguous_scalar(&SV::Utf8("true".into()), &bool_ty).is_some());
    assert!(coerce_unambiguous_scalar(&SV::Utf8("null".into()), &null_ty).is_some());
    assert!(coerce_unambiguous_scalar(&SV::Float64(i64::MIN as f64), &int_ty).is_some());

    // Sibling objects missing the same required key MUST each receive their own quick-fix!
    let sib_schema = load_test_schema(
        r#"{
            "type": "object",
            "properties": {
                "a": { "type": "object", "required": ["id"], "properties": { "id": { "type": "integer", "default": 1 } } },
                "b": { "type": "object", "required": ["id"], "properties": { "id": { "type": "integer", "default": 2 } } }
            }
        }"#,
    );
    let doc = "{\n  \"a\": {},\n  \"b\": {}\n}\n";
    let mut st = new_state_with_doc("file:///sib.json", F::Json, doc, Some(sib_schema));
    let resp = parse_resp(&st.handle_code_action(
        SV::Int64(1),
        Some(&code_action_params("file:///sib.json", 0, 0, 3, 1)),
    ));
    let SV::List(actions) = s_get(&resp, "result").unwrap() else {
        panic!("expected actions");
    };
    let titles: Vec<&str> = actions.iter().filter_map(|a| s_str(a, "title")).collect();
    assert!(
        titles
            .iter()
            .any(|t| t.contains("'id'") && t.contains(".a")),
        "missing quickfix for .a: {titles:?}"
    );
    assert!(
        titles
            .iter()
            .any(|t| t.contains("'id'") && t.contains(".b")),
        "missing quickfix for .b: {titles:?}"
    );
}

#[test]
fn nav_rename_correctness_json_escapes_xml_attrs_hcl_directives_yaml_multidoc() {
    // 1. Arbitrary local JSON pointer `#/properties/foo`: definition works, rename disallowed.
    let ptr_doc = "{\n  \"properties\": {\n    \"foo\": { \"type\": \"string\" },\n    \"bar\": { \"$ref\": \"#/properties/foo\" }\n  }\n}\n";
    let mut st_ptr = new_state_with_doc("file:///ptr.json", F::Json, ptr_doc, None);
    let def_ptr = parse_resp(
        &st_ptr.handle_definition(SV::Int64(1), Some(&pos_params("file:///ptr.json", 3, 25))),
    );
    assert!(
        s_get(&def_ptr, "result").is_some_and(|v| !matches!(v, SV::Null)),
        "expected definition for arbitrary pointer: {def_ptr:?}"
    );
    let prep_ptr = parse_resp(
        &st_ptr.handle_prepare_rename(SV::Int64(2), Some(&pos_params("file:///ptr.json", 3, 25))),
    );
    assert_eq!(s_get(&prep_ptr, "result"), Some(&SV::Null));
    let ren_ptr = parse_resp(&st_ptr.handle_rename(
        SV::Int64(3),
        Some(&rename_params("file:///ptr.json", 3, 25, "baz")),
    ));
    assert_eq!(s_get(&ren_ptr, "result"), Some(&SV::Null));

    // 2. JSON escapes (`\/`, `\uXXXX`) in `$ref` never slice mid-escape on rename!
    let esc_doc = "{\n  \"$defs\": {\n    \"User\": { \"type\": \"string\" }\n  },\n  \"properties\": {\n    \"owner\": { \"$ref\": \"#\\/$defs\\/\\u0055ser\" }\n  }\n}\n";
    let mut st_esc = new_state_with_doc("file:///esc.json", F::Json, esc_doc, None);
    let ren_esc = parse_resp(&st_esc.handle_rename(
        SV::Int64(4),
        Some(&rename_params("file:///esc.json", 5, 30, "Account")),
    ));
    let SV::List(esc_edits) = s_get(
        s_get(s_get(&ren_esc, "result").unwrap(), "changes").unwrap(),
        "file:///esc.json",
    )
    .unwrap() else {
        panic!("expected rename edits for escaped ref: {ren_esc:?}");
    };
    let esc_out = apply_lsp_edits(esc_doc, esc_edits, PosEncoding::Utf16);
    assert!(
        fjson::build_with_options(esc_out.as_bytes(), fjson::ParseOptions::default()).is_ok(),
        "renamed escaped JSON must remain valid JSON:\n{esc_out}"
    );
    assert!(esc_out.contains("\"Account\""), "{esc_out}");
    assert!(esc_out.contains("#\\/$defs\\/Account"), "{esc_out}");

    // 3. XML `fill="#abc"` / `color="#abc"` must NOT be treated as ID references!
    let svg = "<svg>\n  <defs><g id=\"abc\"/></defs>\n  <rect fill=\"#abc\" color=\"#abc\"/>\n  <a href=\"#abc\"/>\n</svg>\n";
    let mut st_svg = new_state_with_doc("file:///img.xml", F::Xml, svg, None);
    // Hovering/definition on `fill="#abc"` (line 2, col 15) must return null.
    let fill_def = parse_resp(
        &st_svg.handle_definition(SV::Int64(5), Some(&pos_params("file:///img.xml", 2, 15))),
    );
    assert_eq!(s_get(&fill_def, "result"), Some(&SV::Null));
    // Renaming `id="abc"` -> `xyz` must ONLY update `id` and `href`, NOT `fill` or `color`!
    let svg_ren = parse_resp(&st_svg.handle_rename(
        SV::Int64(6),
        Some(&rename_params("file:///img.xml", 1, 16, "xyz")),
    ));
    let SV::List(svg_edits) = s_get(
        s_get(s_get(&svg_ren, "result").unwrap(), "changes").unwrap(),
        "file:///img.xml",
    )
    .unwrap() else {
        panic!("expected svg edits");
    };
    let svg_out = apply_lsp_edits(svg, svg_edits, PosEncoding::Utf16);
    assert!(svg_out.contains("id=\"xyz\""), "{svg_out}");
    assert!(svg_out.contains("href=\"#xyz\""), "{svg_out}");
    assert!(
        svg_out.contains("fill=\"#abc\" color=\"#abc\""),
        "color attrs must remain untouched:\n{svg_out}"
    );

    // 4. HCL `%{if local.flag}` / `%{for ... in local.flag}` & comments with `}` inside `${...}`.
    let hcl = "locals {\n  flag = true\n}\noutput \"o\" {\n  value = \"%{if local.flag}yes%{endif}-${/* } */ local.flag}\"\n}\n";
    let mut st_hcl = new_state_with_doc("file:///dir.tf", F::Hcl, hcl, None);
    let hcl_ren = parse_resp(&st_hcl.handle_rename(
        SV::Int64(7),
        Some(&rename_params("file:///dir.tf", 1, 3, "enabled")),
    ));
    let SV::List(hcl_edits) = s_get(
        s_get(s_get(&hcl_ren, "result").unwrap(), "changes").unwrap(),
        "file:///dir.tf",
    )
    .unwrap() else {
        panic!("expected hcl edits");
    };
    let hcl_out = apply_lsp_edits(hcl, hcl_edits, PosEncoding::Utf16);
    assert_eq!(hcl_out.matches("enabled").count(), 3, "{hcl_out}");

    // 5. YAML multi-document `---` resets `active_anchors` (doc 2 alias must not bind to doc 1).
    let ymd = "---\na: &x 1\nb: *x\n---\nc: *x\n";
    let mut st_ymd = new_state_with_doc("file:///multi.yaml", F::Yaml, ymd, None);
    // Line 4 col 4 (`*x` in second doc) must NOT resolve to line 1 `&x`.
    let ymd_def = parse_resp(
        &st_ymd.handle_definition(SV::Int64(8), Some(&pos_params("file:///multi.yaml", 4, 4))),
    );
    assert_eq!(s_get(&ymd_def, "result"), Some(&SV::Null));
    // Renaming `&x` in doc 1 (line 1 col 4) must ONLY update doc 1 (2 edits, NOT doc 2's `*x`).
    let ymd_ren = parse_resp(&st_ymd.handle_rename(
        SV::Int64(9),
        Some(&rename_params("file:///multi.yaml", 1, 4, "y")),
    ));
    let SV::List(ymd_edits) = s_get(
        s_get(s_get(&ymd_ren, "result").unwrap(), "changes").unwrap(),
        "file:///multi.yaml",
    )
    .unwrap() else {
        panic!("expected ymd edits");
    };
    assert_eq!(ymd_edits.len(), 2, "{ymd_edits:?}");
}

#[test]
fn xml_cst_element_path_markdown_format_and_utf8_diag_span() {
    // 1. XML CST element tag-name resolution restores `.service.port` hover path.
    let xml_schema = load_test_schema(
        r#"{
            "type": "object",
            "properties": {
                "service": {
                    "type": "object",
                    "properties": {
                        "port": { "type": "string", "description": "XML service port" }
                    }
                }
            }
        }"#,
    );
    let xml = "<service><port>8080</port></service>";
    let mut st_xml = new_state_with_doc("file:///svc.xml", F::Xml, xml, Some(xml_schema));
    let xml_hover =
        parse_resp(&st_xml.handle_hover(SV::Int64(1), Some(&pos_params("file:///svc.xml", 0, 16))));
    let xml_md = s_get(s_get(&xml_hover, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .expect("xml hover");
    assert!(
        xml_md.contains(".service.port") && xml_md.contains("XML service port"),
        "{xml_md}"
    );

    // 2. `resolve_format` maps `markdown` and `md` to `F::Markdown`.
    let o = CliOptions::default();
    let st_fmt = LspState::new(&o, None, None);
    assert_eq!(
        st_fmt.resolve_format("file:///a", Some("markdown")),
        F::Markdown
    );
    assert_eq!(st_fmt.resolve_format("file:///a", Some("md")), F::Markdown);

    // 3. Multi-byte UTF-8 syntax error advances end col by 1 UTF-8 char (not 1 byte) & clamps before newline.
    let mut st_diag = new_state_with_doc("file:///bad.json", F::Json, "é", None);
    let notif = parse_resp(
        &st_diag
            .build_diagnostics_notification("file:///bad.json")
            .unwrap(),
    );
    let SV::List(diags) = s_get(s_get(&notif, "params").unwrap(), "diagnostics").unwrap() else {
        panic!("expected diagnostics");
    };
    let r = s_get(&diags[0], "range").unwrap();
    let sc = s_usize(s_get(r, "start").unwrap(), "character").unwrap();
    let ec = s_usize(s_get(r, "end").unwrap(), "character").unwrap();
    assert_eq!(
        (sc, ec),
        (0, 1),
        "expected 1-char UTF-16 span on 'é': {r:?}"
    );
}

#[test]
fn did_change_cached_line_index_and_bounded_parsed_cache() {
    let o = CliOptions {
        lsp_no_formatting: true,
        ..CliOptions::default()
    };
    let mut st = LspState::new(&o, None, None);
    let mut sink = Vec::new();

    // Open 3 docs and warm parsed cache -> LRU must stay <= MAX_PARSED_CACHE (2).
    for (i, uri) in ["file:///1.json", "file:///2.json", "file:///3.json"]
        .iter()
        .enumerate()
    {
        st.handle_notification(
            "textDocument/didOpen",
            Some(&s_obj(vec![sf(
                "textDocument",
                s_obj(vec![
                    ss("uri", *uri),
                    ss("languageId", "json"),
                    sf("version", SV::Int64(1)),
                    ss("text", format!("{{\"k\": {}}}", i)),
                ]),
            )])),
            &mut sink,
        );
        let _ = st.handle_hover(SV::Int64(i as i64 + 1), Some(&pos_params(uri, 0, 2)));
        assert!(st.parsed_cache.len() <= super::MAX_PARSED_CACHE);
    }
    assert_eq!(st.parsed_cache.len(), super::MAX_PARSED_CACHE);

    // Multi-change didChange: same-line edit followed by newline insertion, verifying cached LineIndex.
    st.handle_notification(
        "textDocument/didChange",
        Some(&s_obj(vec![
            sf(
                "textDocument",
                s_obj(vec![
                    ss("uri", "file:///3.json"),
                    sf("version", SV::Int64(2)),
                ]),
            ),
            sf(
                "contentChanges",
                SV::List(vec![
                    s_obj(vec![
                        sf("range", super::lsp_range(0, 6, 0, 7)),
                        ss("text", "42"),
                    ]),
                    s_obj(vec![
                        sf("range", super::lsp_range(0, 8, 0, 8)),
                        ss("text", ",\n  \"b\": true"),
                    ]),
                ]),
            ),
        ])),
        &mut sink,
    );
    let doc = &st.docs["file:///3.json"];
    assert_eq!(doc.text, "{\"k\": 42,\n  \"b\": true}");
    assert_eq!(
        doc.line_index
            .to_byte_offset(&doc.text, 1, 2, PosEncoding::Utf16),
        Ok(12)
    );
    // Hover on line 1 `"b"` succeeds using refreshed cache & LineIndex.
    let h = parse_resp(&st.handle_hover(SV::Int64(99), Some(&pos_params("file:///3.json", 1, 3))));
    let md = s_get(s_get(&h, "result").unwrap(), "contents")
        .and_then(|c| s_str(c, "value"))
        .expect("hover after didChange");
    assert!(md.contains(".b"), "{md}");
}

#[test]
fn lsp_audit_fixes_multiroot_uri_didsave_symbols_and_aria_idrefs() {
    use super::{resolve_jailed_schema_path, s_i64};
    use std::path::PathBuf;
    use stury::host::os_seed;

    // 1. uri_to_local_path rejects non-localhost authorities, strips query/fragment, and handles Windows drive letters.
    assert_eq!(
        uri_to_local_path("file://evil.example.com/etc/passwd"),
        None
    );
    assert_eq!(
        uri_to_local_path("file://localhost/tmp/a.json?v=1#frag"),
        Some(PathBuf::from("/tmp/a.json"))
    );
    assert_eq!(
        uri_to_local_path("file:///tmp/b.json#sec"),
        Some(PathBuf::from("/tmp/b.json"))
    );
    assert_eq!(
        uri_to_local_path("file:///C:/Users/dev/app.json"),
        Some(PathBuf::from("C:/Users/dev/app.json"))
    );
    assert_eq!(
        uri_to_local_path("file:///C%3A/Users/dev/app.json?x=1"),
        Some(PathBuf::from("C:/Users/dev/app.json"))
    );

    // 2. Multi-root resolve_jailed_schema_path resolves file:// URI inside the second root.
    let base = std::env::temp_dir().join(format!("stury-lsp-multiroot-{:016x}", os_seed()));
    let r1 = base.join("root1");
    let r2 = base.join("root2");
    std::fs::create_dir_all(&r1).unwrap();
    std::fs::create_dir_all(&r2).unwrap();
    let s2 = r2.join("app.schema.json");
    std::fs::write(
        &s2,
        r#"{"type":"object","properties":{"port":{"type":"integer"}}}"#,
    )
    .unwrap();
    let d1 = r1.join("doc.json");
    std::fs::write(&d1, "{}").unwrap();
    let doc_uri = format!("file://{}", d1.display());
    let s2_uri = format!("file://{}", s2.display());
    let resolved = resolve_jailed_schema_path(&doc_uri, &s2_uri, &[r1.clone(), r2.clone()], None);
    assert!(
        resolved.is_some(),
        "file:// schema in second workspace root must resolve"
    );

    // 3. didSave on a cached schema file evicts it and refreshes dependent open documents.
    let mut st = LspState::new(&CliOptions::default(), None, None);
    st.workspace_roots = vec![r1.clone(), r2.clone()];
    let mut sink = Vec::new();
    let doc_text = format!(r#"{{"$schema":"{s2_uri}","port":"bad"}}"#);
    st.handle_notification(
        "textDocument/didOpen",
        Some(&s_obj(vec![sf(
            "textDocument",
            s_obj(vec![
                ss("uri", &doc_uri),
                ss("languageId", "json"),
                sf("version", SV::Int64(1)),
                ss("text", &doc_text),
            ]),
        )])),
        &mut sink,
    );
    let d_before = st
        .build_diagnostics_notification(&doc_uri)
        .expect("diags before");
    assert!(
        d_before.contains("integer") || d_before.contains("type"),
        "{d_before}"
    );

    // Now relax schema on disk to allow string and send didSave on the schema URI.
    std::fs::write(
        &s2,
        r#"{"type":"object","properties":{"port":{"type":"string"}}}"#,
    )
    .unwrap();
    sink.clear();
    st.handle_notification(
        "textDocument/didSave",
        Some(&s_obj(vec![sf(
            "textDocument",
            s_obj(vec![ss("uri", &s2_uri)]),
        )])),
        &mut sink,
    );
    let d_after = st
        .build_diagnostics_notification(&doc_uri)
        .expect("diags after");
    assert!(
        d_after.contains(r#""diagnostics":[]"#),
        "expected clean diagnostics after schema didSave eviction, got {d_after}"
    );

    // 4. textDocument/documentSymbol returns real line/column ranges (not all zero_range).
    let json_doc = "{\n  \"server\": {\n    \"port\": 8080\n  }\n}\n";
    let mut st_sym = new_state_with_doc("file:///sym.json", F::Json, json_doc, None);
    let sym_resp = parse_resp(&st_sym.handle_document_symbol(
        SV::Int64(1),
        Some(&s_obj(vec![sf(
            "textDocument",
            s_obj(vec![ss("uri", "file:///sym.json")]),
        )])),
    ));
    let SV::List(syms) = s_get(&sym_resp, "result").unwrap() else {
        panic!("expected symbol list: {sym_resp:?}");
    };
    let port_sym = syms
        .iter()
        .find(|s| s_str(s, "name") == Some(".server.port"))
        .expect("expected .server.port symbol");
    let port_start_line = s_get(port_sym, "location")
        .and_then(|l| s_get(l, "range"))
        .and_then(|r| s_get(r, "start"))
        .and_then(|p| s_i64(p, "line"));
    assert_eq!(
        port_start_line,
        Some(2),
        "expected line 2 for .server.port: {port_sym:?}"
    );

    // 5. aria-* IDREF attributes parse space-separated bare IDs (not #id).
    let html = "<section>\n  <h1 id=\"hdr\">Title</h1>\n  <p id=\"desc\">Info</p>\n  <div aria-labelledby=\"hdr desc\" aria-label=\"hdr\">Body</div>\n</section>\n";
    let mut st_aria = new_state_with_doc("file:///page.xml", F::Xml, html, None);
    // Definition on `desc` inside `aria-labelledby="hdr desc"` (line 3, col 28).
    let def_resp = parse_resp(
        &st_aria.handle_definition(SV::Int64(2), Some(&pos_params("file:///page.xml", 3, 28))),
    );
    let def_line = s_get(&def_resp, "result")
        .and_then(|r| s_get(r, "range"))
        .and_then(|r| s_get(r, "start"))
        .and_then(|p| s_i64(p, "line"));
    assert_eq!(
        def_line,
        Some(2),
        "expected definition at <p id=\"desc\"> line 2: {def_resp:?}"
    );

    // Rename `hdr` updates id="hdr" and aria-labelledby="hdr desc", NOT aria-label="hdr".
    let ren_resp = parse_resp(&st_aria.handle_rename(
        SV::Int64(3),
        Some(&rename_params("file:///page.xml", 1, 11, "heading")),
    ));
    let changes = s_get(s_get(&ren_resp, "result").unwrap(), "changes").unwrap();
    let SV::List(edits) = s_get(changes, "file:///page.xml").unwrap() else {
        panic!("expected rename edits: {ren_resp:?}");
    };
    assert_eq!(
        edits.len(),
        2,
        "expected exactly 2 edits (id + aria-labelledby, not aria-label): {edits:?}"
    );

    let _ = std::fs::remove_dir_all(&base);
}
