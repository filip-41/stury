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

#[test]
fn walk_record_fields_until_stops_early_and_partition_rejects_overlap() {
    // 4-column record where column 3 has a reserved (invalid) serial type 10.
    // Header len=5, st=[1 (1B int), 8 (0), 9 (1), 10 (INVALID)].
    let payload = [5u8, 1, 8, 9, 10, 42];
    let mut seen = Vec::new();
    let visited = record::walk_record_fields_until(&payload, Some(2), |slot, st, s, e| {
        seen.push((slot, st, payload[s..e].to_vec()));
        Ok(())
    })
    .unwrap();
    assert_eq!(visited, 3);
    assert_eq!(seen.len(), 3);
    assert_eq!(seen[0], (0, 1, vec![42]));
    assert!(record::validate_record(&payload, SqliteEncoding::Utf8).is_err());

    // PageBitset::merge_disjoint & BtreePartition::check_and_merge reject overlapping pages.
    let mut a = PageBitset::new();
    a.insert(2);
    a.insert(5);
    let mut b = PageBitset::new();
    b.insert(3);
    assert!(a.merge_disjoint(&b));
    assert!(a.contains(2) && a.contains(3) && a.contains(5));
    let mut c = PageBitset::new();
    c.insert(3);
    assert!(!a.merge_disjoint(&c));

    let mut part = BtreePartition {
        visited_interior: a,
        seen_overflow: PageBitset::new(),
        subtrees: Vec::new(),
    };
    let mut ovf_hit = PageBitset::new();
    ovf_hit.insert(5);
    assert!(part.check_and_merge(&PageBitset::new(), &ovf_hit).is_err());
}

#[test]
fn partition_root_subtrees_and_parallel_projected_scan() {
    // Build a 4-page DB: page 1 (sqlite_schema with table t at root_page=2),
    // page 2 (interior table root -> left leaf 3 (rowid 1), right leaf 4 (rowid 2)).
    let ps = 512usize;
    let mut db = vec![0u8; ps * 4];
    db[..ps].copy_from_slice(&minimal_db(ps as u32));
    db[28..32].copy_from_slice(&4u32.to_be_bytes());
    // sqlite_schema row for table `t (id INT, val INT)` with rootpage = 2.
    let ddl = b"CREATE TABLE t (id INT, val INT)";
    let mut srec = alloc::vec![6, 23, 15, 15, 1, (ddl.len() * 2 + 13) as u8];
    srec.extend_from_slice(b"tablett");
    srec.push(2); // rootpage = 2
    srec.extend_from_slice(ddl);
    let soff = ps - (2 + srec.len());
    db[103..105].copy_from_slice(&1u16.to_be_bytes());
    db[105..107].copy_from_slice(&(soff as u16).to_be_bytes());
    db[108..110].copy_from_slice(&(soff as u16).to_be_bytes());
    db[soff] = srec.len() as u8;
    db[soff + 1] = 1; // rowid = 1
    db[soff + 2..soff + 2 + srec.len()].copy_from_slice(&srec);

    // Page 2: interior table page with 1 cell (left_child=3, key=1) and right_child=4.
    let p2 = ps;
    db[p2] = btree::PAGE_INTERIOR_TABLE;
    db[p2 + 3..p2 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c2 = ps - 5;
    db[p2 + 5..p2 + 7].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + 8..p2 + 12].copy_from_slice(&4u32.to_be_bytes()); // right_child = 4
    db[p2 + 12..p2 + 14].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + c2..p2 + c2 + 4].copy_from_slice(&3u32.to_be_bytes()); // left_child = 3
    db[p2 + c2 + 4] = 1; // key = 1

    // Helper to write a 2-column (id, val) row into a leaf page.
    let write_leaf = |buf: &mut [u8], page_no: usize, rowid: u8, id: u8, val: u8| {
        let base = (page_no - 1) * ps;
        buf[base] = btree::PAGE_LEAF_TABLE;
        let rec = [3u8, 1, 1, id, val];
        let off = ps - (2 + rec.len());
        buf[base + 3..base + 5].copy_from_slice(&1u16.to_be_bytes());
        buf[base + 5..base + 7].copy_from_slice(&(off as u16).to_be_bytes());
        buf[base + 8..base + 10].copy_from_slice(&(off as u16).to_be_bytes());
        buf[base + off] = rec.len() as u8;
        buf[base + off + 1] = rowid;
        buf[base + off + 2..base + off + 2 + rec.len()].copy_from_slice(&rec);
    };
    write_leaf(&mut db, 3, 1, 10, 100);
    write_leaf(&mut db, 4, 2, 20, 120);

    let reader = SqliteReader::open(OwnedReadAt::from_vec(db)).unwrap();
    let tbl = reader.resolve_table(Some("t")).unwrap();
    let part = partition_root_subtrees(
        reader.reader(),
        reader.header(),
        reader.page_count(),
        2,
        false,
        4,
        MAX_PARTITION_TRAILING_BYTES,
        &crate::host::NeverCancel,
    )
    .unwrap()
    .expect("interior root must partition");
    assert_eq!(part.subtrees.len(), 2);
    assert_eq!(part.subtrees[0].root_page, 3);
    assert_eq!(part.subtrees[1].root_page, 4);

    struct TwoWorkerExec;
    impl crate::host::Executor for TwoWorkerExec {
        fn parallelism(&self) -> usize {
            2
        }
        fn run_parallel(&self, workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
            let n = workers.clamp(1, 2);
            for wid in 0..n {
                task(wid, n);
            }
        }
    }
    let (names, schema, batches) = reader
        .read_table_batches_projected(tbl, Some(&[1]), &TwoWorkerExec, &crate::host::NeverCancel)
        .unwrap();
    assert_eq!(names, vec!["val"]);
    assert_eq!(schema, vec![LogicalType::Int64]);
    let mut vals = Vec::new();
    for b in &batches {
        if let crate::model::columnar::ColumnData::FlatI64(vs) = &b.columns[0].data {
            vals.extend_from_slice(vs);
        }
    }
    assert_eq!(vals, vec![100, 120]);
}

