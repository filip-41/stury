//! End-to-end integration and security tests for universal SQL `FROM '<glob>'`, bounded
//! `{a,b,c}` brace expansion, parameterized `read_*` / `read_docs` table functions, hidden
//! `_file` / `_format` metadata columns, and jailed `serve` / `mcp` enforcement.

use std::fs;
use std::path::Path;

use stury::formats::sqlite::{SqliteBatchWriter, SqliteWriteOptions};
use stury::io::zip::ZipWriter;
use stury::model::columnar::{LogicalType, VectorBatch};
use stury::model::write::FormatBatchWriter;

use crate::common::cli::{
    cli_err, cli_err_in, cli_exit_cases, cli_ok, cli_ok_in, cli_ok_raw_in, stderr_str,
};
use crate::common::columnar::{col_i64, col_utf8};
use crate::common::mocks::TempDir;
use crate::common::parquet_fixture::write_parquet_batch as write_parquet;

fn write_sqlite(
    path: &Path,
    table_name: &str,
    names: &[&str],
    schema: &[LogicalType],
    batch: &VectorBatch<'static>,
) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let opts = SqliteWriteOptions {
        table_name: table_name.to_owned(),
        ..SqliteWriteOptions::default()
    };
    let mut w = SqliteBatchWriter::with_options(opts).unwrap();
    let mut buf = Vec::new();
    w.begin(names, schema, &mut buf).unwrap();
    w.write_batch(batch, &mut buf).unwrap();
    w.finish(&mut buf).unwrap();
    fs::write(path, buf).unwrap();
}

fn build_multi_sheet_xlsx(sheets: &[(&str, bool, &str)]) -> Vec<u8> {
    let mut wb_sheets = String::new();
    let mut rels = String::new();
    let mut zw = ZipWriter::new();
    for (i, &(name, hidden, rows_xml)) in sheets.iter().enumerate() {
        let idx = i + 1;
        let state_attr = if hidden { " state=\"hidden\"" } else { "" };
        wb_sheets.push_str(&format!(
            "<sheet name=\"{name}\" sheetId=\"{idx}\"{state_attr} r:id=\"rId{idx}\"/>"
        ));
        rels.push_str(&format!(
            "<Relationship Id=\"rId{idx}\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet{idx}.xml\"/>"
        ));
        let ws = format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>{rows_xml}</sheetData></worksheet>"
        );
        zw.add_deflated(&format!("xl/worksheets/sheet{idx}.xml"), ws.as_bytes())
            .unwrap();
    }
    let wb = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets>{wb_sheets}</sheets></workbook>"
    );
    let rels_xml = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">{rels}</Relationships>"
    );
    zw.add_deflated("xl/workbook.xml", wb.as_bytes()).unwrap();
    zw.add_deflated("xl/_rels/workbook.xml.rels", rels_xml.as_bytes())
        .unwrap();
    zw.finish().unwrap()
}

