//! Comprehensive unit tests for `stury lsp` (completions, hover, lossless code actions,
//! go-to-definition, rename, UTF-16 positions, and bounded malformed-doc behavior).

#![forbid(unsafe_code)]

use std::fs;
use std::path::PathBuf;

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
use crate::cli::test_util::TempDir;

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
    fjson::build_with_options(raw.as_bytes(), fjson::ParseOptions::default())
        .expect("json")
        .to_scalar(0)
}

fn pos_obj(line: i64, ch: i64) -> SV {
    s_obj(vec![
        sf("line", SV::Int64(line)),
        sf("character", SV::Int64(ch)),
    ])
}

fn pos_params(uri: &str, line: i64, ch: i64) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf("position", pos_obj(line, ch)),
    ])
}

fn rename_params(uri: &str, line: i64, ch: i64, new_name: &str) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf("position", pos_obj(line, ch)),
        ss("newName", new_name),
    ])
}

fn code_action_params(uri: &str, sl: i64, sc: i64, el: i64, ec: i64) -> SV {
    s_obj(vec![
        sf("textDocument", s_obj(vec![ss("uri", uri)])),
        sf(
            "range",
            s_obj(vec![
                sf("start", pos_obj(sl, sc)),
                sf("end", pos_obj(el, ec)),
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
            let (sp, ep) = (
                s_get(r, "start").expect("start"),
                s_get(r, "end").expect("end"),
            );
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
            (s, en, s_str(e, "newText").unwrap().to_owned())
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
    let mut st = LspState::new(
        &CliOptions {
            lsp_no_formatting: false,
            ..CliOptions::default()
        },
        schema,
        None,
    );
    st.docs.insert(
        uri.to_owned(),
        DocEntry::new(fmt, 1, text.to_owned(), false),
    );
    st
}

fn hover_md(st: &mut LspState, uri: &str, l: i64, c: i64) -> String {
    let resp = parse_resp(&st.handle_hover(SV::Int64(1), Some(&pos_params(uri, l, c))));
    s_get(s_get(&resp, "result").unwrap(), "contents")
        .and_then(|v| s_str(v, "value"))
        .expect("hover markdown")
        .to_owned()
}

fn comp_items(st: &mut LspState, uri: &str, l: i64, c: i64) -> Vec<SV> {
    let resp = parse_resp(&st.handle_completion(SV::Int64(1), Some(&pos_params(uri, l, c))));
    let SV::List(items) = s_get(&resp, "result").unwrap() else {
        panic!("expected completion list: {resp:?}");
    };
    items.clone()
}

fn def_pos(st: &mut LspState, uri: &str, l: i64, c: i64) -> Option<(usize, usize)> {
    let resp = parse_resp(&st.handle_definition(SV::Int64(1), Some(&pos_params(uri, l, c))));
    let res = s_get(&resp, "result")?;
    if matches!(res, SV::Null) {
        return None;
    }
    let start = s_get(s_get(res, "range")?, "start")?;
    Some((s_usize(start, "line")?, s_usize(start, "character")?))
}

fn apply_rename(
    st: &mut LspState,
    uri: &str,
    l: i64,
    c: i64,
    new_name: &str,
    text: &str,
) -> (usize, String) {
    let resp =
        parse_resp(&st.handle_rename(SV::Int64(1), Some(&rename_params(uri, l, c, new_name))));
    let SV::List(edits) = s_get(
        s_get(s_get(&resp, "result").unwrap(), "changes").unwrap(),
        uri,
    )
    .unwrap() else {
        panic!("expected rename edits: {resp:?}");
    };
    (
        edits.len(),
        apply_lsp_edits(text, edits, PosEncoding::Utf16),
    )
}

fn code_actions(st: &mut LspState, uri: &str, sl: i64, sc: i64, el: i64, ec: i64) -> Vec<SV> {
    let resp = parse_resp(
        &st.handle_code_action(SV::Int64(1), Some(&code_action_params(uri, sl, sc, el, ec))),
    );
    let SV::List(actions) = s_get(&resp, "result").unwrap() else {
        panic!("expected actions: {resp:?}");
    };
    actions.clone()
}

fn apply_action(actions: &[SV], uri: &str, needle: &str, text: &str) -> String {
    let act = actions
        .iter()
        .find(|a| s_str(a, "title").is_some_and(|t| t.contains(needle)))
        .unwrap_or_else(|| panic!("action '{needle}' not found in {actions:?}"));
    let SV::List(edits) =
        s_get(s_get(s_get(act, "edit").unwrap(), "changes").unwrap(), uri).unwrap()
    else {
        panic!("expected edits");
    };
    apply_lsp_edits(text, edits, PosEncoding::Utf16)
}

fn did_open(st: &mut LspState, uri: &str, lang: &str, text: &str, sink: &mut Vec<u8>) {
    st.handle_notification(
        "textDocument/didOpen",
        Some(&s_obj(vec![sf(
            "textDocument",
            s_obj(vec![
                ss("uri", uri),
                ss("languageId", lang),
                sf("version", SV::Int64(1)),
                ss("text", text),
            ]),
        )])),
        sink,
    );
}

// ============================================================================
// Baseline regression tests (preserved from original lsp.rs)
// ============================================================================

#[test]
fn line_index_handles_crlf_lf_standalone_cr_and_surrogates() {
    let text = "a😀b\rc\r\nd\n";
    let idx = LineIndex::new(text);
    for (l, c, want) in [
        (0, 0, Ok(0)),
        (0, 1, Ok(1)),
        (0, 2, Err(())), // mid-surrogate
        (0, 3, Ok(5)),
        (0, 4, Ok(6)),
        (1, 0, Ok(7)),  // standalone \r
        (2, 0, Ok(10)), // \r\n
        (3, 0, Ok(12)), // \n
    ] {
        assert_eq!(
            idx.to_byte_offset(text, l, c, PosEncoding::Utf16),
            want,
            "({l},{c})"
        );
    }
    assert_eq!(idx.to_position(text, 5, PosEncoding::Utf16), (0, 3));
    assert_eq!(idx.to_position(text, 10, PosEncoding::Utf16), (2, 0));
}

#[test]
fn strict_json_single_span_fixes() {
    assert_eq!(find_trailing_comma("{\"a\": 1,}"), Some(7));
    for (src, want) in [
        ("{foo: 1}", Some((1, 4, "\"foo\""))),
        ("{'bar': 2}", Some((1, 6, "\"bar\""))),
        (r#"{"msg": "{foo: 1}, 'bar': 2, \"baz\": 3"}"#, None),
        ("[1, 'foo']", None),
        ("{\"a\": [1, 'foo'], 'b': 2}", Some((18, 21, "\"b\""))),
        ("{'a\\'b': 1}", Some((1, 7, "\"a'b\""))),
        ("{'a\"b': 1}", Some((1, 6, "\"a\\\"b\""))),
        (r#"{'a\"b': 1}"#, Some((1, 7, r#""a\"b""#))),
        (r#"{'a\\b': 1}"#, Some((1, 7, r#""a\\b""#))),
        ("{'foo'\n  : 1}", Some((1, 6, "\"foo\""))),
        ("{foo\r\n: 1}", Some((1, 4, "\"foo\""))),
    ] {
        assert_eq!(
            find_unquoted_or_single_quoted_key(src),
            want.map(|(a, b, s)| (a, b, s.to_owned())),
            "{src}"
        );
    }
}

#[test]
fn cancelled_ids_fifo_capped_and_sort_keys_skips_duplicates() {
    let mut st = LspState::new(
        &CliOptions {
            lsp_no_formatting: true,
            ..CliOptions::default()
        },
        None,
        None,
    );
    for i in 0..(MAX_CANCELLED_IDS + 5) {
        st.insert_cancelled_id(format!("i:{i}"));
    }
    assert_eq!(st.cancelled_ids.len(), MAX_CANCELLED_IDS);
    assert!(!st.remove_cancelled_id("i:0") && !st.remove_cancelled_id("i:4"));
    assert!(
        st.remove_cancelled_id("i:5")
            && st.remove_cancelled_id(&format!("i:{}", MAX_CANCELLED_IDS + 4))
    );

    let sort_result = |src: &str| -> Option<String> {
        let mut s = new_state_with_doc("file:///s.json", F::Json, src, None);
        let acts = code_actions(&mut s, "file:///s.json", 0, 0, 0, 0);
        let act = acts
            .iter()
            .find(|a| s_str(a, "title") == Some("Sort object keys"))?;
        let SV::List(edits) = s_get(s_get(s_get(act, "edit")?, "changes")?, "file:///s.json")?
        else {
            return None;
        };
        Some(apply_lsp_edits(src, edits, PosEncoding::Utf16))
    };

    for skipped in [
        r#"{"b":1,"a":2,"b":3}"#,
        r#"{"\u0061":1,"a":2}"#,
        "{\n  \"a\": 1,\n  \"b\": 2\n}",
        "[3, 1, 2]",
    ] {
        assert_eq!(sort_result(skipped), None, "{skipped}");
    }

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
    assert!(find_node_at_offset(&tape, 6).is_some());
    if let Ok(yt) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
        b"k: 'hello\\nworld'\n",
        F::Yaml,
        &ReadOptions::default(),
        |t, _| Ok(find_node_at_offset(t, 0).map(|(_, _, k, _)| k)),
    ) {
        assert!(yt.is_some());
    }
    for (bytes, want_kind) in [(&b"\xa1\x61a\xf6"[..], "object"), (&b"\xf6"[..], "null")] {
        if let Ok(hit) = stury::formats::dispatch::with_doc_tape::<_, SourceError>(
            bytes,
            F::Cbor,
            &ReadOptions::default(),
            |t, _| Ok(find_node_at_offset(t, 0)),
        ) {
            assert_eq!(hit, Some((0, ".".into(), want_kind, None)));
        }
    }
    let root_str = fjson::build_with_options(br#""hi""#, fjson::ParseOptions::default()).unwrap();
    assert_eq!(
        find_node_at_offset(&root_str, 0),
        Some((0, ".".into(), "string", None))
    );
}

#[test]
fn missing_method_with_id_returns_invalid_request() {
    let mut st = LspState::new(
        &CliOptions {
            lsp_no_formatting: true,
            ..CliOptions::default()
        },
        None,
        None,
    );
    let mut out = Vec::new();
    st.handle_message(br#"{"jsonrpc":"2.0","id":7}"#, &mut out);
    let s = String::from_utf8(out).unwrap();
    assert!(s.contains("-32600") && s.contains("Missing method"), "{s}");
}

#[test]
fn completion_escapes_json_keys_and_leaves_yaml_raw() {
    let mut st = LspState::new(
        &CliOptions {
            lsp_no_formatting: true,
            ..CliOptions::default()
        },
        None,
        None,
    );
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
    let mut sc = ValidateScratch::new();
    let rep = crate::cli::schema::validate_doc_bytes(
        &doc,
        F::Toml,
        br#"not = valid = toml"#,
        &ValidateOptions::default(),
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
            "type": "string", "minLength": 1, "pattern": "^[a-z0-9.-]+$",
            "default": "127.0.0.1", "description": "Bind hostname"
        },
        "port": {
            "type": "integer", "minimum": 1, "maximum": 65535,
            "default": 8080, "description": "TCP listening port"
        },
        "tls": { "type": "boolean", "default": false, "description": "Enable TLS termination" },
        "mode": {
            "type": "string", "enum": ["dev", "staging", "prod"],
            "default": "dev", "description": "Deployment environment"
        },
        "version": { "const": "v2", "description": "Fixed schema version" },
        "server": {
            "type": "object", "required": ["workers"],
            "properties": {
                "workers": {
                    "type": "integer", "minimum": 1, "maximum": 128,
                    "default": 4, "description": "Worker thread count"
                },
                "level": {
                    "type": "string", "enum": ["debug", "info", "warn", "error"],
                    "description": "Log verbosity"
                }
            }
        }
    }
}"#;

#[test]
fn initialize_advertises_universal_lsp_capabilities() {
    let mut st = LspState::new(&CliOptions::default(), None, None);
    let resp = parse_resp(&st.handle_initialize(SV::Int64(1), None));
    let caps = s_get(s_get(&resp, "result").unwrap(), "capabilities").unwrap();
    for k in ["hoverProvider", "codeActionProvider", "definitionProvider"] {
        assert_eq!(s_get(caps, k), Some(&SV::Bool(true)), "{k}");
    }
    assert_eq!(
        s_get(s_get(caps, "renameProvider").unwrap(), "prepareProvider"),
        Some(&SV::Bool(true))
    );
    assert!(matches!(
        s_get(s_get(caps, "completionProvider").unwrap(), "triggerCharacters"),
        Some(SV::List(xs)) if !xs.is_empty()
    ));
}

#[test]
fn schema_completions_keys_enums_const_default_booleans_across_formats() {
    let schema = load_test_schema(CONFIG_SCHEMA);

    // 1. YAML enum value & nested key completion.
    let mut st_yaml = new_state_with_doc(
        "file:///cfg.yaml",
        F::Yaml,
        "host: localhost\nmode: \nserver:\n  \n",
        Some(schema.clone()),
    );
    let enum_items = comp_items(&mut st_yaml, "file:///cfg.yaml", 1, 6);
    let enum_inserts: Vec<&str> = enum_items
        .iter()
        .filter_map(|it| s_str(it, "insertText"))
        .collect();
    for v in ["dev", "staging", "prod"] {
        assert!(enum_inserts.contains(&v), "{enum_inserts:?}");
    }
    let nested = comp_items(&mut st_yaml, "file:///cfg.yaml", 3, 2);
    let workers = nested
        .iter()
        .find(|it| s_str(it, "label") == Some("workers"))
        .expect("workers");
    assert_eq!(s_str(workers, "insertText"), Some("workers: "));
    let detail = s_str(workers, "detail").unwrap();
    assert!(
        detail.contains("integer") && detail.contains("required"),
        "{workers:?}"
    );
    let doc_md = s_get(workers, "documentation")
        .and_then(|d| s_str(d, "value"))
        .unwrap_or("");
    assert!(doc_md.contains("Worker thread count"), "{doc_md}");

    // 2. JSONC boolean & const completions.
    let mut st_json = new_state_with_doc(
        "file:///cfg.jsonc",
        F::Jsonc,
        "{\n  \"tls\": ,\n  \"version\": \n}",
        Some(schema.clone()),
    );
    let bool_items = comp_items(&mut st_json, "file:///cfg.jsonc", 1, 9);
    let bool_inserts: Vec<&str> = bool_items
        .iter()
        .filter_map(|it| s_str(it, "insertText"))
        .collect();
    assert!(
        bool_inserts.contains(&"true") && bool_inserts.contains(&"false"),
        "{bool_inserts:?}"
    );
    let const_items = comp_items(&mut st_json, "file:///cfg.jsonc", 2, 13);
    assert!(
        const_items
            .iter()
            .any(|it| s_str(it, "insertText") == Some("\"v2\"")
                && s_str(it, "detail") == Some("const")),
        "{const_items:?}"
    );

    // 3. TOML section-aware enum & key completion.
    let mut st_toml = new_state_with_doc(
        "file:///cfg.toml",
        F::Toml,
        "[server]\nlevel = \n",
        Some(schema.clone()),
    );
    let toml_items = comp_items(&mut st_toml, "file:///cfg.toml", 1, 8);
    assert!(
        toml_items
            .iter()
            .any(|it| s_str(it, "insertText") == Some("\"info\"")),
        "{toml_items:?}"
    );

    let mut st_toml_k =
        new_state_with_doc("file:///cfg2.toml", F::Toml, "[server]\n", Some(schema));
    let toml_k = comp_items(&mut st_toml_k, "file:///cfg2.toml", 1, 0);
    assert!(
        toml_k.iter().any(|it| s_str(it, "label") == Some("workers")
            && s_str(it, "insertText") == Some("workers = ")),
        "{toml_k:?}"
    );
}

#[test]
fn schema_hover_renders_rich_markdown_across_formats() {
    let schema = load_test_schema(CONFIG_SCHEMA);
    let mut st = new_state_with_doc(
        "file:///svc.yaml",
        F::Yaml,
        "# service\nhost: api.local\nport: 8080\nserver:\n  workers: 4\n",
        Some(schema.clone()),
    );
    let md = hover_md(&mut st, "file:///svc.yaml", 2, 1);
    for needle in [
        ".port",
        "integer",
        "required",
        "minimum",
        "maximum",
        "8080",
        "TCP listening port",
    ] {
        assert!(md.contains(needle), "missing '{needle}' in {md}");
    }

    // Hover on nested `workers` in TOML with UTF-16 emoji on preceding line.
    let mut st_t = new_state_with_doc(
        "file:///svc.toml",
        F::Toml,
        "# 🚀 server\n[server]\nworkers = 4\n",
        Some(schema),
    );
    let md_t = hover_md(&mut st_t, "file:///svc.toml", 2, 2);
    for needle in [".server.workers", "Worker thread count", "required"] {
        assert!(md_t.contains(needle), "missing '{needle}' in {md_t}");
    }
}

// ============================================================================
// Deliverable 2: Lossless EditSession Code Actions (preserving comments!)
// ============================================================================

#[test]
fn lossless_code_actions_preserve_comments_yaml_jsonc_toml() {
    let schema = load_test_schema(CONFIG_SCHEMA);

    // 1. YAML: missing required `port`, coercible `tls`, disallowed `extra`, unsorted keys + comments.
    let yaml = "# top banner comment\nhost: localhost # inline host comment\ntls: \"true\" # inline tls\nextra: 99\n";
    let mut st = new_state_with_doc("file:///app.yaml", F::Yaml, yaml, Some(schema.clone()));
    let actions = code_actions(&mut st, "file:///app.yaml", 0, 0, 4, 0);
    let titles: Vec<&str> = actions.iter().filter_map(|a| s_str(a, "title")).collect();
    for needle in [
        "Add missing required property 'port'",
        "Coerce '.tls' to boolean",
        "Remove disallowed property 'extra'",
        "Sort object keys",
    ] {
        assert!(
            titles.iter().any(|t| t.contains(needle)),
            "missing '{needle}' in {titles:?}"
        );
    }

    let added = apply_action(
        &actions,
        "file:///app.yaml",
        "Add missing required property 'port'",
        yaml,
    );
    for s in [
        "port: 8080",
        "# top banner comment",
        "# inline host comment",
        "# inline tls",
    ] {
        assert!(added.contains(s), "{added}");
    }
    let coerced = apply_action(
        &actions,
        "file:///app.yaml",
        "Coerce '.tls' to boolean",
        yaml,
    );
    for s in [
        "tls: true # inline tls",
        "# top banner comment",
        "# inline host comment",
    ] {
        assert!(coerced.contains(s), "{coerced}");
    }
    let removed = apply_action(
        &actions,
        "file:///app.yaml",
        "Remove disallowed property 'extra'",
        yaml,
    );
    assert!(
        !removed.contains("extra")
            && removed.contains("# top banner comment")
            && removed.contains("# inline host comment"),
        "{removed}"
    );
    let sorted = apply_action(&actions, "file:///app.yaml", "Sort object keys", yaml);
    assert!(
        sorted.find("extra:").unwrap() < sorted.find("host:").unwrap()
            && sorted.find("host:").unwrap() < sorted.find("tls:").unwrap(),
        "{sorted}"
    );
    for s in [
        "# top banner comment",
        "# inline host comment",
        "# inline tls",
    ] {
        assert!(sorted.contains(s), "{sorted}");
    }

    // 2. JSONC: coerce `"42"` -> `42` preserving comments.
    let jsonc = "// header comment\n{\n  \"host\": \"example.com\",\n  \"port\": \"42\" // port comment\n}\n";
    let mut st_jc = new_state_with_doc("file:///c.jsonc", F::Jsonc, jsonc, Some(schema));
    let jc_acts = code_actions(&mut st_jc, "file:///c.jsonc", 3, 2, 3, 14);
    let coerced_jc = apply_action(
        &jc_acts,
        "file:///c.jsonc",
        "Coerce '.port' to integer",
        jsonc,
    );
    assert!(
        coerced_jc.contains("\"port\": 42 // port comment")
            && coerced_jc.contains("// header comment"),
        "{coerced_jc}"
    );

    // 3. Flow -> Block reflow on flow YAML.
    let flow_yaml = "items: {z: 1, a: 2}\n";
    let mut st_fl = new_state_with_doc("file:///fl.yaml", F::Yaml, flow_yaml, None);
    let fl_acts = code_actions(&mut st_fl, "file:///fl.yaml", 0, 8, 0, 12);
    let reflowed = apply_action(
        &fl_acts,
        "file:///fl.yaml",
        "Convert flow to block style",
        flow_yaml,
    );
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
    assert_eq!(def_pos(&mut st, "file:///deploy.yaml", 4, 8), Some((1, 10)));
    let prep = parse_resp(
        &st.handle_prepare_rename(SV::Int64(2), Some(&pos_params("file:///deploy.yaml", 4, 8))),
    );
    assert_eq!(
        s_str(s_get(&prep, "result").unwrap(), "placeholder"),
        Some("base")
    );
    let (n, renamed) = apply_rename(&mut st, "file:///deploy.yaml", 4, 8, "common", yaml);
    assert_eq!(n, 3);
    assert_eq!(
        renamed,
        "# shared defaults\ndefaults: &common\n  timeout: 30\nservices:\n  api: *common\n  worker: *common\n"
    );
}

#[test]
fn json_schema_ref_defs_and_anchor_definition_and_rename() {
    let doc = "{\n  \"$defs\": {\n    \"User\": { \"type\": \"object\" },\n    \"Tag\": { \"$anchor\": \"tagNode\", \"type\": \"string\" }\n  },\n  \"properties\": {\n    \"owner\": { \"$ref\": \"#/$defs/User\" },\n    \"reviewer\": { \"$ref\": \"#/$defs/User\" },\n    \"label\": { \"$ref\": \"#tagNode\" }\n  }\n}\n";
    let mut st = new_state_with_doc("file:///s.schema.json", F::Json, doc, None);

    assert_eq!(
        def_pos(&mut st, "file:///s.schema.json", 6, 26).map(|p| p.0),
        Some(2)
    );
    let (_, renamed) = apply_rename(&mut st, "file:///s.schema.json", 6, 26, "Account", doc);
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

    assert_eq!(
        def_pos(&mut st, "file:///s.schema.json", 8, 25).map(|p| p.0),
        Some(3)
    );
    let (_, anc_renamed) = apply_rename(&mut st, "file:///s.schema.json", 8, 25, "labelTag", doc);
    assert!(
        anc_renamed.contains("\"$anchor\": \"labelTag\"")
            && anc_renamed.contains("\"$ref\": \"#labelTag\""),
        "{anc_renamed}"
    );
}

#[test]
fn xml_id_and_idref_definition_and_rename() {
    let xml = "<doc>\n  <section xml:id=\"sec-1\">Intro</section>\n  <ref idref=\"sec-1\"/>\n  <link href=\"#sec-1\"/>\n</doc>\n";
    let mut st = new_state_with_doc("file:///book.xml", F::Xml, xml, None);
    assert_eq!(
        def_pos(&mut st, "file:///book.xml", 3, 16).map(|p| p.0),
        Some(1)
    );
    let (n, renamed) = apply_rename(&mut st, "file:///book.xml", 2, 16, "intro", xml);
    assert_eq!(n, 3);
    assert_eq!(
        renamed,
        "<doc>\n  <section xml:id=\"intro\">Intro</section>\n  <ref idref=\"intro\"/>\n  <link href=\"#intro\"/>\n</doc>\n"
    );
}

#[test]
fn hcl_locals_definition_and_rename() {
    let hcl = "# terraform config\nlocals {\n  env_name = \"prod\"\n}\n\nresource \"null_resource\" \"app\" {\n  tag = local.env_name\n  msg = \"deploy-${local.env_name}\"\n}\n";
    let mut st = new_state_with_doc("file:///main.tf", F::Hcl, hcl, None);
    assert_eq!(
        def_pos(&mut st, "file:///main.tf", 6, 16).map(|p| p.0),
        Some(2)
    );
    let prep = parse_resp(
        &st.handle_prepare_rename(SV::Int64(2), Some(&pos_params("file:///main.tf", 6, 16))),
    );
    assert_eq!(
        s_str(s_get(&prep, "result").unwrap(), "placeholder"),
        Some("env_name")
    );
    let (n, renamed) = apply_rename(&mut st, "file:///main.tf", 2, 4, "stage", hcl);
    assert_eq!(n, 3);
    for s in [
        "stage = \"prod\"",
        "tag = local.stage",
        "msg = \"deploy-${local.stage}\"",
        "# terraform config",
    ] {
        assert!(renamed.contains(s), "{renamed}");
    }
}

#[test]
fn malformed_and_oversized_docs_handled_safely() {
    let mut st = new_state_with_doc(
        "file:///broken.yaml",
        F::Yaml,
        "a: [1, 2\nb: {unclosed\n",
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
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
    for (uri, fmt, doc, l, c, needles) in [
        (
            "file:///c.hcl",
            F::Hcl,
            "host = \"localhost\"\nport = 8080\nmode = \n",
            1,
            2,
            &[".port", "TCP listening port"][..],
        ),
        (
            "file:///c.lua",
            F::Lua,
            "return {\n  host = \"api.local\",\n  port = 9000,\n}\n",
            2,
            4,
            &[".port", "integer"],
        ),
        (
            "file:///c.textproto",
            F::Textproto,
            "host: \"api.local\"\nport: 8080\n",
            0,
            2,
            &[".host", "Bind hostname"],
        ),
        (
            "file:///c.json5",
            F::Json5,
            "{\n  // comment\n  host: 'api.local',\n  port: 443,\n}\n",
            3,
            4,
            &[".port", "TCP listening port"],
        ),
    ] {
        let mut st = new_state_with_doc(uri, fmt, doc, Some(schema.clone()));
        let md = hover_md(&mut st, uri, l, c);
        for n in needles {
            assert!(md.contains(n), "{uri} missing '{n}' in {md}");
        }
    }
    for (uri, fmt, doc, l, c, needle) in [
        (
            "file:///c.hcl",
            F::Hcl,
            "host = \"localhost\"\nport = 8080\nmode = \n",
            2,
            7,
            "staging",
        ),
        (
            "file:///c.ini",
            F::Ini,
            "[server]\nworkers = 4\nlevel = \n",
            2,
            8,
            "warn",
        ),
        (
            "file:///a.env",
            F::Dotenv,
            "host=127.0.0.1\nmode=\n",
            1,
            5,
            "prod",
        ),
        (
            "file:///a.properties",
            F::Properties,
            "port=8080\ntls=\n",
            1,
            4,
            "true",
        ),
    ] {
        let mut st = new_state_with_doc(uri, fmt, doc, Some(schema.clone()));
        let resp = parse_resp(&st.handle_completion(SV::Int64(1), Some(&pos_params(uri, l, c))));
        assert!(format!("{resp:?}").contains(needle), "{uri}: {resp:?}");
    }
}

#[test]
fn toml_lossless_code_actions_and_block_to_flow_reflow_preserve_comments() {
    let toml = "# toml header\nhost = \"127.0.0.1\" # keep host comment\nport = \"8080\" # keep port comment\nunknown_k = 1\n";
    let mut st = new_state_with_doc(
        "file:///cfg.toml",
        F::Toml,
        toml,
        Some(load_test_schema(CONFIG_SCHEMA)),
    );
    let actions = code_actions(&mut st, "file:///cfg.toml", 0, 0, 4, 0);

    let coerced = apply_action(
        &actions,
        "file:///cfg.toml",
        "Coerce '.port' to integer",
        toml,
    );
    for s in [
        "port = 8080 # keep port comment",
        "# toml header",
        "# keep host comment",
    ] {
        assert!(coerced.contains(s), "{coerced}");
    }
    let removed = apply_action(
        &actions,
        "file:///cfg.toml",
        "Remove disallowed property 'unknown_k'",
        toml,
    );
    assert!(
        !removed.contains("unknown_k")
            && removed.contains("# toml header")
            && removed.contains("# keep host comment"),
        "{removed}"
    );

    let block_json = "{\n  \"a\": 1,\n  \"b\": 2\n}\n";
    let mut st_b = new_state_with_doc("file:///b.json", F::Json, block_json, None);
    let b_acts = code_actions(&mut st_b, "file:///b.json", 0, 0, 3, 1);
    let flowed = apply_action(
        &b_acts,
        "file:///b.json",
        "Convert block to flow style",
        block_json,
    );
    assert_eq!(flowed.trim(), "{\"a\": 1, \"b\": 2}");
}

#[test]
fn utf16_surrogate_same_line_rename_and_offline_schema_guard() {
    // Emoji `🚀` is 4 UTF-8 bytes / 2 UTF-16 code units before `*a` on line 3.
    let yaml = "def: &a 1\nmsg: \"🚀\" # note\nref: \"🚀\" # pad\nitems: [\"🚀\", *a]\n";
    let mut st = new_state_with_doc("file:///u16.yaml", F::Yaml, yaml, None);
    assert_eq!(
        def_pos(&mut st, "file:///u16.yaml", 3, 14).map(|p| p.0),
        Some(0)
    );
    let (_, updated) = apply_rename(&mut st, "file:///u16.yaml", 3, 15, "alpha", yaml);
    assert!(
        updated.contains("def: &alpha 1") && updated.contains("items: [\"🚀\", *alpha]"),
        "{updated}"
    );

    // Remote `$schema` URLs must NEVER be loaded (strictly offline).
    assert_eq!(
        extract_local_schema_path(
            "file:///tmp/x.json",
            r#"{"$schema": "https://json-schema.org/draft/2020-12/schema"}"#,
            F::Json,
            &[]
        ),
        None
    );

    // JSONC Draft-07 `definitions` rename preserves comments.
    let jc = "// draft-07 schema\n{\n  \"definitions\": {\n    \"Item\": { \"type\": \"string\" } // def\n  },\n  \"items\": { \"$ref\": \"#/definitions/Item\" }\n}\n";
    let mut st_jc = new_state_with_doc("file:///d7.jsonc", F::Jsonc, jc, None);
    let (_, jc_out) = apply_rename(&mut st_jc, "file:///d7.jsonc", 5, 36, "Entry", jc);
    for s in [
        "\"Entry\": { \"type\": \"string\" } // def",
        "\"$ref\": \"#/definitions/Entry\"",
        "// draft-07 schema",
    ] {
        assert!(jc_out.contains(s), "{jc_out}");
    }
}

// ============================================================================
// Phase B Review Fix Regression Tests
// ============================================================================

#[test]
fn schema_jail_blocks_traversal_absolute_escaping_uri_and_symlinks() {
    let base = TempDir::new("lsp_jail");
    let valid_schema = r#"{"type":"object","properties":{"x":{"type":"integer"}}}"#;
    let ws = base.join("ws");
    let sub = ws.join("sub");
    fs::create_dir_all(&sub).unwrap();
    let in_ws_schema = base.write("ws/schemas/ok.schema.json", valid_schema);
    let outside = base.write("outside.schema.json", valid_schema);
    let doc_uri = format!("file://{}", sub.join("cfg.json").display());
    let ws_roots = vec![ws];

    for bad_ref in [
        "../../../../etc/hosts".to_owned(),
        "../../outside.schema.json".to_owned(),
        "/abs/path.json".to_owned(),
        outside.display().to_string(),
        in_ws_schema.display().to_string(),
        format!("file://{}", outside.display()),
    ] {
        let doc = format!(r#"{{"$schema": "{bad_ref}"}}"#);
        assert_eq!(
            extract_local_schema_path(&doc_uri, &doc, F::Json, &ws_roots),
            None,
            "{bad_ref}"
        );
    }

    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&outside, ws_roots[0].join("schemas/escape_link.json")).unwrap();
        assert_eq!(
            extract_local_schema_path(
                &doc_uri,
                r#"{"$schema": "../schemas/escape_link.json"}"#,
                F::Json,
                &ws_roots
            ),
            None
        );
    }

    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "../schemas/ok.schema.json"}"#,
            F::Json,
            &ws_roots
        ),
        Some(fs::canonicalize(&in_ws_schema).unwrap())
    );
    // Without workspace root, fallback jail is doc's parent dir -> parent traversal blocked.
    assert_eq!(
        extract_local_schema_path(
            &doc_uri,
            r#"{"$schema": "../schemas/ok.schema.json"}"#,
            F::Json,
            &[]
        ),
        None
    );
}

#[test]
fn uri_to_local_path_decodes_utf8_percent_encoding() {
    assert_eq!(
        uri_to_local_path("file:///tmp/caf%C3%A9/a%20b.json")
            .as_deref()
            .and_then(|p| p.to_str()),
        Some("/tmp/café/a b.json")
    );
    assert_eq!(uri_to_local_path("file:///tmp/%FF%FE.json"), None);
    assert_eq!(uri_to_local_path("file:///tmp/a%00b.json"), None);
}

#[test]
fn doubly_recursive_schema_hover_and_completion_return_instantly() {
    let recursive = r##"{
        "$defs": {
            "Node": {
                "type": "object", "description": "Binary tree node",
                "properties": {
                    "val": { "type": "integer", "description": "Node value" },
                    "left": { "$ref": "#/$defs/Node" },
                    "right": { "$ref": "#/$defs/Node" }
                }
            }
        },
        "$ref": "#/$defs/Node"
    }"##;
    let mut st = new_state_with_doc(
        "file:///tree.json",
        F::Json,
        "{\n  \"val\": 1,\n  \"left\": {\n    \"val\": 2\n  }\n}\n",
        Some(load_test_schema(recursive)),
    );
    let start = std::time::Instant::now();
    let md = hover_md(&mut st, "file:///tree.json", 1, 4);
    assert!(md.contains("Node value") && md.contains("integer"), "{md}");
    let items = comp_items(&mut st, "file:///tree.json", 2, 11);
    assert!(
        items.iter().any(|it| s_str(it, "label") == Some("left"))
            && items.iter().any(|it| s_str(it, "label") == Some("right")),
        "{items:?}"
    );
    assert!(start.elapsed() < std::time::Duration::from_secs(2));
}

#[test]
fn coercion_strict_rfc8259_and_sibling_missing_required_dedup() {
    let (int_ty, num_ty, bool_ty, null_ty) = (
        vec!["integer".to_owned()],
        vec!["number".to_owned()],
        vec!["boolean".to_owned()],
        vec!["null".to_owned()],
    );
    for bad in ["0123", "-0123", "+42", " 42 ", "42 ", ".5", "1.", "1.0", ""] {
        assert!(
            coerce_unambiguous_scalar(&SV::Utf8(bad.into()), &int_ty).is_none(),
            "int '{bad}'"
        );
    }
    for bad in [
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
            coerce_unambiguous_scalar(&SV::Utf8(bad.into()), &num_ty).is_none(),
            "num '{bad}'"
        );
    }
    assert!(coerce_unambiguous_scalar(&SV::Utf8(" true ".into()), &bool_ty).is_none());
    assert!(coerce_unambiguous_scalar(&SV::Utf8(" null ".into()), &null_ty).is_none());
    assert!(
        coerce_unambiguous_scalar(&SV::Float64(9_223_372_036_854_775_808.0), &int_ty).is_none()
    );

    for (val, ty) in [
        (SV::Utf8("0".into()), &int_ty),
        (SV::Utf8("-42".into()), &int_ty),
        (SV::Utf8("3.14".into()), &num_ty),
        (SV::Utf8("true".into()), &bool_ty),
        (SV::Utf8("null".into()), &null_ty),
        (SV::Float64(i64::MIN as f64), &int_ty),
    ] {
        assert!(coerce_unambiguous_scalar(&val, ty).is_some(), "{val:?}");
    }

    let sib_schema = load_test_schema(
        r#"{"type":"object","properties":{
            "a":{"type":"object","required":["id"],"properties":{"id":{"type":"integer","default":1}}},
            "b":{"type":"object","required":["id"],"properties":{"id":{"type":"integer","default":2}}}
        }}"#,
    );
    let mut st = new_state_with_doc(
        "file:///sib.json",
        F::Json,
        "{\n  \"a\": {},\n  \"b\": {}\n}\n",
        Some(sib_schema),
    );
    let acts = code_actions(&mut st, "file:///sib.json", 0, 0, 3, 1);
    let titles: Vec<&str> = acts.iter().filter_map(|a| s_str(a, "title")).collect();
    assert!(
        titles
            .iter()
            .any(|t| t.contains("'id'") && t.contains(".a")),
        "{titles:?}"
    );
    assert!(
        titles
            .iter()
            .any(|t| t.contains("'id'") && t.contains(".b")),
        "{titles:?}"
    );
}

#[test]
fn nav_rename_correctness_json_escapes_xml_attrs_hcl_directives_yaml_multidoc() {
    // 1. Arbitrary local JSON pointer: definition works, rename disallowed.
    let ptr_doc = "{\n  \"properties\": {\n    \"foo\": { \"type\": \"string\" },\n    \"bar\": { \"$ref\": \"#/properties/foo\" }\n  }\n}\n";
    let mut st_ptr = new_state_with_doc("file:///ptr.json", F::Json, ptr_doc, None);
    assert!(def_pos(&mut st_ptr, "file:///ptr.json", 3, 25).is_some());
    assert_eq!(
        s_get(
            &parse_resp(
                &st_ptr.handle_prepare_rename(
                    SV::Int64(2),
                    Some(&pos_params("file:///ptr.json", 3, 25))
                )
            ),
            "result"
        ),
        Some(&SV::Null)
    );
    assert_eq!(
        s_get(
            &parse_resp(&st_ptr.handle_rename(
                SV::Int64(3),
                Some(&rename_params("file:///ptr.json", 3, 25, "baz"))
            )),
            "result"
        ),
        Some(&SV::Null)
    );

    // 2. JSON escapes (`\/`, `\uXXXX`) in `$ref` never slice mid-escape on rename.
    let esc_doc = "{\n  \"$defs\": {\n    \"User\": { \"type\": \"string\" }\n  },\n  \"properties\": {\n    \"owner\": { \"$ref\": \"#\\/$defs\\/\\u0055ser\" }\n  }\n}\n";
    let mut st_esc = new_state_with_doc("file:///esc.json", F::Json, esc_doc, None);
    let (_, esc_out) = apply_rename(&mut st_esc, "file:///esc.json", 5, 30, "Account", esc_doc);
    assert!(
        fjson::build_with_options(esc_out.as_bytes(), fjson::ParseOptions::default()).is_ok(),
        "{esc_out}"
    );
    assert!(
        esc_out.contains("\"Account\"") && esc_out.contains("#\\/$defs\\/Account"),
        "{esc_out}"
    );

    // 3. XML `fill="#abc"` / `color="#abc"` must NOT be treated as ID references.
    let svg = "<svg>\n  <defs><g id=\"abc\"/></defs>\n  <rect fill=\"#abc\" color=\"#abc\"/>\n  <a href=\"#abc\"/>\n</svg>\n";
    let mut st_svg = new_state_with_doc("file:///img.xml", F::Xml, svg, None);
    assert_eq!(def_pos(&mut st_svg, "file:///img.xml", 2, 15), None);
    let (_, svg_out) = apply_rename(&mut st_svg, "file:///img.xml", 1, 16, "xyz", svg);
    assert!(
        svg_out.contains("id=\"xyz\"")
            && svg_out.contains("href=\"#xyz\"")
            && svg_out.contains("fill=\"#abc\" color=\"#abc\""),
        "{svg_out}"
    );

    // 4. HCL `%{if local.flag}` & comments with `}` inside `${...}`.
    let hcl = "locals {\n  flag = true\n}\noutput \"o\" {\n  value = \"%{if local.flag}yes%{endif}-${/* } */ local.flag}\"\n}\n";
    let mut st_hcl = new_state_with_doc("file:///dir.tf", F::Hcl, hcl, None);
    let (_, hcl_out) = apply_rename(&mut st_hcl, "file:///dir.tf", 1, 3, "enabled", hcl);
    assert_eq!(hcl_out.matches("enabled").count(), 3, "{hcl_out}");

    // 5. YAML multi-document `---` resets `active_anchors`.
    let ymd = "---\na: &x 1\nb: *x\n---\nc: *x\n";
    let mut st_ymd = new_state_with_doc("file:///multi.yaml", F::Yaml, ymd, None);
    assert_eq!(def_pos(&mut st_ymd, "file:///multi.yaml", 4, 4), None);
    let (n, _) = apply_rename(&mut st_ymd, "file:///multi.yaml", 1, 4, "y", ymd);
    assert_eq!(n, 2);
}

#[test]
fn xml_cst_element_path_markdown_format_and_utf8_diag_span() {
    let xml_schema = load_test_schema(
        r#"{"type":"object","properties":{"service":{"type":"object","properties":{"port":{"type":"string","description":"XML service port"}}}}}"#,
    );
    let mut st_xml = new_state_with_doc(
        "file:///svc.xml",
        F::Xml,
        "<service><port>8080</port></service>",
        Some(xml_schema),
    );
    let xml_md = hover_md(&mut st_xml, "file:///svc.xml", 0, 16);
    assert!(
        xml_md.contains(".service.port") && xml_md.contains("XML service port"),
        "{xml_md}"
    );

    let st_fmt = LspState::new(&CliOptions::default(), None, None);
    assert_eq!(
        st_fmt.resolve_format("file:///a", Some("markdown")),
        F::Markdown
    );
    assert_eq!(st_fmt.resolve_format("file:///a", Some("md")), F::Markdown);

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
    let span = (
        s_usize(s_get(r, "start").unwrap(), "character").unwrap(),
        s_usize(s_get(r, "end").unwrap(), "character").unwrap(),
    );
    assert_eq!(span, (0, 1), "expected 1-char UTF-16 span on 'é': {r:?}");
}

#[test]
fn did_change_cached_line_index_and_bounded_parsed_cache() {
    let mut st = LspState::new(
        &CliOptions {
            lsp_no_formatting: true,
            ..CliOptions::default()
        },
        None,
        None,
    );
    let mut sink = Vec::new();
    for (i, uri) in ["file:///1.json", "file:///2.json", "file:///3.json"]
        .iter()
        .enumerate()
    {
        did_open(&mut st, uri, "json", &format!("{{\"k\": {i}}}"), &mut sink);
        let _ = st.handle_hover(SV::Int64(i as i64 + 1), Some(&pos_params(uri, 0, 2)));
        assert!(st.parsed_cache.len() <= super::MAX_PARSED_CACHE);
    }
    assert_eq!(st.parsed_cache.len(), super::MAX_PARSED_CACHE);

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
    assert!(hover_md(&mut st, "file:///3.json", 1, 3).contains(".b"));
}

#[test]
fn lsp_audit_fixes_multiroot_uri_didsave_symbols_and_aria_idrefs() {
    use super::{resolve_jailed_schema_path, s_i64};

    for (uri, want) in [
        ("file://evil.example.com/etc/passwd", None),
        ("file://localhost/tmp/a.json?v=1#frag", Some("/tmp/a.json")),
        ("file:///tmp/b.json#sec", Some("/tmp/b.json")),
        (
            "file:///C:/Users/dev/app.json",
            Some("C:/Users/dev/app.json"),
        ),
        (
            "file:///C%3A/Users/dev/app.json?x=1",
            Some("C:/Users/dev/app.json"),
        ),
    ] {
        assert_eq!(uri_to_local_path(uri), want.map(PathBuf::from), "{uri}");
    }

    // Multi-root resolve_jailed_schema_path + didSave schema eviction.
    let base = TempDir::new("lsp_multiroot");
    let d1 = base.write("root1/doc.json", "{}");
    let s2 = base.write(
        "root2/app.schema.json",
        r#"{"type":"object","properties":{"port":{"type":"integer"}}}"#,
    );
    let (r1, r2) = (base.join("root1"), base.join("root2"));
    let (doc_uri, s2_uri) = (
        format!("file://{}", d1.display()),
        format!("file://{}", s2.display()),
    );
    assert!(
        resolve_jailed_schema_path(&doc_uri, &s2_uri, &[r1.clone(), r2.clone()], None).is_some()
    );

    let mut st = LspState::new(&CliOptions::default(), None, None);
    st.workspace_roots = vec![r1, r2];
    let mut sink = Vec::new();
    did_open(
        &mut st,
        &doc_uri,
        "json",
        &format!(r#"{{"$schema":"{s2_uri}","port":"bad"}}"#),
        &mut sink,
    );
    let d_before = st
        .build_diagnostics_notification(&doc_uri)
        .expect("diags before");
    assert!(
        d_before.contains("integer") || d_before.contains("type"),
        "{d_before}"
    );

    fs::write(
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
    assert!(d_after.contains(r#""diagnostics":[]"#), "{d_after}");

    // textDocument/documentSymbol returns real line/column ranges.
    let mut st_sym = new_state_with_doc(
        "file:///sym.json",
        F::Json,
        "{\n  \"server\": {\n    \"port\": 8080\n  }\n}\n",
        None,
    );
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
        .expect(".server.port");
    let port_line = s_get(port_sym, "location")
        .and_then(|l| s_get(l, "range"))
        .and_then(|r| s_get(r, "start"))
        .and_then(|p| s_i64(p, "line"));
    assert_eq!(port_line, Some(2), "{port_sym:?}");

    // aria-* IDREF attributes parse space-separated bare IDs (not #id, not aria-label).
    let html = "<section>\n  <h1 id=\"hdr\">Title</h1>\n  <p id=\"desc\">Info</p>\n  <div aria-labelledby=\"hdr desc\" aria-label=\"hdr\">Body</div>\n</section>\n";
    let mut st_aria = new_state_with_doc("file:///page.xml", F::Xml, html, None);
    assert_eq!(
        def_pos(&mut st_aria, "file:///page.xml", 3, 28).map(|p| p.0),
        Some(2)
    );
    let (n, _) = apply_rename(&mut st_aria, "file:///page.xml", 1, 11, "heading", html);
    assert_eq!(n, 2);
}
