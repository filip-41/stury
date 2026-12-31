//! Deterministic Simulation Testing (DST) campaigns for `.dbsty/`:
//!
//! 1. Exhaustive `OnWriteOp(k)` & `OnSyncOp(k)` crash-prefix sweeps across `DropAllUnsynced`,
//!    `TearAllUnsynced`, and `ReorderSubset`.
//! 2. Multi-seed randomized DST sweep mixing `WriteTx`, `OptimisticTx`, pinned
//!    `ReadTx`, `step_maintenance`, `ENOSPC`, `WouldBlock`, `ShortIo`, `FsyncGate`, clock skew,
//!    and mid-flight power losses.
//! 3. Bit-rot corruption sweep across `CURRENT` (single-slot ping-pong survival & dual-slot
//!    rejection), `MANIFEST`, `WAL` (interior vs tail), `VLOG`, `INDEX`, and `SEG-*.sty`.
//! 4. Focused MVCC Snapshot Isolation, 64-slot `SnapshotTracker`, `OptimisticTx` FCW beyond the
//!    256-entry `ConflictRing`, pinned-VLog GC safety, and zero space/file leak verification.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use stury::host::{InlineExecutor, IoError, NeverCancel, StoreVfs};
use stury::io::checksum::{crc32c, mask_crc32c};
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue, VARIANT_EMPTY_METADATA,
    VectorBatch, variant_enc,
};
use stury::ops::query::{QueryEngine, ScanHint, TableSource, TextSearchHint};
use stury::ops::store::{
    ColumnSpec, CommitSeq, DbEngine, DbError, DbOptions, DbTableSource, Durability, EngineState,
    IndexKind, OptimisticTx, ReadTx, SearchOptions, TxError, WriteTx,
};

use crate::oracle::{ModelOp, ShadowOracle};
use crate::sim_vfs::{
    CrashPolicy, CrashTrigger, FaultConfig, FaultRule, InjectedFault, OpKind, SimRng, SimVfs,
};

// ============================================================================
// Shared Schema, ModelOp & Transaction Helpers
// ============================================================================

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

fn op_create_table(name: &str, columns: Vec<ColumnSpec>, pk_cols: Vec<usize>) -> ModelOp {
    ModelOp::CreateTable {
        name: String::from(name),
        columns,
        pk_cols,
    }
}
fn op_drop_table(name: &str) -> ModelOp {
    ModelOp::DropTable {
        name: String::from(name),
    }
}
fn op_create_index(table: &str, name: &str, cols: Vec<usize>, kind: IndexKind) -> ModelOp {
    ModelOp::CreateIndex {
        table: String::from(table),
        name: String::from(name),
        cols,
        kind,
    }
}
fn op_drop_index(name: &str) -> ModelOp {
    ModelOp::DropIndex {
        name: String::from(name),
    }
}
fn op_put(table: &str, row: Vec<ScalarValue>) -> ModelOp {
    ModelOp::Put {
        table: String::from(table),
        row,
    }
}
fn op_del(table: &str, pk: Vec<ScalarValue>) -> ModelOp {
    ModelOp::Delete {
        table: String::from(table),
        pk,
    }
}

fn open_rw(vfs: &Arc<SimVfs>, opts: DbOptions) -> Result<Arc<DbEngine>, DbError> {
    DbEngine::open(Arc::clone(vfs) as Arc<dyn StoreVfs>, opts)
}

fn reopen_rw(vfs: &Arc<SimVfs>, mut opts: DbOptions) -> Result<Arc<DbEngine>, DbError> {
    opts.create_if_missing = false;
    open_rw(vfs, opts)
}

fn open_ro(vfs: &Arc<SimVfs>) -> Result<Arc<DbEngine>, DbError> {
    DbEngine::open_read_only(Arc::clone(vfs) as Arc<dyn StoreVfs>, DbOptions::read_only())
}

fn with_write(db: &Arc<DbEngine>, f: impl FnOnce(&mut WriteTx)) -> CommitSeq {
    let mut w = db.begin_write().unwrap();
    f(&mut w);
    w.commit().unwrap()
}

fn put_rows(w: &mut WriteTx, table: &str, rows: impl IntoIterator<Item = Vec<ScalarValue>>) {
    for row in rows {
        w.put(table, row).unwrap();
    }
}

fn commit_opt_tracked(
    tx: OptimisticTx,
    oracle: &mut ShadowOracle,
    durability: Durability,
    ops: Vec<ModelOp>,
    ctx: &str,
) -> CommitSeq {
    oracle.stage_commit(ops);
    let seq = tx
        .commit()
        .unwrap_or_else(|e| panic!("[{ctx}] OptimisticTx failed: {e}"));
    oracle.confirm_staged(seq, durability);
    seq
}

fn users_cols() -> Vec<ColumnSpec> {
    vec![
        col("id", LogicalType::Int64, false),
        col("name", LogicalType::Utf8, true),
        col("score", LogicalType::Float64, true),
    ]
}

fn blobs_cols() -> Vec<ColumnSpec> {
    vec![
        col("id", LogicalType::Int64, false),
        col("tag", LogicalType::Utf8, false),
        col("payload", LogicalType::Utf8, true),
    ]
}

fn emp_cols(with_rank: bool) -> Vec<ColumnSpec> {
    let mut c = vec![
        col("id", LogicalType::Int64, false),
        col("email", LogicalType::Utf8, true),
        col(
            if with_rank { "dept" } else { "tag" },
            LogicalType::Utf8,
            true,
        ),
    ];
    if with_rank {
        c.push(col("rank", LogicalType::Int64, true));
    }
    c
}

fn emp(id: i64, email: Option<&str>, dept: Option<&str>, rank: Option<i64>) -> Vec<ScalarValue> {
    vec![
        s_i64(id),
        email.map_or(ScalarValue::Null, s_str),
        dept.map_or(ScalarValue::Null, s_str),
        rank.map_or(ScalarValue::Null, s_i64),
    ]
}

fn user_row(id: i64, name: Option<&str>, score: Option<f64>) -> Vec<ScalarValue> {
    vec![
        s_i64(id),
        name.map_or(ScalarValue::Null, s_str),
        score.map_or(ScalarValue::Null, ScalarValue::Float64),
    ]
}

fn blob_row(id: i64, tag: &str, payload: &str) -> Vec<ScalarValue> {
    vec![s_i64(id), s_str(tag), s_str(payload)]
}

fn large_payload(tag: &str, len: usize) -> String {
    let mut s = String::with_capacity(len + tag.len() + 4);
    s.push_str(tag);
    s.push(':');
    let pat = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
    for i in 0..len {
        s.push(pat[(i.wrapping_mul(17).wrapping_add(tag.len())) % pat.len()] as char);
    }
    s
}

fn find_file(files: &[String], prefix: &str) -> String {
    files
        .iter()
        .find(|n| n.starts_with(prefix))
        .cloned()
        .unwrap_or_else(|| panic!("expected {prefix}* file in {files:?}"))
}

fn assert_corrupt_open_or_verify(vfs: &Arc<SimVfs>, pred: impl Fn(&DbError) -> bool, ctx: &str) {
    match open_ro(vfs) {
        Err(ref e) if pred(e) => {}
        Ok(ro) => match ro.verify() {
            Err(ref e) if pred(e) => {}
            other => panic!("[{ctx}] expected corrupt error on open()/verify(), got {other:?}"),
        },
        Err(other) => panic!("[{ctx}] unexpected open() error: {other:?}"),
    }
}

fn compact_opts(seed: u64, durability: Durability) -> DbOptions {
    let mut opts = DbOptions::read_write();
    opts.init_seed = seed;
    opts.durability = durability;
    opts.page_size_exp = 12; // 4 KiB pages for faster splits & tighter space-leak checks
    opts.memtable_flush_bytes = 2048;
    opts.wal_checkpoint_bytes = 16 * 1024;
    opts.vlog_threshold_bytes = 512; // >1 KiB payloads always hit VLOG
    opts.vlog_rollover_bytes = 16 * 1024;
    opts.manifest_rollover_bytes = 32 * 1024;
    opts.l0_compaction_trigger = 2;
    opts.auto_maintenance_mult = 0;
    opts
}

fn apply_model_ops_to_write_tx(tx: &mut WriteTx, ops: &[ModelOp]) -> Result<(), TxError> {
    for op in ops {
        match op {
            ModelOp::CreateTable {
                name,
                columns,
                pk_cols,
            } => {
                let _ = tx.create_table(name, columns.clone(), pk_cols.clone())?;
            }
            ModelOp::DropTable { name } => tx.drop_table(name)?,
            ModelOp::CreateIndex {
                table,
                name,
                cols,
                kind,
            } => {
                let _ = tx.create_index(table, name, cols.clone(), *kind)?;
            }
            ModelOp::DropIndex { name } => tx.drop_index(name)?,
            ModelOp::Put { table, row } => tx.put(table, row.clone())?,
            ModelOp::Delete { table, pk } => tx.delete(table, pk)?,
        }
    }
    Ok(())
}

fn exec_tracked_write(
    db: &Arc<DbEngine>,
    oracle: &mut ShadowOracle,
    durability: Durability,
    ops: Vec<ModelOp>,
    speculative_rollback_ops: Option<Vec<ModelOp>>,
) -> Result<CommitSeq, TxError> {
    let mut w = db.begin_write()?;
    apply_model_ops_to_write_tx(&mut w, &ops)?;
    if let Some(rolled_back) = speculative_rollback_ops {
        let sp = w.savepoint();
        apply_model_ops_to_write_tx(&mut w, &rolled_back)?;
        w.rollback_to(sp);
    }
    oracle.stage_commit(ops);
    match w.commit() {
        Ok(seq) => {
            oracle.confirm_staged(seq, durability);
            Ok(seq)
        }
        Err(e) => {
            if db.state() == EngineState::Ready {
                oracle.discard_staged();
            }
            Err(e)
        }
    }
}

// ============================================================================
// Campaign 1: Exhaustive OnWriteOp(k) & OnSyncOp(k) Crash-Prefix Sweep
// ============================================================================