fn clean_canon_str(p: &Path) -> String {
    let s = fs::canonicalize(p).unwrap().to_string_lossy().into_owned();
    s.strip_prefix(r"\\?\").unwrap_or(&s).to_owned()
}

#[test]
fn universal_glob_all_families_multidoc_gzip_and_from_precedence() {
    let root = TempDir::new("tvf-univ-glob");

    // Multi-doc YAML
    root.write(
        "configs/multi.yaml",
        "service: api\nreplicas: 2\n---\nservice: web\nreplicas: 4\n",
    );
    // Gzipped YAML
    let mut gz_yaml = Vec::new();
    stury::io::compress_bytes(
        stury::io::Compression::Gzip,
        None,
        b"service: worker\nreplicas: 3\n",
        &mut gz_yaml,
    )
    .unwrap();
    root.write("configs/extra.yaml.gz", &gz_yaml);
    // TOML + JSONC
    root.write("configs/c.toml", "service = \"auth\"\nreplicas = 1\n");
    root.write(
        "configs/d.jsonc",
        "// trailing comma\n{\"service\": \"edge\", \"replicas\": 5,}\n",
    );
    // Extensionless `.log` (logfmt)
    root.write("logs/app.log", "level=info msg=boot\nlevel=err msg=boom\n");
    // Unrecognized extensionless garbage file
    root.write("unknown/blob", "not valid anything !!! ### $$$");

    // 1. Multi-doc YAML + brace glob `{yaml,yaml.gz,toml,jsonc}`
    let pat = format!(
        "{}/configs/*.{{yaml,yaml.gz,toml,jsonc}}",
        root.root().display()
    );
    let sql = format!("SELECT service, replicas, _format FROM '{pat}' ORDER BY service");
    let out = cli_ok(&["--sql", &sql, "--to", "json", "-c"], None);
    let rows: Vec<&str> = out.lines().collect();
    assert_eq!(rows.len(), 5, "got:\n{out}");
    assert!(out.contains("\"service\":\"api\",\"replicas\":2,\"_format\":\"yaml\""));
    assert!(out.contains("\"service\":\"auth\",\"replicas\":1,\"_format\":\"toml\""));
    assert!(out.contains("\"service\":\"edge\",\"replicas\":5,\"_format\":\"jsonc\""));
    assert!(out.contains("\"service\":\"web\",\"replicas\":4,\"_format\":\"yaml\""));
    assert!(out.contains("\"service\":\"worker\",\"replicas\":3,\"_format\":\"yaml\""));

    // 2. `multi_doc = false` stops after document 0.
    let multi_path = root.path("configs/multi.yaml");
    let sql_single = format!(
        "SELECT service FROM read_yaml('{}', multi_doc = false)",
        multi_path.display()
    );
    let out_single = cli_ok(&["--sql", &sql_single, "--to", "json", "-c"], None);
    assert_eq!(out_single.trim(), "{\"service\":\"api\"}");

    // 3. `.log` content-sniffs as logfmt without explicit format.
    let log_pat = format!("{}/logs/*.log", root.root().display());
    let out_log = cli_ok(
        &[
            "--sql",
            &format!("SELECT level, msg, _format FROM '{log_pat}' WHERE level = 'err'"),
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert!(
        out_log.contains("\"level\":\"err\"")
            && out_log.contains("\"msg\":\"boom\"")
            && out_log.contains("\"_format\":\"logfmt\""),
        "got: {out_log}"
    );

    // 4. Unrecognized extensionless file errors crisply (exit 2, never silently forces Json).
    let unk_pat = format!("{}/unknown/*", root.root().display());
    let (code_unk, err_unk) = cli_err(&["--sql", &format!("SELECT * FROM '{unk_pat}'")], None);
    assert_eq!(code_unk, 2, "got exit {code_unk}: {err_unk}");
    assert!(
        err_unk.contains("could not detect format") && err_unk.contains("format ="),
        "got: {err_unk}"
    );

    // 5. Outer `--from` does NOT override `read_yaml(...)` or `read_file(...)`.
    let out_prec = cli_ok(
        &[
            "--from",
            "csv",
            "--sql",
            &format!(
                "SELECT service, _format FROM read_yaml('{}', multi_doc = false)",
                multi_path.display()
            ),
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert!(
        out_prec.contains("\"service\":\"api\"") && out_prec.contains("\"_format\":\"yaml\""),
        "got: {out_prec}"
    );

    // 6. `.dbsty/` directory passed to `FROM '<dir>'` outside jail gives positional hint.
    let db_dir = root.path("store.dbsty");
    let src_csv = root.write_s("seed.csv", "id\n1\n");
    cli_ok(&["db", "init", &db_dir.to_string_lossy()], None);
    cli_ok(
        &["db", "import", &db_dir.to_string_lossy(), "items", &src_csv],
        None,
    );
    let (_, err_db) = cli_err(
        &["--sql", &format!("SELECT * FROM '{}'", db_dir.display())],
        None,
    );
    assert!(
        err_db.contains("positional argument to attach .dbsty/ tables"),
        "expected .dbsty positional hint, got: {err_db}"
    );
}

#[test]
fn cross_world_table_functions_sheet_sqlite_markdown_protobuf_and_params() {
    let root = TempDir::new("tvf-cross-world");

    // 1. YAML services
    root.write(
        "services.yaml",
        "- svc: api\n  tier: 1\n- svc: db\n  tier: 2\n",
    );
    // 2. Semicolon-delimited headerless CSV
    root.write("costs.csv", "api;100\ndb;250\n");
    // 3. Markdown with table
    root.write(
        "owners.md",
        "# Owners\n\n| svc | owner |\n| --- | --- |\n| api | alice |\n| db | bob |\n",
    );
    // 4. Multi-sheet XLSX with formulas + hidden sheet
    let q1_rows = concat!(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>svc</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>budget</t></is></c></row>",
        "<row r=\"2\"><c r=\"A2\" t=\"inlineStr\"><is><t>api</t></is></c><c r=\"B2\"><v>10</v></c></row>"
    );
    let q2_rows = concat!(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>svc</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>budget</t></is></c></row>",
        "<row r=\"2\"><c r=\"A2\" t=\"inlineStr\"><is><t>api</t></is></c><c r=\"B2\"><f>15+25</f><v>0</v></c></row>",
        "<row r=\"3\"><c r=\"A3\" t=\"inlineStr\"><is><t>db</t></is></c><c r=\"B3\"><v>80</v></c></row>"
    );
    let hidden_rows = concat!(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>svc</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>budget</t></is></c></row>",
        "<row r=\"2\"><c r=\"A2\" t=\"inlineStr\"><is><t>hidden_svc</t></is></c><c r=\"B2\"><v>999</v></c></row>"
    );
    let wb_bytes = build_multi_sheet_xlsx(&[
        ("Q1", false, q1_rows),
        ("Q2", false, q2_rows),
        ("Scratch", true, hidden_rows),
    ]);
    root.write("budgets.xlsx", &wb_bytes);

    // Sheet with real `_sheet` data column to verify collision safety on `all_sheets = true`.
    let col_rows = concat!(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>_sheet</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>v</t></is></c></row>",
        "<row r=\"2\"><c r=\"A2\" t=\"inlineStr\"><is><t>REAL_DATA</t></is></c><c r=\"B2\"><v>7</v></c></row>"
    );
    let col_wb = build_multi_sheet_xlsx(&[("TabA", false, col_rows)]);
    root.write("sheet_collision.xlsx", &col_wb);

    // 5. SQLite table `prices`
    let sq_batch = VectorBatch::dense(vec![col_utf8(&["api", "db"]), col_i64(vec![5, 12])], 2, 0);
    write_sqlite(
        &root.path("catalog.sqlite"),
        "prices",
        &["svc", "unit_price"],
        &[LogicalType::Utf8, LogicalType::Int64],
        &sq_batch,
    );

    // 6. Protobuf schema + binary payload (`svc="api"`, `code=77`)
    root.write(
        "item.proto",
        "syntax = \"proto3\";\nmessage Item { string svc = 1; int32 code = 2; }\n",
    );
    root.write("item.pb", b"\x0a\x03api\x10\x4d");

    // Cross-world join using both `=` and `=>` named option syntax + `$param`!
    let sql = "
        SELECT y.svc, c.column1 AS cost, m.owner, s.budget, p.unit_price, pb.code
        FROM read_yaml($yaml_path) y
        JOIN read_csv('costs.csv', delimiter => ';', header = false) c ON y.svc = c.column0
        JOIN read_markdown('owners.md', view => 'tables') m ON y.svc = m.svc
        JOIN read_sheet('budgets.xlsx', sheet = 'Q2', eval_formulas => true) s ON y.svc = s.svc
        JOIN read_sqlite('catalog.sqlite', table => 'prices') p ON y.svc = p.svc
        JOIN read_protobuf('item.pb', proto = 'item.proto', message = 'Item') pb ON y.svc = pb.svc
    ";
    let out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            sql,
            "--arg",
            "yaml_path",
            "services.yaml",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        out.trim(),
        "{\"svc\":\"api\",\"cost\":100,\"owner\":\"alice\",\"budget\":40,\"unit_price\":5,\"code\":77}",
        "got: {out}"
    );

    // `read_sheet(..., all_sheets = true, eval_formulas = true)` is isolated from outer
    // `--skip-hidden-sheets`, includes all 3 sheets with `_sheet`, and evaluates Q2's `15+25 = 40`.
    let out_all = cli_ok_in(
        root.root(),
        &[
            "--skip-hidden-sheets",
            "--sql",
            "SELECT svc, budget, _sheet FROM read_sheet('budgets.xlsx', all_sheets = true, eval_formulas = true) ORDER BY _sheet, svc",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    let all_lines: Vec<&str> = out_all.lines().collect();
    assert_eq!(
        all_lines.len(),
        4,
        "expected 4 rows across 3 sheets:\n{out_all}"
    );
    assert_eq!(
        all_lines,
        vec![
            "{\"svc\":\"api\",\"budget\":10,\"_sheet\":\"Q1\"}",
            "{\"svc\":\"api\",\"budget\":40,\"_sheet\":\"Q2\"}",
            "{\"svc\":\"db\",\"budget\":80,\"_sheet\":\"Q2\"}",
            "{\"svc\":\"hidden_svc\",\"budget\":999,\"_sheet\":\"Scratch\"}",
        ]
    );

    // Literal `FROM 'budgets.xlsx'` DOES honor outer `--all-sheets --skip-hidden-sheets --eval-formulas`.
    let out_lit_skip = cli_ok_in(
        root.root(),
        &[
            "--all-sheets",
            "--skip-hidden-sheets",
            "--eval-formulas",
            "--sql",
            "SELECT svc, budget, _sheet FROM 'budgets.xlsx' ORDER BY _sheet, svc",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    let skip_lines: Vec<&str> = out_lit_skip.lines().collect();
    assert_eq!(
        skip_lines,
        vec![
            "{\"svc\":\"api\",\"budget\":10,\"_sheet\":\"Q1\"}",
            "{\"svc\":\"api\",\"budget\":40,\"_sheet\":\"Q2\"}",
            "{\"svc\":\"db\",\"budget\":80,\"_sheet\":\"Q2\"}",
        ]
    );

    // `_sheet` collision safety: real `_sheet` data column is NOT clobbered.
    let out_col = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _sheet, v FROM read_sheet('sheet_collision.xlsx', all_sheets = true)",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(out_col.trim(), "{\"_sheet\":\"REAL_DATA\",\"v\":7}");

    // `read_sheet(..., header = false)` works via fixed `sheet_read_opts`.
    let out_nohdr = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT COUNT(*) AS n FROM read_sheet('budgets.xlsx', sheet = 'Q1', header = false)",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(out_nohdr.trim(), "{\"n\":2}");

    // `read_sheet` rejects non-spreadsheet format (exit 2).
    let (code_sheet, err_sheet) = cli_err_in(
        root.root(),
        &["--sql", "SELECT * FROM read_sheet('costs.csv')"],
        None,
    );
    assert_eq!(code_sheet, 2, "got exit {code_sheet}: {err_sheet}");
    assert!(
        err_sheet.contains("expected spreadsheet"),
        "got: {err_sheet}"
    );

    // `EXPLAIN` renders clean `read_yaml('services.yaml')` on stderr with zero `\0tvf:` NUL leak.
    let explain_out = cli_ok_raw_in(
        root.root(),
        &[
            "--sql",
            "--explain",
            "SELECT * FROM read_yaml('services.yaml')",
        ],
        None,
    );
    let explain = stderr_str(&explain_out);
    assert!(
        explain.contains("read_yaml('services.yaml')")
            && !explain.contains('\0')
            && !explain.contains("tvf:"),
        "explain output:\n{explain}"
    );

    // `read_protobuf` negative (`proto` without `message`, `message` without `proto`) and schemaless decode.
    let (c_no_msg, e_no_msg) = cli_err_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM read_protobuf('item.pb', proto = 'item.proto')",
        ],
        None,
    );
    assert_eq!(c_no_msg, 3, "got exit {c_no_msg}: {e_no_msg}");
    assert!(e_no_msg.contains("message"), "got: {e_no_msg}");

    let (c_no_proto, e_no_proto) = cli_err_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM read_protobuf('item.pb', message = 'Item')",
        ],
        None,
    );
    assert_eq!(c_no_proto, 3, "got exit {c_no_proto}: {e_no_proto}");
    assert!(e_no_proto.contains("proto"), "got: {e_no_proto}");

    let pb_schemaless = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM read_protobuf('item.pb')",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert!(
        pb_schemaless.contains("77") && pb_schemaless.contains("api"),
        "schemaless protobuf output: {pb_schemaless}"
    );

    // `read_dotenv(..., expand_env = true)` expands intra-file `${VAR}` references.
    root.write("app.env", "BASE=hello\nGREET=${BASE}_world\n");
    let env_exp = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT BASE, GREET FROM read_dotenv('app.env', expand_env = true)",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        env_exp.trim(),
        "{\"BASE\":\"hello\",\"GREET\":\"hello_world\"}"
    );

    // `read_file(..., mode = 'doc')` produces uniform document rows with hidden `_file`/`_format` by default.
    let mode_doc = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _file, _format, _doc_index, doc->>'svc' AS svc FROM read_file('services.yaml', mode = 'doc')",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(mode_doc.lines().count(), 1, "got:\n{mode_doc}");
    assert!(
        mode_doc.contains("\"_file\":\"services.yaml\"")
            && mode_doc.contains("\"_format\":\"yaml\"")
            && mode_doc.contains("\"_doc_index\":0"),
        "got: {mode_doc}"
    );
    let mode_doc_star = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM read_file('services.yaml', mode = 'doc')",
            "--to",
            "csv",
        ],
        None,
    );
    assert_eq!(mode_doc_star.lines().next().unwrap(), "_doc_index,doc");
}

