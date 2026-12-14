use std::fs;
use std::net::SocketAddr;
use std::sync::Arc;

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderValue, Request, StatusCode, header};
use base64::Engine as _;
use http_body_util::BodyExt;
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

use stury_hub::api::{AppState, build_router};
use stury_hub::config::{ALL_MCP_TOOLS, AccessLevel, CASE_INSENSITIVE_FS};
use stury_hub::ffi::{self, SheetSelection};
use stury_hub::index::{ActivityEntry, IndexStore, LocalIndexStore, MAX_ACTIVITY_ENTRIES};
use stury_hub::mcp;
use stury_hub::ops::mutate::{GateDecision, MutationGate, MutationProposal};
use stury_hub::ops::read::MAX_RAW_ENDPOINT_BYTES;
use stury_hub::workspace::Workspace;

async fn send_json(app: &Router, mut req: Request<Body>) -> (StatusCode, Value) {
    if !req.headers().contains_key(header::HOST) {
        req.headers_mut()
            .insert(header::HOST, HeaderValue::from_static("127.0.0.1:7420"));
    }
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = resp.into_body().collect().await.unwrap().to_bytes();
    let val = serde_json::from_slice(&bytes)
        .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into_owned()));
    (status, val)
}

fn setup_workspace(read_only: bool, no_ui: bool) -> (TempDir, Router) {
    let dir = TempDir::new().unwrap();
    fs::write(
        dir.path().join("users.csv"),
        "id,name,role\n1,alice,admin\n2,bob,user\n3,carol,editor\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("orders.csv"),
        "oid,uid,total\n100,1,50\n101,2,125\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("config.yaml"),
        "# important comment\nservice: hub\nport: 7420\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("user.schema.json"),
        r#"{"type":"object","required":["service","port"],"properties":{"service":{"type":"string"},"port":{"type":"integer"}}}"#,
    )
    .unwrap();
    fs::write(
        dir.path().join("page.html"),
        "<html><body><h1 class=\"title\">Hello</h1><p>World</p></body></html>",
    )
    .unwrap();
    fs::create_dir_all(dir.path().join(".git")).unwrap();
    fs::write(dir.path().join(".git/config"), "[core]\n").unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), read_only).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, no_ui, "127.0.0.1".into(), addr));
    (dir, app)
}

#[tokio::test]
async fn host_and_origin_guard_blocks_rebinding_and_csrf() {
    let (_dir, app) = setup_workspace(false, false);

    // 1. DNS rebinding via evil Host header is rejected with 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "evil.example:7420")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 2. Cross-origin Origin header is rejected with 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "127.0.0.1:7420")
            .header("origin", "https://evil.example")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 3. Sec-Fetch-Site: cross-site is rejected with 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "127.0.0.1:7420")
            .header("sec-fetch-site", "cross-site")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 4. Same-origin loopback request succeeds
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "localhost:7420")
            .header("origin", "http://localhost:7420")
            .header("sec-fetch-site", "same-origin")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // 5. Bogus POST file sub-route returns 404 before JSON body parsing
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/users.csv/bogus")
            .body(Body::from("not json at all"))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn sandboxing_blocks_traversal_git_symlinks_and_cycles() {
    let (dir, app) = setup_workspace(false, false);

    // 1. Path traversal
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/../etc/passwd/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 2. .git hidden directory
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/.git/config/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    #[cfg(unix)]
    {
        // 3. Symlink escape outside workspace
        let outside = TempDir::new().unwrap();
        let secret = outside.path().join("secret.json");
        fs::write(&secret, r#"{"secret":true}"#).unwrap();
        std::os::unix::fs::symlink(&secret, dir.path().join("escape.json")).unwrap();
        let (st, _) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/files/escape.json/inspect")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN);

        // 4. Symlink inside workspace targeting .git/config is rejected
        std::os::unix::fs::symlink(dir.path().join(".git/config"), dir.path().join("foo.txt"))
            .unwrap();
        let (st, _) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/files/foo.txt/inspect")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN);

        // 5. Symlink directory cycle (`loop -> .`) does not hang/crash list_files
        std::os::unix::fs::symlink(dir.path(), dir.path().join("loop")).unwrap();
        let (st, list) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/files")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let files = list["files"].as_array().unwrap();
        assert!(!files.iter().any(|f| f["path"] == "foo.txt"));
        assert!(!files.iter().any(|f| f["path"].as_str().unwrap().contains(".git")));
    }
}

#[tokio::test]
async fn inspect_paginated_data_and_cross_file_sql() {
    let (_dir, app) = setup_workspace(false, false);

    let (st, insp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/users.csv/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(insp["format"], "csv");
    assert_eq!(insp["num_rows"], 3);

    let (st, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/users.csv/data?offset=1&limit=1")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(data["kind"], "table");
    assert_eq!(data["page"]["total_rows"], 3);
    assert_eq!(data["page"]["rows"][0]["name"], "bob");

    let (st, qres) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "lang": "sql",
                    "expr": "SELECT u.name, o.total FROM 'users.csv' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY o.total"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(qres["count"], 2);
    assert_eq!(qres["rows"][0]["name"], "alice");
    assert_eq!(qres["rows"][1]["total"], 125);

    let (st, css_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "lang": "css",
                    "path": "page.html",
                    "expr": "h1.title text{}"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(css_res["rows"][0], "Hello");
}

#[tokio::test]
async fn schema_check_infer_convert_and_edit_commit_conflict() {
    let (dir, app) = setup_workspace(false, false);

    let (st, chk) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/check")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "config.yaml", "schema_path": "user.schema.json" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(chk["valid"], true);

    let (st, inf) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/infer")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "users.csv", "target_lang": "ddl" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(inf["schema"].as_str().unwrap().contains("CREATE TABLE"));

    let (st, conv) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "config.yaml", "to": "json" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(
        conv["dropped_facts"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "comment")
    );

    let (_, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/config.yaml/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    let etag = data["etag"].as_str().unwrap().to_string();

    let (st, prev) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/config.yaml/edit/preview")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(prev["diff"].as_str().unwrap().contains("-port: 7420"));
    assert!(prev["diff"].as_str().unwrap().contains("+port: 9000"));

    let (st, comm) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/config.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(comm["ok"], true);
    let on_disk = fs::read_to_string(dir.path().join("config.yaml")).unwrap();
    assert!(on_disk.contains("# important comment"));
    assert!(on_disk.contains("port: 9000"));

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/config.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{ "op": "set", "pointer": "/port", "value": 9001 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);
}

#[tokio::test]
async fn read_only_and_no_ui_modes() {
    let (_dir, app) = setup_workspace(true, true);

    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/")
                .header("host", "127.0.0.1:7420")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::NOT_FOUND);

    let (st, h) = send_json(
        &app,
        Request::builder()
            .uri("/healthz")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h["ok"], true);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/config.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": "anything",
                    "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn cbor_projection_schema_diff_and_ui_serving() {
    let (dir, app) = setup_workspace(false, false);

    let (cbor_bytes, _) = ffi::convert_bytes(
        br#"{"env":"prod","replicas":3}"#,
        ffi::STURY_FORMAT_JSON,
        ffi::STURY_FORMAT_CBOR,
        SheetSelection::default(),
        false,
    )
    .unwrap();
    fs::write(dir.path().join("state.cbor"), &cbor_bytes).unwrap();

    let (st, cbor_data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/state.cbor/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(cbor_data["kind"], "binary_projected");
    assert_eq!(cbor_data["projected_format"], "yaml");
    assert!(cbor_data["raw_text"].as_str().unwrap().contains("replicas: 3"));

    let (st, sdiff) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/diff")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "old_schema": r#"{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}}"#,
                    "new_schema": r#"{"type":"object","required":["a","b"],"properties":{"a":{"type":"integer"},"b":{"type":"string"}}}"#,
                    "schema_lang": "json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(sdiff["backward"], "no");
    assert_eq!(sdiff["forward"], "yes");

    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/")
                .header("host", "127.0.0.1:7420")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let html = String::from_utf8(
        resp.into_body().collect().await.unwrap().to_bytes().to_vec(),
    )
    .unwrap();
    assert!(html.to_ascii_lowercase().contains("<!doctype html>"));

    // Non-GET/HEAD on UI fallback returns 405
    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/some-ui-route")
                .header("host", "127.0.0.1:7420")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::METHOD_NOT_ALLOWED);
}

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

fn build_stored_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut central = Vec::new();
    for &(name, data) in entries {
        let offset = out.len() as u32;
        let crc = crc32_ieee(data);
        let len = data.len() as u32;
        let nlen = name.len() as u16;
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&[0u8; 8]);
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&nlen.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(data);

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&[0u8; 8]);
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&len.to_le_bytes());
        central.extend_from_slice(&len.to_le_bytes());
        central.extend_from_slice(&nlen.to_le_bytes());
        central.extend_from_slice(&[0u8; 12]);
        central.extend_from_slice(&offset.to_le_bytes());
        central.extend_from_slice(name.as_bytes());
    }
    let cd_offset = out.len() as u32;
    let cd_size = central.len() as u32;
    out.extend_from_slice(&central);
    let count = entries.len() as u16;
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&[0u8; 4]);
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn build_formula_xlsx() -> Vec<u8> {
    let content_types = br#"<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/></Types>"#;
    let rels = br#"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>"#;
    let workbook = br#"<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Budget" sheetId="1" r:id="rId1"/></sheets></workbook>"#;
    let wb_rels = br#"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#;
    let sheet1 = br#"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Item</t></is></c><c r="B1" t="inlineStr"><is><t>Qty</t></is></c><c r="C1" t="inlineStr"><is><t>Price</t></is></c><c r="D1" t="inlineStr"><is><t>Total</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>Widgets</t></is></c><c r="B2"><v>3</v></c><c r="C2"><v>10</v></c><c r="D2"><f>B2*C2</f><v>30</v></c></row></sheetData><tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>"#;
    let sheet1_rels = br#"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/></Relationships>"#;
    let table1 = br#"<?xml version="1.0" encoding="UTF-8"?><table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="BudgetTable" displayName="BudgetTable" ref="A1:D2" headerRowCount="1"><tableColumns count="4"><tableColumn id="1" name="Item"/><tableColumn id="2" name="Qty"/><tableColumn id="3" name="Price"/><tableColumn id="4" name="Total"/></tableColumns></table>"#;
    build_stored_zip(&[
        ("[Content_Types].xml", content_types),
        ("_rels/.rels", rels),
        ("xl/workbook.xml", workbook),
        ("xl/_rels/workbook.xml.rels", wb_rels),
        ("xl/worksheets/sheet1.xml", sheet1),
        ("xl/worksheets/_rels/sheet1.xml.rels", sheet1_rels),
        ("xl/tables/table1.xml", table1),
    ])
}

