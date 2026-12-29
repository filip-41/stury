//! End-to-end integration tests for offline SQL file globs, Hive partition discovery & pruning,
//! security rejections, and `--partition-by` Parquet/Arrow round-trips.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::Arc;

use stury::formats::arrow::{ArrowBatchWriter, ArrowWriteOptions};
use stury::formats::parquet::{ParquetBatchWriter, ParquetWriteOptions};
use stury::model::columnar::{ColumnData, ColumnVector, LogicalType, ScalarValue, VectorBatch};
use stury::model::write::FormatBatchWriter;
use stury::ops::query::{BatchTableSource, QueryEngine, TableSource, UnionTableSource};

fn stury_bin() -> &'static str {
    env!("CARGO_BIN_EXE_stury")
}

fn run_stury(args: &[&str]) -> Output {
    Command::new(stury_bin())
        .args(args)
        .output()
        .expect("failed to execute stury")
}

fn mk_tmp(tag: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!(
        "stury_hive_it_{tag}_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn write_parquet(
    path: &Path,
    names: &[&str],
    schema: &[LogicalType],
    batch: &VectorBatch<'static>,
) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions::default()).unwrap();
    let mut buf = Vec::new();
    w.begin(names, schema, &mut buf).unwrap();
    w.write_batch(batch, &mut buf).unwrap();
    w.finish(&mut buf).unwrap();
    fs::write(path, buf).unwrap();
}

fn write_arrow(path: &Path, names: &[&str], schema: &[LogicalType], batch: &VectorBatch<'static>) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut w = ArrowBatchWriter::new(ArrowWriteOptions::default());
    let mut buf = Vec::new();
    w.begin(names, schema, &mut buf).unwrap();
    w.write_batch(batch, &mut buf).unwrap();
    w.finish(&mut buf).unwrap();
    fs::write(path, buf).unwrap();
}