#[test]
fn read_docs_mixed_formats_pre_open_pruning_late_keys_and_parquet() {
    let root = TempDir::new("tvf-read-docs");

    root.write("mixed/prod/a.yaml", "service: pay\nport: 8080\n");
    root.write("mixed/prod/b.toml", "service = \"auth\"\nport = 9090\n");
    // Corrupt file in `dev/` — must NOT be opened when pruned by `_file LIKE 'mixed/prod/%'`!
    root.write("mixed/dev/bad.json", "{BROKEN JSON");
    // Corrupt TOML file — must NOT be opened when pruned by `_format = 'yaml'`!
    root.write("mixed/bad.toml", "=== INVALID TOML ===");
    // Extensionless `.log` file — must NOT be falsely pruned by `_format = 'logfmt'`!
    root.write("mixed/prod/events.log", "service=gw status=200\n");
    // NDJSON with a late key only appearing on line 100
    let mut nd = String::new();
    for i in 1..=99 {
        nd.push_str(&format!("{{\"id\":{i}}}\n"));
    }
    nd.push_str("{\"id\":100,\"late_key\":\"found_me\"}\n");
    root.write("mixed/prod/late.ndjson", &nd);

    // Parquet file for streaming tabular DocTableSource
    let pq_batch = VectorBatch::dense(vec![col_utf8(&["pq_svc"]), col_i64(vec![42])], 1, 0);
    write_parquet(
        &root.path("mixed/prod/metrics.parquet"),
        &["service", "val"],
        &[LogicalType::Utf8, LogicalType::Int64],
        &pq_batch,
    );

    // 1. Pre-open `_file LIKE` prunes `mixed/dev/bad.json` and `mixed/bad.toml` without opening them!
    let out_prod = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _file, _format, doc->>'service' AS svc FROM read_docs('mixed/**/*.{yaml,toml,json,log,parquet}') WHERE _file LIKE 'mixed/prod/%' ORDER BY _file",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(out_prod.lines().count(), 4, "got:\n{out_prod}");
    assert!(out_prod.contains("\"svc\":\"pay\"") && out_prod.contains("\"_format\":\"yaml\""));
    assert!(out_prod.contains("\"svc\":\"auth\"") && out_prod.contains("\"_format\":\"toml\""));
    assert!(out_prod.contains("\"svc\":\"gw\"") && out_prod.contains("\"_format\":\"logfmt\""));
    assert!(
        out_prod.contains("\"svc\":\"pq_svc\"") && out_prod.contains("\"_format\":\"parquet\"")
    );

    // 2. Pre-open `_format = 'yaml'` skips `mixed/bad.toml` AND `mixed/dev/bad.json` without opening!
    let out_yaml = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _file, ~jq(doc){.port} AS p FROM read_docs('mixed/**/*.{yaml,toml,json}') WHERE _format = 'yaml'",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(out_yaml.lines().count(), 1, "got:\n{out_yaml}");
    assert!(out_yaml.contains("\"p\":8080"), "got: {out_yaml}");

    // 3. Extensionless `.log` is NOT falsely pruned by `WHERE _format = 'logfmt'` (corrupt typed files still pruned!).
    let out_logfmt = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _file, _format, doc->>'service' AS svc FROM read_docs('mixed/**/*.{yaml,toml,json,log}') WHERE _format = 'logfmt'",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        out_logfmt.trim(),
        "{\"_file\":\"mixed/prod/events.log\",\"_format\":\"logfmt\",\"svc\":\"gw\"}",
        "got: {out_logfmt}"
    );

    // 4. Empty-after-pruning in `read_docs` constructs fixed schema WITHOUT opening corrupt files!
    let out_empty = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM read_docs('mixed/**/*.{toml,json}') WHERE _file = 'nonexistent'",
            "--to",
            "csv",
        ],
        None,
    );
    assert_eq!(out_empty.trim(), "_file,_format,_doc_index,doc");

    // 5. NDJSON late key on row 100 preserved losslessly in `read_docs`.
    let out_late = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _doc_index, doc->>'late_key' AS lk FROM read_docs('mixed/prod/late.ndjson') WHERE doc->>'late_key' IS NOT NULL",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        out_late.trim(),
        "{\"_doc_index\":99,\"lk\":\"found_me\"}",
        "got: {out_late}"
    );

    // 6. Hive directory colliding with reserved `doc` column errors unless `hive_partitioning = false`.
    root.write("hive_clash/doc=1/x.yaml", "k: 1\n");
    let (_, err_hive) = cli_err_in(
        root.root(),
        &["--sql", "SELECT * FROM read_docs('hive_clash/**/*.yaml')"],
        None,
    );
    assert!(
        err_hive.contains("hive_partitioning = false"),
        "got: {err_hive}"
    );
    let ok_no_hive = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT _format, doc->>'k' AS k FROM read_docs('hive_clash/**/*.yaml', hive_partitioning = false)",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert!(ok_no_hive.contains("\"k\":\"1\"") || ok_no_hive.contains("\"k\":1"));
}