#[test]
fn without_rowid_two_level_partition_trailing_order_and_cap() {
    // 6-page DB:
    //   page 1: sqlite_schema with WITHOUT ROWID table `kv (k INT PRIMARY KEY, v INT)` at root 2
    //   page 2: interior index root: left_child=3, trailing_cell=(k=30, v=300), right_child=4
    //   page 3: interior index: left_child=5, trailing_cell=(k=10, v=100), right_child=6
    //   page 5: leaf index: (k=5, v=50)
    //   page 6: leaf index: (k=20, v=200)
    //   page 4: leaf index: (k=40, v=400)
    // Sorted order must be: [5, 10, 20, 30, 40].
    let ps = 512usize;
    let mut db = vec![0u8; ps * 6];
    db[..ps].copy_from_slice(&minimal_db(ps as u32));
    db[28..32].copy_from_slice(&6u32.to_be_bytes());
    let ddl = b"CREATE TABLE kv (k INT PRIMARY KEY, v INT) WITHOUT ROWID";
    let mut srec = alloc::vec![6, 23, 17, 17, 1, (ddl.len() * 2 + 13) as u8];
    srec.extend_from_slice(b"tablekvkv");
    srec.push(2); // rootpage = 2
    srec.extend_from_slice(ddl);
    let soff = ps - (2 + srec.len());
    db[103..105].copy_from_slice(&1u16.to_be_bytes());
    db[105..107].copy_from_slice(&(soff as u16).to_be_bytes());
    db[108..110].copy_from_slice(&(soff as u16).to_be_bytes());
    db[soff] = srec.len() as u8;
    db[soff + 1] = 1;
    db[soff + 2..soff + 2 + srec.len()].copy_from_slice(&srec);

    let write_interior_idx =
        |buf: &mut [u8], page_no: usize, left: u32, right: u32, k: u8, v: u8| {
            let base = (page_no - 1) * ps;
            buf[base] = btree::PAGE_INTERIOR_INDEX;
            buf[base + 3..base + 5].copy_from_slice(&1u16.to_be_bytes());
            let rec = [3u8, 1, 2, k, 0x01, v]; // v is 2-byte big-endian int
            let cell_len = 4 + 1 + rec.len();
            let off = ps - cell_len;
            buf[base + 5..base + 7].copy_from_slice(&(off as u16).to_be_bytes());
            buf[base + 8..base + 12].copy_from_slice(&right.to_be_bytes());
            buf[base + 12..base + 14].copy_from_slice(&(off as u16).to_be_bytes());
            buf[base + off..base + off + 4].copy_from_slice(&left.to_be_bytes());
            buf[base + off + 4] = rec.len() as u8;
            buf[base + off + 5..base + off + 5 + rec.len()].copy_from_slice(&rec);
        };
    let write_leaf_idx = |buf: &mut [u8], page_no: usize, k: u8, v: u16| {
        let base = (page_no - 1) * ps;
        buf[base] = btree::PAGE_LEAF_INDEX;
        let vb = v.to_be_bytes();
        let rec = [3u8, 1, 2, k, vb[0], vb[1]];
        let off = ps - (1 + rec.len());
        buf[base + 3..base + 5].copy_from_slice(&1u16.to_be_bytes());
        buf[base + 5..base + 7].copy_from_slice(&(off as u16).to_be_bytes());
        buf[base + 8..base + 10].copy_from_slice(&(off as u16).to_be_bytes());
        buf[base + off] = rec.len() as u8;
        buf[base + off + 1..base + off + 1 + rec.len()].copy_from_slice(&rec);
    };
    write_interior_idx(&mut db, 2, 3, 4, 30, 44); // 0x012C = 300
    write_interior_idx(&mut db, 3, 5, 6, 10, 100);
    write_leaf_idx(&mut db, 5, 5, 50);
    write_leaf_idx(&mut db, 6, 20, 200);
    write_leaf_idx(&mut db, 4, 40, 400);

    let reader = SqliteReader::open(OwnedReadAt::from_vec(db)).unwrap();
    let tbl = reader.resolve_table(Some("kv")).unwrap();

    // `max_trailing_bytes` smaller than the two trailing cells must fall back cleanly (`Ok(None)`).
    let tiny_cap = partition_root_subtrees(
        reader.reader(),
        reader.header(),
        reader.page_count(),
        2,
        true,
        4,
        4,
        &crate::host::NeverCancel,
    )
    .unwrap();
    assert!(tiny_cap.is_none());

    // Normal 2-level expansion yields 3 subtrees: [5 (+tc 10), 6 (+tc 30), 4].
    let part = partition_root_subtrees(
        reader.reader(),
        reader.header(),
        reader.page_count(),
        2,
        true,
        4,
        MAX_PARTITION_TRAILING_BYTES,
        &crate::host::NeverCancel,
    )
    .unwrap()
    .expect("2-level WITHOUT ROWID root must partition");
    assert_eq!(part.subtrees.len(), 3);
    assert!(part.subtrees[0].trailing_cell.is_some());
    assert!(part.subtrees[1].trailing_cell.is_some());
    assert!(part.subtrees[2].trailing_cell.is_none());

    struct ThreeWorkerExec;
    impl crate::host::Executor for ThreeWorkerExec {
        fn parallelism(&self) -> usize {
            3
        }
        fn run_parallel(&self, workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
            let n = workers.clamp(1, 3);
            for wid in 0..n {
                task(wid, n);
            }
        }
    }
    let (_, _, batches) = reader
        .read_table_batches_projected(tbl, None, &ThreeWorkerExec, &crate::host::NeverCancel)
        .unwrap();
    let mut keys = Vec::new();
    for b in &batches {
        for r in 0..b.len() {
            if let ScalarValue::Int64(k) = b.columns[0].slice_row_typed_scalar(r) {
                keys.push(k);
            }
        }
    }
    assert_eq!(keys, vec![5, 10, 20, 30, 40]);
}

