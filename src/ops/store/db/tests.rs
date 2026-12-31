use super::*;
use crate::host::WriteAt;
use crate::ops::store::test_vfs::MemStoreVfs;

fn col(name: &str, logical_type: LogicalType, nullable: bool) -> ColumnSpec {
    ColumnSpec {
        name: String::from(name),
        logical_type,
        nullable,
    }
}

fn s_i64(v: i64) -> ScalarValue {
    ScalarValue::Int64(v)
}

fn s_str(v: &str) -> ScalarValue {
    ScalarValue::Utf8(String::from(v))
}

fn user_cols() -> Vec<ColumnSpec> {
    vec![
        col("id", LogicalType::Int64, false),
        col("name", LogicalType::Utf8, true),
        col("score", LogicalType::Float64, true),
    ]
}

fn urow(id: i64, name: &str, score: f64) -> Vec<ScalarValue> {
    vec![s_i64(id), s_str(name), ScalarValue::Float64(score)]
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

fn open_mem() -> Arc<DbEngine> {
    DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap()
}

fn seed_user_table(
    db: &Arc<DbEngine>,
    tbl: &str,
    rows: impl IntoIterator<Item = Vec<ScalarValue>>,
) {
    let mut w = db.begin_write().unwrap();
    w.create_table(tbl, user_cols(), vec![0]).unwrap();
    for r in rows {
        w.put(tbl, r).unwrap();
    }
    w.commit().unwrap();
}

fn setup_ro_fixture(
    opts: DbOptions,
    tbl: &str,
    rows: impl IntoIterator<Item = Vec<ScalarValue>>,
) -> (Arc<MemStoreVfs>, Arc<DbEngine>, Arc<DbEngine>) {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(vfs.clone(), opts).unwrap();
    seed_user_table(&rw, tbl, rows);
    rw.flush_and_checkpoint().unwrap();
    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    (vfs, rw, ro)
}

#[test]
fn optimistic_tx_fcw_get_for_update_savepoints_and_disjoint_ddl() {
    let db = open_mem();
    seed_user_table(&db, "kv", [urow(1, "init", 1.0)]);

    let [mut t1, mut t2, mut t3, mut t4, mut t_readlock] =
        core::array::from_fn(|_| db.begin_optimistic_tx().unwrap());
    t1.put("kv", urow(1, "t1", 2.0)).unwrap();
    t2.put("kv", urow(1, "t2", 3.0)).unwrap();
    let sp = t3.savepoint();
    t3.put("kv", urow(1, "rolled_back", 0.0)).unwrap();
    t3.rollback_to(sp);
    t3.put("kv", urow(2, "t3", 4.0)).unwrap();
    assert!(t4.get_for_update("kv", &[s_i64(1)]).unwrap().is_some());
    t4.put("kv", urow(3, "t4", 5.0)).unwrap();
    assert!(
        t_readlock
            .get_for_update("kv", &[s_i64(1)])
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
    assert!(da.commit().is_ok() && db_tx.commit().is_ok());
}

#[test]
fn enospc_clean_abort_fsyncgate_poison_and_maintenance_stepper() {
    let fvfs = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    (opts.memtable_flush_bytes, opts.l0_compaction_trigger) = (64, 2);
    let db = DbEngine::open(fvfs.clone(), opts.clone()).unwrap();

    let mut w = db.begin_write().unwrap();
    w.create_table("t", user_cols(), vec![0]).unwrap();
    w.put("t", urow(1, "a", 1.0)).unwrap();
    assert_eq!(w.commit().unwrap(), 1);

    fvfs.fail_enospc.store(true, Ordering::Release);
    let mut w_full = db.begin_write().unwrap();
    w_full.put("t", urow(2, "b", 2.0)).unwrap();
    assert_eq!(
        w_full.commit(),
        Err(TxError::Db(DbError::Io(IoError::StorageFull)))
    );
    assert_eq!(
        (db.state(), db.status().published_commit_seq),
        (EngineState::Ready, 1)
    );
    assert_eq!(
        db.flush_and_checkpoint(),
        Err(DbError::Io(IoError::StorageFull))
    );
    assert_eq!(db.state(), EngineState::Ready);

    fvfs.fail_enospc.store(false, Ordering::Release);
    let mut w_ok = db.begin_write().unwrap();
    w_ok.put("t", urow(2, "b", 2.0)).unwrap();
    assert_eq!(w_ok.commit().unwrap(), 2);
    assert_eq!(db.step_maintenance(100).unwrap().flushed_rows, 0);
    assert!(db.step_maintenance(8192).unwrap().flushed_rows > 0);
    assert!(db.verify().is_ok());

    fvfs.fail_sync.store(true, Ordering::Release);
    let mut w_boom = db.begin_write().unwrap();
    w_boom.put("t", urow(3, "c", 3.0)).unwrap();
    assert_eq!(w_boom.commit(), Err(TxError::IoPoisoned));
    assert_eq!(db.state(), EngineState::IoPoisoned);
    assert!(matches!(db.begin_write(), Err(TxError::IoPoisoned)));
    assert!(matches!(db.close(), Err(DbError::IoPoisoned)));
    drop(db);

    fvfs.fail_sync.store(false, Ordering::Release);
    let db_rec = DbEngine::open(fvfs, opts).unwrap();
    let r = db_rec.begin_read().unwrap();
    for id in [1, 2] {
        assert!(r.get("t", &[s_i64(id)]).unwrap().is_some());
    }
}

#[test]
fn variant_dictionary_metadata_survives_flush_and_scan() {
    let db = open_mem();
    let obj = ScalarValue::Struct(vec![
        (Box::from("city"), s_str("zurich")),
        (Box::from("pop"), s_i64(420_000)),
    ]);
    let v_scalar =
        crate::model::columnar::variant_column_from_scalars(&[obj]).slice_row_typed_scalar(0);
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "docs",
        vec![
            col("id", LogicalType::Int64, false),
            col("doc", LogicalType::Variant, true),
        ],
        vec![0],
    )
    .unwrap();
    w.put("docs", vec![s_i64(1), v_scalar.clone()]).unwrap();
    w.commit().unwrap();
    db.flush_and_checkpoint().unwrap();

    let r = db.begin_read().unwrap();
    assert_eq!(r.get("docs", &[s_i64(1)]).unwrap().unwrap()[1], v_scalar);
    assert_eq!(
        r.scan_table("docs", None, &NeverCancel).unwrap()[0].columns[1].slice_row_typed_scalar(0),
        v_scalar
    );
}

#[test]
fn write_tx_is_owned_and_try_begin_write_returns_busy() {
    let vfs = Arc::new(MemStoreVfs::new());
    let db = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    assert!(matches!(
        DbEngine::open(vfs, test_opts()),
        Err(DbError::Locked)
    ));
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
            col("id", LogicalType::Int64, false),
            col("v", LogicalType::Utf8, false),
        ],
        vec![0],
    )
    .unwrap();
    w.put("t", vec![s_i64(1), s_str("alpha")]).unwrap();
    w.commit().unwrap();
    db.close().unwrap();

    let slot =
        read_superblock_quorum(vfs.open_read_only(CURRENT_FILE_NAME).unwrap().as_ref()).unwrap();
    assert_eq!(slot.state_flags & SUPERBLOCK_FLAG_CLEAN_SHUTDOWN, 0);

    let wal_name = vfs
        .read_dir_names()
        .unwrap()
        .into_iter()
        .find(|n| n.starts_with("WAL-"))
        .expect("live WAL file");
    let wf = vfs.open_file(&wal_name).unwrap();
    wf.write_all_at(wf.len(), &[0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])
        .unwrap();
    drop(wf);

    let db2 = DbEngine::open(Arc::clone(&vfs), opts).unwrap();
    assert!(db2.verify().unwrap().generation >= 1);
    assert_eq!(
        db2.begin_read().unwrap().get("t", &[s_i64(1)]).unwrap(),
        Some(vec![s_i64(1), s_str("alpha")])
    );
}

