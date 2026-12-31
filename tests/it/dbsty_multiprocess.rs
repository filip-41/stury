//! OS-level cross-handle locking, `busy_timeout_ms`, and concurrent RW/RO stress tests for
//! `.dbsty/`.

#![cfg(not(any(miri, target_family = "wasm")))]

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use crate::common::mocks::TempDir;
use stury::host::{OsStoreVfs, StoreVfs};
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::ops::store::{ColumnSpec, DbEngine, DbError, DbOptions};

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

fn user_row(id: i64, name: impl Into<String>, score: f64) -> Vec<ScalarValue> {
    vec![
        ScalarValue::Int64(id),
        ScalarValue::Utf8(name.into()),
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

fn ro_opts(busy_timeout_ms: u64) -> DbOptions {
    let mut o = DbOptions::read_only();
    o.busy_timeout_ms = busy_timeout_ms;
    o
}

fn open_seeded_db(
    tag: &str,
    table: &str,
    seed_row: Vec<ScalarValue>,
    checkpoint: bool,
) -> (TempDir, Arc<OsStoreVfs>, Arc<DbEngine>) {
    let dir = TempDir::new(tag);
    let vfs = Arc::new(OsStoreVfs::new(dir.root().to_path_buf()));
    let rw = DbEngine::open(vfs.clone(), test_opts()).unwrap();
    let mut w = rw.begin_write().unwrap();
    w.create_table(table, user_cols(), vec![0]).unwrap();
    w.put(table, seed_row).unwrap();
    let seq = w.commit().unwrap();
    assert_eq!(seq, 1);
    if checkpoint {
        rw.flush_and_checkpoint().unwrap();
    }
    (dir, vfs, rw)
}

#[test]
fn busy_timeout_waits_for_lock_and_gc_lock() {
    let dir = TempDir::new("dbsty-busy");
    let vfs = Arc::new(OsStoreVfs::new(dir.root().to_path_buf()));
    {
        let db = DbEngine::open(vfs.clone(), test_opts()).unwrap();
        db.close().unwrap();
    }

    // RW open waits for LOCK up to busy_timeout_ms.
    let lock_guard = vfs.try_lock_exclusive("LOCK").unwrap();
    assert!(matches!(
        DbEngine::open(vfs.clone(), test_opts()),
        Err(DbError::Locked)
    ));
    let releaser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(40));
        drop(lock_guard);
    });
    let mut wait_opts = test_opts();
    wait_opts.busy_timeout_ms = 2_000;
    let rw = DbEngine::open(vfs.clone(), wait_opts).unwrap();
    releaser.join().unwrap();
    rw.close().unwrap();

    // RO open waits for exclusive GC.lock up to busy_timeout_ms.
    let gc_guard = vfs.try_lock_exclusive("GC.lock").unwrap();
    assert!(matches!(
        DbEngine::open_read_only(vfs.clone(), DbOptions::read_only()),
        Err(DbError::Locked)
    ));
    let releaser2 = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(40));
        drop(gc_guard);
    });
    let ro = DbEngine::open_read_only(vfs.clone(), ro_opts(2_000)).unwrap();
    releaser2.join().unwrap();
    ro.close().unwrap();
}

#[test]
fn multithread_os_rw_writer_and_ro_readers_stress() {
    let (_dir, vfs, rw) =
        open_seeded_db("dbsty-mp-stress", "events", user_row(0, "seed", 0.0), true);

    let done = Arc::new(AtomicBool::new(false));
    let writer_db = Arc::clone(&rw);
    let writer_done = Arc::clone(&done);
    let writer = std::thread::spawn(move || {
        for i in 1..=25i64 {
            let mut w = writer_db.begin_write().unwrap();
            w.put("events", user_row(i, format!("ev_{i}"), i as f64))
                .unwrap();
            if i % 3 == 0 {
                w.put("events", user_row(0, format!("head_{i}"), i as f64))
                    .unwrap();
            }
            w.commit().unwrap();
            if i % 5 == 0 {
                writer_db.flush_and_checkpoint().unwrap();
                writer_db.compact_all().unwrap();
            }
        }
        writer_done.store(true, Ordering::Release);
    });

    let mut readers = Vec::new();
    for _ in 0..3 {
        let vfs_r = Arc::clone(&vfs);
        let done_r = Arc::clone(&done);
        readers.push(std::thread::spawn(move || {
            let opts = ro_opts(5_000);
            let ro = DbEngine::open_read_only(vfs_r.clone(), opts.clone()).unwrap();
            let pinned = ro.begin_read().unwrap();
            let pinned_seq = pinned.read_seq();
            let pinned_head = pinned.get("events", &[ScalarValue::Int64(0)]).unwrap();
            let mut last_seq = pinned_seq;
            while !done_r.load(Ordering::Acquire) {
                let _ = ro.refresh().unwrap();
                let s = ro.begin_read().unwrap();
                assert!(s.read_seq() >= last_seq);
                last_seq = s.read_seq();
                assert!(s.get("events", &[ScalarValue::Int64(0)]).unwrap().is_some());
                let ro2 = DbEngine::open_read_only(vfs_r.clone(), opts.clone()).unwrap();
                assert!(
                    ro2.begin_read()
                        .unwrap()
                        .get("events", &[ScalarValue::Int64(0)])
                        .unwrap()
                        .is_some()
                );
                ro2.close().unwrap();
                std::thread::yield_now();
            }
            assert_eq!(
                pinned.get("events", &[ScalarValue::Int64(0)]).unwrap(),
                pinned_head
            );
            drop(pinned);
            ro.close().unwrap();
        }));
    }

    writer.join().unwrap();
    for r in readers {
        r.join().unwrap();
    }
    rw.compact_all().unwrap();
    assert!(rw.verify().is_ok());
    assert_eq!(
        rw.begin_read()
            .unwrap()
            .get("events", &[ScalarValue::Int64(25)])
            .unwrap()
            .unwrap()[1],
        ScalarValue::Utf8("ev_25".into())
    );
    rw.close().unwrap();
}

