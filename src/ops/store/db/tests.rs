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

fn user_cols() -> Vec<ColumnSpec> {
    vec![
        col("id", LogicalType::Int64, false),
        col("name", LogicalType::Utf8, true),
        col("score", LogicalType::Float64, true),
    ]
}

fn urow(id: i64, name: &str, score: f64) -> Vec<ScalarValue> {
    vec![
        ScalarValue::Int64(id),
        ScalarValue::Utf8(String::from(name)),
        ScalarValue::Float64(score),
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

#[test]
fn optimistic_tx_fcw_get_for_update_savepoints_and_disjoint_ddl() {
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("kv", user_cols(), vec![0]).unwrap();
    w.put("kv", urow(1, "init", 1.0)).unwrap();
    w.commit().unwrap();

    let (mut t1, mut t2, mut t3, mut t4, mut t_readlock) = (
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
        db.begin_optimistic_tx().unwrap(),
    );
    t1.put("kv", urow(1, "t1", 2.0)).unwrap();
    t2.put("kv", urow(1, "t2", 3.0)).unwrap();
    let sp = t3.savepoint();
    t3.put("kv", urow(1, "rolled_back", 0.0)).unwrap();
    t3.rollback_to(sp);
    t3.put("kv", urow(2, "t3", 4.0)).unwrap();
    assert!(
        t4.get_for_update("kv", &[ScalarValue::Int64(1)])
            .unwrap()
            .is_some()
    );
    t4.put("kv", urow(3, "t4", 5.0)).unwrap();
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
    assert_eq!(db.state(), EngineState::Ready);
    assert_eq!(db.status().published_commit_seq, 1);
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
    assert!(r.get("t", &[ScalarValue::Int64(1)]).unwrap().is_some());
    assert!(r.get("t", &[ScalarValue::Int64(2)]).unwrap().is_some());
}

#[test]
fn variant_dictionary_metadata_survives_flush_and_scan() {
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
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
            col("id", LogicalType::Int64, false),
            col("doc", LogicalType::Variant, true),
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
    assert!(db2.verify().unwrap().generation >= 1);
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
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table(
        "kv",
        vec![
            col("k", LogicalType::Int64, false),
            col("v", LogicalType::Int64, false),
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
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();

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
    let (long_key, nul_key) = ("k".repeat(80), String::from("a\0b"));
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

    let snap_old = db.begin_read().unwrap();
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1, 2]))
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8("u10".into()),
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
                &[ScalarValue::Utf8(long_key), ScalarValue::Int64(7)],
                Some(&[2]),
            )
            .unwrap(),
        Some(vec![ScalarValue::Int64(777)])
    );
    assert_eq!(
        snap_old
            .get_projected(
                "comp",
                &[ScalarValue::Utf8(nul_key), ScalarValue::Int64(3)],
                Some(&[2]),
            )
            .unwrap(),
        Some(vec![ScalarValue::Null])
    );

    let mut w2 = db.begin_write().unwrap();
    w2.put("nums", urow(10, "updated", 99.0)).unwrap();
    w2.delete("nums", &[ScalarValue::Int64(20)]).unwrap();
    w2.commit().unwrap();

    let snap_mem = db.begin_read().unwrap();
    assert_eq!(
        snap_mem
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Utf8("updated".into())])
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
        Some(vec![ScalarValue::Utf8("u11".into())])
    );
    drop(snap_mem);

    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    let snap_new = db.begin_read().unwrap();
    assert_eq!(
        snap_new
            .get_projected("nums", &[ScalarValue::Int64(10)], Some(&[1, 2]))
            .unwrap(),
        Some(vec![
            ScalarValue::Utf8("updated".into()),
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
            ScalarValue::Utf8("u10".into()),
            ScalarValue::Float64(15.0)
        ])
    );
    assert_eq!(
        snap_old
            .get_projected("nums", &[ScalarValue::Int64(20)], Some(&[1]))
            .unwrap(),
        Some(vec![ScalarValue::Utf8("u20".into())])
    );
    drop(snap_old);
    drop(snap_new);
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn unbounded_snapshots_over_64_and_gc_horizon() {
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("items", user_cols(), vec![0]).unwrap();
    w.put("items", urow(1, "v1", 1.0)).unwrap();
    assert_eq!(w.commit().unwrap(), 1);

    let mut snaps: Vec<_> = (0..100).map(|_| db.begin_read().unwrap()).collect();
    let st = db.status();
    assert_eq!(
        (st.active_snapshots, st.min_active_snapshot_seq),
        (100, Some(1))
    );

    let mut w2 = db.begin_write().unwrap();
    w2.put("items", urow(1, "v2", 2.0)).unwrap();
    assert_eq!(w2.commit().unwrap(), 2);
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();

    // Drop the first 64 fast-slot snapshots; overflow slots must still pin seq 1!
    snaps.drain(0..64);
    let st2 = db.status();
    assert_eq!(
        (st2.active_snapshots, st2.min_active_snapshot_seq),
        (36, Some(1))
    );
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
    assert_eq!(
        (st3.active_snapshots, st3.min_active_snapshot_seq),
        (0, None)
    );
    db.compact_all().unwrap();
    assert!(db.verify().is_ok());
}