fn run_crash_prefix_workload(
    vfs: &Arc<SimVfs>,
    opts: &DbOptions,
    oracle: &mut ShadowOracle,
) -> bool {
    let Ok(db) = open_rw(vfs, opts.clone()) else {
        return false;
    };
    let dur = opts.durability;

    let c1 = vec![
        op_create_table("users", users_cols(), vec![0]),
        op_create_table("blobs", blobs_cols(), vec![0]),
        op_create_index("users", "idx_users_name_uniq", vec![1], IndexKind::Unique),
        op_create_index("users", "idx_users_name_srch", vec![1], IndexKind::Search),
        op_create_index("blobs", "idx_blobs_tag", vec![1], IndexKind::Secondary),
        op_create_index("blobs", "idx_blobs_srch", vec![1, 2], IndexKind::Search),
        op_put("users", user_row(1, Some("alice"), Some(10.5))),
        op_put("users", user_row(2, Some("bob"), None)),
        op_put("users", user_row(3, None, Some(-0.0))),
        op_put("users", user_row(6, None, Some(6.0))),
        op_put(
            "blobs",
            blob_row(100, "v1", &large_payload("b100_v1", 1200)),
        ),
    ];
    if exec_tracked_write(&db, oracle, dur, c1, None).is_err() {
        return false;
    }

    let c2 = vec![
        op_put("users", user_row(1, Some("alice_v2"), Some(22.25))),
        op_del("users", vec![s_i64(3)]),
        op_put(
            "blobs",
            blob_row(200, "v1", &large_payload("b200_v1", 1350)),
        ),
    ];
    let rollback_ops = vec![
        op_put(
            "users",
            user_row(999, Some("ghost_rolled_back"), Some(999.0)),
        ),
        op_del("users", vec![s_i64(2)]),
    ];
    if exec_tracked_write(&db, oracle, dur, c2, Some(rollback_ops)).is_err()
        || db.flush_and_checkpoint().is_err()
    {
        return false;
    }
    oracle.mark_durable_up_to(oracle.head_seq());

    let c3 = vec![
        op_put("users", user_row(4, Some("alice"), Some(44.0))),
        op_put(
            "blobs",
            blob_row(100, "v2", &large_payload("b100_v2", 1250)),
        ),
        op_del("blobs", vec![s_i64(200)]),
        op_drop_index("idx_blobs_tag"),
        op_drop_index("idx_blobs_srch"),
    ];
    if exec_tracked_write(&db, oracle, dur, c3, None).is_err() || db.flush_and_checkpoint().is_err()
    {
        return false;
    }
    oracle.mark_durable_up_to(oracle.head_seq());
    if db.compact_all().is_err() {
        return false;
    }

    let c4 = vec![
        op_put("users", user_row(5, Some("erin"), Some(55.5))),
        op_put(
            "blobs",
            blob_row(300, "v1", &large_payload("b300_v1", 1150)),
        ),
    ];
    if exec_tracked_write(&db, oracle, dur, c4, None).is_err() {
        return false;
    }
    db.close().is_ok()
}

fn verify_crash_point(
    trigger: CrashTrigger,
    policy: CrashPolicy,
    seed: u64,
    ctx: &str,
) -> (bool, bool) {
    let cfg = FaultConfig::default()
        .with_sector_size(512)
        .with_crash_trigger(trigger)
        .with_crash_policy(policy);
    let vfs = Arc::new(SimVfs::with_config(seed, cfg));
    let opts = compact_opts(0xA11C_E001, Durability::Immediate);
    let mut oracle = ShadowOracle::new();

    let completed = run_crash_prefix_workload(&vfs, &opts, &mut oracle);
    let crashed = vfs.crash_count() > 0;
    vfs.clear_faults();

    let durable_files = vfs.durable_file_names();
    if !durable_files.iter().any(|n| n == "CURRENT") {
        let res = reopen_rw(&vfs, opts);
        assert!(
            matches!(
                res,
                Err(DbError::NotFound(_) | DbError::CorruptSuperblock(_))
            ),
            "[{ctx}] expected NotFound/CorruptSuperblock before durable CURRENT, got {:?}",
            res.err()
        );
        return (crashed, completed);
    }

    let db_rec = reopen_rw(&vfs, opts).unwrap_or_else(|e| {
        panic!("[{ctx}] recovery DbEngine::open failed: {e}; durable_files={durable_files:?}")
    });
    oracle.verify_and_adopt_recovery(&db_rec, ctx);
    ShadowOracle::assert_zero_leaks(&db_rec, &vfs, false, ctx);

    if oracle.latest_snapshot().tables.contains_key("users") {
        exec_tracked_write(
            &db_rec,
            &mut oracle,
            Durability::Immediate,
            vec![op_put(
                "users",
                user_row(777, Some("post_crash_ok"), Some(7.7)),
            )],
            None,
        )
        .unwrap_or_else(|e| panic!("[{ctx}] post-crash follow-up write failed: {e}"));
    }
    db_rec
        .flush_and_checkpoint()
        .unwrap_or_else(|e| panic!("[{ctx}] post-crash flush failed: {e}"));
    oracle.mark_durable_up_to(oracle.head_seq());
    db_rec
        .compact_all()
        .unwrap_or_else(|e| panic!("[{ctx}] post-crash compact failed: {e}"));
    ShadowOracle::assert_zero_leaks(&db_rec, &vfs, true, ctx);
    db_rec
        .close()
        .unwrap_or_else(|e| panic!("[{ctx}] post-crash close failed: {e}"));
    drop(db_rec);

    let ro = open_ro(&vfs).unwrap_or_else(|e| panic!("[{ctx}] post-crash RO reopen failed: {e}"));
    oracle.verify_and_adopt_recovery(&ro, ctx);
    ShadowOracle::assert_zero_leaks(&ro, &vfs, true, ctx);
    (crashed, completed)
}

pub fn run_exhaustive_crash_prefix_sweep() -> (u64, u64, usize) {
    let base_vfs = Arc::new(SimVfs::new(0xB45E_1111));
    let base_opts = compact_opts(0xA11C_E001, Durability::Immediate);
    let mut base_oracle = ShadowOracle::new();
    assert!(run_crash_prefix_workload(
        &base_vfs,
        &base_opts,
        &mut base_oracle
    ));
    let (total_writes, total_syncs) = (base_vfs.write_op_count(), base_vfs.sync_op_count());
    assert!(total_writes >= 20 && total_syncs >= 10);

    let base_ro = open_ro(&base_vfs).expect("baseline read-only reopen");
    base_oracle.verify_and_adopt_recovery(&base_ro, "baseline");
    ShadowOracle::assert_zero_leaks(&base_ro, &base_vfs, true, "baseline");
    drop(base_ro);

    let mut crash_points_tested = 0usize;
    for (p_idx, policy) in [
        CrashPolicy::DropAllUnsynced,
        CrashPolicy::TearAllUnsynced,
        CrashPolicy::ReorderSubset,
    ]
    .into_iter()
    .enumerate()
    {
        for (tag, total, mk_trig) in [
            (
                0x5701_0000u64,
                total_writes,
                CrashTrigger::OnWriteOp as fn(u64) -> CrashTrigger,
            ),
            (
                0x5702_0000u64,
                total_syncs,
                CrashTrigger::OnSyncOp as fn(u64) -> CrashTrigger,
            ),
        ] {
            for k in 1..=total {
                let seed = tag ^ ((p_idx as u64) << 16) ^ k;
                let trig = mk_trig(k);
                let ctx = format!("{trig:?}/{total} policy={policy:?} seed={seed:#x}");
                let (crashed, _) = verify_crash_point(trig, policy, seed, &ctx);
                assert!(crashed, "[{ctx}] expected crash trigger to fire");
                crash_points_tested += 1;
            }
        }
    }
    (total_writes, total_syncs, crash_points_tested)
}

// ============================================================================
// Campaign 2: Randomized Multi-Seed DST Sweep
// ============================================================================

struct PinnedSnapshot {
    tx: Arc<ReadTx>,
    seq: CommitSeq,
}

fn verify_pinned_snapshots(oracle: &ShadowOracle, pinned: &[PinnedSnapshot], ctx: &str) {
    for p in pinned {
        oracle.assert_snapshot_matches(&p.tx, p.seq, ctx);
    }
}

fn reopen_after_fault_or_crash(
    vfs: &Arc<SimVfs>,
    opts: &DbOptions,
    oracle: &mut ShadowOracle,
    ctx: &str,
) -> Arc<DbEngine> {
    vfs.clear_faults();
    let db = reopen_rw(vfs, opts.clone()).unwrap_or_else(|e| panic!("[{ctx}] reopen failed: {e}"));
    oracle.verify_and_adopt_recovery(&db, ctx);
    ShadowOracle::assert_zero_leaks(&db, vfs, false, ctx);
    db
}

