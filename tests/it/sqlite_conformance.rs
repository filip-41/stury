//! End-to-end integration tests for the pure-Rust read-only SQLite 3 format reader.

use std::process::Command;
use std::sync::Arc;

use stury::formats::sqlite::{
    SqliteEncoding, SqliteReader, SqliteValue, parse_sqlite_tape, read_sqlite_batches,
    validate_sqlite_bytes, wal_companion_warning,
};
use stury::host::{NeverCancel, OwnedReadAt};
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::ops::query::{CsvTableSource, QueryEngine, SqliteTableSource, TableSource};

fn run_py_sqlite(script: &str) -> Vec<u8> {
    let out = Command::new("python3")
        .args(["-c", script])
        .output()
        .expect("python3 sqlite3 required");
    assert!(
        out.status.success(),
        "python3 sqlite3 script failed:\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
    out.stdout
}

struct TempDirGuard(std::path::PathBuf);

impl TempDirGuard {
    fn new(tag: &str) -> Self {
        let mut dir = std::env::temp_dir();
        dir.push(format!("stury_{tag}_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self) -> &std::path::Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn reads_real_sqlite_multitable_without_rowid_and_overflow() {
    let bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, score REAL, raw BLOB, flag INT, note TEXT)")
con.execute("INSERT INTO users VALUES (10, 'alice', 9.5, X'CAFEBABE', 0, NULL)")
con.execute("INSERT INTO users VALUES (20, 'bob', 1.25, X'01', 1, ?)", ("x" * 16000,))
con.execute("CREATE TABLE kv (a TEXT, b INT, c TEXT, d REAL, PRIMARY KEY (c, a)) WITHOUT ROWID")
for i in range(40):
    con.execute("INSERT INTO kv VALUES (?, ?, ?, ?)", (f"a{i:02d}", i, f"pk{i:02d}", i * 0.5))
con.execute("CREATE INDEX idx_users_name ON users(name)")
con.execute("CREATE TABLE mixed (v INT)")
con.execute("INSERT INTO mixed VALUES (42), ('text'), (3.5), (X'ABCD'), (NULL)")
sys.stdout.buffer.write(con.serialize())
"#,
    );

    let db = SqliteReader::open(OwnedReadAt::from_vec(bytes.clone())).unwrap();
    assert_eq!(db.header().page_size, 512);
    assert_eq!(db.header().text_encoding, SqliteEncoding::Utf8);
    assert!(db.tables().iter().any(|t| t.name == "users"));
    assert!(
        db.tables()
            .iter()
            .any(|t| t.name == "kv" && t.without_rowid)
    );
    assert!(db.indexes().iter().any(|i| i.name == "idx_users_name"));

    let users = db.find_table("users").unwrap();
    let mut urows = Vec::new();
    db.scan_table(users, None, None, &NeverCancel, |r| {
        urows.push(r);
        Ok(true)
    })
    .unwrap();
    assert_eq!(urows.len(), 2);
    assert_eq!(urows[0][0], SqliteValue::Integer(10));
    assert_eq!(urows[0][1], SqliteValue::Text("alice".into()));
    assert_eq!(urows[0][2], SqliteValue::Float(9.5));
    assert_eq!(urows[0][3], SqliteValue::Blob(vec![0xCA, 0xFE, 0xBA, 0xBE]));
    assert_eq!(urows[0][4], SqliteValue::Integer(0));
    assert_eq!(urows[0][5], SqliteValue::Null);
    assert_eq!(urows[1][0], SqliteValue::Integer(20));
    assert_eq!(urows[1][4], SqliteValue::Integer(1));
    assert_eq!(urows[1][5], SqliteValue::Text("x".repeat(16_000)));

    let kv = db.find_table("kv").unwrap();
    let mut krows = Vec::new();
    db.scan_table(kv, None, None, &NeverCancel, |r| {
        krows.push(r);
        Ok(true)
    })
    .unwrap();
    assert_eq!(krows.len(), 40);
    assert_eq!(krows[0][0], SqliteValue::Text("a00".into()));
    assert_eq!(krows[0][1], SqliteValue::Integer(0));
    assert_eq!(krows[0][2], SqliteValue::Text("pk00".into()));
    assert_eq!(krows[39][1], SqliteValue::Integer(39));

    let mut proj = Vec::new();
    db.scan_table(kv, Some(&[2, 1]), Some(2), &NeverCancel, |r| {
        proj.push(r);
        Ok(true)
    })
    .unwrap();
    assert_eq!(
        proj,
        vec![
            vec![SqliteValue::Text("pk00".into()), SqliteValue::Integer(0)],
            vec![SqliteValue::Text("pk01".into()), SqliteValue::Integer(1)],
        ]
    );

    let (names, schema, batches) = read_sqlite_batches(
        Arc::new(OwnedReadAt::from_vec(bytes.clone())),
        Some("mixed"),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(names, vec!["v"]);
    assert_eq!(schema, vec![LogicalType::Variant]);
    assert_eq!(batches[0].len(), 5);

    validate_sqlite_bytes(&bytes, None, &NeverCancel).unwrap();
    assert!(
        !parse_sqlite_tape(&bytes, None, &NeverCancel)
            .unwrap()
            .nodes()
            .is_empty()
    );
    assert!(
        !parse_sqlite_tape(&bytes, Some("users"), &NeverCancel)
            .unwrap()
            .nodes()
            .is_empty()
    );
}

#[test]
fn reads_utf16le_and_utf16be_databases() {
    for (pragma, expected_enc) in [
        ("UTF-16le", SqliteEncoding::Utf16Le),
        ("UTF-16be", SqliteEncoding::Utf16Be),
    ] {
        let script = format!(
            r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA encoding = '{pragma}'")
con.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT)")
con.execute("INSERT INTO t VALUES (1, 'caf\u00e9 \U0001f600 \u65e5\u672c\u8a9e')")
sys.stdout.buffer.write(con.serialize())
"#
        );
        let bytes = run_py_sqlite(&script);
        let db = SqliteReader::open(OwnedReadAt::from_vec(bytes)).unwrap();
        assert_eq!(db.header().text_encoding, expected_enc);
        let t = db.find_table("t").unwrap();
        let mut rows = Vec::new();
        db.scan_table(t, None, None, &NeverCancel, |r| {
            rows.push(r);
            Ok(true)
        })
        .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0][0], SqliteValue::Integer(1));
        assert_eq!(
            rows[0][1],
            SqliteValue::Text("caf\u{00E9} \u{1F600} \u{65E5}\u{672C}\u{8A9E}".into())
        );
    }
}