#[test]
fn stripe_cache_budget_enforces_cap_and_releases_on_drop() {
    let budget = StripeCacheBudget::new(8192);
    let g1 = budget.try_reserve(4096).expect("first 4KiB fits");
    assert_eq!(budget.used_bytes(), 4096);
    let g2 = budget.try_reserve(4096).expect("second 4KiB fits");
    assert_eq!(budget.used_bytes(), 8192);
    assert!(budget.try_reserve(1).is_none());
    drop(g1);
    assert_eq!(budget.used_bytes(), 4096);
    let g3 = budget.try_reserve(4096).expect("freed slot reusable");
    assert_eq!(budget.used_bytes(), 8192);
    drop((g2, g3));
    assert_eq!(budget.used_bytes(), 0);
}

#[test]
fn tx_overlay_lazy_ryow_index_table_def_and_rollbacks() {
    let db = open_mem();
    let mut w = db.begin_write().unwrap();
    assert!(w.table_def("kv").is_none());
    w.create_table(
        "kv",
        vec![
            col("k", LogicalType::Int64, false),
            col("v", LogicalType::Int64, false),
        ],
        vec![0],
    )
    .unwrap();
    assert_eq!(w.table_def("kv").unwrap().name, "kv");
    let ddl_sp = w.savepoint();
    w.drop_table("kv").unwrap();
    assert!(w.table_def("kv").is_none());
    w.rollback_to(ddl_sp);
    assert_eq!(w.table_def("kv").unwrap().name, "kv");

    for i in 0..128i64 {
        w.put("kv", vec![s_i64(i), s_i64(i * 10)]).unwrap();
    }
    for i in 0..128i64 {
        assert_eq!(
            w.get("kv", &[s_i64(i)]).unwrap(),
            Some(vec![s_i64(i), s_i64(i * 10)])
        );
    }
    let sp = w.savepoint();
    w.put("kv", vec![s_i64(5), s_i64(999)]).unwrap();
    w.delete("kv", &[s_i64(6)]).unwrap();
    assert_eq!(
        w.get("kv", &[s_i64(5)]).unwrap(),
        Some(vec![s_i64(5), s_i64(999)])
    );
    assert_eq!(w.get("kv", &[s_i64(6)]).unwrap(), None);
    w.rollback_to(sp);
    assert_eq!(
        w.get("kv", &[s_i64(5)]).unwrap(),
        Some(vec![s_i64(5), s_i64(50)])
    );
    assert_eq!(
        w.get("kv", &[s_i64(6)]).unwrap(),
        Some(vec![s_i64(6), s_i64(60)])
    );
    w.commit().unwrap();

    let mut opt = db.begin_optimistic_tx().unwrap();
    opt.put("kv", vec![s_i64(1), s_i64(777)]).unwrap();
    opt.delete("kv", &[s_i64(2)]).unwrap();
    assert_eq!(
        opt.get("kv", &[s_i64(1)]).unwrap(),
        Some(vec![s_i64(1), s_i64(777)])
    );
    assert_eq!(opt.get("kv", &[s_i64(2)]).unwrap(), None);
    assert_eq!(
        opt.get("kv", &[s_i64(3)]).unwrap(),
        Some(vec![s_i64(3), s_i64(30)])
    );
    opt.commit().unwrap();
    assert_eq!(
        db.begin_read().unwrap().get("kv", &[s_i64(1)]).unwrap(),
        Some(vec![s_i64(1), s_i64(777)])
    );
}