#[tokio::test]
async fn xlsx_fidelity_inspect_formula_protection_and_surgical_edit() {
    let (dir, app) = setup_workspace(false, false);
    fs::write(dir.path().join("budget.xlsx"), build_formula_xlsx()).unwrap();

    let (st, insp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/budget.xlsx/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(insp["format"], "xlsx");
    assert_eq!(insp["sheets"][0]["name"], "Budget");
    assert_eq!(insp["sheets"][0]["has_formulas"], true);
    assert_eq!(insp["sheets"][0]["tables"][0]["name"], "BudgetTable");

    let (st, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/budget.xlsx/data?table=BudgetTable")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(data["page"]["rows"][0]["Item"], "Widgets");
    assert_eq!(data["page"]["rows"][0]["Total"], 30);
    assert_eq!(data["page"]["cell_facts"]["/0/Total"]["formula"], "=B2*C2");
    let etag = data["etag"].as_str().unwrap().to_string();

    // Formula protection refusal without overwrite_formulas
    let (st, refuse) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/budget.xlsx/edit/preview")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "sheet": "Budget",
                    "ops": [{ "op": "set", "pointer": "/0/Total", "value": 999 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(refuse["error"], "edit_refused");
    assert_eq!(refuse["formula_protected"], true);

    // Surgical data cell edit (Price 10 -> 15) returns structured cell_diffs
    let (st, prev) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/budget.xlsx/edit/preview")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "sheet": "Budget",
                    "ops": [{ "op": "set", "pointer": "/0/Price", "value": 15 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(prev["cell_diffs"][0]["column"], "Price");
    assert_eq!(prev["cell_diffs"][0]["old"], 10);
    assert_eq!(prev["cell_diffs"][0]["new"], 15);
    assert!(prev["diff"].as_str().unwrap().contains("Budget · Row 1 · Price: 10 -> 15"));

    // Commit updates disk while preserving formula cell
    let (st, comm) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/budget.xlsx/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "sheet": "Budget",
                    "ops": [{ "op": "set", "pointer": "/0/Price", "value": 15 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(comm["ok"], true);
    let new_etag = comm["etag"].as_str().unwrap().to_string();
    assert_ne!(new_etag, etag);

    let (st, after) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/budget.xlsx/data?sheet=Budget")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(after["page"]["rows"][0]["Price"], 15);
    assert_eq!(after["page"]["cell_facts"]["/0/Total"]["formula"], "=B2*C2");

    // Stale ETag returns 409 Conflict
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/budget.xlsx/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "sheet": "Budget",
                    "ops": [{ "op": "set", "pointer": "/0/Price", "value": 20 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);

    // Explicit overwrite_formulas: true allows overwriting formula cell
    let (st, ow) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/budget.xlsx/edit/preview")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": new_etag,
                    "sheet": "Budget",
                    "overwrite_formulas": true,
                    "ops": [{ "op": "set", "pointer": "/0/Total", "value": 45 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(ow["cell_diffs"][0]["column"], "Total");
    assert_eq!(ow["cell_diffs"][0]["new"], 45);
}

#[tokio::test]
async fn multi_source_mount_cross_source_sql_persistence_search_and_sandbox() {
    let (dir, app) = setup_workspace(false, false);
    fs::write(dir.path().join("budget.xlsx"), build_formula_xlsx()).unwrap();
    fs::create_dir_all(dir.path().join("existing_dir")).unwrap();

    // Sync primary so budget.xlsx is indexed
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources/primary/sync")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // .stury-hub/ must NEVER be accessible via API or listed in /api/v1/files
    assert!(dir.path().join(".stury-hub/config.toml").exists());
    assert!(dir.path().join(".stury-hub/index.json").exists());
    assert!(dir.path().join(".stury-hub/.gitignore").exists());

    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/.stury-hub/config.toml/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Create second local directory to mount as "extra"
    let extra_tmp = TempDir::new().unwrap();
    let extra_dir = extra_tmp.path().join("extra-rates");
    fs::create_dir_all(&extra_dir).unwrap();
    fs::write(extra_dir.join("rates.csv"), "Item,TaxRate\nWidgets,0.15\n").unwrap();

    // Reject invalid / colliding / nonexistent mounts
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": extra_dir, "id": "existing_dir" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "/nonexistent-stury-hub-dir-99999", "id": "extra" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // Mount extra directory under virtual folder "extra"
    let (st, created) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": extra_dir,
                    "id": "extra",
                    "name": "Extra Rates"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    assert_eq!(created["source"]["id"], "extra");
    assert_eq!(created["source"]["file_count"], 1);

    // Verify virtual path in /api/v1/files and no .stury-hub leakage
    let (st, fl) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let files = fl["files"].as_array().unwrap();
    assert!(files.iter().any(|f| f["path"] == "extra/rates.csv" && f["source_id"] == "extra"));
    assert!(!files.iter().any(|f| f["path"].as_str().unwrap().contains(".stury-hub")));

    // Cross-source SQL JOIN between primary 'budget.xlsx' and mounted 'extra/rates.csv'
    let (st, qres) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "lang": "sql",
                    "expr": "SELECT b.Item, b.Total, r.TaxRate FROM 'budget.xlsx' AS b JOIN 'extra/rates.csv' AS r ON b.Item = r.Item"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(qres["count"], 1);
    assert_eq!(qres["rows"][0]["Item"], "Widgets");
    assert_eq!(qres["rows"][0]["Total"], 30);
    assert_eq!(qres["rows"][0]["TaxRate"], 0.15);

    // Symbol search via /api/v1/search finds sheet, table, column, and key
    let (st, s_tbl) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/search?q=BudgetTable")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(s_tbl["results"]
        .as_array()
        .unwrap()
        .iter()
        .any(|r| r["kind"] == "table" && r["path"] == "budget.xlsx" && r["sheet"] == "Budget"));

    let (st, s_col) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/search?q=TaxRate")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(s_col["results"]
        .as_array()
        .unwrap()
        .iter()
        .any(|r| r["kind"] == "column" && r["path"] == "extra/rates.csv"));

    // Verify persistence: reopening Workspace loads mounted "extra" from .stury-hub/config.toml & index.json
    let reopened = Workspace::open(dir.path(), false).unwrap();
    let sources = reopened.list_sources_info();
    assert!(sources.iter().any(|s| s.id == "extra" && s.file_count == 1));
    assert!(reopened.list_files().unwrap().iter().any(|f| f.path == "extra/rates.csv"));

    // Delete mounted source removes its entries from index
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("DELETE")
            .uri("/api/v1/sources/extra")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (_, fl_after) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert!(!fl_after["files"]
        .as_array()
        .unwrap()
        .iter()
        .any(|f| f["path"] == "extra/rates.csv"));
}

#[test]
fn incremental_indexing_skips_unchanged_and_updates_modified_files() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("metrics.csv"), "host,cpu\na,10\n").unwrap();
    fs::write(dir.path().join("app.yaml"), "replicas: 2\n").unwrap();

    let ws = Workspace::open(dir.path(), false).unwrap();
    let initial_runs = ws.inspect_runs();
    assert_eq!(initial_runs, 2);

    // Unchanged sync performs ZERO re-inspects
    ws.sync_all_sources().unwrap();
    assert_eq!(ws.inspect_runs(), initial_runs);

    // Reopening from persisted .stury-hub/index.json also skips unchanged files!
    drop(ws);
    let ws2 = Workspace::open(dir.path(), false).unwrap();
    assert_eq!(ws2.inspect_runs(), 0);

    // Modifying one file (different size/content) re-inspects ONLY that file and updates search symbols
    fs::write(
        dir.path().join("metrics.csv"),
        "host,cpu,memory_gb\na,10,64\nb,20,128\n",
    )
    .unwrap();
    ws2.sync_source("primary").unwrap();
    assert_eq!(ws2.inspect_runs(), 1);

    let hits = ws2.search("memory_gb", 10, true);
    assert!(hits
        .iter()
        .any(|h| h.kind == "column" && h.path == "metrics.csv" && h.name == "memory_gb"));
}

#[tokio::test]
async fn mcp_http_end_to_end_rules_schema_gate_activity_and_tool_toggles() {
    let (dir, app) = setup_workspace(false, true); // --no-ui mode still serves /mcp!
    fs::write(dir.path().join(".env"), "API_KEY=super-secret-value\n").unwrap();

    // Sync so .env is indexed
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources/primary/sync")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // Guard blocks cross-origin and evil Host on /mcp
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("host", "127.0.0.1:7420")
            .header("origin", "https://evil.example")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 1. initialize (no Origin header — standard MCP client)
    let init_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/mcp")
                .header("host", "127.0.0.1:7420")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {
                            "protocolVersion": "2025-03-26",
                            "clientInfo": { "name": "claude-test", "version": "1.0" }
                        }
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(init_resp.status(), StatusCode::OK);
    let session_id = init_resp
        .headers()
        .get("mcp-session-id")
        .unwrap()
        .to_str()
        .unwrap()
        .to_string();
    let init_body: Value = serde_json::from_slice(
        &init_resp.into_body().collect().await.unwrap().to_bytes(),
    )
    .unwrap();
    assert_eq!(init_body["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(init_body["result"]["serverInfo"]["name"], "stury-hub");

    // 2. notifications/initialized -> 202 Accepted
    let notif_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/mcp")
                .header("host", "127.0.0.1:7420")
                .header("mcp-session-id", &session_id)
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({ "jsonrpc": "2.0", "method": "notifications/initialized" })
                        .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(notif_resp.status(), StatusCode::ACCEPTED);

    // Helper for MCP JSON-RPC calls with session id
    let mcp_call = |payload: Value| {
        let app = app.clone();
        let sid = session_id.clone();
        async move {
            send_json(
                &app,
                Request::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("host", "127.0.0.1:7420")
                    .header("mcp-session-id", sid)
                    .header("content-type", "application/json")
                    .body(Body::from(payload.to_string()))
                    .unwrap(),
            )
            .await
        }
    };

    // 3. tools/list lists all 7 tools
    let (st, tlist) = mcp_call(json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" })).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(tlist["result"]["tools"].as_array().unwrap().len(), 7);

    // 4. stury_list_files hides excluded .env
    let (st, flist) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": { "name": "stury_list_files", "arguments": {} }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(flist["result"]["isError"], false);
    let list_payload: Value =
        serde_json::from_str(flist["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let mcp_files = list_payload["files"].as_array().unwrap();
    assert!(mcp_files.iter().any(|f| f["path"] == "config.yaml"));
    assert!(!mcp_files.iter().any(|f| f["path"] == ".env"));

    // 5. stury_query refuses reading excluded .env inside SQL!
    let (st, q_env) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": {
            "name": "stury_query",
            "arguments": { "lang": "sql", "expr": "SELECT * FROM '.env'" }
        }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(q_env["result"]["isError"], true);
    let q_err_txt = q_env["result"]["content"][0]["text"].as_str().unwrap();
    assert!(q_err_txt.to_ascii_lowercase().contains("excluded") || q_err_txt.to_ascii_lowercase().contains("denied"));

    // 6. stury_query with where: true (STURY_EVAL_WHERE) on config.yaml
    let (st, q_where) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": {
            "name": "stury_query",
            "arguments": {
                "lang": "jq",
                "path": "config.yaml",
                "expr": ".port",
                "where": true
            }
        }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(q_where["result"]["isError"], false);
    let qw_payload: Value =
        serde_json::from_str(q_where["result"]["content"][0]["text"].as_str().unwrap())
            .unwrap();
    assert_eq!(qw_payload["rows"][0]["value"], 7420);
    assert!(qw_payload["rows"][0].get("line").is_some());

    // 7. stury_inspect succeeds on config.yaml and refuses .env
    let (st, insp_ok) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 6,
        "method": "tools/call",
        "params": { "name": "stury_inspect", "arguments": { "path": "config.yaml" } }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(insp_ok["result"]["isError"], false);

    let (st, insp_env) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 7,
        "method": "tools/call",
        "params": { "name": "stury_inspect", "arguments": { "path": ".env" } }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(insp_env["result"]["isError"], true);

    // 8. Add rule attaching user.schema.json gate to config.yaml
    let (st, rule_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "config.yaml",
                    "source": "*",
                    "access": "read_write",
                    "schema": "user.schema.json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    let schema_rule_id = rule_res["rule"]["id"].as_str().unwrap().to_string();

    // 9. stury_edit violating schema gate is REFUSED and does not touch disk
    let (st, bad_edit) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 8,
        "method": "tools/call",
        "params": {
            "name": "stury_edit",
            "arguments": {
                "path": "config.yaml",
                "ops": [{ "op": "set", "pointer": "/port", "value": "not-an-integer" }]
            }
        }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(bad_edit["result"]["isError"], true);
    assert!(bad_edit["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("schema gate"));
    assert!(fs::read_to_string(dir.path().join("config.yaml"))
        .unwrap()
        .contains("port: 7420"));

    // 10. Valid stury_edit passes schema gate, commits directly, and preserves YAML comment!
    let (st, good_edit) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 9,
        "method": "tools/call",
        "params": {
            "name": "stury_edit",
            "arguments": {
                "path": "config.yaml",
                "ops": [{ "op": "set", "pointer": "/port", "value": 8888 }]
            }
        }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(good_edit["result"]["isError"], false);
    let on_disk = fs::read_to_string(dir.path().join("config.yaml")).unwrap();
    assert!(on_disk.contains("# important comment"));
    assert!(on_disk.contains("port: 8888"));

    // 11. Downgrade rule to read_only -> stury_edit is refused!
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri(format!("/api/v1/rules/{schema_rule_id}"))
            .header("content-type", "application/json")
            .body(Body::from(json!({ "access": "read_only" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, ro_edit) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 10,
        "method": "tools/call",
        "params": {
            "name": "stury_edit",
            "arguments": {
                "path": "config.yaml",
                "ops": [{ "op": "set", "pointer": "/port", "value": 7777 }]
            }
        }
    }))
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(ro_edit["result"]["isError"], true);
    assert!(ro_edit["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("read-only"));

    // 12. Disable stury_diff in MCP config -> omitted from tools/list and refused on tools/call!
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri("/api/v1/mcp/config")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "enabled_tools": [
                        "stury_list_sources",
                        "stury_list_files",
                        "stury_inspect",
                        "stury_query",
                        "stury_check",
                        "stury_edit"
                    ]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (_, tlist2) = mcp_call(json!({ "jsonrpc": "2.0", "id": 11, "method": "tools/list" })).await;
    assert_eq!(tlist2["result"]["tools"].as_array().unwrap().len(), 6);
    assert!(!tlist2["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .any(|t| t["name"] == "stury_diff"));

    let (_, disabled_call) = mcp_call(json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "tools/call",
        "params": {
            "name": "stury_diff",
            "arguments": { "path_a": "users.csv", "path_b": "orders.csv" }
        }
    }))
    .await;
    assert_eq!(disabled_call["error"]["code"], -32602);
    assert!(disabled_call["error"]["message"]
        .as_str()
        .unwrap()
        .contains("disabled"));

    // 13. Activity log recorded our MCP calls with actor "claude-test"
    let (st, act) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/activity")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let items = act["activity"].as_array().unwrap();
    assert!(items.iter().any(|a| a["actor"] == "claude-test" && a["tool"] == "stury_edit" && a["status"] == "ok"));
    assert!(items.iter().any(|a| a["actor"] == "claude-test" && a["tool"] == "stury_diff" && a["status"] == "error"));
}

#[test]
fn mcp_stdio_roundtrip_initialize_tools_and_resources() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("data.json"), r#"{"ok":true,"count":42}"#).unwrap();
    fs::write(dir.path().join(".env"), "SECRET=123\n").unwrap();
    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let mut actor = "mcp-stdio".to_string();

    // 1. initialize with 2024-11-05 negotiation
    let init_line = mcp::handle_stdio_line(
        &ws,
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","clientInfo":{"name":"cursor-cli"}}}"#,
        &mut actor,
    )
    .unwrap();
    let init_val: Value = serde_json::from_str(&init_line).unwrap();
    assert_eq!(init_val["result"]["protocolVersion"], "2024-11-05");
    assert_eq!(actor, "cursor-cli");

    // 2. notifications/initialized emits nothing on stdout
    assert!(mcp::handle_stdio_line(
        &ws,
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        &mut actor
    )
    .is_none());

    // 3. ping
    let ping_line =
        mcp::handle_stdio_line(&ws, r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#, &mut actor)
            .unwrap();
    let ping_val: Value = serde_json::from_str(&ping_line).unwrap();
    assert_eq!(ping_val["result"], json!({}));

    // 4. resources/list hides .env and lists data.json
    let rlist_line = mcp::handle_stdio_line(
        &ws,
        r#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#,
        &mut actor,
    )
    .unwrap();
    let rlist_val: Value = serde_json::from_str(&rlist_line).unwrap();
    let resources = rlist_val["result"]["resources"].as_array().unwrap();
    assert!(resources.iter().any(|r| r["uri"] == "stury:///data.json"));
    assert!(!resources.iter().any(|r| r["uri"] == "stury:///.env"));

    // 5. resources/read reads data.json and refuses .env
    let rread_ok = mcp::handle_stdio_line(
        &ws,
        r#"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"stury:///data.json"}}"#,
        &mut actor,
    )
    .unwrap();
    let rread_val: Value = serde_json::from_str(&rread_ok).unwrap();
    assert!(rread_val["result"]["contents"][0]["text"]
        .as_str()
        .unwrap()
        .contains("42"));

    let rread_env = mcp::handle_stdio_line(
        &ws,
        r#"{"jsonrpc":"2.0","id":5,"method":"resources/read","params":{"uri":"stury:///.env"}}"#,
        &mut actor,
    )
    .unwrap();
    let rread_env_val: Value = serde_json::from_str(&rread_env).unwrap();
    assert!(rread_env_val.get("error").is_some());

    // 6. Invalid UTF-8 bytes emit -32700 Parse error cleanly instead of failing
    let bad_utf8 = mcp::handle_stdio_bytes(&ws, &[0xff, 0xfe, b'\n'], &mut actor).unwrap();
    let bad_utf8_val: Value = serde_json::from_str(&bad_utf8).unwrap();
    assert_eq!(bad_utf8_val["error"]["code"], -32700);
}

#[tokio::test]
async fn exposure_rule_blocks_symlinks_and_case_variants_across_mcp() {
    let (dir, app) = setup_workspace(false, true);
    fs::write(dir.path().join(".env"), "API_TOKEN=topsecret\n").unwrap();
    fs::create_dir_all(dir.path().join("CERTS")).unwrap();
    fs::write(dir.path().join("CERTS/SERVER.KEY"), "PRIVATE KEY DATA\n").unwrap();

    #[cfg(unix)]
    std::os::unix::fs::symlink(dir.path().join(".env"), dir.path().join("public.txt")).unwrap();

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources/primary/sync")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let call_mcp = |payload: Value| {
        let app = app.clone();
        async move {
            send_json(
                &app,
                Request::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("content-type", "application/json")
                    .body(Body::from(payload.to_string()))
                    .unwrap(),
            )
            .await
        }
    };

    #[cfg(unix)]
    {
        // Symlink public.txt -> .env must be refused as Excluded on inspect, query, edit, and resources/read
        let (_, insp) = call_mcp(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": { "name": "stury_inspect", "arguments": { "path": "public.txt" } }
        }))
        .await;
        assert_eq!(insp["result"]["isError"], true);
        assert!(insp["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("excluded"));

        let (_, q) = call_mcp(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "stury_query",
                "arguments": { "lang": "sql", "expr": "SELECT * FROM 'public.txt'" }
            }
        }))
        .await;
        assert_eq!(q["result"]["isError"], true);
        assert!(q["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_ascii_lowercase()
            .contains("excluded"));

        let (_, rd) = call_mcp(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "resources/read",
            "params": { "uri": "stury:///public.txt" }
        }))
        .await;
        assert!(rd.get("error").is_some());
    }

    // Case-variant CERTS/SERVER.KEY on macOS/Windows must match **/*.key -> Excluded
    if CASE_INSENSITIVE_FS {
        let (_, key_insp) = call_mcp(json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": { "name": "stury_inspect", "arguments": { "path": "CERTS/SERVER.KEY" } }
        }))
        .await;
        assert_eq!(key_insp["result"]["isError"], true);
        assert!(key_insp["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("excluded"));
    }
}

#[tokio::test]
async fn read_only_enforced_on_pool_mutations_and_no_startup_state_dir_writes() {
    let (dir, app) = setup_workspace(true, true);

    // Startup in --read-only mode without --state-dir MUST NOT create .stury-hub on disk
    assert!(!dir.path().join(".stury-hub").exists());

    let extra_dir = TempDir::new().unwrap();
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": extra_dir.path(), "id": "extra" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources/primary/pause")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("DELETE")
            .uri("/api/v1/rules/rule-secrets")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "pattern": "*.csv", "access": "read_only" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri("/api/v1/mcp/config")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "auto_sync": false }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Still no .stury-hub created
    assert!(!dir.path().join(".stury-hub").exists());
}

#[tokio::test]
async fn host_guard_mount_overlaps_rule_schema_clear_batch_and_dry_run() {
    let (dir, app) = setup_workspace(false, true);

    // 1. Missing Host header and malformed IPv6 Host suffix are rejected with 403
    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/api/v1/files")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    let resp_bad_v6 = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/api/v1/files")
                .header("host", "[::1]evil:7420")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp_bad_v6.status(), StatusCode::FORBIDDEN);

    // 2. Reject mounting .stury-hub, primary subdir, or dot-prefixed dir
    let sub = dir.path().join("subdir");
    fs::create_dir_all(&sub).unwrap();
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "path": sub, "id": "submount" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": dir.path().join(".stury-hub"), "id": "state" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // 3. Reject pathological glob pattern in POST /api/v1/rules
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "pattern": "{a}".repeat(500), "access": "excluded" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // 4. Exact-path rule inserts at index 0, and PUT {"schema": null} clears schema
    let (st, created) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "config.yaml",
                    "source": "*",
                    "access": "read_only",
                    "schema": "user.schema.json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    let rule_id = created["rule"]["id"].as_str().unwrap().to_string();
    assert_eq!(created["rules"][0]["id"], rule_id);
    assert_eq!(created["rule"]["schema"], "user.schema.json");

    let (st, cleared) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri(format!("/api/v1/rules/{rule_id}"))
            .header("content-type", "application/json")
            .body(Body::from(json!({ "schema": Value::Null }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(cleared["rule"].get("schema").is_none());

    // 5. MCP dry_run works on read_only rule, while commit refuses; JSON-RPC batch + non-object args check
    let (st, batch_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!([
                    { "jsonrpc": "2.0", "id": 1, "method": "ping" },
                    { "jsonrpc": "2.0", "method": "ping" },
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "tools/call",
                        "params": { "name": "stury_list_files", "arguments": "not-an-object" }
                    },
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": {
                            "name": "stury_edit",
                            "arguments": {
                                "path": "config.yaml",
                                "dry_run": true,
                                "ops": [{ "op": "set", "pointer": "/port", "value": 9999 }]
                            }
                        }
                    }
                ])
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let arr = batch_res.as_array().unwrap();
    // Notification without `id` was suppressed -> 3 replies out of 4 batch entries
    assert_eq!(arr.len(), 3);
    assert_eq!(arr[0]["id"], 1);
    assert_eq!(arr[0]["result"], json!({}));
    assert_eq!(arr[1]["id"], 2);
    assert_eq!(arr[1]["error"]["code"], -32602);
    assert_eq!(arr[2]["id"], 3);
    assert_eq!(arr[2]["result"]["isError"], false);
    assert!(fs::read_to_string(dir.path().join("config.yaml"))
        .unwrap()
        .contains("port: 7420"));

    // 6. Source-relative schema fallback for extra mounted source (and reject dot-prefixed dir)
    let extra_tmp = TempDir::new().unwrap();
    let hidden_dir = extra_tmp.path().join(".secret-dir");
    fs::create_dir_all(&hidden_dir).unwrap();
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": hidden_dir, "id": "hidden" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let extra = extra_tmp.path().join("inventory");
    fs::create_dir_all(&extra).unwrap();
    fs::write(extra.join("item.json"), r#"{"name":"bolt","qty":5}"#).unwrap();
    fs::write(
        extra.join("item.schema.json"),
        r#"{"type":"object","required":["name","qty"],"properties":{"name":{"type":"string"},"qty":{"type":"integer"}}}"#,
    )
    .unwrap();
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": extra,
                    "id": "inv",
                    "schema": "item.schema.json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    let (st, chk) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "tools/call",
                    "params": {
                        "name": "stury_check",
                        "arguments": { "path": "inv/item.json" }
                    }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(chk["result"]["isError"], false);
    let chk_payload: Value =
        serde_json::from_str(chk["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(chk_payload["valid"], true);
}

#[tokio::test]
async fn ndjson_convert_data_inspect_and_schema_check() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("users.ndjson"),
        "{\"name\":\"ada\",\"age\":36}\n{\"name\":\"b\",\"age\":-1}\n{\"age\":\"9\"}\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("user.schema.json"),
        r#"{"type":"object","required":["name","age"],"properties":{"name":{"type":"string","minLength":2},"age":{"type":"integer","minimum":0}}}"#,
    )
    .unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, false, "127.0.0.1".into(), addr));

    // Convert NDJSON -> CSV (previously failed with "2:1: Unexpected text after the value")
    let (st, conv) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "users.ndjson", "to": "csv" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "convert ndjson->csv failed: {conv}");
    let csv_text = conv["content"].as_str().unwrap();
    assert!(csv_text.contains("ada") && csv_text.contains("36"));

    // Data view returns paginated table for valid NDJSON
    let (st, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/users.ndjson/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(data["kind"], "table");
    assert_eq!(data["page"]["total_rows"], 3);

    // Schema check validates each record with exact 1-based NDJSON line numbers
    let (st, chk) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/check")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "users.ndjson", "schema_path": "user.schema.json" })
                    .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(chk["valid"], false);
    let errs = chk["errors"].as_array().unwrap();
    assert!(errs.iter().any(|e| e["line"] == 2 && e["path"] == "/name"));
    assert!(errs.iter().any(|e| e["line"] == 3 && e["path"] == "/age"));
}

#[tokio::test]
async fn convert_write_options_specs_and_refusal_reasons() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("services.yaml"),
        "# web servers\nreplicas: 3 # scaled by hand\nimage: web:1.4\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("cities.csv"),
        "city,country,pop\nParis,FR,2161000\nTokyo,JP,13960000\n",
    )
    .unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, false, "127.0.0.1".into(), addr));

    // 1. services.yaml -> yaml produces clean block YAML (NOT `{ ... }` flow mode) with comments intact
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "services.yaml", "to": "yaml" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "yaml->yaml failed: {res}");
    let yaml_out = res["content"].as_str().unwrap();
    assert!(!yaml_out.contains('{'), "unexpected flow YAML: {yaml_out}");
    assert!(yaml_out.contains("# web servers"), "missing header comment: {yaml_out}");
    assert!(yaml_out.contains("replicas: 3"), "missing replicas: {yaml_out}");
    assert!(yaml_out.contains("image: web:1.4"), "missing image: {yaml_out}");

    // 2. cities.csv -> toml returns actionable error containing "TOML root must be an object"
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "cities.csv", "to": "toml" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    let msg = res["message"].as_str().unwrap();
    assert!(
        msg.contains("TOML root must be an object"),
        "unexpected refusal message: {msg}"
    );

    // 3. cities.csv -> xml with xml_root: "rows" succeeds and produces <rows>...</rows>
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "cities.csv",
                    "to": "xml",
                    "xml_root": "rows"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv->xml failed: {res}");
    let xml_out = res["content"].as_str().unwrap();
    assert!(xml_out.contains("<rows>") && xml_out.contains("</rows>"), "{xml_out}");
    assert!(xml_out.contains("Paris"), "{xml_out}");

    // 4. cities.csv -> plain with delim: "|" produces pipe-delimited output
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "cities.csv",
                    "to": "plain",
                    "delim": "|"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv->plain failed: {res}");
    let plain_out = res["content"].as_str().unwrap();
    assert!(
        plain_out.contains("city|country|pop\nParis|FR|2161000\n"),
        "{plain_out}"
    );

    // 5. cities.csv -> ndjson produces newline-delimited JSON
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "cities.csv", "to": "ndjson" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv->ndjson failed: {res}");
    assert_eq!(res["to"], "ndjson");
    let nd_out = res["content"].as_str().unwrap();
    let lines: Vec<&str> = nd_out.lines().collect();
    assert_eq!(lines.len(), 2, "{nd_out}");
    assert!(lines[0].contains("\"city\":\"Paris\"") && lines[0].contains("\"pop\":2161000"));
    assert!(lines[1].contains("\"city\":\"Tokyo\"") && lines[1].contains("\"pop\":13960000"));

    // 6. cities.csv -> json with infer: false keeps numeric cells as strings
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "cities.csv",
                    "to": "json",
                    "infer": false
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv->json(infer=false) failed: {res}");
    let j_out = res["content"].as_str().unwrap();
    assert!(j_out.contains("\"pop\": \"2161000\""), "{j_out}");
}

#[tokio::test]
async fn csv_edit_row_append_via_set_json() {
    let dir = TempDir::new().unwrap();
    fs::write(
        dir.path().join("cities.csv"),
        "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\n",
    )
    .unwrap();
    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, false, "127.0.0.1".into(), addr));

    // 1. Append 4th row via POST /api/v1/files/cities.csv/edit with JSON object value at /3
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/cities.csv/edit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "ops": [{
                        "op": "set",
                        "pointer": "/3",
                        "value": {
                            "city": "Trondheim",
                            "country": "NO",
                            "population": 212000
                        }
                    }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv edit /3 failed: {res}");
    assert_eq!(res["ok"], true);
    let on_disk = fs::read_to_string(dir.path().join("cities.csv")).unwrap();
    assert_eq!(
        on_disk,
        "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\nTrondheim,NO,212000\n"
    );

    // 2. Append 5th row via /edit/commit with etag and JSON array row at /-
    let etag = res["etag"].as_str().unwrap().to_string();
    let (st, res2) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/cities.csv/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{
                        "op": "set",
                        "pointer": "/-",
                        "value": ["Stavanger", "NO", 146000]
                    }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "csv edit /- failed: {res2}");
    let on_disk2 = fs::read_to_string(dir.path().join("cities.csv")).unwrap();
    assert!(on_disk2.ends_with("Trondheim,NO,212000\nStavanger,NO,146000\n"));
}