fn run_single_dst_seed(seed_idx: u64) -> (u64, u64) {
    let seed =
        0xD857_0000_0000_0000u64 ^ seed_idx.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ 0x1234_5678;
    let mut rng = SimRng::new(seed);
    let mut clock_ns = 1_000_000u64;

    let durability = if seed_idx.is_multiple_of(4) {
        Durability::Buffered
    } else {
        Durability::Immediate
    };
    let sector_size = if seed_idx.is_multiple_of(2) {
        512
    } else {
        4096
    };
    let mut opts = compact_opts(seed ^ 0x55AA, durability);
    opts.page_size_exp = if seed_idx.is_multiple_of(3) { 13 } else { 12 };
    opts.vlog_threshold_bytes = if seed_idx.is_multiple_of(2) {
        256
    } else {
        1024
    };
    opts.auto_maintenance_mult = if seed_idx.is_multiple_of(3) { 4 } else { 0 };

    let vfs = Arc::new(SimVfs::with_config(
        seed ^ 0xCAFE_BABE,
        FaultConfig::default()
            .with_sector_size(sector_size)
            .with_crash_policy(CrashPolicy::Randomized),
    ));
    let mut oracle = ShadowOracle::new();
    let ctx_base = format!("dst_seed={seed_idx}({seed:#x}) dur={durability:?}");

    let mut db = open_rw(&vfs, opts.clone())
        .unwrap_or_else(|e| panic!("[{ctx_base}] initial open failed: {e}"));

    exec_tracked_write(
        &db,
        &mut oracle,
        durability,
        vec![
            op_create_table("items", users_cols(), vec![0]),
            op_create_table("blobs", blobs_cols(), vec![0]),
        ],
        None,
    )
    .unwrap_or_else(|e| panic!("[{ctx_base}] init tables failed: {e}"));
    if durability == Durability::Buffered {
        db.flush_and_checkpoint()
            .unwrap_or_else(|e| panic!("[{ctx_base}] initial checkpoint failed: {e}"));
        oracle.mark_durable_up_to(oracle.head_seq());
    }

    let (mut pinned, mut commits_ok, mut crashes_survived, key_space) =
        (Vec::new(), 1u64, 0u64, 24i64);

    for step in 0..34u64 {
        let step_ctx = format!("{ctx_base} step={step}");

        if step.is_multiple_of(7) {
            clock_ns = match rng.gen_range(3) {
                0 => 0,
                1 => clock_ns.saturating_sub(500_000),
                _ => clock_ns.saturating_add(1u64 << 32),
            };
            let wm = db.advance_logical_clock(clock_ns);
            assert!(wm >= clock_ns || clock_ns < wm);
        }

        let transient_faults = step % 9 == 4;
        if transient_faults {
            vfs.set_fault_config(
                FaultConfig::default()
                    .with_sector_size(sector_size)
                    .with_crash_policy(CrashPolicy::Randomized)
                    .with_rule(FaultRule::probabilistic(
                        OpKind::Write,
                        250_000,
                        InjectedFault::ShortIo { max_bytes: 97 },
                    ))
                    .with_rule(FaultRule::probabilistic(
                        OpKind::Read,
                        250_000,
                        InjectedFault::ShortIo { max_bytes: 83 },
                    )),
            );
        }

        match rng.gen_range(100) {
            0..=39 => {
                let n_ops = 1 + rng.gen_range_usize(4);
                let mut ops = Vec::with_capacity(n_ops);
                for _ in 0..n_ops {
                    let is_blob = rng.chance_ppm(350_000);
                    let id = rng.gen_range(key_space as u64) as i64;
                    if is_blob {
                        if rng.chance_ppm(250_000) {
                            ops.push(op_del("blobs", vec![s_i64(id)]));
                        } else {
                            let len = if rng.chance_ppm(700_000) {
                                1100 + rng.gen_range_usize(600)
                            } else {
                                40 + rng.gen_range_usize(120)
                            };
                            let tag = format!("s{step}_k{id}");
                            ops.push(op_put(
                                "blobs",
                                blob_row(id, &tag, &large_payload(&tag, len)),
                            ));
                        }
                    } else if rng.chance_ppm(250_000) {
                        ops.push(op_del("items", vec![s_i64(id)]));
                    } else {
                        let name = (!rng.chance_ppm(150_000)).then(|| format!("u{id}_s{step}"));
                        let score = match rng.gen_range(5) {
                            0 => None,
                            1 => Some(-0.0),
                            2 => Some(f64::NAN),
                            _ => Some((step as f64) * 1.5 - (id as f64)),
                        };
                        ops.push(op_put("items", user_row(id, name.as_deref(), score)));
                    }
                }
                let sp_ops = rng.chance_ppm(300_000).then(|| {
                    vec![op_put(
                        "items",
                        user_row(9000 + step as i64, Some("rolled_back"), Some(-1.0)),
                    )]
                });
                match exec_tracked_write(&db, &mut oracle, durability, ops, sp_ops) {
                    Ok(_) => commits_ok += 1,
                    Err(TxError::IoPoisoned) => {
                        pinned.clear();
                        drop(db);
                        db = reopen_after_fault_or_crash(&vfs, &opts, &mut oracle, &step_ctx);
                        crashes_survived += 1;
                    }
                    Err(e) => panic!("[{step_ctx}] unexpected WriteTx error: {e}"),
                }
            }

            40..=54 => {
                let k1 = rng.gen_range(key_space as u64) as i64;
                let k2 = (k1 + 1) % key_space;
                let mut o_conflict = db.begin_optimistic_tx().unwrap();
                let mut o_disjoint = db.begin_optimistic_tx().unwrap();
                let _ = o_conflict.get_for_update("items", &[s_i64(k1)]).unwrap();
                o_conflict
                    .put(
                        "items",
                        user_row(k1, Some(&format!("opt_lose_{step}")), Some(1.0)),
                    )
                    .unwrap();
                let r_win2 = user_row(k2, Some(&format!("opt_win_{step}")), Some(2.0));
                o_disjoint.put("items", r_win2.clone()).unwrap();

                exec_tracked_write(
                    &db,
                    &mut oracle,
                    durability,
                    vec![op_put(
                        "items",
                        user_row(k1, Some(&format!("wt_win_{step}")), Some(3.0)),
                    )],
                    None,
                )
                .unwrap();
                commits_ok += 1;

                assert_eq!(
                    o_conflict.commit(),
                    Err(TxError::WriteConflict),
                    "[{step_ctx}] FCW missed"
                );
                commit_opt_tracked(
                    o_disjoint,
                    &mut oracle,
                    durability,
                    vec![op_put("items", r_win2)],
                    &step_ctx,
                );
                commits_ok += 1;
            }

            55..=66 => {
                if pinned.len() < 3 && rng.chance_ppm(650_000) {
                    let rtx = Arc::new(db.begin_read().unwrap());
                    let seq = rtx.read_seq();
                    oracle.assert_snapshot_matches(&rtx, seq, &step_ctx);
                    pinned.push(PinnedSnapshot { tx: rtx, seq });
                } else if let Some(p) = pinned.pop() {
                    oracle.assert_snapshot_matches(&p.tx, p.seq, &step_ctx);
                    drop(p);
                }
            }

            67..=78 => {
                match rng.gen_range(3) {
                    0 => {
                        db.step_maintenance(64 + rng.gen_range_usize(16_384))
                            .unwrap();
                    }
                    1 => {
                        db.flush_and_checkpoint().unwrap();
                        oracle.mark_durable_up_to(oracle.head_seq());
                    }
                    _ => {
                        db.compact_all().unwrap();
                        oracle.mark_durable_up_to(oracle.head_seq());
                    }
                }
                verify_pinned_snapshots(&oracle, &pinned, &step_ctx);
            }

            79..=84 => {
                vfs.clear_faults();
                let before_seq = db.status().published_commit_seq;
                vfs.set_byte_quota(Some(vfs.total_volatile_bytes().saturating_add(16)));
                let mut w = db.begin_write().unwrap();
                w.put(
                    "blobs",
                    blob_row(888, "enospc", &large_payload("enospc_denied", 1400)),
                )
                .unwrap();
                let res = w.commit();
                vfs.clear_faults();
                assert_eq!(res, Err(TxError::Db(DbError::Io(IoError::StorageFull))));
                assert_eq!(
                    (db.state(), db.status().published_commit_seq),
                    (EngineState::Ready, before_seq)
                );
            }

            85..=89 if durability == Durability::Immediate => {
                vfs.clear_faults();
                vfs.push_fault_rule(
                    FaultRule::next_matching(OpKind::SyncData, 1, InjectedFault::FsyncGate)
                        .with_file_prefix("WAL-"),
                );
                let row = user_row(
                    rng.gen_range(key_space as u64) as i64,
                    Some("fsyncgate_row"),
                    Some(0.5),
                );
                assert_eq!(
                    exec_tracked_write(
                        &db,
                        &mut oracle,
                        durability,
                        vec![op_put("items", row)],
                        None
                    ),
                    Err(TxError::IoPoisoned)
                );
                assert_eq!(db.state(), EngineState::IoPoisoned);
                assert!(matches!(db.begin_write(), Err(TxError::IoPoisoned)));
                assert!(matches!(db.close(), Err(DbError::IoPoisoned)));
                pinned.clear();
                drop(db);
                db = reopen_after_fault_or_crash(&vfs, &opts, &mut oracle, &step_ctx);
                crashes_survived += 1;
            }

            _ => {
                vfs.clear_faults();
                verify_pinned_snapshots(&oracle, &pinned, &step_ctx);
                let crash_policy = match rng.gen_range(4) {
                    0 => CrashPolicy::DropAllUnsynced,
                    1 => CrashPolicy::TearAllUnsynced,
                    2 => CrashPolicy::ReorderSubset,
                    _ => CrashPolicy::Randomized,
                };
                vfs.simulate_power_loss_with_policy(rng.next_u64(), crash_policy);
                pinned.clear();
                drop(db);
                db = reopen_after_fault_or_crash(&vfs, &opts, &mut oracle, &step_ctx);
                crashes_survived += 1;
            }
        }

        if transient_faults {
            vfs.clear_faults();
        }
    }

    vfs.clear_faults();
    verify_pinned_snapshots(&oracle, &pinned, &ctx_base);
    pinned.clear();

    db.compact_all().unwrap();
    oracle.mark_durable_up_to(oracle.head_seq());
    ShadowOracle::assert_zero_leaks(&db, &vfs, true, &ctx_base);
    let final_rtx = Arc::new(db.begin_read().unwrap());
    oracle.assert_snapshot_matches(&final_rtx, oracle.head_seq(), &ctx_base);
    drop(final_rtx);

    db.close().unwrap();
    drop(db);
    let ro = open_ro(&vfs).unwrap();
    oracle.verify_and_adopt_recovery(&ro, &ctx_base);
    ShadowOracle::assert_zero_leaks(&ro, &vfs, true, &ctx_base);
    (commits_ok, crashes_survived)
}

pub fn run_randomized_dst_sweep(num_seeds: u64) -> (u64, u64) {
    (0..num_seeds).fold((0, 0), |(tc, tk), i| {
        let (c, k) = run_single_dst_seed(i);
        (tc + c, tk + k)
    })
}

// ============================================================================
// Campaign 3: Bit-Rot Corruption Sweep Across Every On-Disk File Type
// ============================================================================

