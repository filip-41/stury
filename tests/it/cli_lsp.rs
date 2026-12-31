//! End-to-end stdio integration tests for `stury lsp`.

use stury::model::columnar::ScalarValue;

use crate::common::cli::{LspClient, cli_expect_raw, json_field as field, json_path};
use crate::common::mocks::TempDir;

#[test]
fn lsp_stdio_lifecycle_diagnostics_symbols_formatting_and_code_actions() {
    let tmp = TempDir::new("main");
    let schema_path = tmp.write_s(
        "s.json",
        r#"{"type":"object","required":["name"],"properties":{"name":{"type":"string"},"count":{"type":"integer"}}}"#,
    );

    let mut lsp = LspClient::spawn(&["lsp", "--stdio", "--schema", &schema_path]);

    // 1. Initialize.
    lsp.send(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}"#);
    let init = lsp.recv();
    assert_eq!(field(&init, "id"), &ScalarValue::Int64(1));
    let caps = json_path(&init, &["result", "capabilities"]);
    assert_eq!(
        field(caps, "documentFormattingProvider"),
        &ScalarValue::Bool(true)
    );
    assert_eq!(
        field(caps, "positionEncoding"),
        &ScalarValue::Utf8("utf-16".into())
    );

    lsp.send(r#"{"jsonrpc":"2.0","method":"initialized","params":{}}"#);

    // 2. didOpen invalid against schema -> diagnostic published immediately.
    lsp.send(r#"{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///a.json","languageId":"json","version":1,"text":"{\"count\":\"bad\"}"}}}"#);
    let diag1 = lsp.recv();
    assert_eq!(
        field(&diag1, "method"),
        &ScalarValue::Utf8("textDocument/publishDiagnostics".into())
    );
    let ScalarValue::List(ds1) = json_path(&diag1, &["params", "diagnostics"]) else {
        panic!("expected diagnostics list");
    };
    assert!(!ds1.is_empty(), "expected schema error diagnostics");

    // 3. Incremental didChange fixing document -> wait for debounced diagnostics (empty).
    lsp.send(r#"{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///a.json","version":2},"contentChanges":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":15}},"text":"{\"b\":1,\"a\":2,\"name\":\"ok\"}"}]}}"#);
    let diag2 = lsp.recv();
    assert_eq!(
        json_path(&diag2, &["params", "version"]),
        &ScalarValue::Int64(2)
    );
    let ScalarValue::List(ds2) = json_path(&diag2, &["params", "diagnostics"]) else {
        panic!("expected diagnostics list");
    };
    assert!(ds2.is_empty(), "expected clean doc after fix, got {ds2:?}");

    // 4. documentSymbol (via ops::outline).
    lsp.send(r#"{"jsonrpc":"2.0","id":2,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///a.json"}}}"#);
    let syms = lsp.recv();
    assert_eq!(field(&syms, "id"), &ScalarValue::Int64(2));
    let ScalarValue::List(sym_list) = field(&syms, "result") else {
        panic!("expected symbol list");
    };
    assert!(!sym_list.is_empty(), "expected document symbols");

    // 5. formatting (via formats::dispatch::format_cst_bytes).
    lsp.send(r#"{"jsonrpc":"2.0","id":3,"method":"textDocument/formatting","params":{"textDocument":{"uri":"file:///a.json"},"options":{"tabSize":2,"insertSpaces":true}}}"#);
    let fmt = lsp.recv();
    assert_eq!(field(&fmt, "id"), &ScalarValue::Int64(3));
    let ScalarValue::List(edits) = field(&fmt, "result") else {
        panic!("expected text edits");
    };
    assert_eq!(edits.len(), 1, "expected formatting edit: {edits:?}");

    // 6. $/cancelRequest -> -32800.
    lsp.send(r#"{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":4}}"#);
    lsp.send(r#"{"jsonrpc":"2.0","id":4,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///a.json"}}}"#);
    let cancel_resp = lsp.recv();
    assert_eq!(
        json_path(&cancel_resp, &["error", "code"]),
        &ScalarValue::Int64(-32800)
    );

    // 7. codeAction on strict JSON trailing comma + unquoted key.
    lsp.send(r#"{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///bad.json","languageId":"json","version":1,"text":"{\"a\":1,}"}}}"#);
    let _ = lsp.recv(); // publishDiagnostics
    lsp.send(r#"{"jsonrpc":"2.0","id":5,"method":"textDocument/codeAction","params":{"textDocument":{"uri":"file:///bad.json"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":8}},"context":{"diagnostics":[]}}}"#);
    let ca = lsp.recv();
    let ScalarValue::List(actions) = field(&ca, "result") else {
        panic!("expected codeAction list");
    };
    assert!(
        actions.iter().any(
            |a| matches!(field(a, "title"), ScalarValue::Utf8(t) if t.contains("trailing comma"))
        ),
        "expected trailing comma fix in {actions:?}"
    );

    // 8. shutdown -> null; post-shutdown request -> -32600; exit -> 0.
    lsp.send(r#"{"jsonrpc":"2.0","id":6,"method":"shutdown","params":null}"#);
    let sd = lsp.recv();
    assert_eq!(field(&sd, "result"), &ScalarValue::Null);
    lsp.send(r#"{"jsonrpc":"2.0","id":7,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///a.json"}}}"#);
    let after_sd = lsp.recv();
    assert_eq!(
        json_path(&after_sd, &["error", "code"]),
        &ScalarValue::Int64(-32600)
    );
    lsp.send(r#"{"jsonrpc":"2.0","method":"exit","params":null}"#);
    assert_eq!(lsp.wait_code(), 0);
}

#[test]
fn lsp_exit_without_shutdown_returns_1_and_no_formatting_disables_cap() {
    let mut lsp = LspClient::spawn(&["lsp", "--stdio", "--no-formatting"]);
    lsp.send(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}"#);
    let init = lsp.recv();
    assert_eq!(
        json_path(
            &init,
            &["result", "capabilities", "documentFormattingProvider"]
        ),
        &ScalarValue::Bool(false)
    );
    lsp.send(r#"{"jsonrpc":"2.0","method":"exit","params":null}"#);
    assert_eq!(lsp.wait_code(), 1);
}

#[test]
fn lsp_rejects_format_flag_with_schema_and_no_format_collision() {
    cli_expect_raw(&["lsp", "--schema", "s.json", "--format", "json"], None, 2);
}
