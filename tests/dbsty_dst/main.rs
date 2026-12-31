//! Standalone Deterministic Simulation Testing (DST) harness for `.dbsty/` and `.sty`.
//!
//! All simulation infrastructure (`SimVfs`, fault schedules, crash triggers, deterministic clock
//! and PRNG) lives strictly inside `tests/dbsty_dst/` (0 production LOC).

#![forbid(unsafe_code)]

#[cfg(feature = "dbsty")]
mod campaigns;
#[cfg(feature = "dbsty")]
mod oracle;
#[cfg_attr(not(feature = "dbsty"), allow(dead_code))]
mod sim_vfs;

use sim_vfs::{
    CrashPolicy, CrashTrigger, FaultConfig, FaultRule, FaultSchedule, InjectedFault, OpKind,
    SectorSize, SimClock, SimRng, SimVfs,
};
use stury::host::{Clock, IoError, StoreVfs, WriteAt};

#[test]
fn sim_vfs_core_contract_smoke() {
    // 1. Durable vs volatile writes, dir sync reversion, handle detachment, and lock isolation.
    let vfs = SimVfs::with_config(
        0x1111_2222,
        FaultConfig::default().with_sector_size(SectorSize::Bytes512),
    );
    let f = vfs.create_file("A.wal").unwrap();
    f.write_all_at(0, b"durable_v1").unwrap();
    f.sync_data().unwrap();
    vfs.sync_dir().unwrap();
    f.write_all_at(0, b"unsynced_overwrite").unwrap();
    let _unsynced = vfs.create_file("ORPHAN.sty").unwrap();
    let lock1 = vfs.try_lock_exclusive("LOCK").unwrap();
    assert_eq!(
        vfs.try_lock_exclusive("LOCK").err(),
        Some(IoError::WouldBlock)
    );

    vfs.simulate_power_loss_with_policy(42, CrashPolicy::DropAllUnsynced);
    assert_eq!(vfs.crash_count(), 1);
    assert_eq!(vfs.durable_bytes("A.wal").unwrap(), b"durable_v1");
    assert_eq!(vfs.durable_file_names(), vec!["A.wal"]);
    assert_eq!(f.write_all_at(0, b"x"), Err(IoError::Detached));
    assert_eq!(lock1.sync_data(), Err(IoError::Detached));
    let lock2 = vfs.try_lock_exclusive("LOCK").unwrap();
    drop(lock1); // Stale pre-crash lock drop must not disturb post-crash lock.
    assert_eq!(
        vfs.try_lock_exclusive("LOCK").err(),
        Some(IoError::WouldBlock)
    );
    drop(lock2);

    // 2. ENOSPC quota, FsyncGate, ShortIo, bit-rot, CrashTrigger::OnWriteOp, and SimRng/SimClock.
    vfs.set_byte_quota(Some(64));
    let f2 = vfs.open_file("A.wal").unwrap();
    assert_eq!(f2.write_all_at(10, &[0xAA; 100]), Err(IoError::StorageFull));
    vfs.clear_faults();

    vfs.push_fault_rule(
        FaultRule::next_matching(OpKind::SyncData, 1, InjectedFault::FsyncGate)
            .with_file_prefix("A."),
    );
    f2.write_all_at(10, b"_evicted").unwrap();
    assert_eq!(f2.sync_data(), Err(IoError::Other));
    assert_eq!(vfs.durable_bytes("A.wal").unwrap(), b"durable_v1");

    vfs.set_fault_config(
        FaultConfig::default()
            .with_crash_trigger(CrashTrigger::OnWriteOp(vfs.write_op_count() + 1))
            .with_crash_policy(CrashPolicy::TearAllUnsynced)
            .with_fault_schedule(FaultSchedule::new().with_rule(FaultRule::probabilistic(
                OpKind::Read,
                1_000_000,
                InjectedFault::ShortIo { max_bytes: 3 },
            ))),
    );
    let ro = vfs.open_read_only("A.wal").unwrap();
    let mut got = vec![0u8; 10];
    ro.read_exact_at(0, &mut got).unwrap();
    assert_eq!(got, b"durable_v1");
    assert_eq!(f2.write_all_at(0, &[0x55; 1024]), Err(IoError::Detached));

    let snap = vfs.clone_durable_snapshot();
    snap.corrupt_file_bit("A.wal", 0, 0x01).unwrap();
    assert_ne!(snap.durable_bytes("A.wal"), vfs.durable_bytes("A.wal"));

    let (mut r1, mut r2) = (SimRng::new(7), SimRng::new(7));
    assert_eq!(r1.next_u64(), r2.next_u64());
    let clk = SimClock::new(10);
    assert_eq!(clk.now_ns(), 10);
    clk.set_now_ns(99);
    assert_eq!(clk.now_ns(), 99);
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_exhaustive_crash_prefix_sweep() {
    let (writes, syncs, crash_points) = campaigns::run_exhaustive_crash_prefix_sweep();
    assert!(writes >= 20 && syncs >= 10 && crash_points == (writes + syncs) as usize * 3);
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_randomized_multi_seed_sweep() {
    const SEEDS: u64 = 48;
    let (commits, crashes) = campaigns::run_randomized_dst_sweep(SEEDS);
    assert!(
        commits >= 400,
        "expected >= 400 commits across {SEEDS} seeds, got {commits}"
    );
    assert!(
        crashes >= SEEDS,
        "expected >= {SEEDS} crashes survived across {SEEDS} seeds, got {crashes}"
    );
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_bit_rot_corruption_sweep() {
    let checked = campaigns::run_bit_rot_corruption_sweep();
    assert!(
        checked >= 20,
        "expected >= 20 bit-rot cases checked, got {checked}"
    );
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_mvcc_si_fcw_and_space_leak_stress() {
    campaigns::run_mvcc_si_fcw_and_space_leak_campaign();
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_acid_fault_and_rollover_invariants() {
    campaigns::run_acid_fault_and_rollover_campaign();
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_secidx_unique_concurrency_and_mvcc_gc() {
    campaigns::run_secidx_concurrency_and_unique_campaign();
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_index_id_ddl_mvcc_and_enospc_invariants() {
    campaigns::run_index_id_ddl_mvcc_and_enospc_campaign();
}

#[cfg(feature = "dbsty")]
#[test]
fn dst_sidx_search_bm25f_sql_zero_io_and_mvcc() {
    campaigns::run_sidx_search_bm25f_sql_zero_io_and_mvcc_campaign();
}