pub fn run_bit_rot_corruption_sweep() -> usize {
    let base_vfs = Arc::new(SimVfs::new(0xB17A_0701));
    let opts = compact_opts(0xB17A_0701, Durability::Immediate);
    let mut oracle = ShadowOracle::new();
    let db = open_rw(&base_vfs, opts.clone()).unwrap();

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_create_table("t", blobs_cols(), vec![0]),
            op_create_index("t", "idx_t_srch", vec![1, 2], IndexKind::Search),
            op_put(
                "t",
                blob_row(1, "sty_row", "short_inline_row_in_sty alpha beta gamma"),
            ),
            op_put(
                "t",
                blob_row(2, "vlog_row", &large_payload("vlog_bitrot_payload", 1200)),
            ),
            op_put(
                "t",
                blob_row(5, "sty_row_two", "delta epsilon zeta eta theta iota"),
            ),
        ],
        None,
    )
    .unwrap();
    db.flush_and_checkpoint().unwrap();
    oracle.mark_durable_up_to(oracle.head_seq());

    for (id, tag, pay) in [
        (3, "wal_interior", "wal_record_one"),
        (4, "wal_tail", "wal_record_two"),
    ] {
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![op_put("t", blob_row(id, tag, pay))],
            None,
        )
        .unwrap();
    }
    drop(db);

    let files = base_vfs.durable_file_names();
    let (manifest_name, wal_name, vlog_name, index_name, sty_name, sidx_name) = (
        find_file(&files, "MANIFEST-"),
        find_file(&files, "WAL-"),
        find_file(&files, "VLOG-"),
        find_file(&files, "INDEX-"),
        find_file(&files, "SEG-"),
        find_file(&files, "SRCH-"),
    );
    let mut cases_checked = 0usize;

    // 1. CURRENT single-slot & dual-slot corruption.
    {
        let s0 = Arc::new(base_vfs.clone_durable_snapshot());
        s0.corrupt_file_bit("CURRENT", 20, 0x01).unwrap();
        let ro = open_ro(&s0).expect("corrupting inactive slot 0 must survive via slot 1");
        assert!(
            ro.begin_read()
                .unwrap()
                .get("t", &[s_i64(4)])
                .unwrap()
                .is_some()
        );

        let s1 = Arc::new(base_vfs.clone_durable_snapshot());
        s1.corrupt_file_bit("CURRENT", 4096 + 20, 0x01).unwrap();
        let res = open_ro(&s1);
        assert!(
            res.is_ok()
                || matches!(
                    res,
                    Err(DbError::MissingLiveSegment(_) | DbError::CorruptWalInterior(_))
                )
        );

        let s_both = Arc::new(base_vfs.clone_durable_snapshot());
        s_both.corrupt_file_bit("CURRENT", 20, 0xFF).unwrap();
        s_both.corrupt_file_bit("CURRENT", 4096 + 20, 0xFF).unwrap();
        assert!(matches!(
            open_ro(&s_both),
            Err(DbError::CorruptSuperblock(_))
        ));
        cases_checked += 3;
    }

    // 2. CURRENT ping-pong quorum after clean close.
    {
        let v_clean = Arc::new(base_vfs.clone_durable_snapshot());
        let d = reopen_rw(&v_clean, opts.clone()).unwrap();
        d.flush_and_checkpoint().unwrap();
        d.close().unwrap();
        drop(d);
        for slot_off in [16u64, 4096 + 16] {
            let v_one = Arc::new(v_clean.clone_durable_snapshot());
            v_one.corrupt_file_bit("CURRENT", slot_off, 0x80).unwrap();
            let ro = open_ro(&v_one);
            assert!(ro.is_ok() || matches!(ro, Err(DbError::MissingLiveSegment(_))));
            cases_checked += 1;
        }
    }

    // 3. MANIFEST bit-rot.
    for &off in &[0u64, 8, 24, 48] {
        let vm = Arc::new(base_vfs.clone_durable_snapshot());
        if vm.corrupt_file_bit(&manifest_name, off, 0x40).is_ok() {
            assert!(matches!(
                open_ro(&vm),
                Err(DbError::ChecksumMismatch(_) | DbError::CorruptManifest(_))
            ));
            cases_checked += 1;
        }
    }

    // 4 & 5. WAL interior vs tail bit-rot.
    {
        let vw_int = Arc::new(base_vfs.clone_durable_snapshot());
        vw_int.corrupt_file_bit(&wal_name, 20, 0x01).unwrap();
        assert!(matches!(
            open_ro(&vw_int),
            Err(DbError::CorruptWalInterior(_))
        ));

        let vw_tail = Arc::new(base_vfs.clone_durable_snapshot());
        let wlen = vw_tail.durable_bytes(&wal_name).unwrap().len() as u64;
        vw_tail.corrupt_file_bit(&wal_name, wlen - 2, 0x01).unwrap();
        let rtx = open_ro(&vw_tail).unwrap().begin_read().unwrap();
        assert!(rtx.get("t", &[s_i64(3)]).unwrap().is_some());
        assert!(rtx.get("t", &[s_i64(4)]).unwrap().is_none());
        cases_checked += 2;
    }

    // 6. VLOG header & payload bit-rot.
    for &off in &[0u64, 16, 48, 200] {
        let vv = Arc::new(base_vfs.clone_durable_snapshot());
        if vv.corrupt_file_bit(&vlog_name, off, 0x10).is_ok() {
            let is_vlog_err =
                |e: &DbError| matches!(e, DbError::ChecksumMismatch(_) | DbError::CorruptVLog(_));
            let ro = open_ro(&vv).unwrap();
            assert!(ro.verify().as_ref().is_err_and(is_vlog_err));
            assert!(
                ro.begin_read()
                    .unwrap()
                    .get("t", &[s_i64(2)])
                    .as_ref()
                    .is_err_and(is_vlog_err)
            );
            drop(ro);

            let orig_len = vv.durable_bytes(&vlog_name).unwrap().len();
            assert!(
                reopen_rw(&vv, opts.clone())
                    .as_ref()
                    .is_err_and(is_vlog_err)
            );
            assert_eq!(vv.durable_bytes(&vlog_name).unwrap().len(), orig_len);
            cases_checked += 1;
        }
    }

    // 7. INDEX page bit-rot.
    let idx_len = base_vfs.durable_bytes(&index_name).unwrap().len() as u64;
    for page_idx in 0..(idx_len / 4096) {
        for &in_page in &[4u64, 64, 512] {
            let vi = Arc::new(base_vfs.clone_durable_snapshot());
            vi.corrupt_file_bit(&index_name, page_idx * 4096 + in_page, 0x20)
                .unwrap();
            match open_ro(&vi) {
                Err(DbError::ChecksumMismatch(_) | DbError::CorruptIndex(_)) => {}
                Ok(ro) => {
                    let _ = ro.verify();
                    if let Ok(rtx) = ro.begin_read() {
                        let _ = rtx.get("t", &[s_i64(1)]);
                    }
                }
                Err(other) => panic!("INDEX bit-rot unexpected error: {other:?}"),
            }
            cases_checked += 1;
        }
    }

    // 8. SEG-*.sty bit-rot.
    let sty_len = base_vfs.durable_bytes(&sty_name).unwrap().len() as u64;
    for &off in &[0u64, 12, sty_len / 2, sty_len - 16, sty_len - 4] {
        let vs = Arc::new(base_vfs.clone_durable_snapshot());
        vs.corrupt_file_bit(&sty_name, off, 0x80).unwrap();
        assert_corrupt_open_or_verify(&vs, |e| matches!(e, DbError::Sty(_)), &format!("sty@{off}"));
        cases_checked += 1;
    }

    // 9. SRCH-*.sidx bit-rot + forged-CRC metadata mismatch.
    let sidx_bytes = base_vfs.durable_bytes(&sidx_name).unwrap();
    let sidx_len = sidx_bytes.len() as u64;
    let tbase = (sidx_len - 64) as usize;
    let mut sidx_offs: Vec<u64> = vec![0, 8, 24, 56, 60, sidx_len - 60, sidx_len - 8, sidx_len - 2];
    for s in 0..4 {
        let blk64 = u32::from_le_bytes(
            sidx_bytes[tbase + s * 12..tbase + s * 12 + 4]
                .try_into()
                .unwrap(),
        );
        let blen = u32::from_le_bytes(
            sidx_bytes[tbase + s * 12 + 4..tbase + s * 12 + 8]
                .try_into()
                .unwrap(),
        );
        if blen > 0 {
            sidx_offs.push(u64::from(blk64) * 64 + u64::from(blen / 2));
        }
    }
    for (idx_i, &off) in sidx_offs.iter().enumerate() {
        let vx = Arc::new(base_vfs.clone_durable_snapshot());
        vx.corrupt_file_bit(&sidx_name, off, ((1u16 << ((idx_i % 8) + 1)) - 1) as u8)
            .unwrap();
        assert_corrupt_open_or_verify(
            &vx,
            |e| matches!(e, DbError::CorruptSearch(_) | DbError::ChecksumMismatch(_)),
            &format!("sidx@{off}"),
        );
        cases_checked += 1;
    }
    for (label, off, patch) in [
        ("doc_count", 40usize, 99u32.to_le_bytes().to_vec()),
        (
            "bound_sty_id",
            16usize,
            0xDEAD_BEEFu64.to_le_bytes().to_vec(),
        ),
    ] {
        let mut tampered = sidx_bytes.clone();
        tampered[off..off + patch.len()].copy_from_slice(&patch);
        let crc = mask_crc32c(crc32c(&tampered[..60]));
        tampered[60..64].copy_from_slice(&crc.to_le_bytes());
        let vx = Arc::new(base_vfs.clone_durable_snapshot());
        vx.corrupt_durable_bytes(&sidx_name, 0, &tampered).unwrap();
        assert!(
            matches!(open_ro(&vx), Err(DbError::CorruptSearch(_))),
            "forged-CRC {label} escaped"
        );
        cases_checked += 1;
    }

    // 10. Orphan `SRCH-deadbeef00000001.sidx`: RO verify() rejects, RW reopen P5 sweeps.
    {
        let vo = Arc::new(base_vfs.clone_durable_snapshot());
        let d = reopen_rw(&vo, opts.clone()).unwrap();
        d.flush_and_checkpoint().unwrap();
        d.close().unwrap();
        drop(d);

        let orphan = "SRCH-deadbeef00000001.sidx";
        let f = vo.create_file(orphan).unwrap();
        f.write_at(0, b"STYS_ORPHAN_PAYLOAD").unwrap();
        f.sync_data().unwrap();
        vo.sync_dir().unwrap();
        drop(f);
        assert!(vo.durable_file_names().iter().any(|n| n == orphan));

        let ro = open_ro(&vo).unwrap();
        assert!(matches!(ro.verify(), Err(DbError::CorruptManifest(_))));
        drop(ro);

        let rw = reopen_rw(&vo, opts).unwrap();
        assert!(!vo.durable_file_names().iter().any(|n| n == orphan));
        assert!(rw.verify().unwrap().verified_sidx_segments >= 1);
        rw.close().unwrap();
        cases_checked += 1;
    }

    cases_checked
}

// ============================================================================
// Campaign 4: MVCC SI, 64-Slot Tracker, FCW > ConflictRing, Pinned VLog GC
// ============================================================================