#[test]
fn positional_with_stdin_repl_and_missing_param_non_hang() {
    let root = TempDir::new("tvf-entrypoints");
    let yaml_p = root.write_s("a.yaml", "name: alpha\nval: 10\n");

    // 1. Positional CLI file: `SELECT *` omits hidden `_file`/`_format`, explicit select works,
    // `--with-filename` promotes `_file` into `SELECT *`.
    let star = cli_ok(&["--sql", "SELECT * FROM _", "--to", "csv", &yaml_p], None);
    assert_eq!(star.lines().next().unwrap(), "name,val");

    let explicit = cli_ok(
        &[
            "--sql",
            "SELECT _file, _format, name FROM _",
            "--to",
            "json",
            "-c",
            &yaml_p,
        ],
        None,
    );
    assert!(
        explicit.contains("a.yaml") && explicit.contains("\"_format\":\"yaml\""),
        "got: {explicit}"
    );

    let with_fn = cli_ok(
        &[
            "--sql",
            "--with-filename",
            "SELECT * FROM _",
            "--to",
            "csv",
            &yaml_p,
        ],
        None,
    );
    assert_eq!(with_fn.lines().next().unwrap(), "name,val,_file");

    // 2. `--with cfg=a.yaml` exposes hidden `_file` and `_format`.
    let with_tbl = cli_ok(
        &[
            "--sql",
            "--with",
            &format!("cfg={yaml_p}"),
            "SELECT _file, _format, val FROM cfg",
            "--to",
            "json",
            "-c",
            "-n",
        ],
        None,
    );
    assert!(
        with_tbl.contains("a.yaml") && with_tbl.contains("\"_format\":\"yaml\""),
        "got: {with_tbl}"
    );

    // 3. Stdin uses `_file = "<stdin>"` and detected `_format`.
    let stdin_out = cli_ok(
        &[
            "--sql",
            "SELECT _file, _format, x FROM _",
            "--to",
            "json",
            "-c",
        ],
        Some(b"{\"x\":9}\n"),
    );
    assert_eq!(
        stdin_out.trim(),
        "{\"_file\":\"<stdin>\",\"_format\":\"json\",\"x\":9}"
    );

    // 4. REPL supports `FROM '<glob>'`, `read_yaml($p)` with startup `--arg`, and `:from` override.
    root.write("raw_yaml_noext", "name: beta\nval: 20\n");
    let repl_in = concat!(
        "SELECT _file, name, val FROM read_yaml($p)\n",
        ":from yaml\n",
        "SELECT name, val FROM 'raw_yaml_noext'\n",
        ":quit\n",
    );
    let repl_out = cli_ok_in(
        root.root(),
        &["repl", "--sql", "--arg", "p", "a.yaml"],
        Some(repl_in.as_bytes()),
    );
    assert!(
        repl_out.contains("a.yaml")
            && repl_out.contains("alpha")
            && repl_out.contains("beta")
            && repl_out.contains("20"),
        "repl output:\n{repl_out}"
    );

    // 5. Missing `$param` in `read_csv($p)` fails immediately at compile time (exit 3) without
    //    reading or parsing broken stdin!
    let (code_param, err_param) =
        cli_err(&["--sql", "SELECT * FROM read_csv($p)"], Some(b"{BROKEN"));
    assert_eq!(code_param, 3, "got exit {code_param}: {err_param}");
    assert!(
        err_param.contains("$p") && err_param.contains("--arg p"),
        "expected missing param hint, got: {err_param}"
    );

    // 6. Piped stdin `JOIN _` with `read_yaml(...)` probes stdin when `_` is referenced.
    let join_stdin = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT s.env, y.val FROM _ s JOIN read_yaml('a.yaml') y ON s.name = y.name",
            "--to",
            "json",
            "-c",
        ],
        Some(b"{\"name\":\"alpha\",\"env\":\"prod\"}\n"),
    );
    assert_eq!(join_stdin.trim(), "{\"env\":\"prod\",\"val\":10}");

    // 7. Non-jailed CLI deduplication across `./`, literal + glob, and overlapping globs.
    root.write("dedup/a.csv", "id\n1\n");
    root.write("dedup/sub/x.csv", "id\n2\n");
    let dedup_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT id FROM read_csv(['dedup/a.csv', './dedup/a.csv', 'dedup/**/*.csv', 'dedup/sub/*.csv']) ORDER BY id",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        dedup_out.lines().collect::<Vec<_>>(),
        vec!["{\"id\":1}", "{\"id\":2}"]
    );

    // 8. End-to-end SQL constructs (`DESCRIBE`, `NATURAL JOIN`, `USING (_file)`, `DISTINCT ON`,
    //    `UNPIVOT`, `PIVOT`) over file-backed relations with hidden `_file`/`_format`.
    root.write("ops/left.csv", "k,a,b\n1,10,20\n2,30,40\n");
    root.write("ops/right.csv", "k,c\n1,100\n2,200\n");
    root.write("ops/dup.csv", "grp,v\nx,1\nx,2\ny,5\n");

    let desc_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "DESCRIBE read_csv('ops/left.csv')",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert!(
        !desc_out.contains("_file") && !desc_out.contains("_format"),
        "DESCRIBE should hide _file/_format by default: {desc_out}"
    );
    assert_eq!(desc_out.lines().count(), 3, "got:\n{desc_out}");

    let nat_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT k, a, c FROM read_csv('ops/left.csv') NATURAL JOIN read_csv('ops/right.csv') ORDER BY k",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        nat_out.lines().collect::<Vec<_>>(),
        vec![
            "{\"k\":1,\"a\":10,\"c\":100}",
            "{\"k\":2,\"a\":30,\"c\":200}",
        ]
    );

    let using_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT COUNT(*) AS n FROM read_csv('ops/left.csv') a JOIN read_csv('ops/left.csv') b USING (_file)",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(using_out.trim(), "{\"n\":4}");

    let dist_on = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT DISTINCT ON (grp) grp, v FROM read_csv('ops/dup.csv') ORDER BY grp, v DESC",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        dist_on.lines().collect::<Vec<_>>(),
        vec!["{\"grp\":\"x\",\"v\":2}", "{\"grp\":\"y\",\"v\":5}"]
    );

    let unpiv_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT k, col, val FROM read_csv('ops/left.csv') UNPIVOT (val FOR col IN (a, b)) WHERE k = 1 ORDER BY col",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(
        unpiv_out.lines().collect::<Vec<_>>(),
        vec![
            "{\"k\":1,\"col\":\"a\",\"val\":10}",
            "{\"k\":1,\"col\":\"b\",\"val\":20}",
        ]
    );

    let piv_out = cli_ok_in(
        root.root(),
        &[
            "--sql",
            "SELECT * FROM (SELECT grp, v FROM read_csv('ops/dup.csv')) PIVOT (SUM(v) FOR grp IN ('x', 'y'))",
            "--to",
            "json",
            "-c",
        ],
        None,
    );
    assert_eq!(piv_out.trim(), "{\"x\":3,\"y\":5}");
}