#[test]
fn point_lookup_hot_epoch_mvcc_rotation_composite_and_heap_keys() {
    let db = open_mem();
    let mut w = db.begin_write().unwrap();
    w.create_table("nums", user_cols(), vec![0]).unwrap();
    w.create_table(
        "comp",
        vec![
            col("k1", LogicalType::Utf8, false),
            col("k2", LogicalType::Int64, false),
            col("val", LogicalType::Int64, true),
        ],
        vec![0, 1],
    )
    .unwrap();
    for i in 0..300i64 {
        w.put(
            "nums",
            vec![
                s_i64(i),
                if i % 7 == 0 {
                    ScalarValue::Null
                } else {
                    s_str(&format!("u{i}"))
                },
                ScalarValue::Float64(i as f64 * 1.5),
            ],
        )
        .unwrap();
    }
    let (long_key, nul_key) = ("k".repeat(80), String::from("a\0b"));
    w.put("comp", vec![s_str(&long_key), s_i64(7), s_i64(777)])
        .unwrap();
    w.put("comp", vec![s_str(&nul_key), s_i64(3), ScalarValue::Null])
        .unwrap();
    w.commit().unwrap();
    db.flush_and_checkpoint().unwrap();

    let gp = |snap: &ReadTx, tbl, pk: &[ScalarValue], proj: &[usize]| {
        snap.get_projected(tbl, pk, Some(proj)).unwrap()
    };
    let snap_old = db.begin_read().unwrap();
    assert_eq!(
        gp(&snap_old, "nums", &[s_i64(10)], &[1, 2]),
        Some(vec![s_str("u10"), ScalarValue::Float64(15.0)])
    );
    assert_eq!(
        gp(&snap_old, "nums", &[s_i64(7)], &[1]),
        Some(vec![ScalarValue::Null])
    );
    assert_eq!(gp(&snap_old, "nums", &[s_i64(10)], &[]), Some(Vec::new()));
    assert_eq!(
        gp(&snap_old, "comp", &[s_str(&long_key), s_i64(7)], &[2]),
        Some(vec![s_i64(777)])
    );
    assert_eq!(
        gp(&snap_old, "comp", &[s_str(&nul_key), s_i64(3)], &[2]),
        Some(vec![ScalarValue::Null])
    );

    let mut w2 = db.begin_write().unwrap();
    w2.put("nums", urow(10, "updated", 99.0)).unwrap();
    w2.delete("nums", &[s_i64(20)]).unwrap();
    w2.commit().unwrap();

    let snap_mem = db.begin_read().unwrap();
    assert_eq!(
        gp(&snap_mem, "nums", &[s_i64(10)], &[1]),
        Some(vec![s_str("updated")])
    );
    assert_eq!(gp(&snap_mem, "nums", &[s_i64(20)], &[1]), None);
    assert_eq!(
        gp(&snap_mem, "nums", &[s_i64(11)], &[1]),
        Some(vec![s_str("u11")])
    );
    drop(snap_mem);

    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    let snap_new = db.begin_read().unwrap();
    assert_eq!(
        gp(&snap_new, "nums", &[s_i64(10)], &[1, 2]),
        Some(vec![s_str("updated"), ScalarValue::Float64(99.0)])
    );
    assert_eq!(gp(&snap_new, "nums", &[s_i64(20)], &[1]), None);
    assert_eq!(
        gp(&snap_old, "nums", &[s_i64(10)], &[1, 2]),
        Some(vec![s_str("u10"), ScalarValue::Float64(15.0)])
    );
    assert_eq!(
        gp(&snap_old, "nums", &[s_i64(20)], &[1]),
        Some(vec![s_str("u20")])
    );
    drop((snap_old, snap_new));
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn unbounded_snapshots_over_64_and_gc_horizon() {
    let db = open_mem();
    seed_user_table(&db, "items", [urow(1, "v1", 1.0)]);

    let mut snaps: Vec<_> = (0..100).map(|_| db.begin_read().unwrap()).collect();
    let snap_info = || {
        let st = db.status();
        (st.active_snapshots, st.min_active_snapshot_seq)
    };
    assert_eq!(snap_info(), (100, Some(1)));

    let mut w2 = db.begin_write().unwrap();
    w2.put("items", urow(1, "v2", 2.0)).unwrap();
    assert_eq!(w2.commit().unwrap(), 2);
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    // Drop the first 64 fast-slot snapshots; overflow slots must still pin seq 1!
    snaps.drain(0..64);
    assert_eq!(snap_info(), (36, Some(1)));
    for snap in &snaps {
        assert_eq!(snap.read_seq(), 1);
        assert_eq!(
            snap.get("items", &[s_i64(1)]).unwrap().unwrap()[1],
            s_str("v1")
        );
    }

    drop(snaps);
    assert_eq!(snap_info(), (0, None));
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn cross_handle_ro_refresh_and_deferred_gc() {
    let (vfs, rw, ro) = setup_ro_fixture(test_opts(), "kv", [urow(1, "alpha", 1.0)]);
    assert!(matches!(rw.refresh(), Err(DbError::InvalidArgument(_))));
    assert_eq!(ro.state(), EngineState::ReadOnly);
    assert!(matches!(ro.begin_write(), Err(TxError::ReadOnly)));
    assert_eq!(
        vfs.try_lock_exclusive(GC_LOCK_FILE_NAME).err(),
        Some(IoError::WouldBlock)
    );
    assert!(!ro.refresh().unwrap());

    let old_snap = ro.begin_read().unwrap();
    assert_eq!(
        old_snap.get("kv", &[s_i64(1)]).unwrap().unwrap()[1],
        s_str("alpha")
    );
    let seg_files = || -> BTreeSet<String> {
        vfs.read_dir_names()
            .unwrap()
            .into_iter()
            .filter(|n| parse_segment_name(n).is_some())
            .collect()
    };
    let old_files = seg_files();

    for i in 0..5i64 {
        let mut wi = rw.begin_write().unwrap();
        wi.put("kv", urow(1, &format!("alpha_v{i}"), i as f64))
            .unwrap();
        wi.put("kv", urow(100 + i, &"x".repeat(256), i as f64))
            .unwrap();
        wi.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
    }
    rw.compact_all().unwrap();

    let mid_files = seg_files();
    assert!(
        old_files.is_subset(&mid_files),
        "deferred GC must preserve files visible to RO: missing {:?}",
        old_files.difference(&mid_files).collect::<Vec<_>>()
    );
    assert_eq!(
        old_snap.get("kv", &[s_i64(1)]).unwrap().unwrap()[1],
        s_str("alpha")
    );
    assert!(ro.refresh().unwrap() && !ro.refresh().unwrap());
    assert_eq!(
        old_snap.get("kv", &[s_i64(1)]).unwrap().unwrap()[1],
        s_str("alpha")
    );
    let new_snap = ro.begin_read().unwrap();
    assert_eq!(
        new_snap.get("kv", &[s_i64(1)]).unwrap().unwrap()[1],
        s_str("alpha_v4")
    );
    assert!(new_snap.get("kv", &[s_i64(104)]).unwrap().is_some());

    drop((old_snap, new_snap));
    ro.close().unwrap();
    assert!(vfs.try_lock_exclusive(GC_LOCK_FILE_NAME).is_ok());
    rw.compact_all().unwrap();
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn ro_survives_many_rw_flips_without_overwriting_old_fb_or_pf_pages() {
    let init = (0..40i64).map(|i| urow(i, &format!("init_{i:04}"), i as f64));
    let (vfs, rw, ro) = setup_ro_fixture(test_opts(), "items", init);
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
                urow(i, &format!("c{cycle}_{i:04}"), (cycle * 100 + i) as f64),
            )
            .unwrap();
        }
        w.commit().unwrap();
        rw.flush_and_checkpoint().unwrap();
        rw.compact_all().unwrap();
    }
    assert!(rw.status().generation >= old_gen + 6);
    assert!(rw.writer.with(|ws| ws.index_allocated_pages) > old_idx_len);
    assert!(vfs.raw_bytes(&old_idx_name).is_some());
    for i in 0..40i64 {
        assert_eq!(
            old_snap.get("items", &[s_i64(i)]).unwrap().unwrap()[1],
            s_str(&format!("init_{i:04}"))
        );
    }
    assert!(ro.verify().is_ok());

    drop(old_snap);
    ro.close().unwrap();
    assert!(rw.compact_all().unwrap().reclaimed_pages > 0);
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn deferred_wal_and_manifest_unlinked_under_history_retention_seq() {
    let mut opts = test_opts();
    (opts.history_retention_seq, opts.manifest_rollover_bytes) = (1, 1);
    let (vfs, rw, ro) = setup_ro_fixture(opts, "t", [urow(1, "v1", 1.0)]);

    for i in 2..=4i64 {
        let mut w = rw.begin_write().unwrap();
        w.put("t", urow(i, &format!("v{i}"), i as f64)).unwrap();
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
    assert!(count_kind(SegmentKind::Wal) > 1 && count_kind(SegmentKind::Manifest) > 1);

    ro.close().unwrap();
    rw.compact_all().unwrap();
    assert_eq!(
        (
            count_kind(SegmentKind::Wal),
            count_kind(SegmentKind::Manifest)
        ),
        (1, 1)
    );
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn close_with_active_external_ro_reader_keeps_verify_passing() {
    let (_vfs, rw, ro) = setup_ro_fixture(test_opts(), "u", [urow(1, "a", 1.0)]);
    let mut w2 = rw.begin_write().unwrap();
    w2.put("u", urow(2, "b", 2.0)).unwrap();
    w2.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();
    rw.close().unwrap();

    assert_eq!(ro.verify().unwrap().live_tables, 1);
    drop(ro);
}

#[test]
fn intra_tx_vlog_overwrite_updates_vdead_and_live_rows_and_persists_stats() {
    let vfs = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    opts.vlog_threshold_bytes = 64;
    let db = DbEngine::open(vfs.clone(), opts.clone()).unwrap();
    seed_user_table(
        &db,
        "t",
        [
            urow(1, &"x".repeat(200), 1.0),
            urow(1, &"y".repeat(200), 2.0),
        ],
    );
    assert_eq!(db.writer.with(|ws| ws.live_rows), 1);
    db.flush_and_checkpoint().unwrap();
    let sum_dead = |d: &DbEngine| -> u64 {
        d.writer
            .with(|ws| ws.catalog.vlogs.values().map(|m| m.dead_bytes).sum())
    };
    let dead_before = sum_dead(&db);
    assert!(dead_before > 0, "displaced VLog frame must count as dead");
    db.close().unwrap();

    let mut reopen_opts = opts;
    reopen_opts.create_if_missing = false;
    let db2 = DbEngine::open(vfs, reopen_opts).unwrap();
    assert_eq!(sum_dead(&db2), dead_before);
    db2.close().unwrap();
}

#[test]
fn read_tx_get_projected_validates_pk_scalar_types() {
    let db = open_mem();
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "str_pk",
        vec![
            col("k", LogicalType::Utf8, false),
            col("v", LogicalType::Int64, false),
        ],
        vec![0],
    )
    .unwrap();
    w.create_table("int_pk", user_cols(), vec![0]).unwrap();
    w.put("str_pk", vec![s_str("a"), s_i64(7)]).unwrap();
    w.commit().unwrap();

    let r = db.begin_read().unwrap();
    assert!(matches!(
        r.get_projected("str_pk", &[s_i64(1)], None),
        Err(DbError::SchemaMismatch(_))
    ));
    assert!(matches!(
        r.get_projected("int_pk", &[s_str("a")], None),
        Err(DbError::SchemaMismatch(_))
    ));
    assert_eq!(
        r.get_projected("str_pk", &[s_str("a")], None).unwrap(),
        Some(vec![s_str("a"), s_i64(7)])
    );
}
