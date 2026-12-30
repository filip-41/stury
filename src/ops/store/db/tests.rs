use super::*;
use crate::host::WriteAt;
use crate::ops::store::test_vfs::MemStoreVfs;
use crate::ops::store::wire::SUPERBLOCK_SLOT_LEN;
use core::sync::atomic::AtomicBool;

fn user_cols() -> Vec<ColumnSpec> {
    vec![
        ColumnSpec {
            name: String::from("id"),
            logical_type: LogicalType::Int64,
            nullable: false,
        },
        ColumnSpec {
            name: String::from("name"),
            logical_type: LogicalType::Utf8,
            nullable: true,
        },
        ColumnSpec {
            name: String::from("score"),
            logical_type: LogicalType::Float64,
            nullable: true,
        },
    ]
}
fn test_opts() -> DbOptions {
    let mut o = DbOptions::read_write();
    (
        o.page_size_exp,
        o.vlog_threshold_bytes,
        o.auto_maintenance_mult,
    ) = (12, 128, 0);
    o
}

struct FaultFile {
    inner: Box<dyn StoreFile>,
    fail_sync: Arc<AtomicBool>,
    fail_enospc: Arc<AtomicBool>,
}
impl ReadAt for FaultFile {
    fn len(&self) -> u64 {
        self.inner.len()
    }
    fn read_exact_at(&self, o: u64, b: &mut [u8]) -> Result<(), IoError> {
        self.inner.read_exact_at(o, b)
    }
}
impl WriteAt for FaultFile {
    fn write_at(&self, o: u64, b: &[u8]) -> Result<usize, IoError> {
        if self.fail_enospc.load(Ordering::Acquire) {
            return Err(IoError::StorageFull);
        }
        self.inner.write_at(o, b)
    }
}
impl StoreFile for FaultFile {
    fn set_len(&self, n: u64) -> Result<(), IoError> {
        self.inner.set_len(n)
    }
    fn sync_data(&self) -> Result<(), IoError> {
        if self.fail_sync.load(Ordering::Acquire) {
            return Err(IoError::Other);
        }
        self.inner.sync_data()
    }
    fn sync_all(&self) -> Result<(), IoError> {
        self.sync_data()
    }
}
struct FaultVfs {
    inner: MemStoreVfs,
    fail_sync: Arc<AtomicBool>,
    fail_enospc: Arc<AtomicBool>,
}
impl FaultVfs {
    fn new() -> Self {
        Self {
            inner: MemStoreVfs::new(),
            fail_sync: Arc::new(AtomicBool::new(false)),
            fail_enospc: Arc::new(AtomicBool::new(false)),
        }
    }
}
impl StoreVfs for FaultVfs {
    fn open_file(&self, n: &str) -> Result<Box<dyn StoreFile>, IoError> {
        Ok(Box::new(FaultFile {
            inner: self.inner.open_file(n)?,
            fail_sync: Arc::clone(&self.fail_sync),
            fail_enospc: Arc::clone(&self.fail_enospc),
        }))
    }
    fn open_read_only(&self, n: &str) -> Result<Box<dyn ReadAt>, IoError> {
        self.inner.open_read_only(n)
    }
    fn create_file(&self, n: &str) -> Result<Box<dyn StoreFile>, IoError> {
        Ok(Box::new(FaultFile {
            inner: self.inner.create_file(n)?,
            fail_sync: Arc::clone(&self.fail_sync),
            fail_enospc: Arc::clone(&self.fail_enospc),
        }))
    }
    fn rename(&self, f: &str, t: &str) -> Result<(), IoError> {
        self.inner.rename(f, t)
    }
    fn remove_file(&self, n: &str) -> Result<(), IoError> {
        self.inner.remove_file(n)
    }
    fn read_dir_names(&self) -> Result<Vec<String>, IoError> {
        self.inner.read_dir_names()
    }
    fn sync_dir(&self) -> Result<(), IoError> {
        if self.fail_sync.load(Ordering::Acquire) {
            return Err(IoError::Other);
        }
        self.inner.sync_dir()
    }
    fn try_lock_exclusive(&self, n: &str) -> Result<Box<dyn StoreLock>, IoError> {
        self.inner.try_lock_exclusive(n)
    }
    fn try_lock_shared(&self, n: &str) -> Result<Box<dyn StoreLock>, IoError> {
        self.inner.try_lock_shared(n)
    }
}

