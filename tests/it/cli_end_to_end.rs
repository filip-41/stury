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

#[test]
fn mixed_integer_precision_csv_headers_yaml_toml_xml_fmt_and_tags() {
    let tmp = TmpDir::new("precision_fmt");

    // 1. Mixed u64/i64/negative NDJSON & > u64::MAX values stay exact across CSV, SQL, Parquet, Arrow, STY, ORC, Avro.
    let mixed = tmp.path().join("mixed.ndjson");
    fs::write(
        &mixed,
        b"{\"a\":18446744073709551615}\n{\"a\":1}\n{\"a\":-5}\n{\"a\":18446744073709551616}\n",
    )
    .unwrap();
    let (rc, out, err) = run_stury(
        &[
            "fmt",
            "--from",
            "ndjson",
            "--to",
            "csv",
            mixed.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "mixed ndjson -> csv failed: {err}");
    let csv_s = String::from_utf8_lossy(&out);
    assert!(csv_s.contains("18446744073709551615"), "{csv_s}");
    assert!(csv_s.contains("18446744073709551616"), "{csv_s}");
    assert!(csv_s.contains("-5"), "{csv_s}");

    // CSV inference round-trip preserves > u64::MAX exact integer.
    let csv_in = tmp.path().join("big.csv");
    fs::write(&csv_in, csv_s.as_bytes()).unwrap();
    let (rc, out, err) = run_stury(
        &[
            "fmt",
            "--from",
            "csv",
            "--to",
            "ndjson",
            csv_in.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "csv -> ndjson failed: {err}");
    let back = String::from_utf8_lossy(&out);
    assert!(back.contains("18446744073709551615"), "{back}");
    assert!(back.contains("18446744073709551616"), "{back}");

    for ext in ["parquet", "arrow", "sty", "orc", "avro"] {
        let p = tmp.path().join(format!("mixed.{ext}"));
        let (rc, _, err) = run_stury(
            &[
                "fmt",
                "--from",
                "ndjson",
                "--to",
                ext,
                mixed.to_str().unwrap(),
                "-o",
                p.to_str().unwrap(),
            ],
            None,
        );
        assert_eq!(rc, 0, "mixed ndjson -> {ext} failed: {err}");
        let (rc, out, err) = run_stury(
            &["fmt", "--from", ext, "--to", "ndjson", p.to_str().unwrap()],
            None,
        );
        assert_eq!(rc, 0, "{ext} -> ndjson failed: {err}");
        let s = String::from_utf8_lossy(&out);
        assert!(
            s.contains("18446744073709551615"),
            "{ext} lost u64::MAX: {s}"
        );
        assert!(s.contains("18446744073709551616"), "{ext} lost i128: {s}");
        assert!(s.contains("-5"), "{ext} lost negative: {s}");
    }

    // 2. CSV duplicate headers are deterministically deduplicated so JSON and SQL succeed.
    let dup = tmp.path().join("dup.csv");
    fs::write(&dup, b"a,a\n1,2\n").unwrap();
    let (rc, out, err) = run_stury(
        &["--sql", "SELECT * FROM input", dup.to_str().unwrap()],
        None,
    );
    assert_eq!(rc, 0, "sql on dup CSV headers failed: {err}");
    let dup_s = String::from_utf8_lossy(&out);
    assert!(
        dup_s.contains("\"a\"") && dup_s.contains("\"a_1\""),
        "{dup_s}"
    );

    // 3. Same-format YAML, TOML, XML fmt --check preserves BOM/CRLF/merge/decl/spacing.
    let y = tmp.path().join("keep.yaml");
    fs::write(&y, b"\xef\xbb\xbfa: &x\r\n  k: 1\r\nb:\r\n  <<: *x\r\n").unwrap();
    let (rc, _, err) = run_stury(&["fmt", "--check", y.to_str().unwrap()], None);
    assert_eq!(rc, 0, "yaml fmt --check failed: {err}");

    let x = tmp.path().join("keep.xml");
    fs::write(
        &x,
        b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<root><a/></root>\n",
    )
    .unwrap();
    let (rc, _, err) = run_stury(&["fmt", "--check", x.to_str().unwrap()], None);
    assert_eq!(rc, 0, "xml fmt --check failed: {err}");

    let t = tmp.path().join("keep.toml");
    fs::write(&t, b"a   = 1   # keep spacing\n").unwrap();
    let (rc, _, err) = run_stury(&["fmt", "--check", t.to_str().unwrap()], None);
    assert_eq!(rc, 0, "toml fmt --check failed: {err}");

    // 4. XML --xml-arrays preserves element attributes; --to clf is explicitly rejected.
    let (rc, out, err) = run_stury(
        &[
            "fmt",
            "--from",
            "xml",
            "--to",
            "json",
            "--xml-arrays",
            "item",
        ],
        Some(b"<root><item id=\"1\">a</item></root>"),
    );
    assert_eq!(rc, 0, "xml --xml-arrays failed: {err}");
    assert!(
        String::from_utf8_lossy(&out).contains("\"@id\""),
        "{}",
        String::from_utf8_lossy(&out)
    );

    let (rc, _, err) = run_stury(
        &["fmt", "--from", "json", "--to", "clf"],
        Some(b"{\"a\":1}\n"),
    );
    assert_eq!(rc, 2, "expected usage error for --to clf");
    assert!(err.contains("--to clf"), "{err}");

    // 5. CBOR --show-tags works under --facts-policy strict.
    let cbor = tmp.path().join("tag.cbor");
    fs::write(&cbor, [0xc1u8, 0x18, 0x2a]).unwrap();
    let (rc, out, err) = run_stury(
        &[
            "fmt",
            "--from",
            "cbor",
            "--to",
            "json",
            "--show-tags",
            "--facts-policy",
            "strict",
            cbor.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(
        rc, 0,
        "cbor --show-tags --facts-policy strict failed: {err}"
    );
    assert!(
        String::from_utf8_lossy(&out).contains("\"$tag\""),
        "{}",
        String::from_utf8_lossy(&out)
    );
}

#[test]
fn ddl_checks_multitable_schema_locations_and_ordered_sql_sq_peg() {
    let tmp = TmpDir::new("schema_query");

    // 1. SQL DDL CHECK bitwise ops, substr/LIKE/IN/BETWEEN, and multi-table --table selection.
    let ddl = tmp.path().join("multi.sql");
    fs::write(
        &ddl,
        br#"
        CREATE TABLE users (
            qty INT CHECK (qty & 1 = 0 AND qty BETWEEN 2 AND 10),
            name TEXT CHECK (substr(name, 1, 1) = 'A' AND name LIKE 'A%')
        );
        CREATE TABLE orders (
            order_id INT NOT NULL,
            status TEXT CHECK (status IN ('open', 'closed'))
        );
        "#,
    )
    .unwrap();
    let ok_user = tmp.path().join("ok_user.json");
    let bad_bit = tmp.path().join("bad_bit.json");
    let bad_sub = tmp.path().join("bad_sub.json");
    let ok_ord = tmp.path().join("ok_ord.json");
    let bad_ord = tmp.path().join("bad_ord.json");
    fs::write(&ok_user, b"{\"qty\":4,\"name\":\"Alice\"}\n").unwrap();
    fs::write(&bad_bit, b"{\"qty\":3,\"name\":\"Alice\"}\n").unwrap();
    fs::write(&bad_sub, b"{\"qty\":4,\"name\":\"Zed\"}\n").unwrap();
    fs::write(&ok_ord, b"{\"order_id\":7,\"status\":\"open\"}\n").unwrap();
    fs::write(&bad_ord, b"{\"order_id\":7,\"status\":\"pending\"}\n").unwrap();

    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl.to_str().unwrap(),
                ok_user.to_str().unwrap()
            ],
            None
        )
        .0,
        0
    );
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl.to_str().unwrap(),
                bad_bit.to_str().unwrap()
            ],
            None
        )
        .0,
        1
    );
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl.to_str().unwrap(),
                bad_sub.to_str().unwrap()
            ],
            None
        )
        .0,
        1
    );
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl.to_str().unwrap(),
                "--table",
                "orders",
                ok_ord.to_str().unwrap()
            ],
            None
        )
        .0,
        0
    );
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl.to_str().unwrap(),
                "--table",
                "orders",
                bad_ord.to_str().unwrap()
            ],
            None
        )
        .0,
        1
    );

    // 2. JSON and YAML schema diagnostics emit real line/column and RFC 6901 schema_path.
    let sc = tmp.path().join("s.json");
    let bad_j = tmp.path().join("bad.json");
    let bad_y = tmp.path().join("bad.yaml");
    fs::write(
        &sc,
        br#"{"type":"object","properties":{"name":{"type":"string"},"age":{"type":"integer","minimum":0}}}"#,
    )
    .unwrap();
    fs::write(&bad_j, b"{\n  \"name\": \"ok\",\n  \"age\": -5\n}\n").unwrap();
    fs::write(&bad_y, b"name: ok\nother: hi\nage: -5\n").unwrap();
    let (rc, out, _) = run_stury(
        &[
            "check",
            "--no-config",
            "--schema",
            sc.to_str().unwrap(),
            "--report",
            "json",
            bad_j.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 1);
    let jr = String::from_utf8_lossy(&out);
    assert!(
        jr.contains("\"line\": 3") && jr.contains("\"schema_path\": \"#/properties/age\""),
        "{jr}"
    );

    let (rc, out, _) = run_stury(
        &[
            "check",
            "--no-config",
            "--schema",
            sc.to_str().unwrap(),
            "--report",
            "json",
            bad_y.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 1);
    let yr = String::from_utf8_lossy(&out);
    assert!(
        yr.contains("\"line\": 3") && yr.contains("\"schema_path\": \"#/properties/age\""),
        "{yr}"
    );

    // 3. SQL ordered/distinct STRING_AGG, ARRAY_AGG, and COUNT(DISTINCT ...) OVER (...).
    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT ARRAY_AGG(x ORDER BY y DESC) AS a1, ARRAY_AGG(DISTINCT x ORDER BY x ASC) AS a2, STRING_AGG(x, '-' ORDER BY y) AS s1, STRING_AGG(DISTINCT x, ',' ORDER BY x DESC) AS s2 FROM (VALUES ('b',2),('a',1),('b',3),('c',0)) AS t(x,y)",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "ordered/distinct SQL aggs failed: {err}");
    let agg_s = String::from_utf8_lossy(&out);
    assert!(
        agg_s.contains("\"c-a-b-b\"") && agg_s.contains("\"c,b,a\""),
        "{agg_s}"
    );

    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT id, COUNT(DISTINCT x) OVER (PARTITION BY g) AS dc, COUNT(DISTINCT x) OVER () AS total_dc FROM (VALUES (1,1,10),(2,1,10),(3,1,20),(4,2,20),(5,2,30)) AS t(id,g,x) ORDER BY id",
        ],
        Some(b"{}"),
    );
    assert_eq!(rc, 0, "window count(distinct) failed: {err}");
    let w_s = String::from_utf8_lossy(&out);
    assert!(
        w_s.contains("\"dc\": 2") && w_s.contains("\"total_dc\": 3"),
        "{w_s}"
    );

    // 4. sq range(), string indexing (literals AND document TreeNode fields), raw glob delimiters, and CSV vs JSON window row order parity.
    let (rc, out, err) = run_stury(
        &[
            "--sq",
            "[collect(range(4)), collect(range(2, 6)), collect(range(10, 0, -3)), \"abc\"[0], \"abc\"[-1], input.name[0], input.name[-1], count([for m in search(\"a/b c/d a/z\", ~g#{a/*}#) { yield m.value }])]",
        ],
        Some("{\"name\":\"héllo\"}".as_bytes()),
    );
    assert_eq!(rc, 0, "sq range/index/raw-glob failed: {err}");
    let sq_s = String::from_utf8_lossy(&out).replace(char::is_whitespace, "");
    assert_eq!(
        sq_s,
        "[[0,1,2,3],[2,3,4,5],[10,7,4,1],\"a\",\"c\",\"h\",\"o\",2]"
    );

    let wcsv = tmp.path().join("w.csv");
    let wjson = tmp.path().join("w.json");
    fs::write(&wcsv, b"id,g,v\n1,b,10\n2,a,20\n3,b,30\n4,a,40\n").unwrap();
    fs::write(
        &wjson,
        b"[{\"id\":1,\"g\":\"b\",\"v\":10},{\"id\":2,\"g\":\"a\",\"v\":20},{\"id\":3,\"g\":\"b\",\"v\":30},{\"id\":4,\"g\":\"a\",\"v\":40}]\n",
    )
    .unwrap();
    let wq = "for r in input { yield { id: r.id, s: sum(r.v) over (partition by r.g) } }";
    let (rc1, o1, e1) = run_stury(&["--sq", wq, "-c", wcsv.to_str().unwrap()], None);
    let (rc2, o2, e2) = run_stury(&["--sq", wq, "-c", wjson.to_str().unwrap()], None);
    assert_eq!((rc1, rc2), (0, 0), "csv={e1} json={e2}");
    assert_eq!(o1, o2, "sq window order diverged between CSV and JSON");

    // 5. --peg rejects trailing unmatched input by default.
    let (rc, _, _) = run_stury(
        &["-R", "--peg", "pair <- k:[a-z]+ '=' v:[0-9]+ :int"],
        Some(b"a=1\n"),
    );
    assert_eq!(rc, 0);
    let (rc, _, err) = run_stury(
        &["-R", "--peg", "pair <- k:[a-z]+ '=' v:[0-9]+ :int"],
        Some(b"a=1 extra\n"),
    );
    assert_ne!(rc, 0, "expected --peg to reject prefix-only match");
    assert!(err.contains("expected <eof>"), "{err}");

    // 6. Negative-number jq filter without `--` delimiter.
    let (rc, out, err) = run_stury(&["--jq", "-n", "-5"], None);
    assert_eq!(rc, 0, "jq -n -5 failed: {err}");
    assert_eq!(String::from_utf8_lossy(&out).trim(), "-5");

    // 7. SQL DDL CHECK MOD, CAST, and explicit failure on unsupported subquery CHECK.
    let ddl_ext = tmp.path().join("ext.sql");
    fs::write(
        &ddl_ext,
        b"CREATE TABLE t (qty INT CHECK (MOD(qty, 2) = 0 AND CAST(qty AS TEXT) <> ''));\n",
    )
    .unwrap();
    let ok_mod = tmp.path().join("ok_mod.json");
    let bad_mod = tmp.path().join("bad_mod.json");
    fs::write(&ok_mod, b"{\"qty\":4}\n").unwrap();
    fs::write(&bad_mod, b"{\"qty\":3}\n").unwrap();
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl_ext.to_str().unwrap(),
                ok_mod.to_str().unwrap()
            ],
            None
        )
        .0,
        0
    );
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl_ext.to_str().unwrap(),
                bad_mod.to_str().unwrap()
            ],
            None
        )
        .0,
        1
    );

    let ddl_sub = tmp.path().join("sub.sql");
    fs::write(
        &ddl_sub,
        b"CREATE TABLE t (qty INT CHECK (qty IN (SELECT 1)));\n",
    )
    .unwrap();
    assert_eq!(
        run_stury(
            &[
                "check",
                "--no-config",
                "--schema",
                ddl_sub.to_str().unwrap(),
                bad_mod.to_str().unwrap()
            ],
            None
        )
        .0,
        1,
        "unsupported subquery CHECK must not silently exit 0"
    );

    // 8. .dbsty multi-chunk import with unique index fails atomically without committing earlier chunks.
    let db = tmp.path().join("uniq.dbsty");
    assert_eq!(run_stury(&["db", "init", db.to_str().unwrap()], None).0, 0);
    let seed = tmp.path().join("seed.csv");
    let mut seed_buf = String::from("id,v\n");
    for i in 1..=10 {
        seed_buf.push_str(&format!("{i},seed_{i}\n"));
    }
    fs::write(&seed, &seed_buf).unwrap();
    assert_eq!(
        run_stury(
            &[
                "db",
                "import",
                db.to_str().unwrap(),
                "items",
                seed.to_str().unwrap(),
                "--key",
                "id"
            ],
            None
        )
        .0,
        0
    );
    assert_eq!(
        run_stury(
            &[
                "db",
                "index",
                "create",
                db.to_str().unwrap(),
                "items",
                "idx_v",
                "--cols",
                "v",
                "--unique"
            ],
            None
        )
        .0,
        0
    );
    // 10,000 valid rows (> 4,096 chunk size) + 1 final row colliding on unique index `v`.
    let big = tmp.path().join("big_dup.csv");
    let mut big_buf = String::from("id,v\n");
    for i in 100..10_100 {
        big_buf.push_str(&format!("{i},val_{i}\n"));
    }
    big_buf.push_str("999999,seed_1\n");
    fs::write(&big, &big_buf).unwrap();
    let (rc, _, err) = run_stury(
        &[
            "db",
            "import",
            db.to_str().unwrap(),
            "items",
            big.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 5, "expected unique violation exit 5, got {rc}: {err}");
    let (rc, out, err) = run_stury(
        &[
            "--sql",
            "SELECT COUNT(*) AS n FROM items",
            db.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "db query failed: {err}");
    assert!(
        String::from_utf8_lossy(&out).contains("\"n\": 10"),
        "partial chunks leaked on unique-index failure: {}",
        String::from_utf8_lossy(&out)
    );
}

#[test]
fn clock_uuid_raw_stream_multidoc_yaml_and_duplicate_key_edits() {
    let tmp = TmpDir::new("clock_multidoc_dup");

    // 1. CLI jq `now`, `uuid_v4`, `uuid_v7` use wall-clock Unix time and OS RNG entropy.
    let (rc, out1, err) = run_stury(&["-n", "[now, uuid_v4, uuid_v7]"], None);
    assert_eq!(rc, 0, "jq now/uuid failed: {err}");
    let (rc, out2, err) = run_stury(&["-n", "[now, uuid_v4, uuid_v7]"], None);
    assert_eq!(rc, 0, "jq now/uuid second run failed: {err}");
    let s1 = String::from_utf8_lossy(&out1);
    let s2 = String::from_utf8_lossy(&out2);
    assert_ne!(
        s1, s2,
        "uuid_v4/uuid_v7 must differ across invocations: {s1}"
    );
    let (rc, out_now, err) = run_stury(&["-n", "now > 1700000000"], None);
    assert_eq!(rc, 0, "jq now check failed: {err}");
    assert_eq!(String::from_utf8_lossy(&out_now).trim(), "true");
    let (rc, out_v7, err) = run_stury(&["-n", "-r", "uuid_v7"], None);
    assert_eq!(rc, 0, "jq uuid_v7 failed: {err}");
    assert!(
        !String::from_utf8_lossy(&out_v7).starts_with("00000000"),
        "uuid_v7 timestamp prefix must not be zero: {}",
        String::from_utf8_lossy(&out_v7)
    );

    // sq crypto.uuid_v7() produces distinct non-zero-timestamp UUIDs even within the same ms.
    let (rc, sq_u, err) = run_stury(
        &[
            "--sq",
            "-n",
            "import \"std/crypto\" as crypto; let a = crypto.uuid_v7(); let b = crypto.uuid_v7(); a != b and not starts_with(a, \"00000000\")",
        ],
        None,
    );
    assert_eq!(rc, 0, "sq uuid_v7 check failed: {err}");
    assert_eq!(String::from_utf8_lossy(&sq_u).trim(), "true");

    // 2. `-R --stream` reads raw lines (matching jq 1.8.2 precedence).
    let (rc, out_rs, err) = run_stury(&["-R", "--stream", "."], Some(b"hello\nworld\n"));
    assert_eq!(rc, 0, "-R --stream failed: {err}");
    assert_eq!(String::from_utf8_lossy(&out_rs), "\"hello\"\n\"world\"\n");

    // 3. Multi-document YAML 3-way merge preserves edits across all documents (plus added docs).
    let base_y = tmp.path().join("base.yaml");
    let ours_y = tmp.path().join("ours.yaml");
    let theirs_y = tmp.path().join("theirs.yaml");
    fs::write(&base_y, b"# doc 0\na: 1\n---\n# doc 1\nb: 2\n").unwrap();
    fs::write(&ours_y, b"# doc 0\na: 10\n---\n# doc 1\nb: 2\n").unwrap();
    fs::write(&theirs_y, b"# doc 0\na: 1\n---\n# doc 1\nb: 20\n").unwrap();
    let (rc, merged, err) = run_stury(
        &[
            "merge",
            base_y.to_str().unwrap(),
            ours_y.to_str().unwrap(),
            theirs_y.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "multi-doc YAML merge failed: {err}");
    let merged_s = String::from_utf8_lossy(&merged);
    assert!(merged_s.contains("a: 10"), "{merged_s}");
    assert!(
        merged_s.contains("b: 20"),
        "theirs doc 1 edit lost: {merged_s}"
    );
    assert!(
        merged_s.contains("# doc 0") && merged_s.contains("# doc 1"),
        "{merged_s}"
    );

    // Multi-doc YAML merge with an added document on theirs.
    let theirs_add = tmp.path().join("theirs_add.yaml");
    fs::write(
        &theirs_add,
        b"# doc 0\na: 1\n---\n# doc 1\nb: 20\n---\nc: 30\n",
    )
    .unwrap();
    let (rc, merged_add, err) = run_stury(
        &[
            "merge",
            base_y.to_str().unwrap(),
            ours_y.to_str().unwrap(),
            theirs_add.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "multi-doc YAML merge (add doc) failed: {err}");
    let merged_add_s = String::from_utf8_lossy(&merged_add);
    assert!(
        merged_add_s.contains("a: 10")
            && merged_add_s.contains("b: 20")
            && merged_add_s.contains("c: 30"),
        "{merged_add_s}"
    );

    // Multi-doc YAML edit by index and diff -> patch round-trip.
    let (rc, edited_y, err) = run_stury(&["edit", ".[1].b = 99", base_y.to_str().unwrap()], None);
    assert_eq!(rc, 0, "multi-doc YAML edit failed: {err}");
    let edited_s = String::from_utf8_lossy(&edited_y);
    assert!(
        edited_s.contains("a: 1") && edited_s.contains("b: 99"),
        "{edited_s}"
    );
    let (rc, patch_json, err) = run_stury(
        &[
            "diff",
            "--emit-patch",
            base_y.to_str().unwrap(),
            theirs_add.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 1, "multi-doc YAML diff expected exit 1: {err}");
    let (rc, patched_y, err) = run_stury(
        &[
            "patch",
            String::from_utf8_lossy(&patch_json).trim(),
            base_y.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(rc, 0, "multi-doc YAML patch failed: {err}");
    let patched_s = String::from_utf8_lossy(&patched_y);
    assert!(
        patched_s.contains("a: 1") && patched_s.contains("b: 20") && patched_s.contains("c: 30"),
        "{patched_s}"
    );

    // 4. Duplicate-key edit targets the winning (last) key and delete removes all shadowed copies.
    let dup_j = tmp.path().join("dup.json");
    fs::write(&dup_j, br#"{"a": 1, "a": 2}"#).unwrap();
    let (rc, ed_j, err) = run_stury(&["edit", ".a = 9", dup_j.to_str().unwrap()], None);
    assert_eq!(rc, 0, "dup key json edit failed: {err}");
    assert_eq!(String::from_utf8_lossy(&ed_j).trim(), r#"{"a": 1, "a": 9}"#);
    let (rc, rd_j, err) = run_stury(&[".a"], Some(&ed_j));
    assert_eq!(rc, 0, "dup key json read failed: {err}");
    assert_eq!(String::from_utf8_lossy(&rd_j).trim(), "9");

    let (rc, del_j, err) = run_stury(&["edit", "del(.a)", dup_j.to_str().unwrap()], None);
    assert_eq!(rc, 0, "dup key json del failed: {err}");
    let (rc, rd_del, err) = run_stury(&[".a"], Some(&del_j));
    assert_eq!(rc, 0, "dup key json read after del failed: {err}");
    assert_eq!(String::from_utf8_lossy(&rd_del).trim(), "null");

    // 5. REPL persistent history across sessions via STURY_HISTORY.
    let hist_file = tmp.path().join("repl.history");
    let repl_doc = tmp.path().join("repl.json");
    fs::write(&repl_doc, br#"{"x": 41}"#).unwrap();
    let run_repl_session = |script: &[u8]| {
        use std::io::Write as _;
        use std::process::Stdio;
        let mut child = Command::new(stury_bin())
            .args(["repl", repl_doc.to_str().unwrap()])
            .env("STURY_HISTORY", &hist_file)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn stury repl");
        child.stdin.as_mut().unwrap().write_all(script).unwrap();
        let out = child.wait_with_output().unwrap();
        (
            out.status.code().unwrap_or(-1),
            String::from_utf8_lossy(&out.stdout).into_owned(),
            String::from_utf8_lossy(&out.stderr).into_owned(),
        )
    };
    let (rc, out1, err1) = run_repl_session(b".x + 1\n:quit\n");
    assert_eq!(rc, 0, "repl session 1 failed: {err1}");
    assert_eq!(out1.trim(), "42");
    assert!(hist_file.exists(), "STURY_HISTORY file should be saved");

    let (rc, out2, err2) = run_repl_session(b":history\n:quit\n");
    assert_eq!(rc, 0, "repl session 2 failed: {err2}");
    assert!(
        out2.contains(".x + 1"),
        "session 2 :history should load persisted history from session 1, got: {out2}"
    );
}