#[test]
fn concurrent_begin_read_and_refresh_never_mismatches_seq_and_view() {
    let (_dir, vfs, rw) = open_seeded_db(
        "dbsty-refresh-seq",
        "seqtbl",
        user_row(1, "seq_1", 1.0),
        true,
    );

    let ro = DbEngine::open_read_only(vfs.clone(), ro_opts(5_000)).unwrap();
    let done = Arc::new(AtomicBool::new(false));

    let rw_c = Arc::clone(&rw);
    let done_w = Arc::clone(&done);
    let writer = std::thread::spawn(move || {
        for i in 2..=40i64 {
            let mut w = rw_c.begin_write().unwrap();
            w.put("seqtbl", user_row(1, format!("seq_{i}"), i as f64))
                .unwrap();
            let seq = w.commit().unwrap();
            assert_eq!(seq, i as u64);
            if i % 2 == 0 {
                rw_c.flush_and_checkpoint().unwrap();
            }
        }
        done_w.store(true, Ordering::Release);
    });

    let ro_ref = Arc::clone(&ro);
    let done_r = Arc::clone(&done);
    let refresher = std::thread::spawn(move || {
        while !done_r.load(Ordering::Acquire) {
            let _ = ro_ref.refresh().unwrap();
            std::thread::yield_now();
        }
        let _ = ro_ref.refresh().unwrap();
    });

    let mut readers = Vec::new();
    for _ in 0..2 {
        let ro_t = Arc::clone(&ro);
        let done_t = Arc::clone(&done);
        readers.push(std::thread::spawn(move || {
            while !done_t.load(Ordering::Acquire) {
                let tx = ro_t.begin_read().unwrap();
                let seq = tx.read_seq();
                let row = tx
                    .get("seqtbl", &[ScalarValue::Int64(1)])
                    .unwrap()
                    .expect("row 1 must always exist");
                assert_eq!(row[1], ScalarValue::Utf8(format!("seq_{seq}")));
                assert_eq!(row[2], ScalarValue::Float64(seq as f64));
            }
        }));
    }

    writer.join().unwrap();
    refresher.join().unwrap();
    for r in readers {
        r.join().unwrap();
    }
    ro.close().unwrap();
    rw.close().unwrap();
}

#[test]
fn concurrent_ro_close_and_refresh_is_safe() {
    let (_dir, vfs, rw) = open_seeded_db("dbsty-close-ref", "t", user_row(1, "seed", 1.0), false);
    rw.close().unwrap();

    for _ in 0..20 {
        let ro = DbEngine::open_read_only(vfs.clone(), ro_opts(2_000)).unwrap();
        let ro_c = Arc::clone(&ro);
        let ro_r = Arc::clone(&ro);
        let closer = std::thread::spawn(move || {
            let _ = ro_c.close();
        });
        let refresher = std::thread::spawn(move || {
            for _ in 0..10 {
                let res = ro_r.refresh();
                assert!(res.is_ok() || matches!(res, Err(DbError::InvalidArgument(_))));
            }
        });
        closer.join().unwrap();
        refresher.join().unwrap();
        assert_eq!(ro.state(), stury::ops::store::EngineState::Closed);
        assert!(vfs.try_lock_exclusive("GC.lock").is_ok());
    }
}

#[test]
fn open_read_only_racing_with_wal_rollover() {
    let (_dir, vfs, rw) = open_seeded_db("dbsty-wal-roll", "roll", user_row(0, "init", 0.0), true);

    let done = Arc::new(AtomicBool::new(false));
    let rw_w = Arc::clone(&rw);
    let done_w = Arc::clone(&done);
    let writer = std::thread::spawn(move || {
        for i in 1..=30i64 {
            let mut w = rw_w.begin_write().unwrap();
            w.put("roll", user_row(i, format!("r_{i}"), i as f64))
                .unwrap();
            w.commit().unwrap();
            rw_w.flush_and_checkpoint().unwrap();
        }
        done_w.store(true, Ordering::Release);
    });

    let mut opens = 0usize;
    while !done.load(Ordering::Acquire) {
        let ro = DbEngine::open_read_only(vfs.clone(), ro_opts(5_000)).unwrap();
        assert!(
            ro.begin_read()
                .unwrap()
                .get("roll", &[ScalarValue::Int64(0)])
                .unwrap()
                .is_some()
        );
        ro.close().unwrap();
        opens += 1;
    }
    writer.join().unwrap();
    assert!(opens > 0);
    assert!(rw.verify().is_ok());
    rw.close().unwrap();
}

#[cfg(feature = "cli")]
#[test]
fn real_multiprocess_lock_contention_smoke() {
    use crate::common::cli::cli_ok_contains;

    let (dir, vfs, rw) = open_seeded_db("dbsty-proc-lock", "p", user_row(1, "ok", 1.0), false);
    rw.close().unwrap();

    // Hold exclusive GC.lock briefly while a child `stury db status` waits via busy_timeout_ms.
    let gc_guard = vfs.try_lock_exclusive("GC.lock").unwrap();
    let releaser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(80));
        drop(gc_guard);
    });
    cli_ok_contains(&["db", "status", &dir.root_s()], None, &["\"p\""]);
    releaser.join().unwrap();
}