#[test]
fn base_sets_catch_back_edge_to_root_and_shared_trailing_overflow() {
    // 5-page DB:
    //   page 1: sqlite_schema (WITHOUT ROWID table kv at root 2)
    //   page 2: interior index root (left=3, trailing_cell overflows to page 5, right=4)
    //   page 3: leaf index cell whose overflow points to page 5 (same as trailing_cell!)
    //   page 4: leaf index cell
    //   page 5: overflow page
    let ps = 512usize;
    let mut db = vec![0u8; ps * 5];
    db[..ps].copy_from_slice(&minimal_db(ps as u32));
    db[28..32].copy_from_slice(&5u32.to_be_bytes());
    let ddl = b"CREATE TABLE kv (k BLOB PRIMARY KEY) WITHOUT ROWID";
    let mut srec = alloc::vec![6, 23, 17, 17, 1, (ddl.len() * 2 + 13) as u8];
    srec.extend_from_slice(b"tablekvkv");
    srec.push(2);
    srec.extend_from_slice(ddl);
    let soff = ps - (2 + srec.len());
    db[103..105].copy_from_slice(&1u16.to_be_bytes());
    db[105..107].copy_from_slice(&(soff as u16).to_be_bytes());
    db[108..110].copy_from_slice(&(soff as u16).to_be_bytes());
    db[soff] = srec.len() as u8;
    db[soff + 1] = 1;
    db[soff + 2..soff + 2 + srec.len()].copy_from_slice(&srec);

    // For usable=512, index local M=39, X=103. payload_len=150 -> varint [0x81, 0x16], local=39.
    // Page 2: interior index with trailing_cell overflowing to page 5.
    let p2 = ps;
    db[p2] = btree::PAGE_INTERIOR_INDEX;
    db[p2 + 3..p2 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c2 = ps - (4 + 2 + 39 + 4);
    db[p2 + 5..p2 + 7].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + 8..p2 + 12].copy_from_slice(&4u32.to_be_bytes());
    db[p2 + 12..p2 + 14].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + c2..p2 + c2 + 4].copy_from_slice(&3u32.to_be_bytes());
    db[p2 + c2 + 4] = 0x81;
    db[p2 + c2 + 5] = 0x16; // 150
    db[p2 + c2 + 6 + 39..p2 + c2 + 6 + 43].copy_from_slice(&5u32.to_be_bytes());

    // Page 3: leaf index whose overflow ALSO points to page 5.
    let p3 = ps * 2;
    db[p3] = btree::PAGE_LEAF_INDEX;
    db[p3 + 3..p3 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c3 = ps - (2 + 39 + 4);
    db[p3 + 5..p3 + 7].copy_from_slice(&(c3 as u16).to_be_bytes());
    db[p3 + 8..p3 + 10].copy_from_slice(&(c3 as u16).to_be_bytes());
    db[p3 + c3] = 0x81;
    db[p3 + c3 + 1] = 0x16; // 150
    db[p3 + c3 + 2 + 39..p3 + c3 + 2 + 43].copy_from_slice(&5u32.to_be_bytes());

    // Page 4: valid empty leaf index.
    let p4 = ps * 3;
    db[p4] = btree::PAGE_LEAF_INDEX;
    db[p4 + 5..p4 + 7].copy_from_slice(&(ps as u16).to_be_bytes());

    // Page 5: terminal overflow page (next=0).
    let reader = SqliteReader::open(OwnedReadAt::from_vec(db)).unwrap();
    let part = partition_root_subtrees(
        reader.reader(),
        reader.header(),
        reader.page_count(),
        2,
        true,
        4,
        MAX_PARTITION_TRAILING_BYTES,
        &crate::host::NeverCancel,
    )
    .unwrap()
    .expect("root partitions with trailing overflow");
    let (bv, bo) = part.base_sets();
    assert!(bv.contains(2));
    assert!(bo.contains(5));

    // Even reading ONLY the first cell (simulating LIMIT 1) must reject page 5 via base_overflow!
    let mut cur = BtreeCursor::open_with_base(
        reader.reader(),
        *reader.header(),
        reader.page_count(),
        3,
        true,
        Some(alloc::sync::Arc::clone(&bv)),
        Some(alloc::sync::Arc::clone(&bo)),
    )
    .unwrap();
    let err = cur
        .next_cell_ref()
        .expect_err("shared trailing overflow must fail on first cell");
    assert!(alloc::format!("{err}").contains("cycle"), "got: {err}");

    // Opening directly on root_page 2 with base_visited must reject immediately!
    let err = BtreeCursor::open_with_base(
        reader.reader(),
        *reader.header(),
        reader.page_count(),
        2,
        true,
        Some(bv),
        Some(bo),
    )
    .err()
    .expect("back-edge to root_page must fail immediately");
    assert!(alloc::format!("{err}").contains("cycle"), "got: {err}");
}