pub fn run_mvcc_si_fcw_and_space_leak_campaign() {
    let vfs = Arc::new(SimVfs::new(0x4ACC_5151));
    let opts = compact_opts(0x4ACC_5151, Durability::Immediate);
    let mut oracle = ShadowOracle::new();
    let db = open_rw(&vfs, opts).unwrap();

    let v1_blob = large_payload("pinned_v1_blob", 1300);
    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_create_table("kv", blobs_cols(), vec![0]),
            op_put("kv", blob_row(1, "v1", &v1_blob)),
            op_put("kv", blob_row(2, "inline", "small_v1")),
        ],
        None,
    )
    .unwrap();

    let pinned_snap1 = Arc::new(db.begin_read().unwrap());
    assert_eq!(pinned_snap1.read_seq(), 1);
    oracle.assert_snapshot_matches(&pinned_snap1, 1, "mvcc_pin1_initial");

    let mut extra_snaps: Vec<_> = (0..63).map(|_| db.begin_read().unwrap()).collect();
    assert_eq!(db.status().active_snapshots, 64);
    let overflow_snap = db
        .begin_read()
        .expect("65th concurrent snapshot spills to overflow");
    assert_eq!(
        (
            db.status().active_snapshots,
            db.status().min_active_snapshot_seq
        ),
        (65, Some(1))
    );
    drop(overflow_snap);
    extra_snaps.pop();
    assert_eq!(db.status().active_snapshots, 63);
    let reused = db.begin_read().unwrap();
    assert_eq!(db.status().active_snapshots, 64);
    drop(reused);
    extra_snaps.clear();
    assert_eq!(db.status().active_snapshots, 1);

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![op_put(
            "kv",
            blob_row(1, "v2", &large_payload("overwritten_v2_blob", 1400)),
        )],
        None,
    )
    .unwrap();
    db.flush_and_checkpoint().unwrap();
    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![op_del("kv", vec![s_i64(1)])],
        None,
    )
    .unwrap();
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();
    oracle.assert_snapshot_matches(&pinned_snap1, 1, "mvcc_pin1_after_compaction_and_vlog_gc");

    let mut opt_conflict_deep = db.begin_optimistic_tx().unwrap();
    let mut opt_clean_deep = db.begin_optimistic_tx().unwrap();
    opt_conflict_deep
        .put("kv", blob_row(2, "opt_stale", "should_conflict"))
        .unwrap();
    let r_disjoint = blob_row(999, "opt_disjoint", "should_succeed");
    opt_clean_deep.put("kv", r_disjoint.clone()).unwrap();

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![op_put("kv", blob_row(2, "touched_early", "winner_value"))],
        None,
    )
    .unwrap();
    for i in 0..261i64 {
        let row = blob_row(100 + (i % 8), "churn", &format!("v_{i}"));
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![op_put("kv", row)],
            None,
        )
        .unwrap();
        if i == 120 {
            db.flush_and_checkpoint().unwrap();
        }
    }
    assert_eq!(opt_conflict_deep.commit(), Err(TxError::WriteConflict));
    commit_opt_tracked(
        opt_clean_deep,
        &mut oracle,
        Durability::Immediate,
        vec![op_put("kv", r_disjoint)],
        "opt_clean_deep",
    );
    oracle.assert_snapshot_matches(&pinned_snap1, 1, "mvcc_pin1_after_265_commits");

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_create_table("temp_ddl", users_cols(), vec![0]),
            op_put("temp_ddl", user_row(1, Some("ephemeral"), Some(1.0))),
        ],
        None,
    )
    .unwrap();
    let mid_ddl_snap = Arc::new(db.begin_read().unwrap());
    let mid_ddl_seq = mid_ddl_snap.read_seq();
    oracle.assert_snapshot_matches(&mid_ddl_snap, mid_ddl_seq, "mvcc_mid_ddl_visible");
    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![op_drop_table("temp_ddl")],
        None,
    )
    .unwrap();
    oracle.assert_snapshot_matches(&mid_ddl_snap, mid_ddl_seq, "mvcc_mid_ddl_after_drop");
    oracle.assert_snapshot_matches(&pinned_snap1, 1, "mvcc_pin1_after_ddl_drop");
    drop((mid_ddl_snap, pinned_snap1));

    assert_eq!(db.status().active_snapshots, 0);
    db.compact_all().unwrap();
    oracle.mark_durable_up_to(oracle.head_seq());
    ShadowOracle::assert_zero_leaks(&db, &vfs, true, "mvcc_final_clean");
    let final_rtx = Arc::new(db.begin_read().unwrap());
    oracle.assert_snapshot_matches(&final_rtx, oracle.head_seq(), "mvcc_final_read");
    drop(final_rtx);

    db.close().unwrap();
    drop(db);
    let ro = open_ro(&vfs).unwrap();
    oracle.verify_and_adopt_recovery(&ro, "mvcc_final_ro");
    ShadowOracle::assert_zero_leaks(&ro, &vfs, true, "mvcc_final_ro_leaks");
}

// ============================================================================
// Campaign 5: Targeted ACID, Fault, Rollover & Security Invariants
// ============================================================================

pub fn run_acid_fault_and_rollover_campaign() {
    // 1. DropTable + flush + reopen + compact_all() purges dropped table & compacts higher tid.
    {
        let vfs = Arc::new(SimVfs::new(0xD801_0001));
        let opts = compact_opts(0xD801_0001, Durability::Immediate);
        let mut oracle = ShadowOracle::new();
        let db = open_rw(&vfs, opts.clone()).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_create_table("dropped_tbl", blobs_cols(), vec![0]),
                op_create_table("live_tbl", users_cols(), vec![0]),
                op_put(
                    "dropped_tbl",
                    blob_row(1, "v", &large_payload("drop_me", 900)),
                ),
                op_put("dropped_tbl", blob_row(2, "s", "inline")),
                op_put("live_tbl", user_row(1, Some("keep1"), Some(1.0))),
            ],
            None,
        )
        .unwrap();
        db.flush_and_checkpoint().unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_put("live_tbl", user_row(2, Some("keep2"), Some(2.0))),
                op_drop_table("dropped_tbl"),
            ],
            None,
        )
        .unwrap();
        db.flush_and_checkpoint().unwrap();
        oracle.mark_durable_up_to(oracle.head_seq());
        db.close().unwrap();
        drop(db);

        let db2 = reopen_rw(&vfs, opts).unwrap();
        oracle.verify_and_adopt_recovery(&db2, "drop_reopen");
        db2.compact_all().unwrap();
        assert_eq!(
            (
                db2.status().live_sty_segments,
                db2.status().live_vlog_segments
            ),
            (1, 0)
        );
        ShadowOracle::assert_zero_leaks(&db2, &vfs, true, "drop_reopen_compact");
        db2.close().unwrap();
    }

    // 2. ENOSPC during flush_and_checkpoint() and compact_all().
    {
        let vfs = Arc::new(SimVfs::new(0xD801_0002));
        let mut oracle = ShadowOracle::new();
        let db = open_rw(&vfs, compact_opts(0xD801_0002, Durability::Immediate)).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_create_table("t", users_cols(), vec![0]),
                op_put("t", user_row(1, Some("a"), Some(1.0))),
            ],
            None,
        )
        .unwrap();

        vfs.set_byte_quota(Some(vfs.total_volatile_bytes() + 64));
        assert!(matches!(
            db.flush_and_checkpoint(),
            Err(DbError::Io(IoError::StorageFull))
        ));
        vfs.clear_faults();
        assert_eq!(db.state(), EngineState::Ready);
        db.flush_and_checkpoint().unwrap();
        oracle.mark_durable_up_to(oracle.head_seq());

        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![op_put("t", user_row(2, Some("b"), Some(2.0)))],
            None,
        )
        .unwrap();
        db.flush_and_checkpoint().unwrap();
        oracle.mark_durable_up_to(oracle.head_seq());

        vfs.set_byte_quota(Some(vfs.total_volatile_bytes() + 64));
        assert!(matches!(
            db.compact_all(),
            Err(DbError::Io(IoError::StorageFull))
        ));
        vfs.clear_faults();
        assert_eq!(db.state(), EngineState::Ready);
        db.compact_all().unwrap();
        ShadowOracle::assert_zero_leaks(&db, &vfs, true, "enospc_flush_compact_recovered");
        db.close().unwrap();
    }

    // 3. FsyncGate on CURRENT, MANIFEST-, INDEX-, VLOG-, and SyncDir.
    for (idx, (op_kind, prefix, is_vlog)) in [
        (OpKind::SyncData, Some("CURRENT"), false),
        (OpKind::SyncData, Some("MANIFEST-"), false),
        (OpKind::SyncData, Some("INDEX-"), false),
        (OpKind::SyncData, Some("VLOG-"), true),
        (OpKind::SyncDir, None, false),
    ]
    .into_iter()
    .enumerate()
    {
        let seed = 0xD801_0100 + idx as u64;
        let vfs = Arc::new(SimVfs::new(seed));
        let opts = compact_opts(seed, Durability::Immediate);
        let mut oracle = ShadowOracle::new();
        let db = open_rw(&vfs, opts.clone()).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_create_table("t", blobs_cols(), vec![0]),
                op_put("t", blob_row(1, "init", "small")),
            ],
            None,
        )
        .unwrap();

        let mut rule = FaultRule::next_matching(op_kind, 1, InjectedFault::FsyncGate);
        if let Some(p) = prefix {
            rule = rule.with_file_prefix(p);
        }
        vfs.push_fault_rule(rule);

        if is_vlog {
            assert_eq!(
                exec_tracked_write(
                    &db,
                    &mut oracle,
                    Durability::Immediate,
                    vec![op_put(
                        "t",
                        blob_row(2, "big", &large_payload("fsync_vlog", 1000))
                    )],
                    None,
                ),
                Err(TxError::IoPoisoned)
            );
        } else {
            assert_eq!(db.flush_and_checkpoint(), Err(DbError::IoPoisoned));
        }
        assert_eq!(db.state(), EngineState::IoPoisoned);
        drop(db);
        reopen_after_fault_or_crash(
            &vfs,
            &opts,
            &mut oracle,
            &format!("fsyncgate_{op_kind:?}_{prefix:?}"),
        )
        .close()
        .unwrap();
    }

    // 4. Immediate <-> Buffered reopen switching.
    {
        let vfs = Arc::new(SimVfs::new(0xD801_0200));
        let imm = compact_opts(0xD801_0200, Durability::Immediate);
        let mut oracle = ShadowOracle::new();
        let db = open_rw(&vfs, imm.clone()).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_create_table("t", users_cols(), vec![0]),
                op_put("t", user_row(1, Some("imm"), Some(1.0))),
            ],
            None,
        )
        .unwrap();
        db.close().unwrap();
        drop(db);

        let db_buf = reopen_rw(&vfs, compact_opts(0xD801_0200, Durability::Buffered)).unwrap();
        for (id, nm) in [(2, "buf1"), (3, "buf2")] {
            exec_tracked_write(
                &db_buf,
                &mut oracle,
                Durability::Buffered,
                vec![op_put("t", user_row(id, Some(nm), Some(id as f64)))],
                None,
            )
            .unwrap();
        }
        vfs.simulate_power_loss_with_policy(0x9999, CrashPolicy::ReorderSubset);
        drop(db_buf);

        let db_imm = reopen_rw(&vfs, imm).unwrap();
        oracle.verify_and_adopt_recovery(&db_imm, "buffered_to_immediate_reopen");
        for (id, nm) in [(10, "strict1"), (11, "strict2")] {
            exec_tracked_write(
                &db_imm,
                &mut oracle,
                Durability::Immediate,
                vec![op_put("t", user_row(id, Some(nm), Some(id as f64)))],
                None,
            )
            .unwrap();
        }
        drop(db_imm);

        let wal = vfs
            .durable_file_names()
            .into_iter()
            .filter(|n| n.starts_with("WAL-"))
            .max()
            .unwrap();
        vfs.corrupt_file_bit(&wal, 20, 0x01).unwrap();
        assert!(matches!(open_ro(&vfs), Err(DbError::CorruptWalInterior(_))));
    }

    // 5. DbTableSource snapshot-pinned-before-flush ExactEmpty handling.
    {
        let vfs = Arc::new(SimVfs::new(0xD801_0300));
        let mut oracle = ShadowOracle::new();
        let db = open_rw(&vfs, compact_opts(0xD801_0300, Durability::Immediate)).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![
                op_create_table("t", users_cols(), vec![0]),
                op_put("t", user_row(1, Some("pre_flush"), Some(1.0))),
            ],
            None,
        )
        .unwrap();
        let pinned_before_flush = Arc::new(db.begin_read().unwrap());
        db.flush_and_checkpoint().unwrap();
        oracle.mark_durable_up_to(oracle.head_seq());
        oracle.assert_snapshot_matches(&pinned_before_flush, 1, "pinned_before_flush_sql");
        drop(pinned_before_flush);
        db.close().unwrap();
    }

    // 6. Aggressive MANIFEST & VLOG rollover under TearAllUnsynced + DropAllUnsynced crashes.
    for (pidx, policy) in [CrashPolicy::DropAllUnsynced, CrashPolicy::TearAllUnsynced]
        .into_iter()
        .enumerate()
    {
        let seed = 0xD801_0400 + pidx as u64;
        let vfs = Arc::new(SimVfs::new(seed));
        let mut opts = compact_opts(seed, Durability::Immediate);
        (opts.manifest_rollover_bytes, opts.vlog_rollover_bytes) = (256, 2048);
        let mut oracle = ShadowOracle::new();
        let mut db = open_rw(&vfs, opts.clone()).unwrap();
        exec_tracked_write(
            &db,
            &mut oracle,
            Durability::Immediate,
            vec![op_create_table("b", blobs_cols(), vec![0])],
            None,
        )
        .unwrap();
        for round in 0..6i64 {
            exec_tracked_write(
                &db,
                &mut oracle,
                Durability::Immediate,
                vec![
                    op_put(
                        "b",
                        blob_row(round * 2, "r", &large_payload(&format!("v{round}a"), 1200)),
                    ),
                    op_put(
                        "b",
                        blob_row(
                            round * 2 + 1,
                            "r",
                            &large_payload(&format!("v{round}b"), 1200),
                        ),
                    ),
                ],
                None,
            )
            .unwrap();
            db.flush_and_checkpoint().unwrap();
            oracle.mark_durable_up_to(oracle.head_seq());
            if round % 2 == 1 {
                vfs.simulate_power_loss_with_policy(seed ^ (round as u64), policy);
                drop(db);
                db = reopen_after_fault_or_crash(
                    &vfs,
                    &opts,
                    &mut oracle,
                    &format!("rollover_{policy:?}_r{round}"),
                );
            }
        }
        db.compact_all().unwrap();
        ShadowOracle::assert_zero_leaks(&db, &vfs, true, "rollover_final");
        db.close().unwrap();
    }
}

