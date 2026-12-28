//! Comprehensive unit, fixture, and adversarial corruption tests for `formats::sqlite`.

use alloc::vec;
use alloc::vec::Vec;

use super::*;
use crate::host::OwnedReadAt;
use crate::model::columnar::{LogicalType, ScalarValue};
use crate::model::format::FormatId;

fn minimal_db(page_size: u32) -> Vec<u8> {
    let mut db = vec![0u8; page_size as usize];
    db[..16].copy_from_slice(SQLITE_MAGIC);
    let ps_raw = if page_size == 65_536 {
        1u16
    } else {
        page_size as u16
    };
    db[16..18].copy_from_slice(&ps_raw.to_be_bytes());
    db[18] = 1;
    db[19] = 1;
    db[20] = 0;
    db[21] = 64;
    db[22] = 32;
    db[23] = 32;
    db[28..32].copy_from_slice(&1u32.to_be_bytes());
    db[44..48].copy_from_slice(&4u32.to_be_bytes());
    db[56..60].copy_from_slice(&1u32.to_be_bytes());
    db[100] = btree::PAGE_LEAF_TABLE;
    let content_start = if page_size == 65_536 {
        0u16
    } else {
        page_size as u16
    };
    db[105..107].copy_from_slice(&content_start.to_be_bytes());
    db
}