#[test]
fn detects_wal_mode_header_flag() {
    let dir = TempDirGuard::new("wal_test");
    let db_path = dir.path().join("test.sqlite");
    let script = format!(
        r#"
import sqlite3
con = sqlite3.connect({:?})
con.execute("PRAGMA journal_mode = WAL")
con.execute("CREATE TABLE t (x INT)")
con.execute("INSERT INTO t VALUES (1)")
con.commit()
con.close()
"#,
        db_path.to_str().unwrap()
    );
    let _ = run_py_sqlite(&script);
    let bytes = std::fs::read(&db_path).unwrap();

    let db = SqliteReader::open(OwnedReadAt::from_vec(bytes)).unwrap();
    assert!(db.header().is_wal_mode);
    let msg = wal_companion_warning("test.sqlite");
    assert!(msg.contains("test.sqlite-wal"));
}

#[test]
fn sqlite_sql_group_by_cross_format_join_and_cross_batch_drift() {
    let db_bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INT, amount INT)")
con.executemany("INSERT INTO orders VALUES (?, ?, ?)", [
    (1, 10, 100),
    (2, 10, 50),
    (3, 20, 200),
    (4, 20, 25),
])
con.execute("CREATE TABLE drift (id INTEGER PRIMARY KEY, val INT)")
for i in range(2050):
    con.execute("INSERT INTO drift VALUES (?, ?)", (i, i if i < 2049 else "late_text"))
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let orders = Arc::new(
        SqliteTableSource::from_bytes_with_table(db_bytes.clone(), Some("orders")).unwrap(),
    );
    let users =
        Arc::new(CsvTableSource::from_bytes(b"id,name\n10,alice\n20,bob\n".to_vec()).unwrap());
    let eng = QueryEngine::new()
        .with_table("orders", orders)
        .with_table("users", users);
    let res = eng
        .query_sql_serial(
            "SELECT u.name, SUM(o.amount) AS total FROM orders o JOIN users u ON o.user_id = u.id GROUP BY u.name ORDER BY u.name",
        )
        .unwrap();
    let rows = res.rows();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0][0], ScalarValue::Utf8("alice".into()));
    assert_eq!(rows[0][1], ScalarValue::Float64(150.0));
    assert_eq!(rows[1][0], ScalarValue::Utf8("bob".into()));
    assert_eq!(rows[1][1], ScalarValue::Float64(225.0));

    // Cross-batch drift: rows 0..2049 are Int64, row 2049 is "late_text".
    // Verify ORDER BY id preserves "late_text" instead of silently coercing it to 0.
    let drift = Arc::new(
        SqliteTableSource::from_bytes_with_table(db_bytes.clone(), Some("drift")).unwrap(),
    );
    let eng2 = QueryEngine::new().with_primary(drift);
    let r2 = eng2
        .query_sql_serial("SELECT id, val FROM _ ORDER BY id")
        .unwrap();
    let r2_rows = r2.rows();
    assert_eq!(r2_rows.len(), 2050);
    assert_eq!(r2_rows[0][0], ScalarValue::Int64(0));
    assert_eq!(r2_rows[0][1], ScalarValue::Int64(0));
    assert_eq!(r2_rows[2049][0], ScalarValue::Int64(2049));
    assert_eq!(r2_rows[2049][1], ScalarValue::Utf8("late_text".into()));

    // Verify GROUP BY across the drift boundary preserves both numeric and text groups.
    let drift_gb =
        Arc::new(SqliteTableSource::from_bytes_with_table(db_bytes, Some("drift")).unwrap());
    let eng3 = QueryEngine::new().with_primary(drift_gb);
    let r3 = eng3
        .query_sql_serial("SELECT val, COUNT(*) AS n FROM _ GROUP BY val")
        .unwrap();
    let r3_rows = r3.rows();
    assert_eq!(r3_rows.len(), 2050);
    assert!(
        r3_rows
            .iter()
            .any(|r| r[0] == ScalarValue::Utf8("late_text".into())
                && r[1] == ScalarValue::Int64(1))
    );
}