// ============================================================================
// Campaign 6: Secondary Unique & Non-Unique Index Concurrency, SQL & MVCC GC
// ============================================================================

pub fn run_secidx_concurrency_and_unique_campaign() {
    let vfs = Arc::new(SimVfs::new(0x5EC1_0001));
    let opts = compact_opts(0x5EC1_0001, Durability::Immediate);
    let mut oracle = ShadowOracle::new();
    let db = open_rw(&vfs, opts.clone()).unwrap();
    fn uq_err<T>(idx: &str) -> Result<T, TxError> {
        Err(TxError::UniqueViolation {
            index: String::from(idx),
        })
    }

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_create_table("emp", emp_cols(true), vec![0]),
            op_put("emp", emp(1, Some("dup@x.com"), Some("eng"), Some(1))),
            op_put("emp", emp(2, Some("dup@x.com"), Some("eng"), Some(2))),
        ],
        None,
    )
    .unwrap();
    assert_eq!(
        db.create_index("emp", "uq_email", vec![1], IndexKind::Unique),
        uq_err("uq_email")
    );
    assert_eq!(db.status().published_commit_seq, 1);

    exec_tracked_write(
        &db,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_put("emp", emp(2, Some("bob@x.com"), Some("eng"), Some(2))),
            op_put("emp", emp(3, None, Some("ops"), None)),
            op_put("emp", emp(4, None, Some("ops"), None)),
            op_create_index("emp", "uq_email", vec![1], IndexKind::Unique),
            op_create_index("emp", "idx_dept", vec![2], IndexKind::Secondary),
            op_create_index("emp", "uq_dept_rank", vec![2, 3], IndexKind::Unique),
        ],
        None,
    )
    .unwrap();

    {
        let mut w = db.begin_write().unwrap();
        let bad_row = emp(5, Some("bob@x.com"), Some("sales"), Some(1));
        assert_eq!(
            oracle.latest_snapshot().check_unique_put("emp", &bad_row),
            Some(String::from("uq_email"))
        );
        assert_eq!(w.put("emp", bad_row), uq_err("uq_email"));
        let r1 = emp(1, Some("dup@x.com"), Some("eng"), Some(10));
        w.put("emp", r1.clone()).unwrap();
        let sp = w.savepoint();
        w.put("emp", emp(2, Some("bob2@x.com"), Some("eng"), Some(2)))
            .unwrap();
        w.put("emp", emp(5, Some("bob@x.com"), Some("sales"), Some(1)))
            .unwrap();
        w.rollback_to(sp);
        assert_eq!(
            w.put("emp", emp(5, Some("bob@x.com"), Some("sales"), Some(1))),
            uq_err("uq_email")
        );
        let (r5, r6) = (
            emp(5, Some("erin@x.com"), Some("eng"), None),
            emp(6, Some("frank@x.com"), Some("eng"), None),
        );
        w.put("emp", r5.clone()).unwrap();
        w.put("emp", r6.clone()).unwrap();
        oracle.stage_commit(vec![
            op_put("emp", r1),
            op_put("emp", r5),
            op_put("emp", r6),
        ]);
        let seq = w.commit().unwrap();
        oracle.confirm_staged(seq, Durability::Immediate);
    }

    let snap_pre_race = Arc::new(db.begin_read().unwrap());
    oracle.assert_snapshot_matches(
        &snap_pre_race,
        snap_pre_race.read_seq(),
        "secidx_pre_race_mem",
    );

    // Race A (MemTable) & Race B (flushed B+Tree): disjoint PKs racing on the same unique key.
    for (flushed, r1, r2, label) in [
        (
            false,
            emp(101, Some("race_mem@x.com"), Some("eng"), Some(101)),
            emp(102, Some("race_mem@x.com"), Some("ops"), Some(102)),
            "race_mem",
        ),
        (
            true,
            emp(5, Some("moved@x.com"), Some("eng"), Some(50)),
            emp(6, Some("moved@x.com"), Some("eng"), Some(60)),
            "race_bt",
        ),
    ] {
        if flushed {
            db.flush_and_checkpoint().unwrap();
            oracle.mark_durable_up_to(oracle.head_seq());
        }
        let (mut t1, mut t2) = (
            db.begin_optimistic_tx().unwrap(),
            db.begin_optimistic_tx().unwrap(),
        );
        t1.put("emp", r1.clone()).unwrap();
        t2.put("emp", r2).unwrap();
        commit_opt_tracked(
            t1,
            &mut oracle,
            Durability::Immediate,
            vec![op_put("emp", r1)],
            label,
        );
        assert_eq!(t2.commit(), uq_err("uq_email"));
    }

    // Race C: delete-vs-insert on "bob@x.com" (owned by PK=2).
    {
        let mut t_ins = db.begin_optimistic_tx().unwrap();
        t_ins
            .put("emp", emp(200, Some("bob@x.com"), Some("ops"), Some(200)))
            .unwrap();
        assert_eq!(t_ins.commit(), uq_err("uq_email"));

        let (mut t_del, mut t_ins2) = (
            db.begin_optimistic_tx().unwrap(),
            db.begin_optimistic_tx().unwrap(),
        );
        t_del.delete("emp", &[s_i64(2)]).unwrap();
        let r_ins = emp(201, Some("bob@x.com"), Some("ops"), Some(201));
        t_ins2.put("emp", r_ins.clone()).unwrap();
        commit_opt_tracked(
            t_del,
            &mut oracle,
            Durability::Immediate,
            vec![op_del("emp", vec![s_i64(2)])],
            "race_c_del",
        );
        commit_opt_tracked(
            t_ins2,
            &mut oracle,
            Durability::Immediate,
            vec![op_put("emp", r_ins)],
            "race_c_ins",
        );
    }

    let pre_crash_rtx = Arc::new(db.begin_read().unwrap());
    oracle.assert_snapshot_matches(&pre_crash_rtx, oracle.head_seq(), "secidx_pre_crash");
    drop((pre_crash_rtx, snap_pre_race));

    vfs.simulate_power_loss_with_policy(0x5EC1_C0DE, CrashPolicy::DropAllUnsynced);
    drop(db);
    let db2 = reopen_after_fault_or_crash(&vfs, &opts, &mut oracle, "secidx_wal_redo_reopen");

    let snap_before_drop = Arc::new(db2.begin_read().unwrap());
    let snap_before_drop_seq = snap_before_drop.read_seq();
    oracle.assert_snapshot_matches(
        &snap_before_drop,
        snap_before_drop_seq,
        "secidx_pin_before_drop",
    );

    exec_tracked_write(
        &db2,
        &mut oracle,
        Durability::Immediate,
        vec![
            op_drop_index("idx_dept"),
            op_drop_index("uq_dept_rank"),
            op_put(
                "emp",
                emp(202, Some("post_drop@x.com"), Some("eng"), Some(10)),
            ),
        ],
        None,
    )
    .unwrap();
    db2.flush_and_checkpoint().unwrap();
    oracle.mark_durable_up_to(oracle.head_seq());
    db2.compact_all().unwrap();
    oracle.assert_snapshot_matches(
        &snap_before_drop,
        snap_before_drop_seq,
        "secidx_pin_after_compact",
    );
    drop(snap_before_drop);

    db2.compact_all().unwrap();
    ShadowOracle::assert_zero_leaks(&db2, &vfs, true, "secidx_final_clean");
    let final_rtx = Arc::new(db2.begin_read().unwrap());
    oracle.assert_snapshot_matches(&final_rtx, oracle.head_seq(), "secidx_final_verify");
    drop(final_rtx);
    db2.close().unwrap();
}