#[test]
fn serve_and_mcp_security_params_byte_caps_host_path_hiding_and_xinclude_rejection() {
    let base = TempDir::new("tvf-serve-sec");
    let ws = base.path("host_env=secret/ws");
    fs::create_dir_all(ws.join("data/year=2024")).unwrap();
    fs::create_dir_all(ws.join(".git")).unwrap();
    fs::write(ws.join("data/year=2024/a.yaml"), "k: 1\n").unwrap();
    fs::write(ws.join("data/year=2024/b.csv"), "id,v\n1,100\n").unwrap();
    fs::write(
        ws.join("data/big1.csv"),
        format!("id,v\n1,{}\n", "a".repeat(200)),
    )
    .unwrap();
    fs::write(
        ws.join("data/big2.csv"),
        format!("id,v\n2,{}\n", "b".repeat(200)),
    )
    .unwrap();
    fs::write(ws.join(".git/config"), "syntax = \"proto3\";\n").unwrap();
    fs::write(
        ws.join("bad.proto"),
        "syntax = \"proto3\";\nimport \".git/config\";\nmessage M { int32 id = 1; }\n",
    )
    .unwrap();
    fs::write(ws.join("m.pb"), b"\x08\x01").unwrap();

    // Also write an uncompressed Parquet file larger than 256 bytes to test ReadAt byte cap!
    let big_pq = VectorBatch::dense(
        vec![
            col_i64((0..100).collect()),
            col_utf8(&vec!["payload_text"; 100]),
        ],
        100,
        0,
    );
    write_parquet(
        &ws.join("data/big.parquet"),
        &["id", "txt"],
        &[LogicalType::Int64, LogicalType::Utf8],
        &big_pq,
    );

    let canon_ws_s = clean_canon_str(&ws);

    // Also add valid year=2025 YAML for testing repeated parameterized SQL with different params.
    fs::create_dir_all(ws.join("data/year=2025")).unwrap();
    fs::write(ws.join("data/year=2025/a.yaml"), "k: 2\n").unwrap();

    // Compressed `.csv.gz` bomb: compressed < 300 B, decompressed > 300 B!
    let bomb_plain = format!("id,v\n1,{}\n", "z".repeat(4096));
    let mut bomb_gz = Vec::new();
    stury::io::compress_bytes(
        stury::io::Compression::Gzip,
        None,
        bomb_plain.as_bytes(),
        &mut bomb_gz,
    )
    .unwrap();
    assert!(
        bomb_gz.len() < 300,
        "test precondition: gzip bomb should be < 300 B compressed (got {})",
        bomb_gz.len()
    );
    fs::write(ws.join("data/bomb.csv.gz"), &bomb_gz).unwrap();

    // Valid jailed `.proto` with transitive in-jail import (`common.proto`).
    fs::write(
        ws.join("common.proto"),
        "syntax = \"proto3\";\nmessage Tag { int32 id = 1; }\n",
    )
    .unwrap();
    fs::write(
        ws.join("ok.proto"),
        "syntax = \"proto3\";\nimport \"common.proto\";\nmessage M { int32 id = 1; }\n",
    )
    .unwrap();

    // Small XLSX files whose compressed ZIP is small, but whose uncompressed XML / materialized
    // batches exceed small caps (testing SheetReader::open_with_limits & multi-file ByteBudget).
    let mut big_rows = String::from(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>k</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>v</t></is></c></row>",
    );
    for r in 2..=80 {
        big_rows.push_str(&format!(
            "<row r=\"{r}\"><c r=\"A{r}\"><v>{r}</v></c><c r=\"B{r}\" t=\"inlineStr\"><is><t>row_payload_value_0123456789</t></is></c></row>"
        ));
    }
    let bomb_xlsx = build_multi_sheet_xlsx(&[("Sheet1", false, &big_rows)]);
    fs::write(ws.join("data/sheet_bomb.xlsx"), &bomb_xlsx).unwrap();

    let small_rows = concat!(
        "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>k</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>v</t></is></c></row>",
        "<row r=\"2\"><c r=\"A2\"><v>1</v></c><c r=\"B2\" t=\"inlineStr\"><is><t>hello_world_long_string_1234</t></is></c></row>"
    );
    let small_xlsx = build_multi_sheet_xlsx(&[("S", false, small_rows)]);
    fs::write(ws.join("data/s1.xlsx"), &small_xlsx).unwrap();
    fs::write(ws.join("data/s2.xlsx"), &small_xlsx).unwrap();

    // 1. `--xinclude` and `--xinclude-base` are rejected on `serve` and `mcp`.
    cli_exit_cases(&[
        (&["serve", "--stdio", "--xinclude"], None, 2),
        (&["mcp", "--xinclude"], None, 2),
        (&["mcp", "--xinclude", "--xinclude-base", "."], None, 2),
    ]);

    // 2. `serve --stdio` with `--max-memory 300`:
    //    - req 1: parameterized `read_yaml($p)` + `_file` has ZERO host path leak and NO `host_env` Hive leak.
    //    - req 2: uncompressed Parquet > 300 bytes rejected by `max_file_bytes` before ReadAt.
    //    - req 3: cumulative glob (`big1.csv` + `big2.csv` > 300 bytes) rejected by cumulative cap.
    //    - req 4: brace-expanded sensitive dir `{data,.git}/*.yaml` blocked.
    //    - req 5: brace-expanded escape `{data,..}/x.yaml` blocked without leaking host path.
    //    - req 6: transitive `.proto` import `.git/config` blocked without leaking host path.
    //    - req 7: compressed `.csv.gz` bomb (< 300 B compressed, > 300 B decompressed) rejected.
    //    - req 8: brace-expanded literal `{data/year=2024/a.yaml,.git/config}` blocked.
    //    - req 9: same SQL with different `$yr = 2025` returns year 2025 (no stale SQL cache).
    //    - req 10: `"params": null` accepted cleanly.
    //    - req 11: non-object `"params": [1, 2]` rejected cleanly.
    //    - req 12: missing `$p` parameter rejected cleanly.
    //    - req 13: direct path escape (`"path":"../outside"`) does NOT leak host workspace path.
    //    - req 14: jailed valid `.proto` with transitive in-jail import succeeds.
    //    - req 15: `op_query` response-size cap rejects oversized result under `--max-memory 300`.
    let serve_reqs = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"query","params":{"lang":"sql","filter":"SELECT _file, _format, k, year FROM read_yaml($p) WHERE year = $yr","params":{"p":"data/**/*.yaml","yr":2024}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_parquet('data/big.parquet')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":3,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_csv('data/big*.csv')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":4,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_file('{data,.git}/*.yaml')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":5,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_file('{data,..}/x.yaml')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":6,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_protobuf('m.pb', proto = 'bad.proto', message = 'M')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":7,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_csv('data/bomb.csv.gz')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":8,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_file('{data/year=2024/a.yaml,.git/config}')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":9,"method":"query","params":{"lang":"sql","filter":"SELECT _file, _format, k, year FROM read_yaml($p) WHERE year = $yr","params":{"p":"data/**/*.yaml","yr":2025}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":10,"method":"query","params":{"lang":"sql","filter":"SELECT 1 AS ok","params":null}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":11,"method":"query","params":{"lang":"sql","filter":"SELECT 1","params":[1,2]}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":12,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_yaml($p)"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":13,"method":"query","params":{"lang":"jq","path":"../outside.json","filter":"."}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":14,"method":"query","params":{"lang":"sql","filter":"SELECT id FROM read_protobuf('m.pb', proto = 'ok.proto', message = 'M')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":15,"method":"query","params":{"lang":"jq","data":"x","filter":"[range(200)]"}}"#,
        "\n",
    );
    let out = cli_ok_in(
        &ws,
        &["serve", "--stdio", "--max-memory", "300"],
        Some(serve_reqs.as_bytes()),
    );
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines.len(), 15, "serve out:\n{out}");
    assert!(lines[0].contains("\"result\":"), "l0: {}", lines[0]);
    assert!(
        lines[0].contains("\"_file\":\"data/year=2024/a.yaml\"")
            && lines[0].contains("\"_format\":\"yaml\"")
            && lines[0].contains("\"year\":2024"),
        "l0: {}",
        lines[0]
    );
    assert!(
        !lines[0].contains("host_env") && !lines[0].contains(&canon_ws_s),
        "l0 leaked host path or ancestor Hive dir: {}",
        lines[0]
    );

    for idx in [1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 14] {
        let line = lines[idx];
        assert!(
            line.contains("\"error\":"),
            "req {} must fail: {line}",
            idx + 1
        );
        assert!(
            !line.contains(&canon_ws_s),
            "req {} leaked host workspace path: {line}",
            idx + 1
        );
    }
    assert!(lines[1].contains("max file size"), "l1: {}", lines[1]);
    assert!(
        lines[2].contains("cumulative byte limit"),
        "l2: {}",
        lines[2]
    );
    assert!(lines[3].contains("sensitive"), "l3: {}", lines[3]);
    assert!(lines[4].contains("escapes"), "l4: {}", lines[4]);
    assert!(lines[5].contains("sensitive"), "l5: {}", lines[5]);
    assert!(
        lines[6].contains("memory") || lines[6].contains("limit") || lines[6].contains("size"),
        "l6 gzip bomb: {}",
        lines[6]
    );
    assert!(lines[7].contains("sensitive"), "l7: {}", lines[7]);
    assert!(
        lines[8].contains("\"result\":")
            && lines[8].contains("\"year\":2025")
            && lines[8].contains("\"k\":2"),
        "l8 param yr=2025: {}",
        lines[8]
    );
    assert!(
        lines[9].contains("\"result\":") && lines[9].contains("\"ok\":1"),
        "l9 params=null: {}",
        lines[9]
    );
    assert!(lines[10].contains("JSON object"), "l10: {}", lines[10]);
    assert!(lines[11].contains("$p"), "l11: {}", lines[11]);
    assert!(lines[12].contains("escapes"), "l12: {}", lines[12]);
    assert!(
        lines[13].contains("\"result\":") && lines[13].contains("\"id\":1"),
        "l13 jailed transitive proto: {}",
        lines[13]
    );
    assert!(
        lines[14].contains("max response size") || lines[14].contains("memory"),
        "l14 response cap: {}",
        lines[14]
    );

    // 2b. SheetReader ZIP-bomb (`sheet_bomb.xlsx` compressed ~800 B, uncompressed XML > 6 KB)
    //     and multi-file `.xlsx` cumulative cap under `serve --stdio --max-memory 2048`.
    assert!(
        bomb_xlsx.len() < 2048,
        "test precondition: bomb_xlsx compressed should be < 2048 B (got {})",
        bomb_xlsx.len()
    );
    let sheet_cap = small_xlsx.len() + 256;
    let sheet_reqs = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_sheet('data/sheet_bomb.xlsx')"}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"query","params":{"lang":"sql","filter":"SELECT * FROM read_sheet('data/s*.xlsx')"}}"#,
        "\n",
    );
    let sheet_out = cli_ok_in(
        &ws,
        &["serve", "--stdio", "--max-memory", &sheet_cap.to_string()],
        Some(sheet_reqs.as_bytes()),
    );
    let slines: Vec<&str> = sheet_out.lines().collect();
    assert_eq!(slines.len(), 2, "sheet serve out:\n{sheet_out}");
    assert!(
        slines[0].contains("\"error\":") && !slines[0].contains(&canon_ws_s),
        "sheet ZIP bomb must fail: {}",
        slines[0]
    );
    assert!(
        slines[1].contains("\"error\":") && !slines[1].contains(&canon_ws_s),
        "multi-file sheet cumulative cap must fail: {}",
        slines[1]
    );

    // 3. `mcp` `stury_query` with `"params"` works cleanly, hides host path, and blocks `.csv.gz` bomb.
    let mcp_req = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"stury_query","arguments":{"lang":"sql","filter":"SELECT _file, _format, k FROM read_yaml($p)","params":{"p":"data/year=2024/a.yaml"}}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"stury_query","arguments":{"lang":"sql","filter":"SELECT * FROM read_csv('data/bomb.csv.gz')"}}}"#,
        "\n",
    );
    let mcp_out = cli_ok_in(
        &ws,
        &["mcp", "--max-memory", "300"],
        Some(mcp_req.as_bytes()),
    );
    let mlines: Vec<&str> = mcp_out.lines().collect();
    assert_eq!(mlines.len(), 2, "mcp out:\n{mcp_out}");
    assert!(
        mlines[0].contains("\"isError\":false")
            && mlines[0].contains("data/year=2024/a.yaml")
            && !mlines[0].contains(&canon_ws_s),
        "mcp l0: {}",
        mlines[0]
    );
    assert!(
        (mlines[1].contains("\"isError\":true") || mlines[1].contains("\"error\""))
            && !mlines[1].contains(&canon_ws_s),
        "mcp l1 gzip bomb must fail: {}",
        mlines[1]
    );
}