#[test]
fn handles_virtual_generated_columns_and_alter_table_defaults() {
    let db_bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("CREATE TABLE gen (a INT, b INT GENERATED ALWAYS AS (a * 2) VIRTUAL, c TEXT, d INT AS (a + 10) STORED)")
con.execute("INSERT INTO gen (a, c) VALUES (7, 'hello')")
con.execute("CREATE TABLE alt (id INTEGER PRIMARY KEY, x INT)")
con.execute("INSERT INTO alt VALUES (1, 100)")
con.execute("ALTER TABLE alt ADD COLUMN neg INT DEFAULT (-1)")
con.execute("ALTER TABLE alt ADD COLUMN tag TEXT DEFAULT ('ok')")
con.execute("ALTER TABLE alt ADD COLUMN raw BLOB DEFAULT X'CAFE'")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let db = SqliteReader::open(OwnedReadAt::from_vec(db_bytes)).unwrap();

    let gen_tbl = db.find_table("gen").unwrap();
    let mut grows = Vec::new();
    db.scan_table(gen_tbl, None, None, &NeverCancel, |r| {
        grows.push(r);
        Ok(true)
    })
    .unwrap();
    assert_eq!(grows.len(), 1);
    assert_eq!(grows[0][0], SqliteValue::Integer(7));
    assert_eq!(grows[0][1], SqliteValue::Null); // virtual generated excluded from record
    assert_eq!(grows[0][2], SqliteValue::Text("hello".into())); // NOT shifted!
    assert_eq!(grows[0][3], SqliteValue::Integer(17)); // STORED column intact!

    let alt = db.find_table("alt").unwrap();
    let mut arows = Vec::new();
    db.scan_table(alt, None, None, &NeverCancel, |r| {
        arows.push(r);
        Ok(true)
    })
    .unwrap();
    assert_eq!(
        arows[0],
        vec![
            SqliteValue::Integer(1),
            SqliteValue::Integer(100),
            SqliteValue::Integer(-1),
            SqliteValue::Text("ok".into()),
            SqliteValue::Blob(vec![0xCA, 0xFE]),
        ]
    );
}

#[test]
fn rejects_corrupt_rootpage_duplicate_roots_and_truncated_record_body() {
    let db_bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("CREATE TABLE t1 (a INT)")
con.execute("CREATE TABLE t2 (b INT)")
con.execute("INSERT INTO t1 VALUES (1)")
con.execute("INSERT INTO t2 VALUES (2)")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    // Corrupt t2's rootpage (integer 3) in sqlite_schema (page 1) to duplicate t1's rootpage (2).
    let mut dup = db_bytes.clone();
    // Both sqlite_schema cells are on page 1 after offset 108. Locate 't2' record's rootpage byte 3.
    let t2_pos = dup[100..512]
        .windows(b"TABLE t2".len())
        .position(|w| w == b"TABLE t2")
        .expect("t2 DDL present")
        + 100;
    // Just before "CREATE TABLE t2" is the single-byte integer rootpage (3).
    let rp_pos = dup[100..t2_pos]
        .iter()
        .rposition(|&b| b == 3)
        .expect("rootpage 3 present")
        + 100;
    dup[rp_pos] = 2; // duplicate root_page = 2
    assert!(validate_sqlite_bytes(&dup, None, &NeverCancel).is_err());

    // Corrupt rootpage to out-of-range (99 > max_pages).
    let mut oob_rp = db_bytes.clone();
    oob_rp[rp_pos] = 99;
    assert!(validate_sqlite_bytes(&oob_rp, None, &NeverCancel).is_err());

    // Negative rootpage rejected via schema parser check.
    let mut neg_rp = db_bytes.clone();
    neg_rp[rp_pos] = 0xFF; // i8 = -1
    assert!(validate_sqlite_bytes(&neg_rp, None, &NeverCancel).is_err());

    // Truncated record body on page 2 (change serial type of int 1 from 9 to 6 = 8-byte int).
    let mut trunc = db_bytes;
    let cell_off = u16::from_be_bytes([trunc[512 + 8], trunc[512 + 9]]) as usize;
    trunc[512 + cell_off + 3] = 6; // hdr=2, st=6 (needs 8 bytes, body has 0)
    assert!(validate_sqlite_bytes(&trunc, None, &NeverCancel).is_err());
}