pub fn run_index_id_ddl_mvcc_and_enospc_campaign() {
    // 1. DropIndex + manifest rollover + reopen must NOT reuse index_id = 1.
    {
        let vfs = Arc::new(SimVfs::new(0x8340_0001));
        let mut opts = compact_opts(0x8340_0001, Durability::Immediate);
        opts.manifest_rollover_bytes = 1;
        let db = open_rw(&vfs, opts.clone()).unwrap();
        with_write(&db, |w| {
            w.create_table("t1", emp_cols(false), vec![0]).unwrap();
            assert_eq!(
                w.create_index("t1", "i1", vec![1], IndexKind::Unique)
                    .unwrap(),
                1
            );
            w.put("t1", vec![s_i64(10), s_str("collide@x.com"), s_str("a")])
                .unwrap();
        });
        db.flush_and_checkpoint().unwrap();
        db.drop_index("i1").unwrap();
        db.flush_and_checkpoint().unwrap();
        db.close().unwrap();
        drop(db);

        let db2 = reopen_rw(&vfs, opts).unwrap();
        with_write(&db2, |w| {
            w.create_table("t2", emp_cols(false), vec![0]).unwrap();
            w.create_index("t2", "i2", vec![1], IndexKind::Unique)
                .unwrap();
            w.put("t2", vec![s_i64(99), s_str("collide@x.com"), s_str("b")])
                .unwrap();
        });
        let i2 = db2
            .list_indexes()
            .into_iter()
            .find(|i| i.name == "i2")
            .unwrap();
        assert!(i2.index_id >= 2, "index_id reused: {}", i2.index_id);
        let rtx = db2.begin_read().unwrap();
        let hits = rtx
            .get_by_index("t2", "i2", &[s_str("collide@x.com")])
            .unwrap();
        assert_eq!((hits.len(), &hits[0][0]), (1, &s_i64(99)));
        drop(rtx);
        db2.verify().unwrap();
        db2.compact_all().unwrap();
        db2.verify().unwrap();
        db2.close().unwrap();
    }

    // 2. persist_superblock_flip(..., ckpt = None) via compact_table AND dur_changed with pending DDL.
    {
        let vfs = Arc::new(SimVfs::new(0x8340_0002));
        let mut opts = compact_opts(0x8340_0002, Durability::Immediate);
        (opts.memtable_flush_bytes, opts.wal_checkpoint_bytes) =
            (64 * 1024 * 1024, 64 * 1024 * 1024);
        let db = open_rw(&vfs, opts.clone()).unwrap();

        with_write(&db, |w| {
            w.create_table("t0", users_cols(), vec![0]).unwrap();
            w.put("t0", user_row(1, Some("a"), Some(1.0))).unwrap();
        });
        db.flush_and_checkpoint().unwrap();
        with_write(&db, |w| {
            w.put("t0", user_row(2, Some("b"), Some(2.0))).unwrap()
        });
        db.flush_and_checkpoint().unwrap();
        with_write(&db, |w| {
            w.create_table("t_ddl", emp_cols(false), vec![0]).unwrap();
            w.create_index("t_ddl", "idx_ddl", vec![1], IndexKind::Unique)
                .unwrap();
            w.put(
                "t_ddl",
                vec![s_i64(1), s_str("ddl@x.com"), ScalarValue::Null],
            )
            .unwrap();
        });

        assert!(db.step_maintenance(65_536).unwrap().merged_segments >= 2);
        db.verify().unwrap();

        vfs.simulate_power_loss_with_policy(0x8340_C001, CrashPolicy::DropAllUnsynced);
        drop(db);
        let mut ropts = opts;
        ropts.durability = Durability::Buffered;
        let db2 = reopen_rw(&vfs, ropts.clone()).unwrap();
        db2.verify().unwrap();
        assert_eq!(
            db2.begin_read()
                .unwrap()
                .get_by_index("t_ddl", "idx_ddl", &[s_str("ddl@x.com")])
                .unwrap()
                .len(),
            1
        );

        vfs.simulate_power_loss_with_policy(0x8340_C002, CrashPolicy::DropAllUnsynced);
        drop(db2);
        let db3 = reopen_rw(&vfs, ropts).unwrap();
        db3.verify().unwrap();
        db3.close().unwrap();
    }

    // 3. Multi-threaded concurrent begin_read + flush/compaction/VLog-GC stress.
    {
        let vfs = Arc::new(SimVfs::new(0x8340_0004));
        let mut opts = compact_opts(0x8340_0004, Durability::Buffered);
        opts.vlog_threshold_bytes = 64;
        let db = open_rw(&vfs, opts).unwrap();
        with_write(&db, |w| {
            w.create_table("mt", blobs_cols(), vec![0]).unwrap();
            w.create_index("mt", "idx_tag", vec![1], IndexKind::Secondary)
                .unwrap();
            put_rows(
                w,
                "mt",
                (0..20i64).map(|i| blob_row(i, "init", &large_payload("v0", 120))),
            );
        });
        db.flush_and_checkpoint().unwrap();

        let done = Arc::new(AtomicBool::new(false));
        let handles: Vec<_> = (0..4)
            .map(|_| {
                let (db_r, d) = (Arc::clone(&db), Arc::clone(&done));
                std::thread::spawn(move || {
                    while !d.load(Ordering::Relaxed) {
                        let rtx = db_r.begin_read().unwrap();
                        assert_eq!(rtx.scan_rows("mt").unwrap().len(), 20);
                        let _ = rtx.get("mt", &[s_i64(5)]).unwrap();
                        let _ = rtx.get_by_index("mt", "idx_tag", &[s_str("tag")]).unwrap();
                    }
                })
            })
            .collect();
        for round in 0..40u64 {
            with_write(&db, |w| {
                for i in 0..5u64 {
                    let k = ((round * 5 + i) % 20) as i64;
                    w.put(
                        "mt",
                        blob_row(k, "tag", &large_payload(&format!("r{round}_{k}"), 120)),
                    )
                    .unwrap();
                }
            });
            if round.is_multiple_of(3) {
                db.flush_and_checkpoint().unwrap();
            }
            if round.is_multiple_of(6) {
                db.compact_all().unwrap();
            }
        }
        done.store(true, Ordering::Relaxed);
        for h in handles {
            h.join().unwrap();
        }
        db.compact_all().unwrap();
        db.verify().unwrap();
        db.close().unwrap();
    }

    // 4. Unflushed DropTable VLog/SecIdx safety + reopened VLog-only dropped table purge.
    {
        let vfs = Arc::new(SimVfs::new(0x8340_0011));
        let mut opts = compact_opts(0x8340_0011, Durability::Immediate);
        opts.vlog_threshold_bytes = 64;
        (opts.memtable_flush_bytes, opts.wal_checkpoint_bytes) =
            (64 * 1024 * 1024, 64 * 1024 * 1024);
        let db = open_rw(&vfs, opts.clone()).unwrap();
        with_write(&db, |w| {
            w.create_table("vonly", blobs_cols(), vec![0]).unwrap();
            w.create_index("vonly", "v_idx", vec![1], IndexKind::Secondary)
                .unwrap();
            w.put("vonly", blob_row(1, "k1", &large_payload("big1", 200)))
                .unwrap();
        });
        db.flush_and_checkpoint().unwrap();
        with_write(&db, |w| {
            w.put("vonly", blob_row(2, "k2", &large_payload("big2", 200)))
                .unwrap();
            w.drop_table("vonly").unwrap();
        });
        db.step_maintenance(65_536).unwrap();
        db.flush_and_checkpoint().unwrap();
        db.close().unwrap();
        drop(db);

        let db2 = reopen_rw(&vfs, opts).unwrap();
        db2.compact_all().unwrap();
        assert_eq!(db2.status().live_vlog_segments, 0);
        ShadowOracle::assert_zero_leaks(&db2, &vfs, true, "vlog_only_dropped_reopen");
        db2.close().unwrap();
    }

    // 5. ENOSPC atomicity, typed index lookup, unique overlay, and put_batch rollback checks.
    {
        let vfs = Arc::new(SimVfs::new(0x8340_0012));
        let db = open_rw(&vfs, compact_opts(0x8340_0012, Durability::Immediate)).unwrap();
        let dec_ty = LogicalType::Decimal {
            precision: 10,
            scale: 2,
        };
        let typed_cols = vec![
            col("id", LogicalType::Int64, false),
            col("price", dec_ty.clone(), true),
            col("code", LogicalType::Utf8, true),
        ];
        let dec = |value: i128, scale: i8| ScalarValue::Decimal128 {
            value,
            precision: 10,
            scale,
        };
        with_write(&db, |w| {
            w.create_table("items", typed_cols.clone(), vec![0])
                .unwrap();
            w.create_table("other", typed_cols, vec![0]).unwrap();
            w.create_index("items", "uq_price", vec![1], IndexKind::Unique)
                .unwrap();
            w.create_index("items", "uq_code", vec![2], IndexKind::Unique)
                .unwrap();
            w.put("items", vec![s_i64(1), dec(1234, 2), s_str("c1")])
                .unwrap();
            assert_eq!(
                w.put("items", vec![s_i64(2), dec(5678, 2), s_str("c1")]),
                Err(TxError::UniqueViolation {
                    index: String::from("uq_code")
                })
            );
            w.put("items", vec![s_i64(2), dec(5678, 2), s_str("c2")])
                .unwrap();
        });

        let rtx = db.begin_read().unwrap();
        assert!(matches!(
            rtx.get_by_index("items", "uq_price", &[dec(1234, 3)]),
            Err(DbError::SchemaMismatch(_))
        ));
        assert!(matches!(
            rtx.get_by_index("items", "uq_code", &[s_i64(1)]),
            Err(DbError::SchemaMismatch(_))
        ));
        assert_eq!(
            rtx.get_by_index("items", "uq_price", &[dec(1234, 2)])
                .unwrap()
                .len(),
            1
        );
        drop(rtx);

        with_write(&db, |w| {
            w.delete("items", &[s_i64(1)]).unwrap();
            w.put("items", vec![s_i64(10), dec(1234, 2), s_str("c1")])
                .unwrap();
        });

        let (mut o1, mut o2) = (
            db.begin_optimistic_tx().unwrap(),
            db.begin_optimistic_tx().unwrap(),
        );
        o1.create_index("items", "shared_idx_name", vec![2], IndexKind::Secondary)
            .unwrap();
        o2.create_index("other", "shared_idx_name", vec![2], IndexKind::Secondary)
            .unwrap();
        o1.commit().unwrap();
        assert_eq!(o2.commit(), Err(TxError::WriteConflict));

        with_write(&db, |w| {
            w.put("items", vec![s_i64(50), dec(9999, 2), s_str("keep_me")])
                .unwrap();
            let bad_batch = VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![60, 61])),
                    ColumnVector::try_from_scalars(dec_ty, &[dec(6000, 2), dec(6000, 2)]).unwrap(),
                    ColumnVector::try_from_scalars(
                        LogicalType::Utf8,
                        &[s_str("b60"), s_str("b61")],
                    )
                    .unwrap(),
                ],
                2,
                0,
            );
            assert_eq!(
                w.put_batch("items", &bad_batch),
                Err(TxError::UniqueViolation {
                    index: String::from("uq_price")
                })
            );
            assert_eq!(w.get("items", &[s_i64(60)]).unwrap(), None);
            assert!(w.get("items", &[s_i64(50)]).unwrap().is_some());
        });

        db.drop_index("shared_idx_name").unwrap();
        db.flush_and_checkpoint().unwrap();
        vfs.set_byte_quota(Some(vfs.total_volatile_bytes() + 32));
        let _ = db.compact_all();
        vfs.clear_faults();
        assert_eq!(db.state(), EngineState::Ready);
        db.compact_all().unwrap();
        ShadowOracle::assert_zero_leaks(&db, &vfs, true, "enospc_index_atomic");
        db.close().unwrap();
    }
}