#[tokio::test]
async fn raw_endpoint_text_truncation_binary_and_exposure() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("notes.yaml"), "a: 1\nb: 2\n").unwrap();
    fs::write(dir.path().join(".env"), "SECRET=123\n").unwrap();
    fs::write(dir.path().join("blob.bin"), b"\x00\x01\xff\xfe").unwrap();
    // Multi-byte UTF-8 text larger than 512 KiB
    let big = "é".repeat(300_000); // 600,000 bytes
    fs::write(dir.path().join("big.txt"), &big).unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, false, "127.0.0.1".into(), addr));

    // 1. Small text file
    let (st, res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/notes.yaml/raw")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(res["path"], "notes.yaml");
    assert_eq!(res["format"], "yaml");
    assert_eq!(res["is_binary"], false);
    assert_eq!(res["content"], "a: 1\nb: 2\n");
    assert_eq!(res["truncated"], false);
    assert_eq!(res["line_count"], 2);
    assert_eq!(res["encoding"], "utf-8");

    // 2. Large UTF-8 file truncated cleanly at <= 512 KiB
    let (st, res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/big.txt/raw")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(res["is_binary"], false);
    assert_eq!(res["truncated"], true);
    assert_eq!(res["size"], 600_000);
    assert!(res["content"].as_str().unwrap().len() <= MAX_RAW_ENDPOINT_BYTES);
    assert_eq!(res["line_count"], 1);

    // 3. Binary file
    let (st, res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/blob.bin/raw")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(res["is_binary"], true);
    assert!(res["content"].is_null());
    assert_eq!(res["truncated"], false);
    assert!(res["line_count"].is_null());
    assert_eq!(res["encoding"], "binary");

    // 4. Excluded file (.env) -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/.env/raw")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 5. Traversal -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/../etc/passwd/raw")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn save_file_and_format_endpoints() {
    let (dir, app) = setup_workspace(false, false);

    // 1. Save new file in nested directory -> created: true, immediately indexed
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "exports/summary.json",
                    "content": "{\"ok\":true}\n"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "save failed: {res}");
    assert_eq!(res["path"], "exports/summary.json");
    assert_eq!(res["byte_len"], 12);
    assert_eq!(res["created"], true);
    assert_eq!(res["format"], "json");
    assert_eq!(
        fs::read_to_string(dir.path().join("exports/summary.json")).unwrap(),
        "{\"ok\":true}\n"
    );

    let (st, list) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(
        list["files"]
            .as_array()
            .unwrap()
            .iter()
            .any(|f| f["path"] == "exports/summary.json")
    );

    // 2. Conflict when file exists and overwrite=false
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "exports/summary.json",
                    "content": "{\"ok\":false}\n"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);
    assert_eq!(res["error"], "exists");

    // 3. Overwrite with base64 succeeds -> created: false
    let b64 = base64::engine::general_purpose::STANDARD.encode(b"{\"v\":2}\n");
    let (st, res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "exports/summary.json",
                    "content": b64,
                    "is_base64": true,
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(res["created"], false);
    assert_eq!(
        fs::read_to_string(dir.path().join("exports/summary.json")).unwrap(),
        "{\"v\":2}\n"
    );

    // 4. Sandbox blocks traversal, .git, .stury-hub, and symlink escape
    for bad in ["../escape.txt", "/abs/path.txt", ".git/hooks/x", ".stury-hub/config.toml"] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/files/save")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({ "path": bad, "content": "x", "overwrite": true }).to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN, "expected 403 for {bad}");
    }

    // 5. Read-only workspace rejects save with 403
    let (_ro_dir, ro_app) = setup_workspace(true, true);
    let (st, _) = send_json(
        &ro_app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "new.json", "content": "{}" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 6. POST /api/v1/format -> CSV with custom delim, XML with xml_root, binary XLSX, and 422 refusal
    let rows = json!([{"city": "Oslo", "pop": 709000}, {"city": "Bergen", "pop": 289000}]);
    let (st, fmt_csv) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/format")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "value": rows, "to": "csv", "delim": ";" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "format csv failed: {fmt_csv}");
    assert_eq!(fmt_csv["is_binary"], false);
    assert_eq!(fmt_csv["content"], "city;pop\nOslo;709000\nBergen;289000\n");

    let (st, fmt_xlsx) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/format")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "value": rows, "to": "xlsx", "out_sheet": "Cities" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "format xlsx failed: {fmt_xlsx}");
    assert_eq!(fmt_xlsx["is_binary"], true);
    assert!(fmt_xlsx["base64"].as_str().unwrap().len() > 20);

    let (st, fmt_err) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/format")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "value": rows, "to": "toml" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(
        fmt_err["message"]
            .as_str()
            .unwrap()
            .contains("TOML root must be an object")
    );
}