#[test]
fn write_tx_ryow_savepoints_snapshot_isolation_flush_and_drop_table() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    assert_eq!(db.state(), EngineState::Ready);
    assert_eq!(db.advance_logical_clock(100), 100);
    assert_eq!(db.advance_logical_clock(0), 100);
    assert_eq!(db.advance_logical_clock(1u64 << 32), 1u64 << 32);

    let mut w = db.begin_write().unwrap();
    assert_eq!(w.create_table("users", user_cols(), vec![0]).unwrap(), 1);
    w.put(
        "users",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("alice".into()),
            ScalarValue::Float64(10.0),
        ],
    )
    .unwrap();
    let sp = w.savepoint();
    w.put(
        "users",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("tmp".into()),
            ScalarValue::Float64(99.0),
        ],
    )
    .unwrap();
    w.put(
        "users",
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("bob_tmp".into()),
            ScalarValue::Float64(20.0),
        ],
    )
    .unwrap();
    w.rollback_to(sp);
    assert_eq!(w.get("users", &[ScalarValue::Int64(2)]).unwrap(), None);
    assert_eq!(
        w.get("users", &[ScalarValue::Int64(1)]).unwrap().unwrap()[1],
        ScalarValue::Utf8("alice".into())
    );
    assert_eq!(w.commit().unwrap(), 1);

    let snap1 = db.begin_read().unwrap();
    assert_eq!(snap1.snapshot_seq(), 1);
    assert_eq!(db.status().active_snapshots, 1);

    let batch = rows_to_owned_batch(
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("alice_v2".into()),
                ScalarValue::Float64(25.0),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("bob".into()),
                ScalarValue::Float64(30.0),
            ],
        ],
        &[LogicalType::Int64, LogicalType::Utf8, LogicalType::Float64],
    )
    .unwrap();
    let mut w2 = db.begin_write().unwrap();
    assert_eq!(w2.put_batch("users", &batch).unwrap(), 2);
    assert_eq!(w2.commit().unwrap(), 2);
    assert_eq!(db.flush_and_checkpoint().unwrap().flushed_rows, 3);

    let mut w3 = db.begin_write().unwrap();
    w3.delete("users", &[ScalarValue::Int64(1)]).unwrap();
    w3.put(
        "users",
        vec![
            ScalarValue::Int64(3),
            ScalarValue::Utf8("carol".into()),
            ScalarValue::Float64(40.0),
        ],
    )
    .unwrap();
    assert_eq!(w3.commit().unwrap(), 3);
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    assert_eq!(
        snap1
            .get("users", &[ScalarValue::Int64(1)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("alice".into())
    );
    assert_eq!(snap1.scan_rows("users").unwrap().len(), 1);

    let mut w4 = db.begin_write().unwrap();
    w4.drop_table("users").unwrap();
    assert_eq!(w4.commit().unwrap(), 4);
    assert!(snap1.table_def("users").is_some());
    drop(snap1);

    let snap4 = db.begin_read().unwrap();
    assert!(snap4.table_def("users").is_none());
    assert!(matches!(
        snap4.get("users", &[ScalarValue::Int64(2)]),
        Err(DbError::NotFound(_))
    ));
    drop(snap4);

    db.compact_all().unwrap();
    assert_eq!(db.status().live_sty_segments, 0);
    let rep = db.verify().unwrap();
    assert_eq!(
        rep.verified_index_pages + rep.free_index_pages,
        db.status().index_allocated_pages
    );
    db.close().unwrap();
    assert_eq!(db.state(), EngineState::Closed);
}

#[test]
fn drop_table_reopen_compact_all_does_not_wedge_or_leak() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("t1", user_cols(), vec![0]).unwrap();
    w.create_table("t2", user_cols(), vec![0]).unwrap();
    for i in 1..=5i64 {
        w.put(
            "t1",
            vec![
                ScalarValue::Int64(i),
                ScalarValue::Utf8(format!("a{i}")),
                ScalarValue::Float64(1.0),
            ],
        )
        .unwrap();
        w.put(
            "t2",
            vec![
                ScalarValue::Int64(i),
                ScalarValue::Utf8(format!("b{i}")),
                ScalarValue::Float64(2.0),
            ],
        )
        .unwrap();
    }
    w.commit().unwrap();
    db.flush_and_checkpoint().unwrap();

    let mut w2 = db.begin_write().unwrap();
    w2.drop_table("t1").unwrap();
    w2.put(
        "t2",
        vec![
            ScalarValue::Int64(6),
            ScalarValue::Utf8("b6".into()),
            ScalarValue::Float64(3.0),
        ],
    )
    .unwrap();
    w2.commit().unwrap();
    db.flush_and_checkpoint().unwrap();
    db.close().unwrap();

    let db2 = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let stats = db2.compact_all().unwrap();
    assert!(stats.merged_segments >= 2);
    assert_eq!(db2.status().live_sty_segments, 1);
    assert!(db2.verify().is_ok());
    db2.close().unwrap();
}