#[test]
fn streams_via_file_read_at_and_promotes_multibatch_and_duplicate_projections() {
    let dir = TempDirGuard::new("sqlite_file_it");
    let db_path = dir.path().join("app.sqlite");
    let script = format!(
        r#"
import sqlite3
con = sqlite3.connect({:?})
con.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
con.executemany("INSERT INTO users VALUES (?, ?)", [(1, "alice"), (2, "bob")])
con.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INT, amt INT)")
con.executemany("INSERT INTO orders VALUES (?, ?, ?)", [(10, 1, 50), (11, 2, 75)])
con.execute("CREATE TABLE drift (id INTEGER PRIMARY KEY, val)")
for i in range(2050):
    if i == 2048:
        con.execute("INSERT INTO drift VALUES (?, ?)", (i, (1 << 53) + 1))
    elif i == 2049:
        con.execute("INSERT INTO drift VALUES (?, ?)", (i, "late_text"))
    else:
        con.execute("INSERT INTO drift VALUES (?, ?)", (i, i))
con.commit()
con.close()
"#,
        db_path.to_str().unwrap()
    );
    let _ = run_py_sqlite(&script);

    // Direct FileReadAt streaming without loading the whole file into a Vec.
    let fra = Arc::new(stury::host::FileReadAt::open(&db_path).unwrap());
    let src = Arc::new(SqliteTableSource::from_read_at_with_table(fra, Some("users")).unwrap());
    let eng = QueryEngine::new().with_primary(src);
    let res = eng
        .query_sql_serial("SELECT name FROM _ ORDER BY id")
        .unwrap();
    assert_eq!(res.rows().len(), 2);
    assert_eq!(res.rows()[0][0], ScalarValue::Utf8("alice".into()));

    // Duplicate projected columns (including repeated rowid-alias column).
    let fra_dup = Arc::new(stury::host::FileReadAt::open(&db_path).unwrap());
    let db_dup = SqliteReader::open(fra_dup).unwrap();
    let users = db_dup.find_table("users").unwrap();
    let mut dup_rows = Vec::new();
    db_dup
        .scan_table(users, Some(&[0, 1, 0]), Some(1), &NeverCancel, |r| {
            dup_rows.push(r);
            Ok(true)
        })
        .unwrap();
    assert_eq!(
        dup_rows,
        vec![vec![
            SqliteValue::Integer(1),
            SqliteValue::Text("alice".into()),
            SqliteValue::Integer(1),
        ]]
    );

    // Out-of-bounds projection returns EngineError::ColumnOutOfBounds.
    let fra2 = Arc::new(stury::host::FileReadAt::open(&db_path).unwrap());
    let src2 = SqliteTableSource::from_read_at_with_table(fra2, Some("users")).unwrap();
    let err = src2
        .open_source(
            Some(&[99]),
            &[],
            None,
            None,
            &stury::host::InlineExecutor,
            &NeverCancel,
        )
        .err()
        .expect("OOB projection must fail");
    assert!(matches!(
        err,
        stury::engine::EngineError::ColumnOutOfBounds { index: 99, .. }
    ));

    // >2,048-row multi-batch read_sqlite_batches promotes EVERY batch to unified schema.
    let raw = std::fs::read(&db_path).unwrap();
    let (_, schema, batches) = read_sqlite_batches(
        Arc::new(OwnedReadAt::from_vec(raw)),
        Some("drift"),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(batches.len(), 2);
    assert_eq!(schema[1], LogicalType::Variant);
    for b in &batches {
        for (ci, col) in b.columns.iter().enumerate() {
            assert_eq!(col.logical_type, schema[ci]);
        }
    }
    assert_eq!(
        batches[1].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64((1i64 << 53) + 1)
    );
    assert_eq!(
        batches[1].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Utf8("late_text".into())
    );
}