#[test]
fn hive_glob_pruning_skips_corrupt_pruned_file_and_handles_null_and_empty() {
    let root = mk_tmp("prune");

    // year=2024: valid parquet
    let b24 = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20])),
        ],
        2,
        0,
    );
    write_parquet(
        &root.join("year=2024/region=us%2Feast/p.parquet"),
        &["id", "amount"],
        &[LogicalType::Int64, LogicalType::Int64],
        &b24,
    );

    // year=2023: CORRUPT parquet — must NEVER be opened when pruned!
    let bad_dir = root.join("year=2023/region=eu");
    fs::create_dir_all(&bad_dir).unwrap();
    fs::write(bad_dir.join("bad.parquet"), b"NOT_A_VALID_PARQUET_FILE").unwrap();

    // year=__HIVE_DEFAULT_PARTITION__: valid parquet (NULL year)
    let bnull = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![3])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![30])),
        ],
        1,
        0,
    );
    write_parquet(
        &root.join("year=__HIVE_DEFAULT_PARTITION__/region=a%3Db%25/p.parquet"),
        &["id", "amount"],
        &[LogicalType::Int64, LogicalType::Int64],
        &bnull,
    );

    let pat = format!("{}/**/*.parquet", root.display());

    // 1. Pruned corrupt file is never opened; percent-decoded region comes through cleanly.
    let sql = format!("SELECT id, amount, year, region FROM '{pat}' WHERE year = 2024 ORDER BY id");
    let out = run_stury(&["--sql", &sql, "--to", "json", "-c"]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert!(stdout.contains("\"region\":\"us/east\""), "got: {stdout}");
    assert!(stdout.contains("\"year\":2024"), "got: {stdout}");
    assert_eq!(stdout.lines().count(), 2, "got: {stdout}");

    // 2. Partition-only OR prunes corrupt year=2023.
    let sql_or_part =
        format!("SELECT id FROM '{pat}' WHERE (year = 2024 OR year IS NULL) ORDER BY id");
    let out = run_stury(&["--sql", &sql_or_part, "--to", "json", "-c"]);
    assert!(
        out.status.success(),
        "partition-only OR should prune corrupt file; stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert_eq!(stdout.lines().count(), 3, "got: {stdout}");

    // 3. IS NOT DISTINCT FROM NULL keeps __HIVE_DEFAULT_PARTITION__ and prunes corrupt 2023.
    let sql_is_null =
        format!("SELECT id, region FROM '{pat}' WHERE year IS NOT DISTINCT FROM NULL");
    let out = run_stury(&["--sql", &sql_is_null, "--to", "json", "-c"]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert!(stdout.contains("\"id\":3"), "got: {stdout}");
    assert!(stdout.contains("\"region\":\"a=b%\""), "got: {stdout}");

    // 4. OR with non-partition branch MUST NOT prune year=2023 (so corrupt file IS opened).
    let sql_mixed_or = format!("SELECT id FROM '{pat}' WHERE year = 2024 OR amount > 5");
    let out = run_stury(&["--sql", &sql_mixed_or]);
    assert!(
        !out.status.success(),
        "mixed OR must not prune corrupt year=2023 file"
    );

    // 5. Empty after pruning succeeds even when the FIRST matched file (year=2023/bad.parquet)
    // is corrupt — schema probe advances to year=2024/p.parquet — and appends `_filename` when
    // `--with-filename` is enabled.
    let sql_empty = format!("SELECT id, amount, year, region FROM '{pat}' WHERE year = 9999");
    let out = run_stury(&["--sql", &sql_empty, "--to", "csv"]);
    assert!(
        out.status.success(),
        "empty pruned glob should probe past corrupt first file and exit 0; stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert_eq!(stdout.trim(), "id,amount,year,region", "got: {stdout}");

    let sql_empty_fn = format!("SELECT id, _filename, year FROM '{pat}' WHERE year = 9999");
    let out_fn = run_stury(&["--sql", &sql_empty_fn, "--with-filename", "--to", "csv"]);
    assert!(
        out_fn.status.success(),
        "empty pruned glob with --with-filename should expose _filename; stderr: {}",
        String::from_utf8_lossy(&out_fn.stderr)
    );
    let stdout_fn = String::from_utf8(out_fn.stdout).unwrap();
    assert_eq!(stdout_fn.trim(), "id,_filename,year", "got: {stdout_fn}");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn hive_precedence_and_union_table_source_constant_cols() {
    let root = mk_tmp("prec");
    // Data file has region='DATA_OLD', Hive path says region='HIVE_WINS'.
    let b = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
            ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[ScalarValue::Utf8(String::from("DATA_OLD"))],
            )
            .unwrap(),
        ],
        1,
        0,
    );
    write_parquet(
        &root.join("region=HIVE_WINS/part.parquet"),
        &["id", "region"],
        &[LogicalType::Int64, LogicalType::Utf8],
        &b,
    );
    let pat = format!("{}/**/*.parquet", root.display());
    let sql = format!("SELECT id, region FROM '{pat}'");
    let out = run_stury(&["--sql", &sql, "--to", "json", "-c"]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert!(stdout.contains("\"region\":\"HIVE_WINS\""), "got: {stdout}");
    assert!(!stdout.contains("DATA_OLD"), "got: {stdout}");

    // Also verify UnionTableSource::with_hive_columns directly with type override.
    let schema = stury::lang::sql::TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("yr", LogicalType::Utf8),
    ]);
    let child = Arc::new(BatchTableSource::new(
        schema,
        vec![VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7])),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[ScalarValue::Utf8(String::from("stale"))],
                )
                .unwrap(),
            ],
            1,
            0,
        )],
    ));
    let union = UnionTableSource::new(vec![(String::from("a"), child)], false, false)
        .unwrap()
        .with_hive_columns(vec![(
            String::from("yr"),
            LogicalType::Int64,
            vec![ScalarValue::Int64(2025)],
        )])
        .unwrap();
    let eng = QueryEngine::new().with_table("u", Arc::new(union));
    let res = eng
        .query_sql_serial("SELECT id, yr FROM u WHERE yr = 2025")
        .unwrap();
    assert_eq!(
        res.rows(),
        vec![vec![ScalarValue::Int64(7), ScalarValue::Int64(2025)]]
    );

    // Hive column named `_filename` overrides synthetic `_filename` without creating duplicates.
    let child2 = Arc::new(BatchTableSource::new(
        stury::lang::sql::TableSchema::from_pairs([("id", LogicalType::Int64)]),
        vec![VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![11]),
            )],
            1,
            0,
        )],
    ));
    let union_fn = UnionTableSource::new(vec![(String::from("file.parquet"), child2)], true, false)
        .unwrap()
        .with_hive_columns(vec![(
            String::from("_filename"),
            LogicalType::Int64,
            vec![ScalarValue::Int64(99)],
        )])
        .unwrap();
    let fn_schema = union_fn.table_schema();
    let fn_cols: Vec<_> = fn_schema
        .columns
        .iter()
        .filter(|c| c.name.eq_ignore_ascii_case("_filename"))
        .collect();
    assert_eq!(fn_cols.len(), 1, "must not duplicate _filename column");
    assert_eq!(fn_cols[0].logical_type, LogicalType::Int64);
    let eng_fn = QueryEngine::new().with_table("u", Arc::new(union_fn));
    let res_fn = eng_fn
        .query_sql_serial("SELECT id, _filename FROM u")
        .unwrap();
    assert_eq!(
        res_fn.rows(),
        vec![vec![ScalarValue::Int64(11), ScalarValue::Int64(99)]]
    );

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn glob_rejects_uri_and_unc_and_supports_csv_ndjson_arrow() {
    let out = run_stury(&["--sql", "SELECT * FROM 'file:///etc/passwd'"]);
    assert_eq!(out.status.code(), Some(2));
    let out = run_stury(&["--sql", "SELECT * FROM 's3://bucket/data/*.parquet'"]);
    assert_eq!(out.status.code(), Some(2));
    let out = run_stury(&["--sql", "SELECT * FROM '\\\\server\\share\\data.csv'"]);
    assert_eq!(out.status.code(), Some(2));

    let root = mk_tmp("fmts");
    // CSV
    fs::create_dir_all(root.join("csv/p=1")).unwrap();
    fs::write(root.join("csv/p=1/a.csv"), "id,v\n1,10\n").unwrap();
    let out = run_stury(&[
        "--sql",
        &format!("SELECT id, v, p FROM '{}/csv/**/*.csv'", root.display()),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8(out.stdout).unwrap().contains("\"p\":1"));

    // NDJSON
    fs::create_dir_all(root.join("nd/p=2")).unwrap();
    fs::write(root.join("nd/p=2/a.ndjson"), "{\"id\":5,\"v\":50}\n").unwrap();
    let out = run_stury(&[
        "--sql",
        &format!("SELECT id, v, p FROM '{}/nd/**/*.ndjson'", root.display()),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8(out.stdout).unwrap().contains("\"p\":2"));

    // Arrow IPC
    let ba = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![9])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![90])),
        ],
        1,
        0,
    );
    write_arrow(
        &root.join("arr/p=3/a.arrow"),
        &["id", "v"],
        &[LogicalType::Int64, LogicalType::Int64],
        &ba,
    );
    let out = run_stury(&[
        "--sql",
        &format!("SELECT id, v, p FROM '{}/arr/**/*.arrow'", root.display()),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8(out.stdout).unwrap().contains("\"p\":3"));

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn partition_by_parquet_and_arrow_roundtrip_over_64_partitions_and_empty() {
    let root = mk_tmp("part_rt");
    let input_csv = root.join("in.csv");
    let mut csv = String::from("part,val,tag\n");
    // First batch (>2048 rows total across batches) writes partitions 0..70 so LRU evicts part=0.
    // Second batch revisits part=0 so it MUST open a fresh file without overwriting.
    let mut expected_sum: i64 = 0;
    for i in 0..70i64 {
        let v = i * 10;
        csv.push_str(&format!("{i},{v},t{i}\n"));
        expected_sum += v;
    }
    for i in 70..2048i64 {
        let p = 1 + (i % 69);
        csv.push_str(&format!("{p},1,pad\n"));
        expected_sum += 1;
    }
    csv.push_str("0,9999,revisit\n");
    expected_sum += 9999;
    let expected_cnt = 2049i64;
    fs::write(&input_csv, csv).unwrap();

    // Parquet write
    let pq_out = root.join("pq_out");
    let out = run_stury(&[
        "--sql",
        "SELECT part, val, tag FROM _",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        &pq_out.to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );

    // Strip verification: inspect a copy outside `part=0/` so Hive discovery does not re-inject `part`.
    let p0_files: Vec<PathBuf> = fs::read_dir(pq_out.join("part=0"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    assert_eq!(
        p0_files.len(),
        2,
        "expected 2 files in part=0: {p0_files:?}"
    );
    let stripped_copy = root.join("check_strip.parquet");
    fs::copy(&p0_files[0], &stripped_copy).unwrap();
    let inspect_cols = run_stury(&[
        "--sql",
        &format!("SELECT * FROM '{}' LIMIT 1", stripped_copy.display()),
        "--to",
        "csv",
    ]);
    let header = String::from_utf8(inspect_cols.stdout).unwrap();
    let first_line = header.lines().next().unwrap_or("");
    assert_eq!(
        first_line, "val,tag",
        "partition col must be stripped from data file, got header: {first_line}"
    );

    // Full Hive round-trip via glob!
    let rt_sql = format!(
        "SELECT COUNT(*) AS cnt, SUM(val) AS s FROM '{}/**/*.parquet'",
        pq_out.display()
    );
    let rt = run_stury(&["--sql", &rt_sql, "--to", "json", "-c"]);
    assert!(
        rt.status.success(),
        "{}",
        String::from_utf8_lossy(&rt.stderr)
    );
    let rt_s = String::from_utf8(rt.stdout).unwrap();
    assert!(
        rt_s.contains(&format!("\"cnt\":{expected_cnt}")),
        "expected cnt {expected_cnt}, got: {rt_s}"
    );
    assert!(
        rt_s.contains(&format!("\"s\":{expected_sum}")),
        "expected sum {expected_sum}, got: {rt_s}"
    );

    // Arrow round-trip
    let arr_out = root.join("arr_out");
    let out = run_stury(&[
        "--sql",
        "SELECT part, val FROM _ WHERE part < 5 AND tag != 'pad'",
        "--partition-by",
        "part",
        "--to",
        "arrow",
        "-o",
        &arr_out.to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let arr_rt = run_stury(&[
        "--sql",
        &format!(
            "SELECT COUNT(*) AS cnt FROM '{}/**/*.arrow'",
            arr_out.display()
        ),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        arr_rt.status.success(),
        "{}",
        String::from_utf8_lossy(&arr_rt.stderr)
    );
    assert!(
        String::from_utf8(arr_rt.stdout)
            .unwrap()
            .contains("\"cnt\":6")
    );

    // Empty input creates output dir and exits 0 cleanly.
    let empty_out = root.join("empty_out");
    let out = run_stury(&[
        "--sql",
        "SELECT part, val FROM _ WHERE part = -999",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        &empty_out.to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(empty_out.is_dir());

    // CLI validation rejects incompatible formats and missing/stdout -o with exit 2.
    let bad_fmt = run_stury(&[
        "--sql",
        "SELECT part, val FROM _",
        "--partition-by",
        "part",
        "--to",
        "csv",
        "-o",
        &root.join("bad").to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(bad_fmt.status.code(), Some(2));
    let bad_stdout = run_stury(&[
        "--sql",
        "SELECT part, val FROM _",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(bad_stdout.status.code(), Some(2));
    let bad_dash = run_stury(&[
        "--sql",
        "SELECT part, val FROM _",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        "-",
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(bad_dash.status.code(), Some(2));
    let bad_jq = run_stury(&[
        "--jq",
        ".",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        &root.join("bad_jq").to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(bad_jq.status.code(), Some(2));
    let bad_comp = run_stury(&[
        "--sql",
        "SELECT part, val FROM _",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "--compress",
        "gzip",
        "-o",
        &root.join("bad_comp").to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(bad_comp.status.code(), Some(2));

    // `-e` / `--exit-status` returns exit 4 on 0 emitted rows and exit 0 on >0 emitted rows.
    let e_empty = run_stury(&[
        "-e",
        "--sql",
        "SELECT part, val FROM _ WHERE part = -999",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        &root.join("e_empty").to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(
        e_empty.status.code(),
        Some(4),
        "expected exit 4 for -e with 0 rows; stderr: {}",
        String::from_utf8_lossy(&e_empty.stderr)
    );
    let e_nonempty = run_stury(&[
        "-e",
        "--sql",
        "SELECT part, val FROM _ WHERE part = 0 LIMIT 1",
        "--partition-by",
        "part",
        "--to",
        "parquet",
        "-o",
        &root.join("e_nonempty").to_string_lossy(),
        &input_csv.to_string_lossy(),
    ]);
    assert_eq!(
        e_nonempty.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&e_nonempty.stderr)
    );

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn serve_and_mcp_sql_globs_work_and_enforce_jail_and_sensitive_dir_blocks() {
    let ws = mk_tmp("serve_ws");
    let outside = mk_tmp("serve_outside");
    fs::create_dir_all(ws.join("data/year=2024")).unwrap();
    fs::write(ws.join("data/year=2024/a.csv"), "id,v\n1,10\n2,20\n").unwrap();
    fs::create_dir_all(ws.join(".git")).unwrap();
    fs::write(ws.join(".git/secret.csv"), "id,v\n9,99\n").unwrap();
    fs::write(outside.join("escape.csv"), "id,v\n8,88\n").unwrap();

    let run_in_ws = |args: &[&str], stdin_bytes: &[u8]| -> Output {
        let mut child = Command::new(stury_bin())
            .args(args)
            .current_dir(&ws)
            .env_remove("STURY_CONFIG")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn stury");
        child.stdin.take().unwrap().write_all(stdin_bytes).unwrap();
        child.wait_with_output().unwrap()
    };

    // 1. `stury serve --stdio`: valid SQL glob returns rows; `.git`, `.g?t`, and `../` are rejected.
    let outside_name = outside.file_name().unwrap().to_string_lossy();
    let serve_reqs = format!(
        concat!(
            r#"{{"id":1,"op":"query","lang":"sql","filter":"SELECT SUM(v) AS total, year FROM 'data/**/*.csv' GROUP BY year"}}"#,
            "\n",
            r#"{{"id":2,"op":"query","lang":"sql","filter":"SELECT * FROM '.git/*.csv'"}}"#,
            "\n",
            r#"{{"id":3,"op":"query","lang":"sql","filter":"SELECT * FROM '.g?t/*.csv'"}}"#,
            "\n",
            r#"{{"id":4,"op":"query","lang":"sql","filter":"SELECT * FROM '../{out}/*.csv'"}}"#,
            "\n",
        ),
        out = outside_name
    );
    let out = run_in_ws(&["serve", "--stdio"], serve_reqs.as_bytes());
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    let lines: Vec<&str> = stdout.lines().collect();
    assert_eq!(lines.len(), 4, "stdout:\n{stdout}");
    assert!(lines[0].contains("\"ok\":true"), "line0: {}", lines[0]);
    assert!(lines[0].contains("\"total\":30"), "line0: {}", lines[0]);
    assert!(lines[0].contains("\"year\":2024"), "line0: {}", lines[0]);
    for (idx, line) in lines[1..].iter().enumerate() {
        assert!(
            line.contains("\"ok\":false"),
            "expected rejection on req {}: {line}",
            idx + 2
        );
    }
    assert!(lines[1].contains("sensitive"), "line1: {}", lines[1]);
    assert!(lines[2].contains("sensitive"), "line2: {}", lines[2]);
    assert!(lines[3].contains("escapes"), "line3: {}", lines[3]);

    // 2. `stury mcp`: `stury_query` with SQL glob succeeds inside jail and blocks `.git` / `../`.
    let mcp_reqs = format!(
        concat!(
            r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"stury_query","arguments":{{"lang":"sql","filter":"SELECT COUNT(*) AS n FROM 'data/**/*.csv'"}}}}}}"#,
            "\n",
            r#"{{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{"name":"stury_query","arguments":{{"lang":"sql","filter":"SELECT * FROM '.git/secret.csv'"}}}}}}"#,
            "\n",
            r#"{{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{"name":"stury_query","arguments":{{"lang":"sql","filter":"SELECT * FROM '../{out}/*.csv'"}}}}}}"#,
            "\n",
        ),
        out = outside_name
    );
    let mcp_out = run_in_ws(&["mcp"], mcp_reqs.as_bytes());
    assert!(
        mcp_out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&mcp_out.stderr)
    );
    let mcp_stdout = String::from_utf8(mcp_out.stdout).unwrap();
    let ml: Vec<&str> = mcp_stdout.lines().collect();
    assert_eq!(ml.len(), 3, "mcp stdout:\n{mcp_stdout}");
    assert!(ml[0].contains("\"isError\":false"), "ml0: {}", ml[0]);
    assert!(ml[0].contains("\\\"n\\\":2"), "ml0: {}", ml[0]);
    assert!(
        ml[1].contains("\"error\"") && ml[1].contains("-32602"),
        "ml1: {}",
        ml[1]
    );
    assert!(ml[1].contains("sensitive"), "ml1: {}", ml[1]);
    assert!(
        ml[2].contains("\"error\"") && ml[2].contains("-32602"),
        "ml2: {}",
        ml[2]
    );
    assert!(ml[2].contains("escapes"), "ml2: {}", ml[2]);

    let _ = fs::remove_dir_all(&ws);
    let _ = fs::remove_dir_all(&outside);
}

#[test]
fn glob_supports_sty_format_and_literal_dash_filename() {
    let root = mk_tmp("sty_dash");
    // Build a `.sty` file inside a Hive partition dir and query via glob.
    let src_csv = root.join("src.csv");
    fs::write(&src_csv, "id,v\n1,100\n2,200\n").unwrap();
    let sty_path = root.join("sty/part=7/data.sty");
    fs::create_dir_all(sty_path.parent().unwrap()).unwrap();
    let mk_sty = run_stury(&[
        "fmt",
        "--to",
        "sty",
        "-o",
        &sty_path.to_string_lossy(),
        &src_csv.to_string_lossy(),
    ]);
    assert!(
        mk_sty.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&mk_sty.stderr)
    );
    let sty_q = run_stury(&[
        "--sql",
        &format!(
            "SELECT SUM(v) AS s, part FROM '{}/sty/**/*.sty' GROUP BY part",
            root.display()
        ),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        sty_q.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&sty_q.stderr)
    );
    let sty_s = String::from_utf8(sty_q.stdout).unwrap();
    assert!(sty_s.contains("\"s\":300"), "got: {sty_s}");
    assert!(sty_s.contains("\"part\":7"), "got: {sty_s}");

    // Literal file named `-` must be read as `./-`, never stdin.
    let dash_dir = root.join("dash");
    fs::create_dir_all(&dash_dir).unwrap();
    fs::write(dash_dir.join("-"), "id,v\n5,55\n").unwrap();
    let dash_out = Command::new(stury_bin())
        .args([
            "--from",
            "csv",
            "--sql",
            "SELECT id, v FROM '-'",
            "--to",
            "json",
            "-c",
        ])
        .current_dir(&dash_dir)
        .stdin(Stdio::null())
        .output()
        .expect("run stury on literal '-'");
    assert!(
        dash_out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&dash_out.stderr)
    );
    let dash_s = String::from_utf8(dash_out.stdout).unwrap();
    assert!(dash_s.contains("\"id\":5"), "got: {dash_s}");
    assert!(dash_s.contains("\"v\":55"), "got: {dash_s}");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn phase5_cross_feature_cte_asof_range_aggs_and_hive_partition() {
    use stury::model::columnar::LogicalType;

    // 1. Multi-ref CTE feeding ASOF JOIN + STRING_AGG + MEDIAN.
    let trades_schema = stury::lang::sql::TableSchema::from_pairs([
        ("sym", LogicalType::Utf8),
        ("ts", LogicalType::Int64),
        ("px", LogicalType::Float64),
    ]);
    let trades_rows = vec![
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(10),
            ScalarValue::Float64(100.0),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(20),
            ScalarValue::Float64(110.0),
        ],
        vec![
            ScalarValue::Utf8("B".into()),
            ScalarValue::Int64(15),
            ScalarValue::Float64(200.0),
        ],
    ];
    let quotes_schema = stury::lang::sql::TableSchema::from_pairs([
        ("sym", LogicalType::Utf8),
        ("ts", LogicalType::Int64),
        ("tag", LogicalType::Utf8),
    ]);
    let quotes_rows = vec![
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(5),
            ScalarValue::Utf8("q1".into()),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(18),
            ScalarValue::Utf8("q2".into()),
        ],
        vec![
            ScalarValue::Utf8("B".into()),
            ScalarValue::Int64(12),
            ScalarValue::Utf8("q3".into()),
        ],
    ];
    let eng = QueryEngine::new()
        .with_table(
            "trades",
            Arc::new(BatchTableSource::from_rows(trades_schema, &trades_rows).unwrap()),
        )
        .with_table(
            "quotes",
            Arc::new(BatchTableSource::from_rows(quotes_schema, &quotes_rows).unwrap()),
        );
    let r1 = eng
        .query_sql_serial(
            "WITH base AS (SELECT sym, ts, px FROM trades) \
             SELECT b1.sym, STRING_AGG(q.tag, ',') AS tags, MEDIAN(b1.px) AS med_px, \
                    (SELECT COUNT(*) FROM base b2) AS total_trades \
             FROM base b1 ASOF LEFT JOIN quotes q ON b1.sym = q.sym AND b1.ts >= q.ts \
             GROUP BY b1.sym ORDER BY b1.sym",
        )
        .unwrap();
    assert_eq!(
        r1.rows(),
        vec![
            vec![
                ScalarValue::Utf8("A".into()),
                ScalarValue::Utf8("q1,q2".into()),
                ScalarValue::Float64(105.0),
                ScalarValue::Int64(3),
            ],
            vec![
                ScalarValue::Utf8("B".into()),
                ScalarValue::Utf8("q3".into()),
                ScalarValue::Float64(200.0),
                ScalarValue::Int64(3),
            ],
        ]
    );

    // 2. generate_series joined via BETWEEN range join + ORDER BY ALL.
    let win_schema = stury::lang::sql::TableSchema::from_pairs([
        ("label", LogicalType::Utf8),
        ("lo", LogicalType::Int64),
        ("hi", LogicalType::Int64),
    ]);
    let win_rows = vec![
        vec![
            ScalarValue::Utf8("low".into()),
            ScalarValue::Int64(1),
            ScalarValue::Int64(2),
        ],
        vec![
            ScalarValue::Utf8("high".into()),
            ScalarValue::Int64(4),
            ScalarValue::Int64(5),
        ],
    ];
    let eng2 = QueryEngine::new().with_table(
        "wins",
        Arc::new(BatchTableSource::from_rows(win_schema, &win_rows).unwrap()),
    );
    let r2 = eng2
        .query_sql_serial(
            "SELECT g.x, w.label FROM generate_series(1, 5) AS g(x) \
             INNER JOIN wins w ON g.x BETWEEN w.lo AND w.hi \
             ORDER BY ALL DESC",
        )
        .unwrap();
    assert_eq!(
        r2.rows(),
        vec![
            vec![ScalarValue::Int64(5), ScalarValue::Utf8("high".into())],
            vec![ScalarValue::Int64(4), ScalarValue::Utf8("high".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Utf8("low".into())],
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("low".into())],
        ]
    );

    // 3. Offline Hive-pruned glob inside CTE + UNION BY NAME + STDDEV_SAMP/ARG_MAX -> --partition-by.
    let root = mk_tmp("p5_xfeat");
    fs::create_dir_all(root.join("in/yr=2024")).unwrap();
    fs::create_dir_all(root.join("in/yr=2025")).unwrap();
    fs::write(
        root.join("in/yr=2024/a.csv"),
        "id,val,tag\n1,10,old\n2,20,old2\n",
    )
    .unwrap();
    fs::write(
        root.join("in/yr=2025/b.csv"),
        "id,val,tag\n3,10,x\n4,30,peak\n",
    )
    .unwrap();
    let out_dir = root.join("out_part");
    let sql = format!(
        "WITH d AS (SELECT id, val, tag, yr FROM '{}/in/**/*.csv' WHERE yr = 2025) \
         SELECT yr, CAST(STDDEV_SAMP(val) AS BIGINT) AS sd, ARG_MAX(tag, val) AS top_tag \
         FROM d GROUP BY yr \
         UNION ALL BY NAME \
         SELECT 2025 AS yr, 0 AS extra_only",
        root.display()
    );
    let out = run_stury(&[
        "--sql",
        &sql,
        "--partition-by",
        "yr",
        "--to",
        "parquet",
        "-o",
        out_dir.to_str().unwrap(),
    ]);
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let verify = run_stury(&[
        "--sql",
        &format!(
            "SELECT yr, sd, top_tag, extra_only FROM '{}/**/*.parquet' ORDER BY extra_only NULLS FIRST",
            out_dir.display()
        ),
        "--to",
        "json",
        "-c",
    ]);
    assert!(
        verify.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&verify.stderr)
    );
    let vs = String::from_utf8(verify.stdout).unwrap();
    assert!(vs.contains("\"top_tag\":\"peak\""), "got: {vs}");
    assert!(vs.contains("\"extra_only\":0"), "got: {vs}");

    let _ = fs::remove_dir_all(&root);
}