#[test]
fn tvf_compression_edge_cases_and_repl_with_meta() {
    let dir = TempDir::new("stury_tvf_compression");
    let root = &dir.0;

    // 1. Zstd stream starting with an RFC 8878 skippable frame (magic 0x184D_2A51) and NO inner
    //    format extension (`skip.zst`):
    //    - `compression = 'zstd'` must succeed (NOT falsely intercepted as Brotli!).
    //    - `compression = 'gzip'` must report magic header mismatch (NOT Brotli!).
    let mut skip_zst = Vec::new();
    skip_zst.extend_from_slice(&0x184D_2A51u32.to_le_bytes());
    skip_zst.extend_from_slice(&4u32.to_le_bytes());
    skip_zst.extend_from_slice(b"META");
    stury::io::compress_bytes(
        stury::io::Compression::Zstd,
        None,
        br#"[{"a":7,"b":"ok"}]"#,
        &mut skip_zst,
    )
    .unwrap();
    fs::write(root.join("skip.zst"), &skip_zst).unwrap();

    let ok_skip = cli_ok_in(
        root,
        &[
            "--sql",
            "SELECT a, b FROM read_file('skip.zst', compression = 'zstd')",
            "-c",
            "--to",
            "json",
        ],
        None,
    );
    assert!(
        ok_skip.contains("\"a\":7") && ok_skip.contains("\"b\":\"ok\""),
        "skip.zst zstd output: {ok_skip}"
    );

    let (_, err_gzip) = cli_err_in(
        root,
        &[
            "--sql",
            "SELECT * FROM read_file('skip.zst', compression = 'gzip')",
        ],
        None,
    );
    assert!(
        err_gzip.contains("magic header mismatch")
            && !err_gzip.to_ascii_lowercase().contains("brotli"),
        "expected gzip magic header mismatch (not brotli), got: {err_gzip}"
    );

    // 2. Default `.xz` file (8 MiB dictionary header) must succeed under `--max-memory 1M`
    //    (both via `read_csv` and via streaming stdin!).
    let csv_plain = b"id,name\n1,ada\n2,grace\n";
    let crc32 = stury::io::checksum::crc32_ieee;
    let mut xz = Vec::from([0xFDu8, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0x00, 0x00]);
    xz.extend_from_slice(&crc32(&[0x00, 0x00]).to_le_bytes());
    let mut body = vec![0x00u8, 0x21, 0x01, 0x16]; // LZMA2, 8 MiB dict
    while (body.len() + 5) % 4 != 0 {
        body.push(0x00);
    }
    let mut bh = vec![((body.len() + 5) / 4 - 1) as u8];
    bh.extend_from_slice(&body);
    bh.extend_from_slice(&crc32(&bh).to_le_bytes());
    let bh_len = bh.len();
    xz.extend_from_slice(&bh);
    let mut blk = vec![0x01u8, 0x00, (csv_plain.len() - 1) as u8];
    blk.extend_from_slice(csv_plain);
    blk.push(0x00);
    let unpadded = (bh_len + blk.len()) as u8;
    while blk.len() % 4 != 0 {
        blk.push(0x00);
    }
    xz.extend_from_slice(&blk);
    let mut idx = vec![0x00u8, 0x01, unpadded, csv_plain.len() as u8];
    while (idx.len() + 4) % 4 != 0 {
        idx.push(0x00);
    }
    let bsize = ((idx.len() + 4) / 4 - 1) as u8;
    xz.extend_from_slice(&idx);
    xz.extend_from_slice(&crc32(&idx).to_le_bytes());
    let ftr = [bsize, 0, 0, 0, 0, 0];
    xz.extend_from_slice(&crc32(&ftr).to_le_bytes());
    xz.extend_from_slice(&ftr);
    xz.extend_from_slice(b"YZ");
    fs::write(root.join("data.csv.xz"), &xz).unwrap();

    let xz_file_out = cli_ok_in(
        root,
        &[
            "--max-memory",
            "1048576",
            "--sql",
            "SELECT id, name FROM read_csv('data.csv.xz') ORDER BY id",
            "-c",
            "--to",
            "json",
        ],
        None,
    );
    assert!(
        xz_file_out.contains("\"name\":\"ada\"") && xz_file_out.contains("\"name\":\"grace\""),
        "xz file under --max-memory 1M failed: {xz_file_out}"
    );
    let xz_stdin_out = cli_ok_in(
        root,
        &[
            "--max-memory",
            "1048576",
            "--from",
            "csv",
            "--sql",
            "SELECT COUNT(*) AS n FROM _",
            "-c",
            "--to",
            "json",
        ],
        Some(&xz),
    );
    assert!(
        xz_stdin_out.contains("\"n\":2"),
        "xz stdin under --max-memory 1M failed: {xz_stdin_out}"
    );

    // 3. `.env.gz` with `compression = 'none'` must NOT detect `FormatId::Dotenv`.
    let mut env_gz = Vec::new();
    stury::io::compress_bytes(
        stury::io::Compression::Gzip,
        None,
        b"FOO=bar\n",
        &mut env_gz,
    )
    .unwrap();
    fs::write(root.join(".env.gz"), &env_gz).unwrap();
    let (_, env_err) = cli_err_in(
        root,
        &[
            "--sql",
            "SELECT * FROM read_file('.env.gz', compression = 'none')",
        ],
        None,
    );
    assert!(
        env_err.contains("could not detect format"),
        "expected no Dotenv detection for .env.gz with compression='none', got: {env_err}"
    );

    // 4. REPL started in default `jq` mode with `--with t=a.csv`, switching `:lang sql`,
    //    querying `SELECT _file, * FROM t`.
    fs::write(root.join("a.csv"), "id,val\n10,hello\n").unwrap();
    let repl_out = cli_ok_in(
        root,
        &["repl", "--with", "t=a.csv"],
        Some(b":lang sql\nSELECT _file, * FROM t\n:quit\n"),
    );
    assert!(
        repl_out.contains("a.csv") && repl_out.contains("hello") && repl_out.contains("10"),
        "REPL --with _file in sql mode failed:\n{repl_out}"
    );
}