#[test]
fn format_id_aliases_and_header_validation() {
    assert_eq!(FormatId::from_name("sqlite"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_name("sqlite3"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_name("sqlite-db"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_name("db"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_extension(".sqlite"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_extension(".sqlite3"), Some(FormatId::Sqlite));
    assert_eq!(FormatId::from_extension(".db"), Some(FormatId::Sqlite));

    // Read-only: no WRITE_* or HAS_CST.
    let flags = FormatId::Sqlite.caps().flags;
    use crate::model::format::CapFlags as C;
    assert!(flags.contains(C::READ_TREE));
    assert!(flags.contains(C::READ_TABLE));
    assert!(flags.contains(C::TABULAR_NATIVE));
    assert!(flags.contains(C::NATIVE_BYTES));
    assert!(!flags.contains(C::WRITE_TREE));
    assert!(!flags.contains(C::WRITE_BATCH));
    assert!(!flags.contains(C::HAS_CST));

    // 65536-byte page size encoded as 1.
    let db64 = minimal_db(65_536);
    let h = SqliteHeader::parse(&db64).unwrap();
    assert_eq!(h.page_size, 65_536);
    assert_eq!(h.usable_size, 65_536);
    assert!(!h.is_wal_mode);
    assert_eq!(h.text_encoding, SqliteEncoding::Utf8);

    // WAL mode bytes 18/19.
    let mut wal = minimal_db(512);
    wal[18] = 2;
    wal[19] = 2;
    assert!(SqliteHeader::parse(&wal).unwrap().is_wal_mode);

    // Bogus page sizes rejected.
    for bad in [0u16, 2, 256, 300, 1000, 3000] {
        let mut db = minimal_db(512);
        db[16..18].copy_from_slice(&bad.to_be_bytes());
        assert!(
            SqliteHeader::parse(&db).is_err(),
            "accepted bad page_size {bad}"
        );
    }

    // Usable size < 480 rejected.
    let mut res = minimal_db(512);
    res[20] = 33; // 512 - 33 = 479 < 480
    assert!(SqliteHeader::parse(&res).is_err());

    // Forged giant page_count rejected.
    let mut giant = minimal_db(512);
    giant[28..32].copy_from_slice(&u32::MAX.to_be_bytes());
    assert!(SqliteReader::open(OwnedReadAt::from_vec(giant)).is_err());
}

#[test]
fn adversarial_corrupt_btree_and_overflow_chains() {
    // Truncated header.
    assert!(SqliteReader::open(OwnedReadAt::from_vec(b"SQLite format 3\0".to_vec())).is_err());

    // OOB cell pointer on page 1.
    let mut oob = minimal_db(512);
    oob[103..105].copy_from_slice(&1u16.to_be_bytes()); // cell_count = 1
    oob[105..107].copy_from_slice(&500u16.to_be_bytes()); // content start
    oob[108..110].copy_from_slice(&511u16.to_be_bytes()); // points to last byte -> truncated
    assert!(SqliteReader::open(OwnedReadAt::from_vec(oob)).is_err());

    // Overlapping cell pointer array and content area.
    let mut overlap = minimal_db(512);
    overlap[103..105].copy_from_slice(&2u16.to_be_bytes()); // ptr_array_end = 112
    overlap[105..107].copy_from_slice(&110u16.to_be_bytes()); // overlaps ptr array!
    assert!(SqliteReader::open(OwnedReadAt::from_vec(overlap)).is_err());

    // Self-referential interior B-tree page cycle on page 1.
    let mut cycle = minimal_db(512);
    cycle[100] = btree::PAGE_INTERIOR_TABLE;
    cycle[103..105].copy_from_slice(&0u16.to_be_bytes()); // 0 cells
    cycle[105..107].copy_from_slice(&512u16.to_be_bytes());
    cycle[108..112].copy_from_slice(&1u32.to_be_bytes()); // right_child = page 1!
    let err = SqliteReader::open(OwnedReadAt::from_vec(cycle))
        .err()
        .expect("cycle must error");
    assert!(alloc::format!("{err}").contains("cycle"), "got: {err}");

    // Overflow chain cycle on page 2 referenced from page 1.
    let mut ovf = vec![0u8; 1024];
    ovf[..512].copy_from_slice(&minimal_db(512));
    ovf[28..32].copy_from_slice(&2u32.to_be_bytes()); // page_count = 2
    ovf[103..105].copy_from_slice(&1u16.to_be_bytes()); // 1 cell
    ovf[105..107].copy_from_slice(&120u16.to_be_bytes()); // content start
    ovf[108..110].copy_from_slice(&120u16.to_be_bytes()); // cell ptr -> 120
    // Cell at 120: payload_len=540 (> 477 usable-35), rowid=1.
    // varint(540) = [0x84, 0x1C], varint(1) = [0x01].
    // For U=512, P=540: M=39, K=39+((540-39)%508)=532>477 -> local=39, remaining=501.
    // Max possible overflow for 2-page DB is (2-1)*508 = 508 >= 501; page 2 self-cycles on hop 2?
    // Wait: use 3 pages with remaining=961 so hop 1 succeeds and hop 2 hits the cycle.
    let mut ovf3 = vec![0u8; 1536];
    ovf3[..512].copy_from_slice(&minimal_db(512));
    ovf3[28..32].copy_from_slice(&3u32.to_be_bytes()); // page_count = 3
    ovf3[103..105].copy_from_slice(&1u16.to_be_bytes());
    ovf3[105..107].copy_from_slice(&120u16.to_be_bytes());
    ovf3[108..110].copy_from_slice(&120u16.to_be_bytes());
    // payload_len = 1000 -> varint [0x87, 0x68], local = 39, remaining = 961 <= 2*508=1016.
    ovf3[120] = 0x87;
    ovf3[121] = 0x68;
    ovf3[122] = 0x01;
    let ovf_ptr_off = 123 + 39;
    ovf3[ovf_ptr_off..ovf_ptr_off + 4].copy_from_slice(&2u32.to_be_bytes());
    ovf3[512..516].copy_from_slice(&2u32.to_be_bytes()); // page 2 -> page 2 cycle
    let err = SqliteReader::open(OwnedReadAt::from_vec(ovf3))
        .err()
        .expect("overflow cycle must error");
    let msg = alloc::format!("{err}");
    assert!(
        msg.contains("cycle") || msg.contains("shared"),
        "got: {msg}"
    );

    // 512-byte file claiming payload_len = 2_000_000_000 must reject immediately without OOM.
    let mut bomb = vec![0u8; 512];
    bomb[..512].copy_from_slice(&minimal_db(512));
    bomb[103..105].copy_from_slice(&1u16.to_be_bytes());
    bomb[105..107].copy_from_slice(&120u16.to_be_bytes());
    bomb[108..110].copy_from_slice(&120u16.to_be_bytes());
    // varint(2_000_000_000) = [0x87, 0xBC, 0xD3, 0xEA, 0x00]
    let p_varint = [0x87u8, 0xBC, 0xD3, 0xEA, 0x00];
    bomb[120..125].copy_from_slice(&p_varint);
    bomb[125] = 0x01; // rowid = 1
    let err = SqliteReader::open(OwnedReadAt::from_vec(bomb))
        .err()
        .expect("giant payload_len bomb must error");
    assert!(alloc::format!("{err}").contains("capacity"), "got: {err}");

    // Self-referencing overflow page (page 1 cell points overflow directly to page 1).
    let mut self_ovf = vec![0u8; 1536];
    self_ovf[..512].copy_from_slice(&minimal_db(512));
    self_ovf[28..32].copy_from_slice(&3u32.to_be_bytes());
    self_ovf[103..105].copy_from_slice(&1u16.to_be_bytes());
    self_ovf[105..107].copy_from_slice(&120u16.to_be_bytes());
    self_ovf[108..110].copy_from_slice(&120u16.to_be_bytes());
    self_ovf[120] = 0x87;
    self_ovf[121] = 0x68;
    self_ovf[122] = 0x01;
    self_ovf[ovf_ptr_off..ovf_ptr_off + 4].copy_from_slice(&1u32.to_be_bytes());
    let err = SqliteReader::open(OwnedReadAt::from_vec(self_ovf))
        .err()
        .expect("self-referencing overflow page must error");
    assert!(alloc::format!("{err}").contains("cycle"), "got: {err}");

    // Cell pointer inside unallocated gap (between ptr_array_end and cell_content_start).
    let mut gap = minimal_db(512);
    gap[103..105].copy_from_slice(&1u16.to_be_bytes());
    gap[105..107].copy_from_slice(&400u16.to_be_bytes());
    gap[108..110].copy_from_slice(&200u16.to_be_bytes()); // < 400!
    assert!(SqliteReader::open(OwnedReadAt::from_vec(gap)).is_err());

    // Shared overflow page chain bomb across 2 cells.
    let mut shared = vec![0u8; 2048];
    shared[..512].copy_from_slice(&minimal_db(512));
    shared[28..32].copy_from_slice(&4u32.to_be_bytes());
    shared[103..105].copy_from_slice(&2u16.to_be_bytes());
    shared[105..107].copy_from_slice(&120u16.to_be_bytes());
    shared[108..110].copy_from_slice(&120u16.to_be_bytes());
    shared[110..112].copy_from_slice(&200u16.to_be_bytes());
    // Both cells point to overflow page 2 with payload_len=540 (local=39, remaining=501).
    // Cell 1 is a valid 5-column sqlite_schema 'view' row so cell 2 is reached and triggers
    // the shared overflow page check.
    let schema_rec: [u8; 12] = [6, 21, 15, 15, 8, 0, b'v', b'i', b'e', b'w', b'v', b'v'];
    for (base, rid) in [(120usize, 1u8), (200usize, 2u8)] {
        shared[base] = 0x84;
        shared[base + 1] = 0x1C;
        shared[base + 2] = rid;
        shared[base + 3..base + 3 + schema_rec.len()].copy_from_slice(&schema_rec);
        let op = base + 3 + 39;
        shared[op..op + 4].copy_from_slice(&2u32.to_be_bytes());
    }
    let err = SqliteReader::open(OwnedReadAt::from_vec(shared))
        .err()
        .expect("shared overflow page must error");
    assert!(alloc::format!("{err}").contains("shared"), "got: {err}");

    // Stale page_count header (file_change_counter != version_valid_for) derives from file_len.
    let mut stale = minimal_db(512);
    stale[24..28].copy_from_slice(&99u32.to_be_bytes()); // file_change_counter
    stale[92..96].copy_from_slice(&1u32.to_be_bytes()); // version_valid_for (mismatch!)
    stale[28..32].copy_from_slice(&u32::MAX.to_be_bytes()); // stale giant page_count
    let h = SqliteHeader::parse(&stale).unwrap();
    assert_eq!(h.effective_page_count(stale.len() as u64).unwrap(), 1);

    // B-tree depth exceeding MAX_BTREE_DEPTH (64) rejected cleanly.
    let n_pages = (btree::MAX_BTREE_DEPTH + 2) as u32;
    let mut deep = vec![0u8; n_pages as usize * 512];
    deep[..512].copy_from_slice(&minimal_db(512));
    deep[28..32].copy_from_slice(&n_pages.to_be_bytes());
    deep[100] = btree::PAGE_INTERIOR_TABLE;
    deep[103..105].copy_from_slice(&0u16.to_be_bytes());
    deep[105..107].copy_from_slice(&512u16.to_be_bytes());
    deep[108..112].copy_from_slice(&2u32.to_be_bytes());
    for p in 2..n_pages {
        let base = (p - 1) as usize * 512;
        deep[base] = btree::PAGE_INTERIOR_TABLE;
        deep[base + 3..base + 5].copy_from_slice(&0u16.to_be_bytes());
        deep[base + 5..base + 7].copy_from_slice(&512u16.to_be_bytes());
        deep[base + 8..base + 12].copy_from_slice(&(p + 1).to_be_bytes());
    }
    let last_base = (n_pages - 1) as usize * 512;
    deep[last_base] = btree::PAGE_LEAF_TABLE;
    deep[last_base + 5..last_base + 7].copy_from_slice(&512u16.to_be_bytes());
    let err = SqliteReader::open(OwnedReadAt::from_vec(deep))
        .err()
        .expect("excessive B-tree depth must error");
    assert!(alloc::format!("{err}").contains("depth"), "got: {err}");

    // sqlite_schema table claiming root_page == 1 (sqlite_schema itself) must be rejected.
    let mut rp1 = vec![0u8; 512];
    rp1[..512].copy_from_slice(&minimal_db(512));
    let ddl = b"CREATE TABLE t (a INT)";
    let mut rec = alloc::vec![6, 23, 15, 15, 9, (ddl.len() * 2 + 13) as u8]; // st=9 -> integer 1
    rec.extend_from_slice(b"tablett");
    rec.extend_from_slice(ddl);
    let off = 512 - (2 + rec.len());
    rp1[103..105].copy_from_slice(&1u16.to_be_bytes());
    rp1[105..107].copy_from_slice(&(off as u16).to_be_bytes());
    rp1[108..110].copy_from_slice(&(off as u16).to_be_bytes());
    rp1[off] = rec.len() as u8;
    rp1[off + 1] = 1;
    rp1[off + 2..off + 2 + rec.len()].copy_from_slice(&rec);
    let err = SqliteReader::open(OwnedReadAt::from_vec(rp1))
        .err()
        .expect("rootpage 1 must error");
    assert!(alloc::format!("{err}").contains("page 1"), "got: {err}");
}

#[test]
fn ddl_parser_handles_quotes_comments_rowid_alias_and_without_rowid() {
    let ddl = r#"
        CREATE TABLE /* comment */ "weird ""items""" (
            id INTEGER PRIMARY KEY, -- rowid alias
            "col name" VARCHAR(50) NOT NULL DEFAULT 'hi''there',
            `bt col` DOUBLE PRECISION,
            [br col] BLOB,
            amt NUMERIC DEFAULT 42
        ) STRICT
    "#;
    let t = schema::parse_create_table_ddl("weird \"items\"", 2, ddl).unwrap();
    assert!(t.strict);
    assert!(!t.without_rowid);
    assert_eq!(t.rowid_alias_col, Some(0));
    assert_eq!(t.columns.len(), 5);
    assert_eq!(t.columns[0].affinity, SqliteAffinity::Integer);
    assert!(t.columns[0].is_rowid_alias);
    assert_eq!(t.columns[1].name, "col name");
    assert_eq!(t.columns[1].affinity, SqliteAffinity::Text);
    assert!(t.columns[1].not_null);
    assert_eq!(
        t.columns[1].default_literal,
        SqliteValue::Text("hi'there".into())
    );
    assert_eq!(t.columns[2].name, "bt col");
    assert_eq!(t.columns[2].affinity, SqliteAffinity::Real);
    assert_eq!(t.columns[3].name, "br col");
    assert_eq!(t.columns[3].affinity, SqliteAffinity::Blob);
    assert_eq!(t.columns[4].affinity, SqliteAffinity::Numeric);
    assert_eq!(t.columns[4].default_literal, SqliteValue::Integer(42));

    // WITHOUT ROWID reorders storage slots: PK columns first, then non-PK in DDL order.
    let wor = "CREATE TABLE kv (a TEXT, b INT, c TEXT, d REAL, PRIMARY KEY (c, a)) WITHOUT ROWID";
    let tw = schema::parse_create_table_ddl("kv", 3, wor).unwrap();
    assert!(tw.without_rowid);
    assert_eq!(tw.rowid_alias_col, None);
    assert_eq!(tw.storage_to_ddl, vec![2, 0, 1, 3]);

    // INT PRIMARY KEY (not exact "INTEGER") and column-level INTEGER PRIMARY KEY DESC are NOT
    // rowid aliases; table-level PRIMARY KEY (id DESC) IS a rowid alias per SQLite semantics.
    let t_int =
        schema::parse_create_table_ddl("t", 2, "CREATE TABLE t (id INT PRIMARY KEY)").unwrap();
    assert_eq!(t_int.rowid_alias_col, None);
    let t_desc =
        schema::parse_create_table_ddl("t", 2, "CREATE TABLE t (id INTEGER PRIMARY KEY DESC)")
            .unwrap();
    assert_eq!(t_desc.rowid_alias_col, None);
    let t_tdesc = schema::parse_create_table_ddl(
        "t",
        2,
        "CREATE TABLE t (id INTEGER, PRIMARY KEY (id DESC))",
    )
    .unwrap();
    assert_eq!(t_tdesc.rowid_alias_col, Some(0));
    assert!(t_tdesc.columns[0].is_rowid_alias);

    // Affinity precedence matches SQLite §3.1: INT -> CHAR/CLOB/TEXT -> empty/BLOB -> REAL/FLOA/DOUB -> Numeric.
    assert_eq!(
        SqliteAffinity::from_declared_type("INT_BLOB"),
        SqliteAffinity::Integer
    );
    assert_eq!(
        SqliteAffinity::from_declared_type("TEXT_BLOB"),
        SqliteAffinity::Text
    );
    assert_eq!(
        SqliteAffinity::from_declared_type("BLOB_REAL"),
        SqliteAffinity::Blob
    );
    assert_eq!(SqliteAffinity::from_declared_type(""), SqliteAffinity::Blob);
    assert_eq!(
        SqliteAffinity::from_declared_type("DOUBLE_FOO"),
        SqliteAffinity::Real
    );
    assert_eq!(
        SqliteAffinity::from_declared_type("DECIMAL(10,2)"),
        SqliteAffinity::Numeric
    );

    // Unclosed '(' in DDL is rejected.
    assert!(schema::parse_create_table_ddl("bad", 2, "CREATE TABLE bad (id INT").is_err());

    // Virtual generated columns are excluded from storage_to_ddl; STORED generated columns stay.
    let t_gen = schema::parse_create_table_ddl(
        "g",
        2,
        "CREATE TABLE g (a INT, b INT GENERATED ALWAYS AS (a * 2) VIRTUAL, c INT AS (a + 1), d INT AS (a * 3) STORED, e TEXT)",
    )
    .unwrap();
    assert!(!t_gen.columns[0].is_virtual_generated);
    assert!(t_gen.columns[1].is_virtual_generated);
    assert!(t_gen.columns[2].is_virtual_generated);
    assert!(!t_gen.columns[3].is_virtual_generated);
    assert!(!t_gen.columns[4].is_virtual_generated);
    assert_eq!(t_gen.storage_to_ddl, vec![0, 3, 4]);

    // Extended DEFAULT literals: (-1), - 5, ('foo'), X'CAFE', 0x10.
    let t_def = schema::parse_create_table_ddl(
        "d",
        2,
        "CREATE TABLE d (a INT DEFAULT (-1), b INT DEFAULT - 5, c TEXT DEFAULT ('foo'), d BLOB DEFAULT X'CAFE', e INT DEFAULT 0x10)",
    )
    .unwrap();
    assert_eq!(t_def.columns[0].default_literal, SqliteValue::Integer(-1));
    assert_eq!(t_def.columns[1].default_literal, SqliteValue::Integer(-5));
    assert_eq!(
        t_def.columns[2].default_literal,
        SqliteValue::Text("foo".into())
    );
    assert_eq!(
        t_def.columns[3].default_literal,
        SqliteValue::Blob(vec![0xCA, 0xFE])
    );
    assert_eq!(t_def.columns[4].default_literal, SqliteValue::Integer(16));

    // Concatenated expression DEFAULT ('a' || 'b') must NOT become "a' || 'b".
    // Quoted parens and scientific-notation exponent signs must parse cleanly.
    let t_edge = schema::parse_create_table_ddl(
        "e",
        2,
        "CREATE TABLE e (a TEXT DEFAULT ('a' || 'b'), b TEXT DEFAULT ('a)b'), c TEXT DEFAULT ('('), d REAL DEFAULT 1e-5, f REAL DEFAULT -1.5e-2)",
    )
    .unwrap();
    assert_eq!(t_edge.columns[0].default_literal, SqliteValue::Null);
    assert_eq!(
        t_edge.columns[1].default_literal,
        SqliteValue::Text("a)b".into())
    );
    assert_eq!(
        t_edge.columns[2].default_literal,
        SqliteValue::Text("(".into())
    );
    assert_eq!(t_edge.columns[3].default_literal, SqliteValue::Float(1e-5));
    assert_eq!(
        t_edge.columns[4].default_literal,
        SqliteValue::Float(-1.5e-2)
    );
}

#[test]
fn mixed_affinity_widens_without_silent_zero_coercion() {
    let rows = vec![
        vec![SqliteValue::Integer(42), SqliteValue::Integer(1)],
        vec![SqliteValue::Text("oops".into()), SqliteValue::Float(2.5)],
        vec![SqliteValue::Float(3.5), SqliteValue::Null],
        vec![SqliteValue::Blob(vec![0xDE, 0xAD]), SqliteValue::Integer(3)],
    ];
    let batch = rows_to_owned_batch(2, rows, 0).unwrap();
    assert_eq!(batch.columns[0].logical_type, LogicalType::Variant);
    assert_eq!(batch.columns[1].logical_type, LogicalType::Float64);

    // Ensure > 2^53 integer + float widens to Variant (no lossy float truncation).
    let big = (1i64 << 53) + 1;
    let rows2 = vec![
        vec![SqliteValue::Integer(big)],
        vec![SqliteValue::Float(1.5)],
    ];
    let batch2 = rows_to_owned_batch(1, rows2, 0).unwrap();
    assert_eq!(batch2.columns[0].logical_type, LogicalType::Variant);
    assert_eq!(
        batch2.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(big)
    );

    // STRICT non-ANY column rejects incompatible runtime drift instead of coercing to 0.
    let bad_strict = rows_to_owned_batch_with_schema(
        1,
        vec![vec![SqliteValue::Text("not_an_int".into())]],
        0,
        Some(&[LogicalType::Int64]),
    );
    assert!(bad_strict.is_err());

    // Cross-batch merge of Int64 and Float64 widens conservatively to Variant (never lossy float).
    assert_eq!(
        columnar::merge_sqlite_logical_type(&LogicalType::Int64, &LogicalType::Float64),
        LogicalType::Variant
    );
}
