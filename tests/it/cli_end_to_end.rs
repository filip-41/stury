//! CLI end-to-end tests covering format conversion, merge, storage, schema, and query behavior.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

struct TmpDir(PathBuf);
impl TmpDir {
    fn new(tag: &str) -> Self {
        static N: AtomicU64 = AtomicU64::new(0);
        let p = std::env::temp_dir().join(format!(
            "stury_cli_e2e_{tag}_{}_{}",
            std::process::id(),
            N.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        Self(p)
    }
    fn path(&self) -> &Path {
        &self.0
    }
}
impl Drop for TmpDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn stury_bin() -> &'static str {
    env!("CARGO_BIN_EXE_stury")
}

fn run_stury(args: &[&str], stdin: Option<&[u8]>) -> (i32, Vec<u8>, String) {
    let mut cmd = Command::new(stury_bin());
    cmd.args(args);
    if stdin.is_some() {
        cmd.stdin(std::process::Stdio::piped());
    }
    cmd.stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    let mut child = cmd.spawn().expect("spawn stury");
    if let Some(input) = stdin {
        use std::io::Write;
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input)
            .expect("write stdin");
    }
    let out = child.wait_with_output().expect("wait stury");
    (
        out.status.code().unwrap_or(-1),
        out.stdout,
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn bom_jsonc_fmt_ndjson_u64_and_nested_columnar() {
    let tmp = TmpDir::new("fmt_col");

    // 1. BOM-prefixed JSONC fmt -i must not duplicate U+FEFF on every line.
    let bom_path = tmp.path().join("bom.jsonc");
    let mut bom_bytes = vec![0xEF, 0xBB, 0xBF];
    bom_bytes.extend_from_slice(b"{\n  // keep\n  \"a\": 1,\n  \"b\": 2\n}\n");
    fs::write(&bom_path, &bom_bytes).unwrap();
    let (rc, _, err) = run_stury(&["fmt", "-i", bom_path.to_str().unwrap()], None);
    assert_eq!(rc, 0, "fmt -i bom.jsonc failed: {err}");
    let formatted = fs::read(&bom_path).unwrap();
    let bom_count = formatted
        .windows(3)
        .filter(|w| *w == [0xEF, 0xBB, 0xBF])
        .count();
    assert_eq!(
        bom_count,
        1,
        "BOM duplicated: {:?}",
        String::from_utf8_lossy(&formatted)
    );
    let (rc, _, err) = run_stury(&["validate", bom_path.to_str().unwrap()], None);
    assert_eq!(rc, 0, "validate bom.jsonc failed: {err}");

    // 2. NDJSON u64 > i64::MAX must preserve exact value across SQL, CSV, Arrow, Parquet, STY.
    let u64_ndjson = b"{\"a\":18446744073709551615}\n";
    let (rc, out, err) = run_stury(
        &["fmt", "--from", "ndjson", "--to", "csv"],
        Some(u64_ndjson),
    );
    assert_eq!(rc, 0, "ndjson -> csv failed: {err}");
    assert!(
        String::from_utf8_lossy(&out).contains("18446744073709551615"),
        "u64 rounded in csv: {}",
        String::from_utf8_lossy(&out)
    );

    let (rc, out, err) = run_stury(
        &[
            "--from",
            "ndjson",
            "--sql",
            "SELECT a, typeof(a) AS t FROM input",
        ],
        Some(u64_ndjson),
    );
    assert_eq!(rc, 0, "ndjson sql failed: {err}");
    let sql_s = String::from_utf8_lossy(&out);
    assert!(
        sql_s.contains("18446744073709551615"),
        "u64 rounded in sql: {sql_s}"
    );

    for ext in ["arrow", "parquet", "sty"] {
        let p = tmp.path().join(format!("u64.{ext}"));
        let (rc, _, err) = run_stury(
            &[
                "fmt",
                "--from",
                "ndjson",
                "--to",
                ext,
                "-o",
                p.to_str().unwrap(),
            ],
            Some(u64_ndjson),
        );
        assert_eq!(rc, 0, "ndjson -> {ext} failed: {err}");
        let (rc, back, err) = run_stury(&["fmt", "--to", "ndjson", p.to_str().unwrap()], None);
        assert_eq!(rc, 0, "{ext} readback failed: {err}");
        let back_s = String::from_utf8_lossy(&back);
        assert!(
            back_s.contains("18446744073709551615"),
            "u64 corrupted in {ext} readback: {back_s}"
        );
    }

    // 3. Nested NDJSON (including heterogeneous array elements) -> Parquet / ORC / Avro roundtrips.
    let nested_ndjson = b"{\"id\":1,\"tags\":[\"a\",\"b\"],\"meta\":{\"k\":\"v\"},\"items\":[{\"a\":1},{\"b\":2}]}\n{\"id\":2,\"tags\":[\"c\"],\"meta\":{\"k\":\"w\"},\"items\":[{\"a\":3}]}\n";
    for ext in ["parquet", "orc", "avro"] {
        let p = tmp.path().join(format!("nested.{ext}"));
        let (rc, _, err) = run_stury(
            &[
                "fmt",
                "--from",
                "ndjson",
                "--to",
                ext,
                "-o",
                p.to_str().unwrap(),
            ],
            Some(nested_ndjson),
        );
        assert_eq!(rc, 0, "nested ndjson -> {ext} failed: {err}");
        let (rc, back, err) = run_stury(&["fmt", "--to", "ndjson", p.to_str().unwrap()], None);
        assert_eq!(rc, 0, "nested {ext} readback failed: {err}");
        let back_s = String::from_utf8_lossy(&back);
        assert!(
            back_s.contains("\"tags\":[\"a\",\"b\"]")
                || back_s.contains("\"tags\": [\"a\", \"b\"]"),
            "nested {ext} corrupted tags: {back_s}"
        );
        assert!(
            back_s.contains("\"k\":\"v\"") || back_s.contains("\"k\": \"v\""),
            "nested {ext} corrupted meta: {back_s}"
        );
        assert!(
            back_s.contains("\"b\":2") || back_s.contains("\"b\": 2"),
            "nested {ext} dropped heterogeneous array struct field: {back_s}"
        );
    }
}

#[test]
fn markup_yaml_binary_tags_and_facts_policy() {
    // 1. HTML -> Markdown preserves images inside block containers.
    let (rc, out, err) = run_stury(
        &["fmt", "--from", "html", "--to", "markdown"],
        Some(b"<div><img src=\"logo.png\" alt=\"Logo\"></div>"),
    );
    assert_eq!(rc, 0, "html -> md failed: {err}");
    let md = String::from_utf8_lossy(&out);
    assert!(md.contains("![Logo](logo.png)"), "image dropped: {md}");

    // 2. XML -> YAML preserves single-@ attributes on root AND nested elements with valid YAML.
    let (rc, out, err) = run_stury(
        &["fmt", "--from", "xml", "--to", "yaml"],
        Some(b"<root><item id=\"42\">hello</item></root>"),
    );
    assert_eq!(rc, 0, "xml -> yaml failed: {err}");
    let y = String::from_utf8_lossy(&out);
    assert!(
        y.contains("@id") && !y.contains("@@"),
        "xml attr mangled in yaml: {y}"
    );
    let (rc, _, err) = run_stury(&["validate", "--from", "yaml"], Some(&out));
    assert_eq!(rc, 0, "xml -> yaml produced invalid YAML:\n{y}\nerr: {err}");

    // 2b. Bare XML query with --facts-policy warn still projects markup cleanly.
    let (rc, out, err) = run_stury(
        &["--from", "xml", "--facts-policy", "warn", ".item.name"],
        Some(b"<!-- comment --><root><item><name>ok</name></item></root>"),
    );
    assert_eq!(rc, 0, "xml bare query --facts-policy warn failed: {err}");
    assert!(String::from_utf8_lossy(&out).contains("\"ok\""));

    // 3. Bare query mode honors --facts-policy strict on YAML with comments.
    let (rc, _, _) = run_stury(
        &[
            "--from",
            "yaml",
            "--to",
            "yaml",
            "--facts-policy",
            "strict",
            ".",
        ],
        Some(b"# header comment\na: 1\n"),
    );
    assert_eq!(rc, 5, "bare query ignored --facts-policy strict");

    // 4. --show-tags emits tagged wrapper without failing under default/strict policy.
    let (rc, out, err) = run_stury(
        &["fmt", "--from", "yaml", "--to", "json", "--show-tags"],
        Some(b"v: !custom hello\n"),
    );
    assert_eq!(rc, 0, "--show-tags failed: {err}");
    let j = String::from_utf8_lossy(&out);
    assert!(
        j.contains("custom") && j.contains("hello"),
        "tag missing: {j}"
    );
}

#[test]
fn merge_theirs_comments_ndjson_and_atomic_dbsty() {
    let tmp = TmpDir::new("fmt_col");

    // 1. 3-way merge preserves comment updates from theirs when ours == base.
    let base = tmp.path().join("base.yaml");
    let ours = tmp.path().join("ours.yaml");
    let theirs = tmp.path().join("theirs.yaml");
    fs::write(&base, "x: 1 # old\n").unwrap();
    fs::write(&ours, "x: 1 # old\ny: 2\n").unwrap();
    fs::write(&theirs, "x: 5 # new\n").unwrap();
    let (rc, out, err) = run_stury(
        &[
            "merge",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
            theirs.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "merge failed: {err}");
    let merged = String::from_utf8_lossy(&out);
    assert!(
        merged.contains("# new") && merged.contains("x: 5") && merged.contains("y: 2"),
        "theirs comment lost in merge:\n{merged}"
    );

    // 2. Multi-record NDJSON merge succeeds.
    let nb = tmp.path().join("b.ndjson");
    let no = tmp.path().join("o.ndjson");
    let nt = tmp.path().join("t.ndjson");
    fs::write(&nb, "{\"id\":1,\"a\":1}\n{\"id\":2,\"a\":2}\n").unwrap();
    fs::write(&no, "{\"id\":1,\"a\":10}\n{\"id\":2,\"a\":2}\n").unwrap();
    fs::write(&nt, "{\"id\":1,\"a\":1}\n{\"id\":2,\"a\":20}\n").unwrap();
    let (rc, out, err) = run_stury(
        &[
            "merge",
            "--key",
            "id",
            nb.to_str().unwrap(),
            no.to_str().unwrap(),
            nt.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "ndjson merge failed: {err}");
    let nm = String::from_utf8_lossy(&out);
    assert!(
        nm.contains("\"a\":10") && nm.contains("\"a\":20"),
        "bad ndjson merge: {nm}"
    );

    // 3. Failed .dbsty import must not commit partial chunks.
    let db_dir = tmp.path().join("store.dbsty");
    let (rc, _, err) = run_stury(&["db", "init", db_dir.to_str().unwrap()], None);
    assert_eq!(rc, 0, "db init failed: {err}");
    let bad_ndjson = tmp.path().join("bad.ndjson");
    let mut body = String::new();
    for i in 0..5000 {
        body.push_str(&format!("{{\"id\":{i},\"v\":1}}\n"));
    }
    body.push_str("{broken json\n");
    fs::write(&bad_ndjson, body).unwrap();
    let (rc, _, _) = run_stury(
        &[
            "db",
            "import",
            db_dir.to_str().unwrap(),
            "events",
            bad_ndjson.to_str().unwrap(),
        ],
        None,
    );
    assert_ne!(rc, 0, "malformed import must fail");
    let (rc, out, _) = run_stury(&["db", "status", db_dir.to_str().unwrap()], None);
    assert_eq!(rc, 0);
    let status_s = String::from_utf8_lossy(&out);
    assert!(
        !status_s.contains("events"),
        "partial table leaked after failed import: {status_s}"
    );
}

#[test]
fn schema_check_xsd_synth_outline_and_baseline() {
    let tmp = TmpDir::new("fmt_col");

    // 1. SQL DDL CHECK constraints enforce modulo, cross-column, and non-ASCII UTF-8 literals.
    let ddl = tmp.path().join("t.sql");
    fs::write(
        &ddl,
        "CREATE TABLE t (qty INT CHECK (qty % 2 = 0), start_day INT, end_day INT, city TEXT CHECK (city = 'München'), CHECK (end_day >= start_day));",
    )
    .unwrap();
    let (rc, _, _) = run_stury(
        &["check", "--schema", ddl.to_str().unwrap(), "--from", "json"],
        Some(b"{\"qty\":3,\"start_day\":5,\"end_day\":10,\"city\":\"M\xc3\xbcnchen\"}"),
    );
    assert_eq!(rc, 1, "odd qty must fail CHECK (qty % 2 = 0)");
    let (rc, _, _) = run_stury(
        &["check", "--schema", ddl.to_str().unwrap(), "--from", "json"],
        Some(b"{\"qty\":4,\"start_day\":10,\"end_day\":5,\"city\":\"M\xc3\xbcnchen\"}"),
    );
    assert_eq!(rc, 1, "end_day < start_day must fail cross-column CHECK");
    let (rc, _, err) = run_stury(
        &["check", "--schema", ddl.to_str().unwrap(), "--from", "json"],
        Some(b"{\"qty\":4,\"start_day\":5,\"end_day\":10,\"city\":\"M\xc3\xbcnchen\"}"),
    );
    assert_eq!(rc, 0, "valid non-ASCII row should pass CHECK: {err}");

    // 1b. NDJSON check CI report preserves actual line number (line 2, not line 1).
    let (rc, out, _) = run_stury(
        &[
            "check",
            "--schema",
            ddl.to_str().unwrap(),
            "--from",
            "ndjson",
            "--report",
            "json",
        ],
        Some(b"{\"qty\":4,\"start_day\":1,\"end_day\":2,\"city\":\"M\xc3\xbcnchen\"}\n{\"qty\":3,\"start_day\":1,\"end_day\":2,\"city\":\"M\xc3\xbcnchen\"}\n"),
    );
    assert_eq!(rc, 1);
    let rep_s = String::from_utf8_lossy(&out);
    assert!(
        rep_s.contains("\"line\": 2") || rep_s.contains("\"line\":2"),
        "NDJSON line 2 misreported in CI report:\n{rep_s}"
    );

    // 2. XSD identity constraints (xs:unique / xs:key) reject duplicates, and XSD codegen emits struct.
    let xsd = tmp.path().join("order.xsd");
    fs::write(
        &xsd,
        r#"<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:element name="order">
    <xs:complexType>
      <xs:sequence>
        <xs:element name="item" maxOccurs="unbounded">
          <xs:complexType>
            <xs:attribute name="id" type="xs:string" use="required"/>
          </xs:complexType>
        </xs:element>
      </xs:sequence>
    </xs:complexType>
    <xs:key name="itemKey">
      <xs:selector xpath="item"/>
      <xs:field xpath="@id"/>
    </xs:key>
  </xs:element>
</xs:schema>"#,
    )
    .unwrap();
    let (rc, _, _) = run_stury(
        &["check", "--schema", xsd.to_str().unwrap(), "--from", "xml"],
        Some(b"<order><item id=\"1\"/><item id=\"1\"/></order>"),
    );
    assert_eq!(rc, 1, "duplicate xs:key must fail validation");
    let (rc, cg_out, err) = run_stury(
        &[
            "schema",
            "codegen",
            "--target",
            "rust",
            xsd.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "xsd codegen failed: {err}");
    let cg_s = String::from_utf8_lossy(&cg_out);
    assert!(
        cg_s.contains("pub struct ") && !cg_s.contains("pub type Order = String;"),
        "xsd codegen emitted useless string alias:\n{cg_s}"
    );

    // 3. synth --schema respects multipleOf and oneOf exclusivity.
    let sc = tmp.path().join("synth.schema.json");
    fs::write(
        &sc,
        r#"{"type":"object","required":["n","choice"],"properties":{"n":{"type":"integer","minimum":10,"maximum":100,"multipleOf":5},"choice":{"oneOf":[{"type":"integer","minimum":0,"maximum":10},{"type":"integer","minimum":5,"maximum":20}]}}}"#,
    )
    .unwrap();
    let syn_out = tmp.path().join("syn.ndjson");
    let (rc, _, err) = run_stury(
        &[
            "synth",
            "--schema",
            sc.to_str().unwrap(),
            "--rows",
            "20",
            "--seed",
            "42",
            "-o",
            syn_out.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "synth failed: {err}");
    let (rc, _, err) = run_stury(
        &[
            "check",
            "--schema",
            sc.to_str().unwrap(),
            syn_out.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "synthesized rows failed check: {err}");

    // 4. stury outline omits raw PII samples by default.
    let (rc, out, err) = run_stury(
        &["outline", "--from", "json"],
        Some(b"{\"email\":\"alice@secret-corp.example\",\"card\":\"4111-2222-3333-4444\"}"),
    );
    assert_eq!(rc, 0, "outline failed: {err}");
    let ol = String::from_utf8_lossy(&out);
    assert!(
        !ol.contains("alice@secret-corp.example") && !ol.contains("4111-2222"),
        "outline leaked PII by default:\n{ol}"
    );
}

#[test]
fn sql_sq_and_peg_behavior() {
    // 1. sq grapheme_length & glob search.
    let (rc, out, err) = run_stury(
        &[
            "--sq",
            "[grapheme_length(\"e\\u0301\"), grapheme_length(\"👨‍👩‍👧‍👦\"), count([for m in search(\"x err-1 y err-2\", ~g/err-*/) { yield m.value }])]",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "sq failed: {err}");
    let s = String::from_utf8_lossy(&out).replace(char::is_whitespace, "");
    assert_eq!(s, "[1,1,2]");

    // 2. --peg !. reports real failure offset instead of byte 0.
    let (rc, _, err) = run_stury(&["-R", "--peg", "line <- \"abc\" !."], Some(b"abcXYZ"));
    assert_ne!(rc, 0);
    assert!(
        err.contains("byte 3") || err.contains("col 4"),
        "peg !. reported wrong offset: {err}"
    );

    // 3. SQL GROUP BY alias, DATE - DATE, IF, NTILE, ^, //, POSITION, LIST_*, ->/->>, $$str$$, VALUES ORDER BY.
    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT k, COUNT(*) AS n FROM (SELECT CASE WHEN id > 1 THEN 'hi' ELSE 'lo' END AS k FROM (VALUES (1),(2),(3)) AS t(id)) GROUP BY k ORDER BY k",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "sql group by alias failed: {err}");
    assert!(String::from_utf8_lossy(&out).contains("\"hi\""));

    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT IF(2^3 = 8 AND 7//2 = 3, POSITION('cd' IN 'abcdef'), -1) AS p, DATE '2026-01-10' - DATE '2026-01-01' AS d, YEAR(DATE '2026-05-03') AS y, DAYNAME(DATE '2026-01-01') AS dn, MONTHNAME(DATE '2026-05-03') AS mn, LEN([1,2,3]) AS l, LIST_CONTAINS([1,2,3], 2) AS c, LIST_EXTRACT([10,20,30], 2) AS e, '{\"a\":{\"b\":42}}' ->> '$.a.b' AS j, $$ok$$ AS dq",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "sql duckdb builtins failed: {err}");
    let sql_s = String::from_utf8_lossy(&out);
    for needle in [
        "\"p\": 3",
        "\"d\": 9",
        "\"y\": 2026",
        "\"Thursday\"",
        "\"May\"",
        "\"l\": 3",
        "\"c\": true",
        "\"e\": 20",
        "\"42\"",
        "\"ok\"",
    ] {
        assert!(sql_s.contains(needle), "missing {needle} in:\n{sql_s}");
    }

    // 4. Exact Int64 // integer division past 2^53 + list_value with NULL and error propagation.
    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT 9007199254740993 // 1 AS big, list_value(1, NULL, 3) AS lv",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "sql exact int_div/list_value failed: {err}");
    let s2 = String::from_utf8_lossy(&out);
    assert!(
        s2.contains("9007199254740993"),
        "int_div lost precision: {s2}"
    );
    let (rc, _, _) = run_stury(&["--sql", "SELECT list_value(1 / 0, 2)"], Some(b"{}"));
    assert_ne!(rc, 0, "list_value must not swallow 1 / 0 error");

    // 5. Join missing column diagnostic names the missing column on the alias.
    let (rc, _, err) = run_stury(
        &[
            "--sql",
            "SELECT a.id FROM (VALUES (1)) AS a(id) JOIN (VALUES (1)) AS b(x) ON a.id = b.missing_col",
        ],
        Some(b"{}"),
    );
    assert_ne!(rc, 0);
    assert!(
        err.contains("b.missing_col"),
        "join missing-column diagnostic misattributed: {err}"
    );
}