pub fn run_sidx_search_bm25f_sql_zero_io_and_mvcc_campaign() {
    let vfs = Arc::new(SimVfs::new(0x51D7_2026));
    let mut opts = compact_opts(0x51D7_2026, Durability::Immediate);
    opts.vlog_threshold_bytes = 256;
    let db = open_rw(&vfs, opts).unwrap();

    let cols = vec![
        col("id", LogicalType::Int64, false),
        col("title", LogicalType::Utf8, true),
        col("body", LogicalType::Utf8, true),
    ];
    let doc = |id: i64, title: &str, body: &str| vec![s_i64(id), s_str(title), s_str(body)];

    with_write(&db, |w| {
        w.create_table("docs", cols, vec![0]).unwrap();
        put_rows(
            w,
            "docs",
            [
                doc(1, "rust storage", "columnar engine fast"),
                doc(2, "python notes", "rust rust mentioned in body"),
                doc(3, "tie doc", "alpha beta"),
                doc(4, "tie doc", "alpha beta"),
            ],
        );
    });
    db.flush_and_checkpoint().unwrap();

    with_write(&db, |w| {
        put_rows(
            w,
            "docs",
            [
                doc(5, "zig compiler", "manual memory safety"),
                doc(
                    6,
                    "vlog giant",
                    &format!("rust columnar {}", "x".repeat(400)),
                ),
            ],
        );
    });
    db.flush_and_checkpoint().unwrap();

    db.create_index_with_weights(
        "docs",
        "idx_docs_srch",
        vec![1, 2],
        IndexKind::Search,
        vec![64, 16],
    )
    .unwrap();
    let st = db.status();
    assert_eq!(
        (
            st.live_sty_segments,
            st.live_sidx_segments,
            db.verify().unwrap().verified_sidx_segments
        ),
        (2, 2, 2)
    );

    with_write(&db, |w| {
        put_rows(
            w,
            "docs",
            [
                doc(7, "rust memtable", "unflushed delta row"),
                doc(3, "updated doc", "completely replaced"),
            ],
        );
    });

    let rtx = Arc::new(db.begin_read().unwrap());
    let hits = rtx
        .search("docs", "idx_docs_srch", "rust", &SearchOptions::default())
        .unwrap();
    let hit_ids: Vec<i64> = hits
        .iter()
        .map(|h| match h.pk[0] {
            ScalarValue::Int64(n) => n,
            _ => unreachable!(),
        })
        .collect();
    assert_eq!(hit_ids.len(), 4);
    assert!([1, 2, 6, 7].iter().all(|id| hit_ids.contains(id)));
    assert!(hits[0].pk[0] == s_i64(1) || hits[0].pk[0] == s_i64(7));

    let alpha_hits = rtx
        .search("docs", "idx_docs_srch", "alpha", &SearchOptions::default())
        .unwrap();
    assert_eq!((alpha_hits.len(), &alpha_hits[0].pk[0]), (1, &s_i64(4)));

    #[allow(clippy::field_reassign_with_default)]
    let sopts = {
        let mut o = SearchOptions::default();
        o.require_all_terms = true;
        o
    };
    let ssrc = rtx
        .search_source("docs", "idx_docs_srch", "rust columnar", &sopts)
        .unwrap();
    let srows = QueryEngine::new()
        .with_table("s", Arc::new(ssrc) as Arc<dyn TableSource>)
        .query_sql_serial("SELECT id, _score FROM s ORDER BY _score DESC, id ASC")
        .unwrap()
        .rows();
    assert_eq!(srows.len(), 2);

    db.compact_all().unwrap();
    assert_eq!(
        (
            db.status().live_sty_segments,
            db.status().live_sidx_segments
        ),
        (1, 1)
    );

    with_write(&db, |w| w.delete("docs", &[s_i64(6)]).unwrap());
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();
    assert_eq!(
        rtx.search("docs", "idx_docs_srch", "rust", &SearchOptions::default())
            .unwrap()
            .len(),
        4
    );
    drop(rtx);
    db.compact_all().unwrap();
    assert_eq!(db.status().live_sidx_segments, 1);

    // Zero `.sty` I/O on 0-hit SQL & Regex queries.
    let rtx2 = Arc::new(db.begin_read().unwrap());
    let src2 = Arc::new(DbTableSource::from_read_tx(Arc::clone(&rtx2), "docs").unwrap());
    let qe2 = QueryEngine::new().with_table("docs", Arc::clone(&src2) as Arc<dyn TableSource>);
    vfs.set_tracing(true);
    let before_trace = vfs.op_trace().len();
    for sql in [
        "SELECT * FROM docs WHERE search(body, 'nonexistenttokenxyz')",
        "SELECT * FROM docs WHERE title LIKE '%zzzzmissing%'",
        "SELECT * FROM docs WHERE title ILIKE '%ZZZZMISSING%'",
        "SELECT * FROM docs WHERE contains(body, 'qqqqabsent')",
    ] {
        assert!(
            qe2.query_sql_serial(sql).unwrap().rows().is_empty(),
            "expected 0 rows for `{sql}`"
        );
    }
    let mut re_miss = ScanHint::default();
    re_miss.text_hints.push((
        2,
        TextSearchHint::Regex(String::from("qqqqabsent|zzzzmissing")),
    ));
    let re_msrc = src2
        .open_source_with_hint(
            None,
            &[],
            None,
            None,
            &re_miss,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
    assert!(
        !re_msrc
            .new_cursor()
            .next_batch(&mut OwnedBatch::new_with_schema(&[], 0), &NeverCancel)
            .unwrap()
    );
    let sty_reads = vfs.op_trace()[before_trace..]
        .iter()
        .filter(|r| r.op == OpKind::Read && r.file.starts_with("SEG-"))
        .count();
    assert_eq!(
        sty_reads, 0,
        "0-hit .sidx queries must perform ZERO SEG-*.sty reads"
    );
    vfs.set_tracing(false);

    assert_eq!(
        qe2.query_sql_serial("SELECT id FROM docs WHERE search(title, 'rust') ORDER BY id")
            .unwrap()
            .rows(),
        vec![vec![s_i64(1)], vec![s_i64(7)]]
    );
    assert_eq!(
        qe2.query_sql_serial("SELECT id FROM docs WHERE title ILIKE '%ZIG%' ORDER BY id")
            .unwrap()
            .rows(),
        vec![vec![s_i64(5)]]
    );
    drop((re_msrc, qe2, src2, rtx2));

    // Variant column Search + SQL pushdown.
    let var_str = |s: &str| {
        let mut raw = Vec::new();
        variant_enc::encode_str(&mut raw, s.as_bytes());
        ScalarValue::variant(&VARIANT_EMPTY_METADATA, &raw)
    };
    let long_s = format!("omega needle {}", "padding ".repeat(20));
    with_write(&db, |w| {
        w.create_table(
            "vdocs",
            vec![
                col("id", LogicalType::Int64, false),
                col("payload", LogicalType::Variant, true),
            ],
            vec![0],
        )
        .unwrap();
        put_rows(
            w,
            "vdocs",
            [
                vec![s_i64(1), var_str("alpha beta gamma 123")],
                vec![
                    s_i64(2),
                    var_str("delta needle forty chars variant string!"),
                ],
                vec![s_i64(3), var_str(&long_s)],
            ],
        );
    });
    db.create_index("vdocs", "idx_vdocs_srch", vec![1], IndexKind::Search)
        .unwrap();
    for phase in 0..2 {
        if phase == 1 {
            db.flush_and_checkpoint().unwrap();
            db.compact_all().unwrap();
        }
        let vrtx = Arc::new(db.begin_read().unwrap());
        let mut vpks: Vec<i64> = vrtx
            .search(
                "vdocs",
                "idx_vdocs_srch",
                "needle",
                &SearchOptions::default(),
            )
            .unwrap()
            .into_iter()
            .map(|h| match h.pk[0] {
                ScalarValue::Int64(id) => id,
                _ => panic!("expected Int64 pk"),
            })
            .collect();
        vpks.sort_unstable();
        assert_eq!(vpks, vec![2, 3], "Variant search failed at phase {phase}");
        let vsrc = Arc::new(DbTableSource::from_read_tx(Arc::clone(&vrtx), "vdocs").unwrap());
        let vqe = QueryEngine::new().with_table("vdocs", vsrc as Arc<dyn TableSource>);
        assert_eq!(
            vqe.query_sql_serial("SELECT id FROM vdocs WHERE payload LIKE '%needle%' ORDER BY id")
                .unwrap()
                .rows(),
            vec![vec![s_i64(2)], vec![s_i64(3)]]
        );
        assert_eq!(
            vqe.query_sql_serial("SELECT id FROM vdocs WHERE payload ILIKE '%GAMMA%' ORDER BY id")
                .unwrap()
                .rows(),
            vec![vec![s_i64(1)]]
        );
    }

    db.drop_index("idx_docs_srch").unwrap();
    db.drop_index("idx_vdocs_srch").unwrap();
    db.flush_and_checkpoint().unwrap();
    db.compact_all().unwrap();
    assert_eq!(db.status().live_sidx_segments, 0);
    ShadowOracle::assert_zero_leaks(&db, &vfs, true, "sidx_campaign_final");
    db.close().unwrap();
}