#[test]
fn rejects_cross_table_shared_overflow_page_in_validate() {
    let mut db = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("CREATE TABLE t1 (s TEXT)")
con.execute("CREATE TABLE t2 (s TEXT)")
con.execute("INSERT INTO t1 VALUES (?)", ("a" * 900,))
con.execute("INSERT INTO t2 VALUES (?)", ("b" * 900,))
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let p2 = 512usize;
    let p3 = 1024usize;
    let c2_off = u16::from_be_bytes([db[p2 + 8], db[p2 + 9]]) as usize;
    let c3_off = u16::from_be_bytes([db[p3 + 8], db[p3 + 9]]) as usize;
    // For P=903 (hdr 3 + 900), U=512: M=39, K=39+((903-39)%508)=39+356=395 <= 477 -> local=395.
    let ovf_ptr_t1 = p2 + c2_off + 3 + 395;
    let ovf_ptr_t2 = p3 + c3_off + 3 + 395;
    let t1_ovf = u32::from_be_bytes(db[ovf_ptr_t1..ovf_ptr_t1 + 4].try_into().unwrap());
    assert!(t1_ovf >= 4, "expected overflow page >= 4, got {t1_ovf}");
    db[ovf_ptr_t2..ovf_ptr_t2 + 4].copy_from_slice(&t1_ovf.to_be_bytes());
    let err = validate_sqlite_bytes(&db, None, &NeverCancel)
        .expect_err("cross-table shared overflow page must error");
    assert!(
        format!("{err}").contains("shared"),
        "expected shared overflow error, got: {err}"
    );
}

#[cfg(feature = "cli")]
#[test]
fn cli_sqlite_join_sheet_from_csv_and_wal_warning() {
    let dir = TempDirGuard::new("sqlite_cli_bin");
    let db_path = dir.path().join("shop.sqlite");
    let script = format!(
        r#"
import sqlite3
con = sqlite3.connect({:?})
con.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
con.executemany("INSERT INTO users VALUES (?, ?)", [(1, "alice"), (2, "bob")])
con.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INT, total INT)")
con.executemany("INSERT INTO orders VALUES (?, ?, ?)", [(10, 1, 50), (11, 2, 75)])
con.commit()
con.close()
"#,
        db_path.to_str().unwrap()
    );
    let _ = run_py_sqlite(&script);
    let bin = env!("CARGO_BIN_EXE_stury");
    let db_s = db_path.to_str().unwrap();

    let join = Command::new(bin)
        .args([
            "--sql",
            "SELECT u.name, o.total FROM users u JOIN orders o ON u.id = o.user_id ORDER BY u.name",
            db_s,
        ])
        .output()
        .unwrap();
    assert!(
        join.status.success(),
        "{}",
        String::from_utf8_lossy(&join.stderr)
    );
    let jout = String::from_utf8_lossy(&join.stdout);
    assert!(jout.contains("alice") && jout.contains("50") && jout.contains("bob"));

    let sheet = Command::new(bin)
        .args([
            "--sql",
            "SELECT name FROM _ ORDER BY id",
            "--sheet",
            "users",
            db_s,
        ])
        .output()
        .unwrap();
    assert!(
        sheet.status.success(),
        "{}",
        String::from_utf8_lossy(&sheet.stderr)
    );
    let sout = String::from_utf8_lossy(&sheet.stdout);
    assert!(sout.contains("alice") && sout.contains("bob"));

    let from_csv = Command::new(bin)
        .args(["--from", "csv", "--sql", "SELECT * FROM users", db_s])
        .output()
        .unwrap();
    assert!(
        !from_csv.status.success(),
        "--from csv must ignore SQLite tables"
    );

    std::fs::write(format!("{db_s}-wal"), b"wal-data").unwrap();
    let wal = Command::new(bin).args(["validate", db_s]).output().unwrap();
    assert!(wal.status.success());
    let werr = String::from_utf8_lossy(&wal.stderr);
    assert!(
        werr.contains("-wal") && werr.contains(&format!("'{db_s}'")),
        "got: {werr}"
    );
}

#[test]
fn rejects_corrupt_record_serial_types_and_utf16_surrogates() {
    let db_bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("PRAGMA encoding = 'UTF-16le'")
con.execute("CREATE TABLE t (s TEXT)")
con.execute("INSERT INTO t VALUES ('ab')")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    // Find 'a\0b\0' inside page 2 and corrupt first code unit into an unpaired high surrogate 0xD800.
    let mut bad_utf16 = db_bytes.clone();
    let needle = [b'a', 0, b'b', 0];
    let pos = 512
        + bad_utf16[512..]
            .windows(4)
            .position(|w| w == needle)
            .expect("needle present");
    bad_utf16[pos] = 0x00;
    bad_utf16[pos + 1] = 0xD8;
    assert!(validate_sqlite_bytes(&bad_utf16, None, &NeverCancel).is_err());

    // Change serial type of 'ab' (4*2+13 = 21 = 0x15) to reserved serial type 10.
    let mut bad_st = db_bytes;
    assert_eq!(bad_st[pos - 1], 21);
    bad_st[pos - 1] = 10;
    assert!(validate_sqlite_bytes(&bad_st, None, &NeverCancel).is_err());
}