#[test]
fn page_64k_zero_byte_leaf_index_cell_at_end_does_not_truncate() {
    let ps = 65_536usize;
    let mut db = minimal_db(ps as u32);
    db[100] = btree::PAGE_LEAF_INDEX;
    db[103..105].copy_from_slice(&1u16.to_be_bytes());
    db[105..107].copy_from_slice(&65_535u16.to_be_bytes());
    db[108..110].copy_from_slice(&65_535u16.to_be_bytes());
    db[65_535] = 0; // payload_len = 0 -> pos = 65_536 (would truncate to 0 as u16!)
    let db_reader = OwnedReadAt::from_vec(db);
    let mut cur = BtreeCursor::open(
        &db_reader,
        SqliteHeader::parse(&minimal_db(ps as u32)).unwrap(),
        1,
        1,
        true,
    )
    .unwrap();
    let cell = cur.next_cell_ref().unwrap().expect("0-byte leaf cell");
    assert_eq!(cell.payload, &[]);
    assert!(cur.next_cell_ref().unwrap().is_none());
}

#[test]
fn adaptive_col_preserves_int_float_variant_fidelity() {
    let tbl = schema::parse_create_table_ddl("m", 2, "CREATE TABLE m (v ANY)").unwrap();
    let proj = RowProjection::new(&tbl, None);

    // Case 1: [Int(1), Float(2.5), Text("x")]
    let mut b1 = SqliteBatchBuilder::new_adaptive(1, 8, None);
    let r_int1 = [2u8, 9]; // st=9 -> integer 1
    let mut r_f25 = alloc::vec![2u8, 7];
    r_f25.extend_from_slice(&2.5f64.to_be_bytes());
    let r_tx = [2u8, 15, b'x']; // st=15 -> 1-byte text "x"
    for p in [&r_int1[..], &r_f25[..], &r_tx[..]] {
        b1.push_cell(
            BtreeCellRef {
                rowid: None,
                payload: p,
            },
            &tbl,
            SqliteEncoding::Utf8,
            &proj,
        )
        .unwrap();
    }
    let out1 = b1.finish(0).unwrap();
    assert_eq!(out1.columns[0].logical_type, LogicalType::Variant);
    assert_eq!(
        out1.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        out1.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Float64(2.5)
    );
    assert_eq!(
        out1.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Utf8("x".into())
    );

    // Case 2: [Float(2.5), Int(1), Int((1<<53)+1)]
    let big = (1i64 << 53) + 1;
    let mut b2 = SqliteBatchBuilder::new_adaptive(1, 8, None);
    let mut r_big = alloc::vec![2u8, 6]; // st=6 -> 8-byte int
    r_big.extend_from_slice(&big.to_be_bytes());
    for p in [&r_f25[..], &r_int1[..], &r_big[..]] {
        b2.push_cell(
            BtreeCellRef {
                rowid: None,
                payload: p,
            },
            &tbl,
            SqliteEncoding::Utf8,
            &proj,
        )
        .unwrap();
    }
    let out2 = b2.finish(0).unwrap();
    assert_eq!(out2.columns[0].logical_type, LogicalType::Variant);
    assert_eq!(
        out2.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(2.5)
    );
    assert_eq!(
        out2.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        out2.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Int64(big)
    );
}