#[tokio::test]
async fn saved_queries_crud_persistence_and_read_only() {
    let (dir, app) = setup_workspace(false, false);

    // Initially empty
    let (st, res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/queries")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(res["queries"].as_array().unwrap().len(), 0);

    // Validation errors
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/queries")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "name": " ", "lang": "sql", "expr": "SELECT 1" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/queries")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "name": "Bad Lang", "lang": "python", "expr": "1" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // Create -> 201
    let (st, created) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/queries")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "name": "Admins",
                    "lang": "sql",
                    "expr": "SELECT * FROM 'users.csv' WHERE role = 'admin'",
                    "file": "users.csv",
                    "description": "All admin users"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "create query failed: {created}");
    let qid = created["query"]["id"].as_str().unwrap().to_string();
    assert_eq!(created["query"]["name"], "Admins");
    assert_eq!(created["query"]["lang"], "sql");
    assert_eq!(created["query"]["file"], "users.csv");
    assert!(!created["query"]["updated_at"].as_str().unwrap().is_empty());

    // Update -> 200
    let (st, updated) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri(format!("/api/v1/queries/{qid}"))
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "name": "All Editors",
                    "file": null,
                    "description": "Updated"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "update query failed: {updated}");
    assert_eq!(updated["query"]["name"], "All Editors");
    assert!(updated["query"]["file"].is_null());

    // Persisted in config.toml across reopen
    let reopened = Workspace::open(dir.path(), false).unwrap();
    let persisted = reopened.list_saved_queries();
    assert_eq!(persisted.len(), 1);
    assert_eq!(persisted[0].id, qid);
    assert_eq!(persisted[0].name, "All Editors");

    // Delete -> 200
    let (st, deleted) = send_json(
        &app,
        Request::builder()
            .method("DELETE")
            .uri(format!("/api/v1/queries/{qid}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(deleted["deleted"], true);
    assert_eq!(deleted["id"], qid);

    // Missing -> 404
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("DELETE")
            .uri("/api/v1/queries/nonexistent")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);

    // Read-only rejects POST/PUT/DELETE with 403
    let (_ro_dir, ro_app) = setup_workspace(true, true);
    let (st, _) = send_json(
        &ro_app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/queries")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "name": "Test", "lang": "jq", "expr": "." }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn per_source_rules_source_status_and_workspace_enrichment() {
    let (_dir, app) = setup_workspace(false, false);
    let sec = TempDir::new().unwrap();
    let sec_root = sec.path().join("finance_data");
    fs::create_dir_all(&sec_root).unwrap();
    fs::write(sec_root.join("report.csv"), "k,v\na,1\n").unwrap();

    // Mount secondary source "finance"
    let (st, mounted) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": sec_root.display().to_string(), "id": "finance" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "mount source failed: {mounted}");

    // 1. Per-source rule using source_id: "finance" with relative pattern "*.csv" -> read_only
    let (st, r_fin) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "*.csv",
                    "source_id": "finance",
                    "access": "read_only"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "create rule failed: {r_fin}");
    assert_eq!(r_fin["rule"]["source_id"], "finance");
    let fin_rule_id = r_fin["rule"]["id"].as_str().unwrap().to_string();

    // Primary users.csv stays read_write, while finance/report.csv becomes read_only
    let (st, files_res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let files = files_res["files"].as_array().unwrap();
    let prim_csv = files.iter().find(|f| f["path"] == "users.csv").unwrap();
    let fin_csv = files.iter().find(|f| f["path"] == "finance/report.csv").unwrap();
    assert_eq!(prim_csv["access"], "read_write");
    assert_eq!(fin_csv["access"], "read_only");

    // Primary-scoped rule applies ONLY to primary files, not finance
    let (st, r_prim) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "users.csv",
                    "source_id": "primary",
                    "access": "read_only"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    assert_eq!(r_prim["rule"]["source_id"], "primary");

    // Update finance rule back to global (source_id: null) via PUT /api/v1/rules/{id}
    let (st, upd_r) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri(format!("/api/v1/rules/{fin_rule_id}"))
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "source_id": null, "pattern": "finance/*.csv" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(upd_r["rule"]["source_id"].is_null());

    // GET /api/v1/rules exposes source_id on every rule
    let (st, rules_res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/rules")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(
        rules_res["rules"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["source_id"] == "primary")
    );

    // 2. PUT /api/v1/sources/{id} with status: "paused" / "active"
    let (st, s_paused) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri("/api/v1/sources/finance")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "status": "paused" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "pause source failed: {s_paused}");
    assert_eq!(s_paused["source"]["paused"], true);
    assert_eq!(s_paused["source"]["status"], "paused");

    let (st, s_active) = send_json(
        &app,
        Request::builder()
            .method("PUT")
            .uri("/api/v1/sources/finance")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "status": "active" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(s_active["source"]["paused"], false);
    assert_eq!(s_active["source"]["status"], "active");

    // 3. Enriched GET /api/v1/workspace
    let (st, ws_res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/workspace")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(ws_res["last_synced_at"].as_str().is_some());
    assert_eq!(ws_res["mcp_enabled_tools"], ALL_MCP_TOOLS.len());
    assert_eq!(ws_res["mcp_total_tools"], ALL_MCP_TOOLS.len());
    assert_eq!(ws_res["capabilities"]["mcp"], true);
}

#[tokio::test]
async fn http_exposure_rules_enforced_across_all_read_and_write_endpoints_and_mcp_source_counts() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join(".env"), "API_KEY=supersecret\n").unwrap();
    fs::write(dir.path().join("locked.yaml"), "env: prod\nreplicas: 2\n").unwrap();
    fs::write(dir.path().join("open.yaml"), "env: dev\nreplicas: 1\n").unwrap();
    fs::write(
        dir.path().join("schema.json"),
        r#"{"type":"object","properties":{"env":{"type":"string"},"replicas":{"type":"integer"}}}"#,
    )
    .unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    ws.add_rule(
        "locked.yaml".into(),
        None,
        AccessLevel::ReadOnly,
        None,
    )
    .unwrap();
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, true, "127.0.0.1".into(), addr));

    // Excluded `.env` MUST be blocked with 403 on EVERY content-reading & mutating HTTP endpoint
    for uri in [
        "/api/v1/files/.env/raw",
        "/api/v1/files/.env/data",
        "/api/v1/files/.env/inspect",
    ] {
        let (st, _) = send_json(&app, Request::builder().uri(uri).body(Body::empty()).unwrap()).await;
        assert_eq!(st, StatusCode::FORBIDDEN, "expected 403 for GET {uri}");
    }

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/convert")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "path": ".env", "to": "json" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Direct query on `.env` -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "lang": "jq", "path": ".env", "expr": "." }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Cross-file SQL FROM '.env' -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "lang": "sql", "expr": "SELECT * FROM '.env'" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Schema check on `.env` and with `schema_path: ".env"` -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/check")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": ".env", "schema_path": "schema.json" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/check")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": "open.yaml", "schema_path": ".env" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Schema infer on `.env` -> 403
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/schema/infer")
            .header("content-type", "application/json")
            .body(Body::from(json!({ "path": ".env" }).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Edit preview & commit on `.env` -> 403
    for suffix in ["edit/preview", "edit/commit", "edit"] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri(format!("/api/v1/files/.env/{suffix}"))
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "etag": "any",
                        "ops": [{ "op": "set", "pointer": "/API_KEY", "value": "x" }]
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN, "expected 403 for {suffix} on .env");
    }

    // ReadOnly `locked.yaml`: preview succeeds (200), commit / edit / save blocked (403)
    let (st, locked_data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/locked.yaml/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let locked_etag = locked_data["etag"].as_str().unwrap().to_string();

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/locked.yaml/edit/preview")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": locked_etag,
                    "ops": [{ "op": "set", "pointer": "/replicas", "value": 9 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/locked.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": locked_etag,
                    "ops": [{ "op": "set", "pointer": "/replicas", "value": 9 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "locked.yaml",
                    "content": "env: hacked\n",
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // MCP stury_list_sources filters Excluded `.env` out of file_count and formats!
    let (st, mcp_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": { "name": "stury_list_sources", "arguments": {} }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let payload: Value =
        serde_json::from_str(mcp_res["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let primary = &payload["sources"][0];
    // 3 exposed files: locked.yaml, open.yaml, schema.json (NOT .env!)
    assert_eq!(primary["file_count"], 3);
    let fmts = primary["formats"].as_array().unwrap();
    assert!(!fmts.iter().any(|f| f == "DOTENV"));
}

#[tokio::test]
async fn schema_on_write_gate_enforced_on_http_edit_and_save_including_ndjson() {
    let (dir, app) = setup_workspace(false, true);
    fs::write(
        dir.path().join("event.schema.json"),
        r#"{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}"#,
    )
    .unwrap();

    // Attach user.schema.json to config.yaml and event.schema.json to **/*.ndjson
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "config.yaml",
                    "access": "read_write",
                    "schema": "user.schema.json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "pattern": "**/*.ndjson",
                    "access": "read_write",
                    "schema": "event.schema.json"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    // Fetch current etag of config.yaml
    let (st, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/config.yaml/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let etag = data["etag"].as_str().unwrap().to_string();

    // 1. Invalid HTTP /edit/commit fails schema gate with 422 and does NOT write to disk
    let (st, bad_edit) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/config.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{ "op": "set", "pointer": "/port", "value": "not-an-integer" }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(bad_edit["error"], "schema_gate_failed");
    assert!(bad_edit["error_count"].as_u64().unwrap() >= 1);
    assert!(fs::read_to_string(dir.path().join("config.yaml")).unwrap().contains("port: 7420"));

    // 2. Invalid HTTP /files/save fails schema gate with 422 and leaves file untouched
    let (st, bad_save) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "config.yaml",
                    "content": "service: hub\nport: wrong\n",
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(bad_save["error"], "schema_gate_failed");
    assert!(fs::read_to_string(dir.path().join("config.yaml")).unwrap().contains("port: 7420"));

    // 3. Invalid NDJSON /files/save fails schema gate with 422 and does not create file
    let (st, bad_ndjson) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "logs/events.ndjson",
                    "content": "{\"id\":1}\n{\"id\":\"oops\"}\n",
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(bad_ndjson["error"], "schema_gate_failed");
    assert_eq!(bad_ndjson["errors"][0]["line"], 2);
    assert!(!dir.path().join("logs/events.ndjson").exists());

    // 4. Valid NDJSON /files/save succeeds
    let (st, ok_ndjson) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "logs/events.ndjson",
                    "content": "{\"id\":1}\n{\"id\":2}\n",
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(ok_ndjson["created"], true);
    assert!(dir.path().join("logs/events.ndjson").exists());
}

#[tokio::test]
async fn empty_edit_requests_rejected_across_http_and_mcp() {
    let (_dir, app) = setup_workspace(false, true);
    let (st, data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/config.yaml/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let etag = data["etag"].as_str().unwrap().to_string();

    for suffix in ["edit/preview", "edit/commit", "edit"] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri(format!("/api/v1/files/config.yaml/{suffix}"))
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({ "etag": etag, "ops": [], "jq_expr": "   " }).to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST, "expected 400 on empty {suffix}");
    }

    let (st, mcp_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "stury_edit",
                        "arguments": { "path": "config.yaml", "ops": [] }
                    }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(mcp_res["result"]["isError"], true);
}

#[tokio::test]
async fn symlink_ancestor_save_and_interior_dot_segments_blocked() {
    let dir = TempDir::new().unwrap();
    fs::create_dir_all(dir.path().join("secrets")).unwrap();
    fs::create_dir_all(dir.path().join("readonly_dir")).unwrap();
    fs::create_dir_all(dir.path().join("sub")).unwrap();
    fs::write(dir.path().join("sub/users.csv"), "id,name\n1,alice\n").unwrap();

    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(dir.path().join("secrets"), dir.path().join("public_link"))
            .unwrap();
        std::os::unix::fs::symlink(
            dir.path().join("readonly_dir"),
            dir.path().join("ro_link"),
        )
        .unwrap();
    }

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    ws.add_rule("secrets/**".into(), None, AccessLevel::Excluded, None)
        .unwrap();
    ws.add_rule("readonly_dir/**".into(), None, AccessLevel::ReadOnly, None)
        .unwrap();
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, true, "127.0.0.1".into(), addr));

    // 1. Interior `.` segments, leading `./`, empty `//`, trailing `/`, and `\` are rejected with 403
    for bad in [
        "./sub/users.csv",
        "sub/./users.csv",
        "sub//users.csv",
        "sub/users.csv/",
        "sub\\users.csv",
    ] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/files/save")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({ "path": bad, "content": "x", "overwrite": true }).to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN, "save should reject '{bad}'");

        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/convert")
                .header("content-type", "application/json")
                .body(Body::from(json!({ "path": bad, "to": "json" }).to_string()))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN, "convert should reject '{bad}'");
    }

    // 2. Symlink ancestor targeting Excluded or ReadOnly directory MUST be blocked on save_file
    #[cfg(unix)]
    {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/files/save")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "path": "public_link/new_secret.yaml",
                        "content": "secret: leaked\n",
                        "overwrite": true
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN);
        assert!(!dir.path().join("secrets/new_secret.yaml").exists());

        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/files/save")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "path": "ro_link/nested/new_ro.yaml",
                        "content": "k: v\n",
                        "overwrite": true
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::FORBIDDEN);
        assert!(!dir.path().join("readonly_dir/nested/new_ro.yaml").exists());
    }
}

#[tokio::test]
async fn host_guard_unspecified_bind_and_reverse_proxy_https_origins() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("data.json"), "{\"ok\":true}\n").unwrap();
    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "0.0.0.0:7420".parse().unwrap();
    let app = build_router(
        AppState::new(ws, true, "0.0.0.0".into(), addr)
            .with_allowed_hosts(vec!["studio.internal".into()]),
    );

    // 1. Non-loopback Host matching bound port succeeds when bound to 0.0.0.0
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "192.168.1.50:7420")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // 2. HTTPS Origin matching request Host succeeds
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "192.168.1.50:7420")
            .header("origin", "https://192.168.1.50:7420")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // 3. Cross-origin CSRF is still blocked even on 0.0.0.0
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "192.168.1.50:7420")
            .header("origin", "https://evil.example")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "192.168.1.50:7420")
            .header("sec-fetch-site", "cross-site")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 4. Mismatched port is rejected
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "192.168.1.50:9999")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 5. Explicitly configured --allowed-hosts works behind HTTPS reverse proxy (port 443 omitted)
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .header("host", "studio.internal")
            .header("origin", "https://studio.internal")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
}

struct DenyProtectedGate;

impl MutationGate for DenyProtectedGate {
    fn check(&self, proposal: &MutationProposal<'_>) -> GateDecision {
        if proposal.path.contains("protected") {
            GateDecision::Deny {
                code: "approval_required".to_string(),
                reason: format!("manual approval required to mutate {}", proposal.path),
                details: Some(json!({ "actor": proposal.actor, "canonical": proposal.canonical_path })),
            }
        } else {
            GateDecision::Allow
        }
    }
}

#[tokio::test]
async fn custom_mutation_gate_blocks_http_and_mcp_mutations() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("protected.yaml"), "port: 8080\n").unwrap();
    fs::write(dir.path().join("allowed.yaml"), "port: 8080\n").unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(
        AppState::new(ws, true, "127.0.0.1".into(), addr)
            .with_mutation_gate(Arc::new(DenyProtectedGate)),
    );

    // 1. HTTP /edit on protected.yaml is denied by custom MutationGate
    let (st, denied_edit) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/protected.yaml/edit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }] }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert_eq!(denied_edit["error"], "mutation_rejected");
    assert_eq!(denied_edit["gate_code"], "approval_required");
    assert!(fs::read_to_string(dir.path().join("protected.yaml")).unwrap().contains("8080"));

    // 2. HTTP /files/save on protected.yaml is also denied by the same MutationGate
    let (st, denied_save) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/save")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "path": "protected-new.yaml",
                    "content": "port: 9999\n",
                    "overwrite": true
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert_eq!(denied_save["error"], "mutation_rejected");
    assert!(!dir.path().join("protected-new.yaml").exists());

    // 3. MCP stury_edit on protected.yaml is also denied by the same MutationGate
    let (st, mcp_denied) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "tools/call",
                    "params": {
                        "name": "stury_edit",
                        "arguments": {
                            "path": "protected.yaml",
                            "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }]
                        }
                    }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(mcp_denied["result"]["isError"], true);
    assert!(mcp_denied["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("approval_required"));
    assert!(fs::read_to_string(dir.path().join("protected.yaml")).unwrap().contains("8080"));

    // 4. Allowed path succeeds
    let (st, ok_edit) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/allowed.yaml/edit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "ops": [{ "op": "set", "pointer": "/port", "value": 9000 }] }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(ok_edit["ok"], true);
    assert!(fs::read_to_string(dir.path().join("allowed.yaml")).unwrap().contains("9000"));
}

#[tokio::test]
async fn save_overwrite_preserves_permissions_activity_compacts_and_cap_utf8_handles_invalid_bytes() {
    // 1. Overwrite preserves file permissions on Unix
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let (dir, app) = setup_workspace(false, true);
        let p = dir.path().join("perms.txt");
        fs::write(&p, "v1\n").unwrap();
        fs::set_permissions(&p, fs::Permissions::from_mode(0o640)).unwrap();

        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("POST")
                .uri("/api/v1/files/save")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({ "path": "perms.txt", "content": "v2\n", "overwrite": true }).to_string(),
                ))
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let mode = fs::metadata(&p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o640);
    }

    // 2. Append-only activity log compacts when > 2x cap and reloads cleanly
    let state_dir = TempDir::new().unwrap();
    let store = LocalIndexStore::open_with_persistence(state_dir.path(), true).unwrap();
    let total = MAX_ACTIVITY_ENTRIES * 2 + 25;
    for i in 0..total {
        store.record_activity(ActivityEntry {
            id: format!("act-{i}"),
            timestamp: i as u64,
            actor: "test".into(),
            tool: "stury_query".into(),
            target: None,
            summary: format!("run {i}"),
            status: "ok".into(),
            elapsed_ms: 1.0,
        });
    }
    let disk_lines = fs::read_to_string(state_dir.path().join("activity.jsonl"))
        .unwrap()
        .lines()
        .count();
    assert!(
        disk_lines <= MAX_ACTIVITY_ENTRIES + 30,
        "expected compaction to keep activity.jsonl bounded, got {disk_lines} lines"
    );
    let reloaded = LocalIndexStore::open_with_persistence(state_dir.path(), true).unwrap();
    let recent = reloaded.list_activity(MAX_ACTIVITY_ENTRIES);
    assert_eq!(recent.len(), MAX_ACTIVITY_ENTRIES);
    assert_eq!(recent[0].id, format!("act-{}", total - 1));

    // 3. cap_utf8_text_at does not collapse to empty on invalid continuation byte runs
    let bad_bytes = vec![0x80u8; 200];
    let (capped, truncated) = stury_hub::ops::read::cap_utf8_text_at(&bad_bytes, 64);
    assert!(truncated);
    assert!(!capped.is_empty());
}

#[tokio::test]
async fn graceful_shutdown_exits_promptly_with_active_sse_client() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("data.json"), "{\"ok\":true}\n").unwrap();
    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let state = AppState::new(ws, true, "127.0.0.1".into(), addr);
    let shutdown_state = state.clone();
    let (sig_tx, sig_rx) = tokio::sync::oneshot::channel::<()>();
    let app = build_router(state);

    let server_handle = tokio::spawn(async move {
        axum::serve(listener, app)
            .with_graceful_shutdown(async move {
                let _ = sig_rx.await;
                shutdown_state.trigger_shutdown();
            })
            .await
            .unwrap();
    });

    // Open a live SSE client connection to /api/v1/events
    let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    let req = format!(
        "GET /api/v1/events HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAccept: text/event-stream\r\n\r\n",
        addr.port()
    );
    let req_bytes = req.as_bytes();
    let mut written = 0usize;
    while written < req_bytes.len() {
        stream.writable().await.unwrap();
        match stream.try_write(&req_bytes[written..]) {
            Ok(n) => written += n,
            Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
            Err(e) => panic!("SSE write failed: {e}"),
        }
    }

    // Read response headers to confirm SSE stream is open
    let mut header_buf = [0u8; 512];
    let n = tokio::time::timeout(std::time::Duration::from_secs(2), async {
        loop {
            stream.readable().await.unwrap();
            match stream.try_read(&mut header_buf) {
                Ok(n) => return n,
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
                Err(e) => panic!("SSE read failed: {e}"),
            }
        }
    })
    .await
    .expect("timed out waiting for SSE headers");
    let header_text = String::from_utf8_lossy(&header_buf[..n]);
    assert!(
        header_text.contains("200 OK") && header_text.contains("text/event-stream"),
        "expected SSE 200 response, got: {header_text}"
    );

    // Trigger graceful shutdown while SSE client is still connected!
    let _ = sig_tx.send(());

    // Server must finish promptly (without hanging on the open SSE stream)
    tokio::time::timeout(std::time::Duration::from_secs(3), server_handle)
        .await
        .expect("server hung during graceful shutdown with active SSE client")
        .unwrap();
}

#[tokio::test]
async fn host_guard_allowed_hosts_ipv6_ports_and_strict_loopback_origin() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("data.json"), "{\"ok\":true}\n").unwrap();
    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(
        AppState::new(ws, true, "127.0.0.1".into(), addr).with_allowed_hosts(vec![
            "studio.internal".into(),
            "2001:db8::1".into(),
            "data.local:8443".into(),
        ]),
    );

    // Portless allowed host matches no port or bound_port, rejects arbitrary ports
    for (host, expected) in [
        ("studio.internal", StatusCode::OK),
        ("studio.internal:7420", StatusCode::OK),
        ("studio.internal:9999", StatusCode::FORBIDDEN),
        ("[2001:db8::1]", StatusCode::OK),
        ("[2001:db8::1]:7420", StatusCode::OK),
        ("[2001:db8::1]:9999", StatusCode::FORBIDDEN),
        ("data.local:8443", StatusCode::OK),
        ("data.local", StatusCode::FORBIDDEN),
        ("data.local:7420", StatusCode::FORBIDDEN),
    ] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/files")
                .header("host", host)
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, expected, "unexpected status for Host: {host}");
    }

    // Sibling loopback origins allowed ONLY when BOTH origin and request host are loopback on bound_port
    for (host, origin, expected) in [
        ("127.0.0.1:7420", "http://localhost:7420", StatusCode::OK),
        ("127.0.0.1:7420", "http://[::1]:7420", StatusCode::OK),
        ("127.0.0.1:7420", "https://studio.internal", StatusCode::FORBIDDEN),
        ("studio.internal", "http://127.0.0.1:7420", StatusCode::FORBIDDEN),
        ("studio.internal", "https://studio.internal", StatusCode::OK),
        ("127.0.0.1:7420", "http://localhost:9999", StatusCode::FORBIDDEN),
    ] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/files")
                .header("host", host)
                .header("origin", origin)
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(
            st, expected,
            "unexpected status for Host: {host}, Origin: {origin}"
        );
    }
}

#[tokio::test]
async fn round1_etag_rules_search_query_traversal_ndjson_and_mcp_compliance() {
    let dir = TempDir::new().unwrap();
    fs::write(dir.path().join("config.yaml"), "port: 7420\n").unwrap();
    fs::write(dir.path().join("plain.json"), "{\"k\":\"v\",\"n\":1}\n").unwrap();
    // BOM-prefixed NDJSON + second NDJSON for stury_diff + invalid NDJSON
    fs::write(
        dir.path().join("a.ndjson"),
        "\u{FEFF}{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bob\"}\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("b.jsonl"),
        "{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bobby\"}\n",
    )
    .unwrap();
    fs::write(dir.path().join("bad.ndjson"), "{\"id\":1}\n{not json\n").unwrap();

    // Special filename for RFC 3986 percent-encoding in MCP resources
    fs::create_dir_all(dir.path().join("reports")).unwrap();
    fs::write(
        dir.path().join("reports/Q4 #1 100% café.json"),
        "{\"ok\":true}\n",
    )
    .unwrap();

    // Many excluded files + 1 visible file matching "target" to test filter-before-truncate in search
    fs::create_dir_all(dir.path().join("secrets")).unwrap();
    for i in 0..10 {
        fs::write(
            dir.path().join(format!("secrets/target_{i:02}.json")),
            format!("{{\"n\":{i}}}"),
        )
        .unwrap();
    }
    fs::write(dir.path().join("visible_target.json"), "{\"ok\":1}").unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(Arc::clone(&ws), true, "127.0.0.1".into(), addr));

    // 1. Empty / whitespace etag rejected on /edit/preview and /edit/commit with 400
    for suffix in ["edit/preview", "edit/commit"] {
        for bad_etag in ["", "   "] {
            let (st, _) = send_json(
                &app,
                Request::builder()
                    .method("POST")
                    .uri(format!("/api/v1/files/config.yaml/{suffix}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "etag": bad_etag,
                            "ops": [{ "op": "set", "pointer": "/port", "value": 8080 }]
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await;
            assert_eq!(
                st,
                StatusCode::BAD_REQUEST,
                "expected 400 for etag={bad_etag:?} on {suffix}"
            );
        }
    }

    // 2. Cross-file path traversal in SQL and jq returns 403 forbidden_path
    let (st, sql_trav) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "lang": "sql",
                    "expr": "SELECT * FROM '../outside.csv'"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert_eq!(sql_trav["error"], "forbidden_path");

    let (st, jq_trav) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/query")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "lang": "jq",
                    "path": "plain.json",
                    "expr": "~sql(\"SELECT * FROM '../outside.json'\")"
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert_eq!(jq_trav["error"], "forbidden_path");

    // 3. Search filters excluded files BEFORE truncation
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "pattern": "secrets/**", "access": "excluded" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    let filtered = ws.search("target", 2, false);
    assert!(
        filtered.iter().any(|r| r.path == "visible_target.json"),
        "expected visible_target.json to survive filtering before truncation: {filtered:?}"
    );
    assert!(
        !filtered.iter().any(|r| r.path.starts_with("secrets/")),
        "excluded files must not appear in filtered search results: {filtered:?}"
    );

    // 4. Plain JSON direct parse + BOM NDJSON + raw=true preserves "ndjson" + invalid NDJSON errors
    let (st, plain_data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/plain.json/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(plain_data["parsed"]["k"], "v");
    assert_eq!(plain_data["parsed"]["n"], 1);

    let (st, bom_data) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/a.ndjson/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "BOM NDJSON /data failed: {bom_data}");
    assert_eq!(bom_data["kind"], "table");
    assert_eq!(bom_data["format"], "ndjson");
    assert_eq!(bom_data["page"]["total_rows"], 2);

    let (st, raw_ndjson) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/a.ndjson/data?raw=true")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(raw_ndjson["kind"], "document");
    assert_eq!(raw_ndjson["format"], "ndjson");

    let (st, bad_ndjson) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/bad.ndjson/data")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(
        st,
        StatusCode::BAD_REQUEST,
        "invalid NDJSON /data should return 400 instead of swallowing error: {bad_ndjson}"
    );

    // 5. MCP compliance: listChanged: false, -32602 unknown tool, percent-encoded URIs, NDJSON diff, DELETE /mcp
    let init_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/mcp")
                .header("host", "127.0.0.1:7420")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {
                            "protocolVersion": "2025-03-26",
                            "clientInfo": { "name": "compliance-client" }
                        }
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(init_resp.status(), StatusCode::OK);
    let session_id = init_resp
        .headers()
        .get("mcp-session-id")
        .unwrap()
        .to_str()
        .unwrap()
        .to_string();
    let init_json: Value = serde_json::from_slice(
        &init_resp.into_body().collect().await.unwrap().to_bytes(),
    )
    .unwrap();
    assert_eq!(init_json["result"]["capabilities"]["tools"]["listChanged"], false);
    assert_eq!(init_json["result"]["capabilities"]["resources"]["listChanged"], false);

    // Unknown tool returns -32602
    let (st, unk_tool) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": { "name": "nonexistent_tool", "arguments": {} }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(unk_tool["error"]["code"], -32602);

    // Percent-encoded resources/list and resources/read roundtrip + malformed % rejected
    let (st, rlist) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "jsonrpc": "2.0", "id": 3, "method": "resources/list" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let expected_uri = "stury:///reports/Q4%20%231%20100%25%20caf%C3%A9.json";
    assert!(
        rlist["result"]["resources"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["uri"] == expected_uri),
        "expected percent-encoded URI {expected_uri} in resources/list: {rlist}"
    );

    let (st, rread) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "resources/read",
                    "params": { "uri": expected_uri }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(rread["result"]["contents"][0]["text"]
        .as_str()
        .unwrap()
        .contains("\"ok\":true"));

    let (st, bad_pct) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "resources/read",
                    "params": { "uri": "stury:///reports/bad%ZZ.json" }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(bad_pct["error"]["code"], -32602);

    // MCP stury_diff on NDJSON/JSONL files succeeds!
    let (st, ndjson_diff) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {
                        "name": "stury_diff",
                        "arguments": { "path_a": "a.ndjson", "path_b": "b.jsonl" }
                    }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(
        ndjson_diff["result"]["isError"], false,
        "stury_diff on NDJSON failed: {ndjson_diff}"
    );
    let diff_text = ndjson_diff["result"]["content"][0]["text"].as_str().unwrap();
    assert!(diff_text.contains("bobby"), "expected diff payload to show bob->bobby: {diff_text}");

    // DELETE /mcp returns 204 No Content and removes session
    let del_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri("/mcp")
                .header("host", "127.0.0.1:7420")
                .header("mcp-session-id", &session_id)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(del_resp.status(), StatusCode::NO_CONTENT);

    // Follow-up call with the deleted session ID falls back to default "mcp" actor
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .header("mcp-session-id", &session_id)
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": { "name": "stury_list_sources", "arguments": {} }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let recent_act = ws.list_activity(1);
    assert_eq!(recent_act[0].tool, "stury_list_sources");
    assert_eq!(recent_act[0].actor, "mcp");

    // 6. Deleting all exposure rules is refused when only 1 rule remains
    let (st, rules_res) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/rules")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let rule_ids: Vec<String> = rules_res["rules"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["id"].as_str().unwrap().to_string())
        .collect();
    // Delete all but the last rule
    for id in &rule_ids[..rule_ids.len() - 1] {
        let (st, _) = send_json(
            &app,
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/v1/rules/{id}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
    }
    // Attempting to delete the last remaining rule MUST return 400
    let last_id = rule_ids.last().unwrap();
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("DELETE")
            .uri(format!("/api/v1/rules/{last_id}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    assert_eq!(ws.list_rules().len(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn canonical_keys_and_stricter_symlink_access_and_watcher_moved_dir() {
    use std::os::unix::fs::symlink;

    let dir = TempDir::new().unwrap();
    fs::create_dir_all(dir.path().join("ro")).unwrap();
    fs::write(dir.path().join("ro/locked.yaml"), "port: 7420\n").unwrap();
    fs::create_dir_all(dir.path().join("rw")).unwrap();
    fs::write(dir.path().join("rw/open.yaml"), "port: 8000\n").unwrap();
    symlink(dir.path().join("ro/locked.yaml"), dir.path().join("alias_ro.yaml")).unwrap();
    symlink(dir.path().join("rw/open.yaml"), dir.path().join("alias_rw.yaml")).unwrap();

    let ws = Arc::new(Workspace::open(dir.path(), false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(Arc::clone(&ws), true, "127.0.0.1".into(), addr));

    // Mark ro/** as read_only
    let (st, _) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/rules")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "pattern": "ro/**", "access": "read_only" }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    // Inspect via symlink must report read_only (stricter of alias & target) and use canonical index key
    let (st, insp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/alias_ro.yaml/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(insp["access"], "read_only");
    assert_eq!(insp["path"], "ro/locked.yaml");
    assert!(ws.index().get_entry("alias_ro.yaml").is_none());
    assert!(ws.index().get_entry("ro/locked.yaml").is_some());

    // Edit via writable symlink updates canonical index key (does NOT create alias entry)
    let (st, rw_insp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files/alias_rw.yaml/inspect")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let etag = rw_insp["etag"].as_str().unwrap().to_string();

    let (st, edit_res) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/files/alias_rw.yaml/edit/commit")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "etag": etag,
                    "ops": [{ "op": "set", "pointer": "/port", "value": 9090 }]
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let new_etag = edit_res["etag"].as_str().unwrap();
    assert!(ws.index().get_entry("alias_rw.yaml").is_none());
    assert_eq!(
        ws.index().get_entry("rw/open.yaml").unwrap().etag,
        new_etag
    );

    // Move an external directory into the watched workspace -> watcher indexes nested files!
    let staging = TempDir::new().unwrap();
    let moved_src = staging.path().join("imported_dir");
    fs::create_dir_all(moved_src.join("nested")).unwrap();
    fs::write(moved_src.join("nested/hello.json"), "{\"hi\":true}\n").unwrap();

    let mut events_rx = ws.subscribe();
    let moved_dst = dir.path().join("imported_dir");
    // Use copy+rename inside workspace temp or direct rename (same filesystem /tmp)
    if fs::rename(&moved_src, &moved_dst).is_err() {
        fs::create_dir_all(moved_dst.join("nested")).unwrap();
        fs::write(moved_dst.join("nested/hello.json"), "{\"hi\":true}\n").unwrap();
    }

    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
    let mut found_in_index = false;
    while tokio::time::Instant::now() < deadline {
        if ws.index().get_entry("imported_dir/nested/hello.json").is_some() {
            found_in_index = true;
            break;
        }
        let _ = tokio::time::timeout(std::time::Duration::from_millis(100), events_rx.recv()).await;
    }
    assert!(
        found_in_index,
        "watcher did not index file inside moved-in directory 'imported_dir/nested/hello.json'"
    );
}

#[tokio::test]
async fn round2_secondary_protection_ipv6_origin_symmetry_ndjson_format_and_rpc_batch_cap() {
    // 1. Secondary-source protection when primary/<source_id> is created/deleted & via remove_prefix_entries_for_source
    let primary_dir = TempDir::new().unwrap();
    let secondary_parent = TempDir::new().unwrap();
    let secondary_dir = secondary_parent.path().join("ledger_src");
    fs::create_dir_all(&secondary_dir).unwrap();
    fs::write(primary_dir.path().join("events.ndjson"), "{\"id\":1}\n{\"id\":2}\n").unwrap();
    fs::write(primary_dir.path().join("logs.jsonl"), "{\"ok\":true}\n").unwrap();
    fs::write(primary_dir.path().join("plain.json"), "{\"a\":1}\n").unwrap();
    fs::write(secondary_dir.join("ledger.json"), "{\"total\":42}\n").unwrap();

    let ws = Arc::new(Workspace::open(primary_dir.path(), false).unwrap());
    ws.add_local_source(
        &secondary_dir.display().to_string(),
        Some("Ledger".into()),
        Some("ledger".into()),
        None,
    )
    .unwrap();
    assert!(ws.index().get_entry("ledger/ledger.json").is_some());

    // Source-scoped removal for "primary" cannot wipe mounted "ledger" source entries
    assert!(!ws.index().remove_entry_for_source("primary", "ledger/ledger.json"));
    assert!(
        ws.index()
            .remove_prefix_entries_for_source("primary", "ledger/")
            .is_empty()
    );
    assert!(ws.index().get_entry("ledger/ledger.json").is_some());

    // Creating & deleting primary/ledger on disk + syncing primary must never overwrite or wipe secondary "ledger"
    let colliding = primary_dir.path().join("ledger");
    fs::create_dir_all(&colliding).unwrap();
    fs::write(colliding.join("ledger.json"), "{\"fake\":true}\n").unwrap();
    ws.sync_source("primary").unwrap();
    assert_eq!(
        ws.index().get_entry("ledger/ledger.json").unwrap().source_id,
        "ledger"
    );
    fs::remove_dir_all(&colliding).unwrap();
    // Wait briefly so any real OS watcher event for primary/ledger deletion is processed
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    ws.sync_source("primary").unwrap();
    assert_eq!(
        ws.index().get_entry("ledger/ledger.json").unwrap().source_id,
        "ledger",
        "deleting primary/ledger must never wipe mounted secondary source 'ledger'"
    );

    // 2. NDJSON format consistency across stury_list_files(format="ndjson"), /api/v1/files, /api/v1/sources, and inspect
    let addr_7420: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(
        AppState::new(Arc::clone(&ws), true, "127.0.0.1".into(), addr_7420).with_allowed_hosts(
            vec![
                "studio.internal".into(),
                "2001:0db8:0000:0000::0001".into(),
                "https-only.local:443".into(),
                "http-only.local:80".into(),
            ],
        ),
    );

    let (st, files_resp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/files")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let files_arr = files_resp["files"].as_array().unwrap();
    let ndjson_file = files_arr
        .iter()
        .find(|f| f["path"] == "events.ndjson")
        .unwrap();
    assert_eq!(ndjson_file["format"], "ndjson");
    let jsonl_file = files_arr
        .iter()
        .find(|f| f["path"] == "logs.jsonl")
        .unwrap();
    assert_eq!(jsonl_file["format"], "ndjson");

    let (st, sources_resp) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/sources")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let primary_src = sources_resp["sources"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == "primary")
        .unwrap();
    let primary_formats: Vec<&str> = primary_src["formats"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(
        primary_formats.contains(&"NDJSON"),
        "expected /api/v1/sources formats to include NDJSON, got: {primary_formats:?}"
    );

    let (st, mcp_ndjson) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {
                        "name": "stury_list_files",
                        "arguments": { "format": "ndjson" }
                    }
                })
                .to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(mcp_ndjson["result"]["isError"], false);
    let listed: Value =
        serde_json::from_str(mcp_ndjson["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let listed_paths: Vec<&str> = listed["files"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|f| f["path"].as_str())
        .collect();
    assert!(
        listed_paths.contains(&"events.ndjson") && listed_paths.contains(&"logs.jsonl"),
        "stury_list_files(format=\"ndjson\") must return .ndjson/.jsonl files: {listed_paths:?}"
    );
    assert!(
        !listed_paths.contains(&"plain.json"),
        "stury_list_files(format=\"ndjson\") must not include plain.json: {listed_paths:?}"
    );

    // 3. IPv6 RFC 5952 canonicalization and --allowed-hosts port 80/443 symmetry
    for (host, origin, expected) in [
        // Expanded IPv6 loopback canonicalizes to [::1]
        ("[0:0:0:0:0:0:0:1]:7420", Some("http://[::1]:7420"), StatusCode::OK),
        ("127.0.0.1:7420", Some("http://[0:0:0:0:0:0:0:1]:7420"), StatusCode::OK),
        // Expanded IPv6 in --allowed-hosts ("2001:0db8:0000:0000::0001") matches canonical & expanded forms
        ("[2001:db8::1]", Some("https://[2001:0db8:0:0::1]"), StatusCode::OK),
        ("[2001:0db8::0001]:443", Some("https://[2001:db8::1]"), StatusCode::OK),
        ("[2001:db8::1]:80", Some("http://[2001:0db8::1]"), StatusCode::OK),
        ("[2001:db8::1]:7420", Some("http://[2001:0db8::1]:7420"), StatusCode::OK),
        ("[2001:db8::1]:9999", None, StatusCode::FORBIDDEN),
        // Unported extra allowed host allows None, 80, 443, and bound_port (7420), rejects 9999
        ("studio.internal:80", Some("http://studio.internal"), StatusCode::OK),
        ("studio.internal:443", Some("https://studio.internal"), StatusCode::OK),
        ("studio.internal:443", Some("http://studio.internal"), StatusCode::FORBIDDEN),
        ("studio.internal:80", Some("https://studio.internal"), StatusCode::FORBIDDEN),
        ("studio.internal:9999", None, StatusCode::FORBIDDEN),
        // Explicit :443 extra allowed host accepts portless Host + https Origin, rejects :80 & http Origin
        ("https-only.local", Some("https://https-only.local"), StatusCode::OK),
        ("https-only.local:443", Some("https://https-only.local"), StatusCode::OK),
        ("https-only.local", Some("http://https-only.local"), StatusCode::FORBIDDEN),
        ("https-only.local:80", None, StatusCode::FORBIDDEN),
        // Explicit :80 extra allowed host accepts portless Host + http Origin, rejects :443 & https Origin
        ("http-only.local", Some("http://http-only.local"), StatusCode::OK),
        ("http-only.local:80", Some("http://http-only.local"), StatusCode::OK),
        ("http-only.local", Some("https://http-only.local"), StatusCode::FORBIDDEN),
        ("http-only.local:443", None, StatusCode::FORBIDDEN),
    ] {
        let mut req = Request::builder().uri("/api/v1/files").header("host", host);
        if let Some(o) = origin {
            req = req.header("origin", o);
        }
        let (st, _) = send_json(&app, req.body(Body::empty()).unwrap()).await;
        assert_eq!(
            st, expected,
            "unexpected status for Host={host} Origin={origin:?}"
        );
    }

    // 4. Cross-port 80 vs 443 Origin rejection on port-80 and port-443 bound servers
    let app_p80 = build_router(AppState::new(
        Arc::clone(&ws),
        true,
        "127.0.0.1".into(),
        "127.0.0.1:80".parse().unwrap(),
    ));
    for (host, origin, expected) in [
        ("localhost", "http://localhost", StatusCode::OK),
        ("localhost", "https://localhost", StatusCode::FORBIDDEN),
        ("localhost", "http://127.0.0.1", StatusCode::OK),
        ("localhost", "https://127.0.0.1", StatusCode::FORBIDDEN),
        ("[0:0::1]", "http://[::1]", StatusCode::OK),
        ("[0:0::1]", "https://[::1]", StatusCode::FORBIDDEN),
    ] {
        let (st, _) = send_json(
            &app_p80,
            Request::builder()
                .uri("/api/v1/files")
                .header("host", host)
                .header("origin", origin)
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(
            st, expected,
            "port-80 server unexpected status for Host={host} Origin={origin}"
        );
    }

    let app_p443 = build_router(AppState::new(
        Arc::clone(&ws),
        true,
        "127.0.0.1".into(),
        "127.0.0.1:443".parse().unwrap(),
    ));
    for (host, origin, expected) in [
        ("localhost", "https://localhost", StatusCode::OK),
        ("localhost", "http://localhost", StatusCode::FORBIDDEN),
        ("127.0.0.1", "https://localhost", StatusCode::OK),
        ("127.0.0.1", "http://localhost", StatusCode::FORBIDDEN),
    ] {
        let (st, _) = send_json(
            &app_p443,
            Request::builder()
                .uri("/api/v1/files")
                .header("host", host)
                .header("origin", origin)
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(
            st, expected,
            "port-443 server unexpected status for Host={host} Origin={origin}"
        );
    }

    // 5. JSON-RPC batch cap: 64 items succeed, 65 items return -32600
    let batch_64: Vec<Value> = (0..64)
        .map(|i| json!({ "jsonrpc": "2.0", "id": i, "method": "ping" }))
        .collect();
    let (st, ok_batch) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(Value::Array(batch_64).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(ok_batch.as_array().unwrap().len(), 64);

    let batch_65: Vec<Value> = (0..65)
        .map(|i| json!({ "jsonrpc": "2.0", "id": i, "method": "ping" }))
        .collect();
    let (st, err_batch) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("content-type", "application/json")
            .body(Body::from(Value::Array(batch_65).to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(err_batch["error"]["code"], -32600);
    assert!(
        err_batch["error"]["message"]
            .as_str()
            .unwrap()
            .contains("batch size exceeds maximum"),
        "expected batch cap error message, got: {err_batch}"
    );
}

#[tokio::test]
async fn fs_browse_directories_autocomplete_hidden_mounted_and_errors() {
    let container = TempDir::new().unwrap();
    let container_canon = fs::canonicalize(container.path()).unwrap();

    let primary_dir = container.path().join("primary-ws");
    let secondary_dir = container.path().join("secondary-data");
    let sub_alpha = container.path().join("sub-alpha");
    let sub_beta = container.path().join("Sub-beta");
    let hidden_dir = container.path().join(".hidden-vault");
    fs::create_dir_all(&primary_dir).unwrap();
    fs::create_dir_all(&secondary_dir).unwrap();
    fs::create_dir_all(&sub_alpha).unwrap();
    fs::create_dir_all(&sub_beta).unwrap();
    fs::create_dir_all(&hidden_dir).unwrap();

    // Regular files must never appear in directory browse results
    fs::write(container.path().join("readme.txt"), "hello\n").unwrap();
    fs::write(container.path().join("sub-file.csv"), "a,b\n1,2\n").unwrap();
    fs::write(primary_dir.join("data.csv"), "id\n1\n").unwrap();
    fs::write(secondary_dir.join("extra.csv"), "id\n2\n").unwrap();

    #[cfg(unix)]
    {
        // Broken symlink must be skipped gracefully; symlink to dir should be included
        std::os::unix::fs::symlink(
            container.path().join("does-not-exist-target"),
            container.path().join("broken-link"),
        )
        .unwrap();
        std::os::unix::fs::symlink(&secondary_dir, container.path().join("link-to-secondary"))
            .unwrap();
    }

    let ws = Arc::new(Workspace::open(&primary_dir, false).unwrap());
    let addr: SocketAddr = "127.0.0.1:7420".parse().unwrap();
    let app = build_router(AppState::new(ws, true, "127.0.0.1".into(), addr));

    // 1. Default browse (no path param) starts at workspace parent, lists directories only,
    //    skips hidden directories, sorts case-insensitively, and flags primary workspace as mounted.
    let (st, def) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/fs/browse")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "default browse failed: {def}");
    assert_eq!(def["current"], container_canon.display().to_string());
    assert_eq!(
        def["workspace_root"],
        fs::canonicalize(&primary_dir)
            .unwrap()
            .display()
            .to_string()
    );
    assert_eq!(
        def["workspace_parent"],
        container_canon.display().to_string()
    );
    assert_eq!(def["exists"], true);
    assert!(def["prefix_filter"].is_null());
    assert_eq!(def["truncated"], false);

    let entries = def["entries"].as_array().unwrap();
    let names: Vec<&str> = entries
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"primary-ws"));
    assert!(names.contains(&"secondary-data"));
    assert!(names.contains(&"sub-alpha"));
    assert!(names.contains(&"Sub-beta"));
    assert!(!names.contains(&"readme.txt"));
    assert!(!names.contains(&"sub-file.csv"));
    assert!(!names.contains(&".hidden-vault"));
    assert!(!names.contains(&"broken-link"));

    // Verify case-insensitive alphabetical ordering (sub-alpha before Sub-beta)
    let pos_alpha = names.iter().position(|n| *n == "sub-alpha").unwrap();
    let pos_beta = names.iter().position(|n| *n == "Sub-beta").unwrap();
    assert!(pos_alpha < pos_beta, "expected alphabetical sort: {names:?}");

    // Primary workspace is mounted; secondary-data is not yet mounted
    let primary_entry = entries.iter().find(|e| e["name"] == "primary-ws").unwrap();
    assert_eq!(primary_entry["is_mounted"], true);
    let secondary_entry = entries
        .iter()
        .find(|e| e["name"] == "secondary-data")
        .unwrap();
    assert_eq!(secondary_entry["is_mounted"], false);

    // 2. Hidden directories returned with show_hidden=true
    let (st, with_hidden) = send_json(
        &app,
        Request::builder()
            .uri(format!(
                "/api/v1/fs/browse?path={}&show_hidden=true",
                container_canon.display()
            ))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let hidden_names: Vec<&str> = with_hidden["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert!(
        hidden_names.contains(&".hidden-vault"),
        "expected .hidden-vault with show_hidden=true: {hidden_names:?}"
    );

    // 3. Dot prefix returns hidden matches even when show_hidden is false (default)
    for (suffix, expected_prefix) in [("/.hid", ".hid"), ("/.", ".")] {
        let (st, dot_res) = send_json(
            &app,
            Request::builder()
                .uri(format!(
                    "/api/v1/fs/browse?path={}{suffix}",
                    container_canon.display()
                ))
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "dot prefix {suffix} failed: {dot_res}");
        assert_eq!(dot_res["exists"], false);
        assert_eq!(dot_res["prefix_filter"], expected_prefix);
        assert_eq!(dot_res["current"], container_canon.display().to_string());
        let dot_names: Vec<&str> = dot_res["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["name"].as_str().unwrap())
            .collect();
        assert_eq!(dot_names, vec![".hidden-vault"]);
    }

    // 4. Partial prefix autocomplete filters case-insensitively and populates prefix_filter
    let (st, ac) = send_json(
        &app,
        Request::builder()
            .uri(format!(
                "/api/v1/fs/browse?path={}/Sub",
                container_canon.display()
            ))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "autocomplete failed: {ac}");
    assert_eq!(ac["exists"], false);
    assert_eq!(ac["prefix_filter"], "Sub");
    assert_eq!(ac["current"], container_canon.display().to_string());
    let ac_names: Vec<&str> = ac["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert_eq!(ac_names, vec!["sub-alpha", "Sub-beta"]);

    // 5. Mount secondary source and verify is_mounted=true (including symlink to it)
    let (st, created) = send_json(
        &app,
        Request::builder()
            .method("POST")
            .uri("/api/v1/sources")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "path": secondary_dir.display().to_string() }).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "mount source failed: {created}");

    let (st, after_mount) = send_json(
        &app,
        Request::builder()
            .uri(format!(
                "/api/v1/fs/browse?path={}",
                container_canon.display()
            ))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let after_entries = after_mount["entries"].as_array().unwrap();
    assert_eq!(
        after_entries
            .iter()
            .find(|e| e["name"] == "secondary-data")
            .unwrap()["is_mounted"],
        true
    );
    assert_eq!(
        after_entries
            .iter()
            .find(|e| e["name"] == "sub-alpha")
            .unwrap()["is_mounted"],
        false
    );
    #[cfg(unix)]
    assert_eq!(
        after_entries
            .iter()
            .find(|e| e["name"] == "link-to-secondary")
            .unwrap()["is_mounted"],
        true
    );

    // 6. Non-existent deep path and trailing-slash missing path return 404
    for missing in [
        format!("{}/does-not-exist/deep-child", container_canon.display()),
        format!("{}/does-not-exist/", container_canon.display()),
    ] {
        let (st, err) = send_json(
            &app,
            Request::builder()
                .uri(format!("/api/v1/fs/browse?path={missing}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::NOT_FOUND, "expected 404 for {missing}: {err}");
        assert_eq!(err["error"], "not_found");
    }

    // 7. Truncation cap at 250 entries
    let many_dir = TempDir::new().unwrap();
    for i in 0..260 {
        fs::create_dir(many_dir.path().join(format!("dir-{i:03}"))).unwrap();
    }
    let (st, many_res) = send_json(
        &app,
        Request::builder()
            .uri(format!(
                "/api/v1/fs/browse?path={}",
                many_dir.path().display()
            ))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(many_res["truncated"], true);
    let many_entries = many_res["entries"].as_array().unwrap();
    assert_eq!(many_entries.len(), 250);
    assert_eq!(many_entries[0]["name"], "dir-000");
    assert_eq!(many_entries[249]["name"], "dir-249");

    // 8. Tilde expansion resolves HOME when set
    if std::env::var_os("HOME").is_some_and(|v| !v.is_empty()) {
        let (st, tilde_res) = send_json(
            &app,
            Request::builder()
                .uri("/api/v1/fs/browse?path=~")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "tilde browse failed: {tilde_res}");
        assert_eq!(tilde_res["current"], tilde_res["home"]);
        assert_eq!(tilde_res["exists"], true);
    }

    // 9. Host/Origin CSRF guard applies to /api/v1/fs/browse
    let (st, _) = send_json(
        &app,
        Request::builder()
            .uri("/api/v1/fs/browse")
            .header("host", "127.0.0.1:7420")
            .header("origin", "https://evil.example")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 10. Read-only mode blocks /api/v1/fs/browse to prevent host directory enumeration
    let ro_ws = Arc::new(Workspace::open(&primary_dir, true).unwrap());
    let ro_app = build_router(AppState::new(ro_ws, false, "127.0.0.1".into(), addr));
    let (st, ro_err) = send_json(
        &ro_app,
        Request::builder()
            .uri("/api/v1/fs/browse")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN, "expected 403 in read-only mode: {ro_err}");
}