#[test]
fn rejects_overlapping_and_duplicate_cell_spans_and_trailing_overflow_ptr() {
    // Craft a 64 KiB single-page DB where two cell pointers alias the exact same cell span.
    let ps = 65_536usize;
    let mut db = vec![0u8; ps];
    db[..16].copy_from_slice(stury::formats::sqlite::SQLITE_MAGIC);
    db[16..18].copy_from_slice(&1u16.to_be_bytes()); // 65536
    db[18] = 1;
    db[19] = 1;
    db[21] = 64;
    db[22] = 32;
    db[23] = 32;
    db[28..32].copy_from_slice(&1u32.to_be_bytes());
    db[44..48].copy_from_slice(&4u32.to_be_bytes());
    db[56..60].copy_from_slice(&1u32.to_be_bytes());
    db[100] = stury::formats::sqlite::btree::PAGE_LEAF_TABLE;
    db[103..105].copy_from_slice(&2u16.to_be_bytes()); // 2 cells
    let cell_off = 65_520u16;
    db[105..107].copy_from_slice(&cell_off.to_be_bytes());
    db[108..110].copy_from_slice(&cell_off.to_be_bytes());
    db[110..112].copy_from_slice(&cell_off.to_be_bytes()); // duplicate!
    let c = cell_off as usize;
    db[c] = 3; // payload_len
    db[c + 1] = 1; // rowid
    db[c + 2] = 2; // hdr len
    db[c + 3] = 9; // st=9 (int 1)
    let err = SqliteReader::open(OwnedReadAt::from_vec(db.clone()))
        .err()
        .expect("duplicate cell pointer bomb must fail");
    assert!(
        format!("{err}").contains("overlapping") || format!("{err}").contains("duplicate"),
        "unexpected error: {err}"
    );

    // Partial overlap between two distinct cell spans.
    let c2 = cell_off as usize + 2;
    db[110..112].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[c2] = 3;
    db[c2 + 1] = 2;
    db[c2 + 2] = 2;
    db[c2 + 3] = 9;
    let err2 = SqliteReader::open(OwnedReadAt::from_vec(db))
        .err()
        .expect("overlapping cell spans must fail");
    assert!(format!("{err2}").contains("overlapping"), "got: {err2}");

    // Trailing non-zero overflow next pointer rejected.
    let mut ovf = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("CREATE TABLE t (s TEXT)")
con.execute("INSERT INTO t VALUES (?)", ("z" * 900,))
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let c_off = u16::from_be_bytes([ovf[512 + 8], ovf[512 + 9]]) as usize;
    let ovf_ptr_off = 512 + c_off + 3 + 395;
    let last_ovf = u32::from_be_bytes(ovf[ovf_ptr_off..ovf_ptr_off + 4].try_into().unwrap());
    let base = (last_ovf as usize - 1) * 512;
    assert_eq!(
        u32::from_be_bytes(ovf[base..base + 4].try_into().unwrap()),
        0
    );
    ovf[base..base + 4].copy_from_slice(&999u32.to_be_bytes());
    let err3 = validate_sqlite_bytes(&ovf, None, &NeverCancel)
        .expect_err("trailing non-zero overflow pointer must fail");
    assert!(format!("{err3}").contains("trailing"), "got: {err3}");
}