#[test]
fn fixed_schema_builder_caps_wider_ddlless_rows() {
    let tbl = SqliteTableInfo {
        name: "nosql".into(),
        root_page: 2,
        is_internal: false,
        is_virtual: false,
        without_rowid: false,
        strict: false,
        columns: Vec::new(),
        rowid_alias_col: None,
        storage_to_ddl: Vec::new(),
    };
    let proj = RowProjection::new(&tbl, None);
    // Row 0 has 1 column, row 1 has 3 columns.
    let r0 = [2u8, 9];
    let r1 = [4u8, 9, 1, 1, 20, 30];
    let mut fixed = SqliteBatchBuilder::new(&[LogicalType::Variant], 4, None);
    fixed
        .push_cell(
            BtreeCellRef {
                rowid: None,
                payload: &r0,
            },
            &tbl,
            SqliteEncoding::Utf8,
            &proj,
        )
        .unwrap();
    fixed
        .push_cell(
            BtreeCellRef {
                rowid: None,
                payload: &r1,
            },
            &tbl,
            SqliteEncoding::Utf8,
            &proj,
        )
        .unwrap();
    let batch = fixed.finish(0).unwrap();
    assert_eq!(batch.columns.len(), 1);
    assert_eq!(batch.len(), 2);
}

#[test]
fn read_ahead_slab_non_slice_hit_miss_eof_64k_error_and_retained() {
    use crate::host::{IoError, ReadAt};
    use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct NonSliceReader {
        data: Vec<u8>,
        reads: AtomicUsize,
        fail_next: AtomicBool,
    }

    impl ReadAt for NonSliceReader {
        fn len(&self) -> u64 {
            self.data.len() as u64
        }

        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            self.reads.fetch_add(1, Ordering::Relaxed);
            if self.fail_next.swap(false, Ordering::Relaxed) {
                return Err(IoError::Other);
            }
            let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
            let end = start.checked_add(dst.len()).ok_or(IoError::UnexpectedEof)?;
            let slice = self.data.get(start..end).ok_or(IoError::UnexpectedEof)?;
            dst.copy_from_slice(slice);
            Ok(())
        }
    }

    impl ReadAt for &NonSliceReader {
        fn len(&self) -> u64 {
            (**self).len()
        }

        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            (**self).read_exact_at(offset, dst)
        }
    }

    // 1. Small DB (4 pages x 512 B = 2 KiB): slab resizes only to `avail` (2 KiB), not 128 KiB,
    //    and sequential leaf reads hit the slab without extra `read_exact_at` calls.
    let ps = 512usize;
    let mut db = vec![0u8; ps * 4];
    db[..ps].copy_from_slice(&minimal_db(ps as u32));
    db[28..32].copy_from_slice(&4u32.to_be_bytes());
    let p2 = ps;
    db[p2] = btree::PAGE_INTERIOR_TABLE;
    db[p2 + 3..p2 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c2 = ps - 5;
    db[p2 + 5..p2 + 7].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + 8..p2 + 12].copy_from_slice(&4u32.to_be_bytes());
    db[p2 + 12..p2 + 14].copy_from_slice(&(c2 as u16).to_be_bytes());
    db[p2 + c2..p2 + c2 + 4].copy_from_slice(&3u32.to_be_bytes());
    db[p2 + c2 + 4] = 1;
    // Page 3: leaf with rowid 1
    let p3 = ps * 2;
    db[p3] = btree::PAGE_LEAF_TABLE;
    db[p3 + 3..p3 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c3 = ps - 4;
    db[p3 + 5..p3 + 7].copy_from_slice(&(c3 as u16).to_be_bytes());
    db[p3 + 8..p3 + 10].copy_from_slice(&(c3 as u16).to_be_bytes());
    db[p3 + c3..p3 + c3 + 4].copy_from_slice(&[2, 1, 2, 9]);
    // Page 4: leaf with rowid 2
    let p4 = ps * 3;
    db[p4] = btree::PAGE_LEAF_TABLE;
    db[p4 + 3..p4 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c4 = ps - 4;
    db[p4 + 5..p4 + 7].copy_from_slice(&(c4 as u16).to_be_bytes());
    db[p4 + 8..p4 + 10].copy_from_slice(&(c4 as u16).to_be_bytes());
    db[p4 + c4..p4 + c4 + 4].copy_from_slice(&[2, 2, 2, 9]);

    let hdr = SqliteHeader::parse(&db).unwrap();
    let reader = NonSliceReader {
        data: db,
        reads: AtomicUsize::new(0),
        fail_next: AtomicBool::new(false),
    };
    let mut cur = OwnedBtreeCursor::open(&reader, hdr, 4, 2, false).unwrap();
    assert_eq!(
        reader.reads.load(Ordering::Relaxed),
        1,
        "slab refill reads tail once"
    );
    assert!(
        cur.retained_bytes() < 128 * 1024,
        "tiny file slab must not allocate 128 KiB, got {}",
        cur.retained_bytes()
    );
    let r1 = cur.next_cell_ref().unwrap().expect("row 1");
    assert_eq!(r1.rowid, Some(1));
    let r2 = cur.next_cell_ref().unwrap().expect("row 2");
    assert_eq!(r2.rowid, Some(2));
    assert!(cur.next_cell_ref().unwrap().is_none());
    assert_eq!(
        reader.reads.load(Ordering::Relaxed),
        1,
        "pages 2, 3, and 4 must all hit the single slab refill"
    );

    // 2. Slab miss + error invalidation on the SAME cursor: open at page 3 so the slab caches
    //    pages 3 and 4 (`visited = {3}`, page 4 is cached but unvisited). Resetting to page 1
    //    misses the slab and fails with an injected error, setting `valid_len = 0`; resetting to
    //    page 4 afterward must re-read from `reader` instead of serving stale slab bytes.
    let mut cur_inv = OwnedBtreeCursor::open(&reader, hdr, 4, 3, false).unwrap();
    let reads_before = reader.reads.load(Ordering::Relaxed);
    assert_eq!(reads_before, 2);
    reader.fail_next.store(true, Ordering::Relaxed);
    assert!(cur_inv.reset_root(1).is_err());
    assert_eq!(reader.reads.load(Ordering::Relaxed), reads_before + 1);
    cur_inv.reset_root(4).unwrap();
    assert_eq!(cur_inv.next_cell_ref().unwrap().unwrap().rowid, Some(2));
    assert_eq!(
        reader.reads.load(Ordering::Relaxed),
        reads_before + 2,
        "failed refill must invalidate slab so previously cached page 4 re-reads"
    );

    // 3. `page_size == 65_536` (still `< READ_AHEAD_BYTES`): EOF tail clamps to file size (2 pages).
    let ps64 = 65_536usize;
    let mut db64 = vec![0u8; ps64 * 2];
    db64[..ps64].copy_from_slice(&minimal_db(ps64 as u32));
    db64[28..32].copy_from_slice(&2u32.to_be_bytes());
    db64[ps64] = btree::PAGE_LEAF_TABLE;
    db64[ps64 + 3..ps64 + 5].copy_from_slice(&1u16.to_be_bytes());
    let c64 = ps64 - 4;
    db64[ps64 + 5..ps64 + 7].copy_from_slice(&(c64 as u16).to_be_bytes());
    db64[ps64 + 8..ps64 + 10].copy_from_slice(&(c64 as u16).to_be_bytes());
    db64[ps64 + c64..ps64 + c64 + 4].copy_from_slice(&[2, 7, 2, 9]);
    let hdr64 = SqliteHeader::parse(&db64).unwrap();
    let reader64 = NonSliceReader {
        data: db64,
        reads: AtomicUsize::new(0),
        fail_next: AtomicBool::new(false),
    };
    let mut cur64 = OwnedBtreeCursor::open(&reader64, hdr64, 2, 2, false).unwrap();
    assert_eq!(cur64.next_cell_ref().unwrap().unwrap().rowid, Some(7));
    assert!(cur64.next_cell_ref().unwrap().is_none());
    assert_eq!(reader64.reads.load(Ordering::Relaxed), 1);
    assert!(cur64.retained_bytes() >= ps64);
    // Page buffer (64 KiB) + slab clamped to EOF tail (64 KiB) + small metadata << 192 KiB.
    assert!(
        cur64.retained_bytes() < 192 * 1024,
        "64 KiB tail slab should not allocate 128 KiB; retained_bytes={}",
        cur64.retained_bytes()
    );

    // 4. EOF tail clamping with trailing partial bytes (`< ps`): slab reads up to EOF cleanly.
    let mut db_tail = vec![0u8; ps * 4 + 256];
    db_tail[..ps * 4].copy_from_slice(&reader.data);
    let reader_tail = NonSliceReader {
        data: db_tail,
        reads: AtomicUsize::new(0),
        fail_next: AtomicBool::new(false),
    };
    let mut cur_tail = OwnedBtreeCursor::open(&reader_tail, hdr, 4, 2, false).unwrap();
    assert_eq!(cur_tail.next_cell_ref().unwrap().unwrap().rowid, Some(1));
    assert_eq!(cur_tail.next_cell_ref().unwrap().unwrap().rowid, Some(2));
    assert!(cur_tail.next_cell_ref().unwrap().is_none());
    assert_eq!(reader_tail.reads.load(Ordering::Relaxed), 1);
    assert!(cur_tail.retained_bytes() < 128 * 1024);
}

#[test]
fn row_projection_ddlless_oob_slot_is_safe() {
    let tbl = SqliteTableInfo {
        name: "nosql".into(),
        root_page: 2,
        is_internal: false,
        is_virtual: false,
        without_rowid: false,
        strict: false,
        columns: Vec::new(),
        rowid_alias_col: None,
        storage_to_ddl: Vec::new(),
    };
    let proj = RowProjection::new(&tbl, Some(&[0, usize::MAX, record::MAX_RECORD_COLUMNS]));
    assert!(proj.has_non_storage_out);
    assert_eq!(proj.out_storage_slot, vec![0, u32::MAX, u32::MAX]);
    assert!(proj.need_storage.len() <= record::MAX_RECORD_COLUMNS);
    assert_eq!(proj.max_needed_slot, Some(0));
}