#[test]
fn cross_handle_ro_refresh_and_deferred_gc() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("kv", user_cols(), vec![0]).unwrap();
    w.put("kv", urow(1, "alpha", 1.0)).unwrap();
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

    assert!(matches!(rw.refresh(), Err(DbError::InvalidArgument(_))));

    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
    assert_eq!(ro.state(), EngineState::ReadOnly);
    assert!(matches!(ro.begin_write(), Err(TxError::ReadOnly)));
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
    assert!(vfs.try_lock_exclusive(GC_LOCK_FILE_NAME).is_ok());
    rw.compact_all().unwrap();
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn ro_survives_many_rw_flips_without_overwriting_old_fb_or_pf_pages() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("items", user_cols(), vec![0]).unwrap();
    for i in 0..40i64 {
        w.put("items", urow(i, &format!("init_{i:04}"), i as f64))
            .unwrap();
    }
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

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
    assert!(rw.compact_all().unwrap().reclaimed_pages > 0);
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[test]
fn deferred_wal_and_manifest_unlinked_under_history_retention_seq() {
    let vfs = Arc::new(MemStoreVfs::new());
    let mut opts = test_opts();
    (opts.history_retention_seq, opts.manifest_rollover_bytes) = (1, 1);
    let rw = DbEngine::open(vfs.clone(), opts).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("t", user_cols(), vec![0]).unwrap();
    w.put("t", urow(1, "v1", 1.0)).unwrap();
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

    let ro = DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()).unwrap();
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
fn tx_table_def_tracks_create_drop_and_rollback() {
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
    let mut w = db.begin_write().unwrap();
    assert!(w.table_def("scratch").is_none());
    w.create_table("scratch", user_cols(), vec![0]).unwrap();
    assert_eq!(w.table_def("scratch").unwrap().name, "scratch");
    let sp = w.savepoint();
    w.drop_table("scratch").unwrap();
    assert!(w.table_def("scratch").is_none());
    w.rollback_to(sp);
    assert_eq!(w.table_def("scratch").unwrap().name, "scratch");
    w.put("scratch", urow(1, "ada", 99.5)).unwrap();
    w.commit().unwrap();

    let r = db.begin_read().unwrap();
    assert_eq!(
        r.get("scratch", &[ScalarValue::Int64(1)]).unwrap(),
        Some(urow(1, "ada", 99.5))
    );
}

#[test]
fn close_with_active_external_ro_reader_keeps_verify_passing() {
    let vfs = Arc::new(MemStoreVfs::new());
    let rw = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table("u", user_cols(), vec![0]).unwrap();
    w.put("u", urow(1, "a", 1.0)).unwrap();
    w.commit().unwrap();
    rw.flush_and_checkpoint().unwrap();

    let mut ro_opts = test_opts();
    (ro_opts.read_only, ro_opts.create_if_missing) = (true, false);
    let ro = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, ro_opts).unwrap();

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
    let db = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, opts.clone()).unwrap();
    let mut w = db.begin_write().unwrap();
    w.create_table("t", user_cols(), vec![0]).unwrap();
    w.put("t", urow(1, &"x".repeat(200), 1.0)).unwrap();
    w.put("t", urow(1, &"y".repeat(200), 2.0)).unwrap();
    w.commit().unwrap();
    assert_eq!(db.writer.with(|ws| ws.live_rows), 1);
    db.flush_and_checkpoint().unwrap();
    let dead_before: u64 = db
        .writer
        .with(|ws| ws.catalog.vlogs.values().map(|m| m.dead_bytes).sum());
    assert!(dead_before > 0, "displaced VLog frame must count as dead");
    db.close().unwrap();

    let mut reopen_opts = opts;
    reopen_opts.create_if_missing = false;
    let db2 = DbEngine::open(Arc::clone(&vfs) as Arc<dyn StoreVfs>, reopen_opts).unwrap();
    let dead_after: u64 = db2
        .writer
        .with(|ws| ws.catalog.vlogs.values().map(|m| m.dead_bytes).sum());
    assert_eq!(dead_after, dead_before);
    db2.close().unwrap();
}

#[test]
fn read_tx_get_projected_validates_pk_scalar_types() {
    let db = DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts()).unwrap();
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
    w.put(
        "str_pk",
        vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(7)],
    )
    .unwrap();
    w.commit().unwrap();

    let r = db.begin_read().unwrap();
    assert!(matches!(
        r.get_projected("str_pk", &[ScalarValue::Int64(1)], None),
        Err(DbError::SchemaMismatch(_))
    ));
    assert!(matches!(
        r.get_projected("int_pk", &[ScalarValue::Utf8("a".into())], None),
        Err(DbError::SchemaMismatch(_))
    ));
    assert_eq!(
        r.get_projected("str_pk", &[ScalarValue::Utf8("a".into())], None)
            .unwrap(),
        Some(vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(7)])
    );
}