#[test]
fn handles_pk_desc_reserved_space_64k_pages_strict_real_fts5_and_freelist() {
    let bytes = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 65536")
con.execute("CREATE TABLE t_tbl_desc (id INTEGER, v TEXT, PRIMARY KEY (id DESC))")
con.execute("INSERT INTO t_tbl_desc VALUES (10, 'ten'), (20, 'twenty')")
con.execute("CREATE TABLE t_col_desc (id INTEGER PRIMARY KEY DESC, v TEXT)")
con.execute("INSERT INTO t_col_desc VALUES (10, 'ten'), (20, 'twenty')")
con.execute("CREATE TABLE s_real (id INTEGER PRIMARY KEY, r REAL) STRICT")
con.execute("INSERT INTO s_real VALUES (1, 1), (2, 1.0), (3, 1.5)")
con.execute("CREATE TABLE n_real (id INTEGER PRIMARY KEY, r REAL)")
con.execute("INSERT INTO n_real VALUES (1, 1), (2, 1.0), (3, 1.5)")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let db = SqliteReader::open(OwnedReadAt::from_vec(bytes.clone())).unwrap();
    assert_eq!(db.header().page_size, 65_536);
    assert!(db.find_table("t_tbl_desc").unwrap().columns[0].is_rowid_alias);
    assert!(!db.find_table("t_col_desc").unwrap().columns[0].is_rowid_alias);
    validate_sqlite_bytes(&bytes, None, &NeverCancel).unwrap();

    // Non-strict REAL and STRICT REAL emit Float64 consistently across tape, cursor, and SQL.
    for tbl_name in ["s_real", "n_real"] {
        let tbl = db.find_table(tbl_name).unwrap();
        let mut rows = Vec::new();
        db.scan_table(tbl, None, None, &NeverCancel, |r| {
            rows.push(r);
            Ok(true)
        })
        .unwrap();
        assert_eq!(rows[0][1], SqliteValue::Float(1.0), "{tbl_name} row 0");
        assert_eq!(rows[1][1], SqliteValue::Float(1.0), "{tbl_name} row 1");
        assert_eq!(rows[2][1], SqliteValue::Float(1.5), "{tbl_name} row 2");

        let src = Arc::new(
            SqliteTableSource::from_bytes_with_table(bytes.clone(), Some(tbl_name)).unwrap(),
        );
        let eng = QueryEngine::new().with_primary(src);
        let res = eng
            .query_sql_serial("SELECT id, r FROM _ ORDER BY id")
            .unwrap();
        assert_eq!(
            res.rows()[0][1],
            ScalarValue::Float64(1.0),
            "{tbl_name} sql 0"
        );
        assert_eq!(
            res.rows()[1][1],
            ScalarValue::Float64(1.0),
            "{tbl_name} sql 1"
        );
        assert_eq!(
            res.rows()[2][1],
            ScalarValue::Float64(1.5),
            "{tbl_name} sql 2"
        );
    }

    // reserved_space = 16 with valid 512-byte database file (usable = 496; shift cells down 16 B).
    let mut res_db = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("PRAGMA page_size = 512")
con.execute("CREATE TABLE r (id INTEGER PRIMARY KEY, x TEXT)")
con.execute("INSERT INTO r VALUES (1, 'ok')")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    res_db[20] = 16; // usable = 496
    for (p_idx, hdr_off) in [(0usize, 100usize), (1usize, 0usize)] {
        let base = p_idx * 512;
        let cc =
            u16::from_be_bytes([res_db[base + hdr_off + 3], res_db[base + hdr_off + 4]]) as usize;
        let cs =
            u16::from_be_bytes([res_db[base + hdr_off + 5], res_db[base + hdr_off + 6]]) as usize;
        let shift = 16usize;
        let old_slice = res_db[base + cs..base + 512].to_vec();
        res_db[base + cs - shift..base + 512 - shift].copy_from_slice(&old_slice);
        res_db[base + 512 - shift..base + 512].fill(0);
        let new_cs = (cs - shift) as u16;
        res_db[base + hdr_off + 5..base + hdr_off + 7].copy_from_slice(&new_cs.to_be_bytes());
        for i in 0..cc {
            let off = base + hdr_off + 8 + i * 2;
            let cp = u16::from_be_bytes([res_db[off], res_db[off + 1]]);
            res_db[off..off + 2].copy_from_slice(&(cp - shift as u16).to_be_bytes());
        }
    }
    let rdb = SqliteReader::open(OwnedReadAt::from_vec(res_db.clone())).unwrap();
    assert_eq!(rdb.header().reserved_space, 16);
    assert_eq!(rdb.header().usable_size, 496);
    validate_sqlite_bytes(&res_db, None, &NeverCancel).unwrap();

    // Corrupt freelist page count with trunk = 0 rejected.
    let mut bad_fl = res_db;
    bad_fl[36..40].copy_from_slice(&5u32.to_be_bytes());
    let err = validate_sqlite_bytes(&bad_fl, None, &NeverCancel)
        .expect_err("freelist count mismatch must fail");
    assert!(format!("{err}").contains("freelist"), "got: {err}");

    // Virtual table (fts5): skipped by resolve_table(None), Unsupported on explicit selection.
    let fts = run_py_sqlite(
        r#"
import sqlite3, sys
con = sqlite3.connect(":memory:")
con.execute("CREATE TABLE regular (id INTEGER PRIMARY KEY, name TEXT)")
con.execute("INSERT INTO regular VALUES (1, 'ok')")
con.execute("CREATE VIRTUAL TABLE docs USING fts5(title, body)")
con.execute("INSERT INTO docs VALUES ('hello', 'world')")
sys.stdout.buffer.write(con.serialize())
"#,
    );
    let fdb = SqliteReader::open(OwnedReadAt::from_vec(fts.clone())).unwrap();
    assert!(fdb.find_table("docs").unwrap().is_virtual);
    assert_eq!(fdb.resolve_table(None).unwrap().name, "regular");
    let verr = fdb
        .resolve_table(Some("docs"))
        .expect_err("explicit virtual table must error");
    assert!(
        matches!(verr, stury::formats::sqlite::SqliteError::Unsupported(_)),
        "got: {verr}"
    );
    validate_sqlite_bytes(&fts, None, &NeverCancel).unwrap();
}