#[test]
fn optimistic_tx_fcw_get_for_update_savepoints_and_disjoint_ddl() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("kv", user_cols(), vec![0]).unwrap();
    w.put(
        "kv",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("init".into()),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    w.commit().unwrap();

    let (mut t1, mut t2, mut t3, mut t4, mut t_readlock) = (
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
    );
    t1.put(
        "kv",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("t1".into()),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    t2.put(
        "kv",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("t2".into()),
            ScalarValue::Float64(3.0),
        ],
    )
    .unwrap();
    let sp = t3.savepoint();
    t3.put(
        "kv",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("rolled_back".into()),
            ScalarValue::Float64(0.0),
        ],
    )
    .unwrap();
    t3.rollback_to(sp);
    t3.put(
        "kv",
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("t3".into()),
            ScalarValue::Float64(4.0),
        ],
    )
    .unwrap();
    assert!(
        t4.get_for_update("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .is_some()
    );
    t4.put(
        "kv",
        vec![
            ScalarValue::Int64(3),
            ScalarValue::Utf8("t4".into()),
            ScalarValue::Float64(5.0),
        ],
    )
    .unwrap();
    assert!(
        t_readlock
            .get_for_update("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .is_some()
    );

    assert!(t1.commit().is_ok());
    assert_eq!(t2.commit(), Err(TxError::WriteConflict));
    assert!(t3.commit().is_ok());
    assert_eq!(t4.commit(), Err(TxError::WriteConflict));
    assert_eq!(t_readlock.commit(), Err(TxError::WriteConflict));

    let (mut da, mut db_tx) = (
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
    );
    da.create_table("a", user_cols(), vec![0]).unwrap();
    db_tx.create_table("b", user_cols(), vec![0]).unwrap();
    assert!(da.commit().is_ok());
    assert!(db_tx.commit().is_ok());
}

#[test]
fn wal_crash_recovery_cp01_cp05_cp07_cp08_vlog_gc_and_bitrot() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    assert!(matches!(
        DbEngine::open(vfs.clone(), test_opts()),
        Err(DbError::Locked)
    ));

    let (big_v1, big_v2) = ("V".repeat(256), "W".repeat(256));
    let mut w = db.begin_write().unwrap();
    w.create_table("blobs", user_cols(), vec![0]).unwrap();
    w.put(
        "blobs",
        vec![
            ScalarValue::Int64(10),
            ScalarValue::Utf8(big_v1.clone()),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    w.put(
        "blobs",
        vec![
            ScalarValue::Int64(20),
            ScalarValue::Utf8(big_v1.clone()),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    w.commit().unwrap();
    let mut w2 = db.begin_write().unwrap();
    w2.put(
        "blobs",
        vec![
            ScalarValue::Int64(10),
            ScalarValue::Utf8(big_v2.clone()),
            ScalarValue::Float64(3.0),
        ],
    )
    .unwrap();
    w2.commit().unwrap();

    drop(db);
    for (fname, garbage) in [
        (
            SegmentKind::Wal.file_name(3),
            vec![0xDE, 0xAD, 0xBE, 0xEF, 0x42],
        ),
        (
            SegmentKind::Manifest.file_name(1),
            vec![0xBA, 0xAD, 0xF0, 0x0D],
        ),
        (SegmentKind::Index.file_name(2), vec![0xAA; 4096]),
    ] {
        let mut raw = vfs.raw_bytes(&fname).unwrap();
        raw.extend_from_slice(&garbage);
        vfs.overwrite_raw(&fname, raw);
    }
    let vname = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .find(|n| matches!(parse_segment_name(n), Some((SegmentKind::VLog, _))))
        .unwrap();
    let mut vraw = vfs.raw_bytes(&vname).unwrap();
    vraw.extend_from_slice(&[0x53, 0x54, 0x59, 0x56, 0xFF]);
    vfs.overwrite_raw(&vname, vraw);
    let mut cur_raw = vfs.raw_bytes(CURRENT_FILE_NAME).unwrap();
    cur_raw[SUPERBLOCK_SLOT_LEN + 10] ^= 0xFF;
    vfs.overwrite_raw(CURRENT_FILE_NAME, cur_raw);
    vfs.overwrite_raw(&SegmentKind::Sty.file_name(999), b"orphan".to_vec());

    let db2 = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    assert!(vfs.raw_bytes(&SegmentKind::Sty.file_name(999)).is_none());
    let r = db2.begin_read().unwrap();
    assert_eq!(
        r.get("blobs", &[ScalarValue::Int64(10)]).unwrap().unwrap()[1],
        ScalarValue::Utf8(big_v2)
    );
    assert_eq!(
        r.get("blobs", &[ScalarValue::Int64(20)]).unwrap().unwrap()[1],
        ScalarValue::Utf8(big_v1)
    );
    drop(r);

    let cstats = db2.compact_all().unwrap();
    assert!(cstats.vlog_relocated_bytes > 0 && cstats.unlinked_files > 0);
    assert!(db2.verify().is_ok());
    db2.close().unwrap();

    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    assert_eq!(ro.state(), EngineState::ReadOnly);
    assert!(matches!(ro.begin_write(), Err(TxError::ReadOnly)));
    assert!(ro.verify().is_ok());

    let live_vlg = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .find(|n| matches!(parse_segment_name(n), Some((SegmentKind::VLog, _))))
        .unwrap();
    let mut bad = vfs.raw_bytes(&live_vlg).unwrap();
    bad[40] ^= 0x80;
    vfs.overwrite_raw(&live_vlg, bad);
    assert!(matches!(ro.verify(), Err(DbError::ChecksumMismatch(_))));
    assert!(matches!(
        DbEngine::open(vfs, test_opts()),
        Err(DbError::ChecksumMismatch(_))
    ));
}

#[test]
fn enospc_clean_abort_fsyncgate_poison_and_maintenance_stepper() {
    let fvfs = Arc::new(FaultVfs::new());
    let mut opts = test_opts();
    (opts.memtable_flush_bytes, opts.l0_compaction_trigger) = (64, 2);
    let db = DbEngine::open(fvfs.clone(), opts.clone()).unwrap();

    let mut w = db.begin_write().unwrap();
    w.create_table("t", user_cols(), vec![0]).unwrap();
    w.put(
        "t",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    assert_eq!(w.commit().unwrap(), 1);

    fvfs.fail_enospc.store(true, Ordering::Release);
    let mut w_full = db.begin_write().unwrap();
    w_full
        .put(
            "t",
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("b".into()),
                ScalarValue::Float64(2.0),
            ],
        )
        .unwrap();
    assert_eq!(
        w_full.commit(),
        Err(TxError::Db(DbError::Io(IoError::StorageFull)))
    );
    assert_eq!(db.state(), EngineState::Ready);
    assert_eq!(db.status().published_commit_seq, 1);
    assert_eq!(
        db.flush_and_checkpoint(),
        Err(DbError::Io(IoError::StorageFull))
    );
    assert_eq!(db.state(), EngineState::Ready);

    fvfs.fail_enospc.store(false, Ordering::Release);
    let mut w_ok = db.begin_write().unwrap();
    w_ok.put(
        "t",
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("b".into()),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    assert_eq!(w_ok.commit().unwrap(), 2);
    assert_eq!(db.step_maintenance(100).unwrap().flushed_rows, 0);
    assert!(db.step_maintenance(8192).unwrap().flushed_rows > 0);
    assert!(db.verify().is_ok());

    fvfs.fail_sync.store(true, Ordering::Release);
    let mut w_boom = db.begin_write().unwrap();
    w_boom
        .put(
            "t",
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Utf8("c".into()),
                ScalarValue::Float64(3.0),
            ],
        )
        .unwrap();
    assert_eq!(w_boom.commit(), Err(TxError::IoPoisoned));
    assert_eq!(db.state(), EngineState::IoPoisoned);
    assert!(matches!(db.begin_write(), Err(TxError::IoPoisoned)));
    assert!(matches!(db.close(), Err(DbError::IoPoisoned)));
    drop(db);

    fvfs.fail_sync.store(false, Ordering::Release);
    let db_rec = DbEngine::open(fvfs, opts).unwrap();
    let r = db_rec.begin_read().unwrap();
    assert!(r.get("t", &[ScalarValue::Int64(1)]).unwrap().is_some());
    assert!(r.get("t", &[ScalarValue::Int64(2)]).unwrap().is_some());
}

#[test]
fn variant_dictionary_metadata_survives_flush_and_scan() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let obj = ScalarValue::Struct(vec![
        (Box::from("city"), ScalarValue::Utf8("zurich".into())),
        (Box::from("pop"), ScalarValue::Int64(420_000)),
    ]);
    let v_scalar =
        crate::model::columnar::variant_column_from_scalars(&[obj]).slice_row_typed_scalar(0);
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "docs",
        vec![
            ColumnSpec {
                name: String::from("id"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("doc"),
                logical_type: LogicalType::Variant,
                nullable: true,
            },
        ],
        vec![0],
    )
    .unwrap();
    w.put("docs", vec![ScalarValue::Int64(1), v_scalar.clone()])
        .unwrap();
    w.commit().unwrap();
    db.flush_and_checkpoint().unwrap();

    let r = db.begin_read().unwrap();
    assert_eq!(
        r.get("docs", &[ScalarValue::Int64(1)]).unwrap().unwrap()[1],
        v_scalar
    );
    assert_eq!(
        r.scan_table("docs", None, &NeverCancel).unwrap()[0].columns[1].slice_row_typed_scalar(0),
        v_scalar
    );
}

#[test]
fn write_tx_is_owned_and_try_begin_write_returns_busy() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let w1: WriteTx = db.try_begin_write().unwrap();
    assert!(matches!(db.try_begin_write(), Err(TxError::Busy)));
    drop(w1);
    let w2: WriteTx = db.try_begin_write().unwrap();
    w2.commit().unwrap();
    assert!(db.try_begin_write().is_ok());
}

#[test]
fn buffered_close_does_not_mark_clean_and_recovers_torn_wal_tail() {
    let vfs: Arc<dyn StoreVfs> = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    opts.durability = Durability::Buffered;
    let db = DbEngine::open(Arc::clone(&vfs), opts.clone()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "t",
        vec![
            ColumnSpec {
                name: String::from("id"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("v"),
                logical_type: LogicalType::Utf8,
                nullable: false,
            },
        ],
        vec![0],
    )
    .unwrap();
    w.put(
        "t",
        vec![ScalarValue::Int64(1), ScalarValue::Utf8("alpha".into())],
    )
    .unwrap();
    w.commit().unwrap();
    db.close().unwrap();

    let slot =
        read_superblock_quorum(vfs.open_read_only(CURRENT_FILE_NAME).unwrap().as_ref()).unwrap();
    assert_eq!(
        slot.state_flags & SUPERBLOCK_FLAG_CLEAN_SHUTDOWN,
        0,
        "Buffered close must not write SUPERBLOCK_FLAG_CLEAN_SHUTDOWN with unsynced WAL"
    );

    // Simulate a torn WAL tail after crash-after-close.
    let wal_name = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .find(|n| n.starts_with("WAL-"))
        .expect("live WAL file");
    let wf = vfs.open_file(&wal_name).unwrap();
    let cur_len = wf.len();
    wf.write_all_at(cur_len, &[0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])
        .unwrap();
    drop(wf);

    let db2 = DbEngine::open(Arc::clone(&vfs), opts).unwrap();
    let rep = db2.verify().unwrap();
    assert!(rep.generation >= 1);
    let r = db2.begin_read().unwrap();
    assert_eq!(
        r.get("t", &[ScalarValue::Int64(1)]).unwrap(),
        Some(vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("alpha".into())
        ])
    );
}

#[test]
fn stripe_cache_budget_enforces_cap_and_releases_on_drop() {
    let budget = StripeCacheBudget::new(8192);
    let g1 = budget.try_reserve(4096).expect("first 4KiB fits");
    assert_eq!(budget.used_bytes(), 4096);
    let g2 = budget.try_reserve(4096).expect("second 4KiB fits");
    assert_eq!(budget.used_bytes(), 8192);
    assert!(budget.try_reserve(1).is_none(), "budget cap enforced");
    drop(g1);
    assert_eq!(budget.used_bytes(), 4096);
    let g3 = budget.try_reserve(4096).expect("freed slot reusable");
    assert_eq!(budget.used_bytes(), 8192);
    drop(g2);
    drop(g3);
    assert_eq!(budget.used_bytes(), 0);
}

#[test]
fn tx_overlay_lazy_ryow_index_handles_interleaved_gets_and_rollbacks() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "kv",
        vec![
            ColumnSpec {
                name: String::from("k"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("v"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
        ],
        vec![0],
    )
    .unwrap();
    for i in 0..128i64 {
        w.put(
            "kv",
            vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)],
        )
        .unwrap();
    }
    for i in 0..128i64 {
        assert_eq!(
            w.get("kv", &[ScalarValue::Int64(i)]).unwrap(),
            Some(vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
        );
    }
    let sp = w.savepoint();
    w.put("kv", vec![ScalarValue::Int64(5), ScalarValue::Int64(999)])
        .unwrap();
    w.delete("kv", &[ScalarValue::Int64(6)]).unwrap();
    assert_eq!(
        w.get("kv", &[ScalarValue::Int64(5)]).unwrap(),
        Some(vec![ScalarValue::Int64(5), ScalarValue::Int64(999)])
    );
    assert_eq!(w.get("kv", &[ScalarValue::Int64(6)]).unwrap(), None);
    w.rollback_to(sp);
    assert_eq!(
        w.get("kv", &[ScalarValue::Int64(5)]).unwrap(),
        Some(vec![ScalarValue::Int64(5), ScalarValue::Int64(50)])
    );
    assert_eq!(
        w.get("kv", &[ScalarValue::Int64(6)]).unwrap(),
        Some(vec![ScalarValue::Int64(6), ScalarValue::Int64(60)])
    );
    w.commit().unwrap();

    let mut opt = db.begin_optimistic_tx().unwrap();
    opt.put("kv", vec![ScalarValue::Int64(1), ScalarValue::Int64(777)])
        .unwrap();
    opt.delete("kv", &[ScalarValue::Int64(2)]).unwrap();
    assert_eq!(
        opt.get("kv", &[ScalarValue::Int64(1)]).unwrap(),
        Some(vec![ScalarValue::Int64(1), ScalarValue::Int64(777)])
    );
    assert_eq!(opt.get("kv", &[ScalarValue::Int64(2)]).unwrap(), None);
    assert_eq!(
        opt.get("kv", &[ScalarValue::Int64(3)]).unwrap(),
        Some(vec![ScalarValue::Int64(3), ScalarValue::Int64(30)])
    );
    opt.commit().unwrap();
}

#[test]
fn point_lookup_hot_epoch_mvcc_rotation_composite_and_heap_keys() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();

    // Table 1: single Int64 PK, Table 2: composite (Utf8, Int64) PK including >64B heap keys & NUL
    let mut w = db.begin_write().unwrap();
    w.create_table("nums", user_cols(), vec![0]).unwrap();
    w.create_table(
        "comp",
        vec![
            ColumnSpec {
                name: String::from("k1"),
                logical_type: LogicalType::Utf8,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("k2"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("val"),
                logical_type: LogicalType::Int64,
                nullable: true,
            },
        ],
        vec![0, 1],
    )
    .unwrap();
    for i in 0..300i64 {
        w.put(
            "nums",
            vec![
                ScalarValue::Int64(i),
                if i % 7 == 0 {
                    ScalarValue::Null
                } else {
                    ScalarValue::Utf8(format!("u{i}"))
                },
                ScalarValue::Float64(i as f64 * 1.5),
            ],
        )
        .unwrap();
    }
    let long_key = "k".repeat(80);
    let nul_key = String::from("a\0b");
    w.put(
        "comp",
        vec![
            ScalarValue::Utf8(long_key.clone()),
            ScalarValue::Int64(7),
            ScalarValue::Int64(777),
        ],
    )
    .unwrap();
    w.put(
        "comp",
        vec![
            ScalarValue::Utf8(nul_key.clone()),
            ScalarValue::Int64(3),
            ScalarValue::Null,
        ],
    )
    .unwrap();
    w.commit().unwrap();
    db.flush_and_checkpoint().unwrap();

    // Pin snapshot BEFORE updates + flush + compact; warm its `IdxHotEpoch` & `single_stripe`.
    let snap_old = db.begin_read().unwrap();
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1, 2]))
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8(String::from("u10")),
            ScalarValue::Float64(15.0)
        ])
    );
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(7)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Null])
    );
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[]))
            .unwrap(),
        Some(Vec::new())
    );
    assert_eq!(
        snap_old
            .get_projected(
                "comp",
                &[ScalarValue::Utf8(long_key.clone()), ScalarValue::Int64(7)],
                Some(&[2]),
            )
            .unwrap(),
        Some(vec![ScalarValue::Int64(777)])
    );
    assert_eq!(
        snap_old
            .get_projected(
                "comp",
                &[ScalarValue::Utf8(nul_key.clone()), ScalarValue::Int64(3)],
                Some(&[2]),
            )
            .unwrap(),
        Some(vec![ScalarValue::Null])
    );

    // Mutate, delete, flush, and compact while `snap_old` is still pinned.
    let mut w2 = db.begin_write().unwrap();
    w2.put(
        "nums",
        vec![
            ScalarValue::Int64(10),
            ScalarValue::Utf8(String::from("updated")),
            ScalarValue::Float64(99.0),
        ],
    )
    .unwrap();
    w2.delete("nums", &[ScalarValue::Int64(20)]).unwrap();
    w2.commit().unwrap();

    // Check mixed memtable + checkpointed lookups before flush.
    let snap_mem = db.begin_read().unwrap();
    assert_eq!(
        snap_mem
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Utf8(String::from("updated"))])
    );
    assert_eq!(
        snap_mem
            .get_projected("nums", &[ScalarValue::Int64(20)], Some(&[1]))
            .unwrap(),
        None
    );
    assert_eq!(
        snap_mem
            .get_projected("nums", &[ScalarValue::Int64(11)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Utf8(String::from("u11"))])
    );
    drop(snap_mem);

    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    // New snapshot sees updated values via rotated `IdxHotEpoch`; `snap_old` still sees old snapshot.
    let snap_new = db.begin_read().unwrap();
    assert_eq!(
        snap_new
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1, 2]))
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8(String::from("updated")),
            ScalarValue::Float64(99.0)
        ])
    );
    assert_eq!(
        snap_new
            .get_projected("nums", &[ScalarValue::Int64(20)], Some(&[1]))
            .unwrap(),
        None
    );
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1, 2]))
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8(String::from("u10")),
            ScalarValue::Float64(15.0)
        ])
    );
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(20)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Utf8(String::from("u20"))])
    );
    drop(snap_old);
    drop(snap_new);
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn unbounded_snapshots_over_64_and_gc_horizon() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("items", user_cols(), vec![0]).unwrap();
    w.put(
        "items",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("v1".into()),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    assert_eq!(w.commit().unwrap(), 1);

    let mut snaps = Vec::with_capacity(100);
    for _ in 0..100 {
        snaps.push(db.begin_read().unwrap());
    }
    let st = db.status();
    assert_eq!(st.active_snapshots, 100);
    assert_eq!(st.min_active_snapshot_seq, Some(1));

    let mut w2 = db.begin_write().unwrap();
    w2.put(
        "items",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("v2".into()),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    assert_eq!(w2.commit().unwrap(), 2);
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    // Drop the first 64 fast-slot snapshots; overflow slots must still pin seq 1!
    snaps.drain(0..64);
    let st2 = db.status();
    assert_eq!(st2.active_snapshots, 36);
    assert_eq!(st2.min_active_snapshot_seq, Some(1));

    for snap in &snaps {
        assert_eq!(snap.read_seq(), 1);
        assert_eq!(
            snap.get("items", &[ScalarValue::Int64(1)])
                .unwrap()
                .unwrap()[1],
            ScalarValue::Utf8("v1".into())
        );
    }

    drop(snaps);
    let st3 = db.status();
    assert_eq!(st3.active_snapshots, 0);
    assert_eq!(st3.min_active_snapshot_seq, None);
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn cross_handle_ro_refresh_and_deferred_gc() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("kv", user_cols(), vec![0]).unwrap();
    w.put(
        "kv",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("alpha".into()),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

    // RW handle rejects refresh().
    assert!(matches!(rw.refresh(), Err(DbError::InvalidArgument(_))));

    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    // RO handle holds shared GC.lock.
    assert_eq!(
        vfs.try_lock_exclusive(GC_LOCK_FILE_NAME).err(),
        Some(IoError::WouldBlock)
    );
    assert!(!ro.refresh().unwrap());

    let old_snap = ro.begin_read().unwrap();
    assert_eq!(
        old_snap
            .get("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("alpha".into())
    );

    let old_files: BTreeSet<String> = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .filter(|n| parse_segment_name(n).is_some())
        .collect();

    // Mutate, flush, and compact on RW while RO holds shared GC.lock.
    for i in 0..5i64 {
        let mut wi = rw.begin_write().unwrap();
        wi.put(
            "kv",
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8(format!("alpha_v{i}")),
                ScalarValue::Float64(i as f64),
            ],
        )
        .unwrap();
        wi.put(
            "kv",
            vec![
                ScalarValue::Int64(100 + i),
                ScalarValue::Utf8("x".repeat(256)),
                ScalarValue::Float64(i as f64),
            ],
        )
        .unwrap();
        wi.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
    }
    rw.compact_all().unwrap();

    // Every segment file that existed before RO opened must still be intact.
    let mid_files: BTreeSet<String> = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .filter(|n| parse_segment_name(n).is_some())
        .collect();
    assert!(
        old_files.is_subset(&mid_files),
        "deferred GC must preserve files visible to RO: missing {:?}",
        old_files.difference(&mid_files).collect::<Vec<_>>()
    );

    // Old RO snapshot stays bit-exact; refresh advances to latest state.
    assert_eq!(
        old_snap
            .get("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("alpha".into())
    );
    assert!(ro.refresh().unwrap());
    assert!(!ro.refresh().unwrap());
    assert_eq!(
        old_snap
            .get("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("alpha".into())
    );
    let new_snap = ro.begin_read().unwrap();
    assert_eq!(
        new_snap
            .get("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("alpha_v4".into())
    );
    assert!(
        new_snap
            .get("kv", &[ScalarValue::Int64(104)])
            .unwrap()
            .is_some()
    );

    drop(old_snap);
    drop(new_snap);
    ro.close().unwrap();
    // GC.lock is released after RO closes.
    assert!(vfs.try_lock_exclusive(GC_LOCK_FILE_NAME).is_ok());
    rw.compact_all().unwrap();
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn ro_survives_many_rw_flips_without_overwriting_old_fb_or_pf_pages() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    {
        let mut w = rw.begin_write().unwrap();
        w.create_table("items", user_cols(), vec![0]).unwrap();
        for i in 0..40i64 {
            w.put(
                "items",
                vec![
                    ScalarValue::Int64(i),
                    ScalarValue::Utf8(format!("init_{i:04}")),
                    ScalarValue::Float64(i as f64),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
    }

    // Snapshot a fresh RO handle holding shared GC.lock across 6+ RW superblock flips.
    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    let old_snap = ro.begin_read().unwrap();
    let old_gen = ro.status().generation;
    let old_idx_name =
        SegmentKind::Index.file_name(rw.writer.with(|ws| ws.current_slot.index_file_id));
    let old_idx_len = rw.writer.with(|ws| ws.index_allocated_pages);

    for cycle in 1..=6i64 {
        let mut w = rw.begin_write().unwrap();
        for i in 0..40i64 {
            w.put(
                "items",
                vec![
                    ScalarValue::Int64(i),
                    ScalarValue::Utf8(format!("c{cycle}_{i:04}")),
                    ScalarValue::Float64((cycle * 100 + i) as f64),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
        rw.compact_all().unwrap();
    }
    let new_gen = rw.status().generation;
    assert!(
        new_gen >= old_gen + 6,
        "old_gen={old_gen} new_gen={new_gen}"
    );
    assert!(
        rw.writer.with(|ws| ws.index_allocated_pages) > old_idx_len,
        "INDEX must grow rather than reuse old_fb/old_pf_pages while GC.lock is held"
    );

    // Every pre-flip row must remain readable via a brand-new RO open against the old index pages
    // and via the pinned snapshot on the existing RO handle.
    assert!(vfs.raw_bytes(&old_idx_name).is_some());
    for i in 0..40i64 {
        assert_eq!(
            old_snap
                .get("items", &[ScalarValue::Int64(i)])
                .unwrap()
                .unwrap()[1],
            ScalarValue::Utf8(format!("init_{i:04}"))
        );
    }
    assert!(ro.verify().is_ok());

    drop(old_snap);
    ro.close().unwrap();
    let stats = rw.compact_all().unwrap();
    assert!(
        stats.reclaimed_pages > 0,
        "expected deferred pages reclaimed once GC.lock released"
    );
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn deferred_wal_and_manifest_unlinked_under_history_retention_seq() {
    let vfs = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    opts.history_retention_seq = 1;
    opts.manifest_rollover_bytes = 1;
    let rw = DbEngine::open(vfs.clone(), opts).unwrap();
    {
        let mut w = rw.begin_write().unwrap();
        w.create_table("t", user_cols(), vec![0]).unwrap();
        w.put(
            "t",
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("v1".into()),
                ScalarValue::Float64(1.0),
            ],
        )
        .unwrap();
        w.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
    }

    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    for i in 2..=4i64 {
        let mut w = rw.begin_write().unwrap();
        w.put(
            "t",
            vec![
                ScalarValue::Int64(i),
                ScalarValue::Utf8(format!("v{i}")),
                ScalarValue::Float64(i as f64),
            ],
        )
        .unwrap();
        w.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
    }
    let count_kind = |kind: SegmentKind| {
        vfs.read_dir_names()
            .unwrap()
            .into_iter()
            .filter(|n| parse_segment_name(n).is_some_and(|(k, _)| k == kind))
            .count()
    };
    assert!(count_kind(SegmentKind::Wal) > 1);
    assert!(count_kind(SegmentKind::Manifest) > 1);

    ro.close().unwrap();
    rw.compact_all().unwrap();
    assert_eq!(count_kind(SegmentKind::Wal), 1);
    assert_eq!(count_kind(SegmentKind::Manifest), 1);
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn tx_table_def_tracks_create_drop_and_rollback() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();

    let mut w = db.begin_write().unwrap();
    assert!(w.table_def("scratch").is_none());
    w.create_table("scratch", user_cols(), vec![0]).unwrap();
    assert_eq!(w.table_def("scratch").unwrap().name, "scratch");
    let sp = w.savepoint();
    w.drop_table("scratch").unwrap();
    assert!(w.table_def("scratch").is_none());
    w.rollback_to(sp);
    assert_eq!(w.table_def("scratch").unwrap().name, "scratch");
    w.put(
        "scratch",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8(String::from("ada")),
            ScalarValue::Float64(99.5),
        ],
    )
    .unwrap();
    w.commit().unwrap();

    let r = db.begin_read().unwrap();
    assert_eq!(
        r.get("scratch", &[ScalarValue::Int64(1)]).unwrap(),
        Some(vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8(String::from("ada")),
            ScalarValue::Float64(99.5),
        ])
    );
}

#[test]
fn close_with_active_external_ro_reader_keeps_verify_passing() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("u", user_cols(), vec![0]).unwrap();
    w.put(
        "u",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8(String::from("a")),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

    // External RO handle holds GC read lock so subsequent flush defers old WAL unlinking.
    let mut ro_opts = test_opts();
    ro_opts.read_only = true;
    ro_opts.create_if_missing = false;
    let ro = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, ro_opts).unwrap();

    let mut w2 = rw.begin_write().unwrap();
    w2.put(
        "u",
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8(String::from("b")),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    w2.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();
    rw.close().unwrap();

    // Verify must succeed while deferred retired WALs exist from active external RO reader.
    let rep = ro.verify().unwrap();
    assert_eq!(rep.live_tables, 1);
    drop(ro);
}

#[test]
fn intra_tx_vlog_overwrite_updates_vdead_and_live_rows_and_persists_stats() {
    let vfs = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    opts.vlog_threshold_bytes = 64;
    let db = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, opts.clone()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("t", user_cols(), vec![0]).unwrap();
    w.put(
        "t",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("x".repeat(200)),
            ScalarValue::Float64(1.0),
        ],
    )
    .unwrap();
    // Intra-tx overwrite of same PK must mark displaced VLog frame dead and not double-count live_rows.
    w.put(
        "t",
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("y".repeat(200)),
            ScalarValue::Float64(2.0),
        ],
    )
    .unwrap();
    w.commit().unwrap();
    assert_eq!(db.writer.with(|ws| ws.live_rows), 1);
    db.flush_and_checkpoint().unwrap();
    let dead_before = db
        .writer
        .with(|ws| ws.catalog.vlogs.values().map(|m| m.dead_bytes).sum::<u64>());
    assert!(dead_before > 0, "displaced VLog frame must count as dead");
    db.close().unwrap();

    let mut reopen_opts = opts;
    reopen_opts.create_if_missing = false;
    let db2 = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, reopen_opts).unwrap();
    let dead_after = db2
        .writer
        .with(|ws| ws.catalog.vlogs.values().map(|m| m.dead_bytes).sum::<u64>());
    assert_eq!(
        dead_after, dead_before,
        "VLog dead_bytes must persist across flush and reopen"
    );
    db2.close().unwrap();
}

#[test]
fn read_tx_get_projected_validates_pk_scalar_types() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs, test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "str_pk",
        vec![
            ColumnSpec {
                name: String::from("k"),
                logical_type: LogicalType::Utf8,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("v"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
        ],
        vec![0],
    )
    .unwrap();
    w.create_table("int_pk", user_cols(), vec![0]).unwrap();
    w.put(
        "str_pk",
        vec![ScalarValue::Utf8(String::from("a")), ScalarValue::Int64(7)],
    )
    .unwrap();
    w.commit().unwrap();

    let r = db.begin_read().unwrap();
    // Passing Int64 to Utf8 PK must NOT take the Int64 fast path silently; must return SchemaMismatch.
    assert!(matches!(
        r.get_projected("str_pk", &[ScalarValue::Int64(1)], None),
        Err(DbError::SchemaMismatch(_))
    ));
    // Passing Utf8 to Int64 PK must also return SchemaMismatch.
    assert!(matches!(
        r.get_projected("int_pk", &[ScalarValue::Utf8(String::from("a"))], None),
        Err(DbError::SchemaMismatch(_))
    ));
    assert_eq!(
        r.get_projected("str_pk", &[ScalarValue::Utf8(String::from("a"))], None)
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8(String::from("a")),
            ScalarValue::Int64(7)
        ])
    );
}