#[cfg(feature = "cli")]
#[test]
fn cli_sq_attaches_multiple_sqlite_tables() {
    let dir = TempDirGuard::new("sqlite_sq_multi");
    let db_path = dir.path().join("shop.sqlite");
    let script = format!(
        r#"
import sqlite3
con = sqlite3.connect({:?})
con.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
con.executemany("INSERT INTO users VALUES (?, ?)", [(1, "alice"), (2, "bob")])
con.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INT, total INT)")
con.executemany("INSERT INTO orders VALUES (?, ?, ?)", [(10, 1, 50), (11, 2, 75)])
con.commit()
con.close()
"#,
        db_path.to_str().unwrap()
    );
    let _ = run_py_sqlite(&script);
    let bin = env!("CARGO_BIN_EXE_stury");
    let db_s = db_path.to_str().unwrap();

    let out = Command::new(bin)
        .args([
            "--sq",
            "~sql{ SELECT u.name, o.total FROM users u JOIN orders o ON u.id = o.user_id ORDER BY u.id }",
            db_s,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "sq multi-table attach failed:\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let sout = String::from_utf8_lossy(&out.stdout);
    assert!(
        sout.contains("alice")
            && sout.contains("50")
            && sout.contains("bob")
            && sout.contains("75"),
        "got: {sout}"
    );
}

#[test]
fn ddlless_sqlite_table_source_caps_wider_later_rows() {
    let ps = 512usize;
    let mut db = vec![0u8; ps * 2];
    db[..16].copy_from_slice(b"SQLite format 3\0");
    db[16..18].copy_from_slice(&(ps as u16).to_be_bytes());
    db[18] = 1;
    db[19] = 1;
    db[21] = 64;
    db[22] = 32;
    db[23] = 32;
    db[28..32].copy_from_slice(&2u32.to_be_bytes());
    db[44..48].copy_from_slice(&4u32.to_be_bytes());
    db[56..60].copy_from_slice(&1u32.to_be_bytes());
    db[100] = stury::formats::sqlite::btree::PAGE_LEAF_TABLE;
    // sqlite_schema row for table `nosql` with NULL sql and rootpage = 2.
    let srec = [
        6u8, 23, 23, 23, 1, 0, b't', b'a', b'b', b'l', b'e', b'n', b'o', b's', b'q', b'l', b'n',
        b'o', b's', b'q', b'l', 2,
    ];
    let soff = ps - (2 + srec.len());
    db[103..105].copy_from_slice(&1u16.to_be_bytes());
    db[105..107].copy_from_slice(&(soff as u16).to_be_bytes());
    db[108..110].copy_from_slice(&(soff as u16).to_be_bytes());
    db[soff] = srec.len() as u8;
    db[soff + 1] = 1;
    db[soff + 2..soff + 2 + srec.len()].copy_from_slice(&srec);

    // Page 2: row 1 has 1 column (7); row 2 has 3 columns (9, 20, 30).
    let p2 = ps;
    db[p2] = stury::formats::sqlite::btree::PAGE_LEAF_TABLE;
    let r0 = [2u8, 1, 7];
    let r1 = [4u8, 9, 1, 1, 20, 30];
    let off1 = ps - (2 + r1.len());
    let off0 = off1 - (2 + r0.len());
    db[p2 + 3..p2 + 5].copy_from_slice(&2u16.to_be_bytes());
    db[p2 + 5..p2 + 7].copy_from_slice(&(off0 as u16).to_be_bytes());
    db[p2 + 8..p2 + 10].copy_from_slice(&(off0 as u16).to_be_bytes());
    db[p2 + 10..p2 + 12].copy_from_slice(&(off1 as u16).to_be_bytes());
    db[p2 + off0] = r0.len() as u8;
    db[p2 + off0 + 1] = 1;
    db[p2 + off0 + 2..p2 + off0 + 2 + r0.len()].copy_from_slice(&r0);
    db[p2 + off1] = r1.len() as u8;
    db[p2 + off1 + 1] = 2;
    db[p2 + off1 + 2..p2 + off1 + 2 + r1.len()].copy_from_slice(&r1);

    let src = Arc::new(SqliteTableSource::from_bytes(db).unwrap());
    assert_eq!(src.table_schema().columns.len(), 1);
    let eng = QueryEngine::new().with_primary(src);
    let res = eng.query_sql_serial("SELECT * FROM input").unwrap().batches;
    assert_eq!(res.len(), 1);
    assert_eq!(res[0].columns.len(), 1);
    assert_eq!(res[0].len(), 2);
    assert_eq!(
        res[0].columns[0].slice_row_typed_scalar(0),
        stury::model::columnar::ScalarValue::Int64(7)
    );
    assert_eq!(
        res[0].columns[0].slice_row_typed_scalar(1),
        stury::model::columnar::ScalarValue::Int64(1)
    );
}
