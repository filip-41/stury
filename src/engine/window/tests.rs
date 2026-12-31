use super::partition::{
    BucketScratch, WindowPartitionCollector, eval_heavy_hitter_bucket_into_sink,
    eval_materialized_bucket_into_sink, eval_window_partitioned_into_sink, group_bucket_rows,
};
use super::spill::{mk_sctx, partition_out_est, rn_spec};
use super::*;
use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
use crate::engine::pipeline::{BatchSpool, CollectBatchSink, LockedSeqSink, SpoolBatchSink};
use crate::engine::radix_partition::{
    MaterializedBucket, RadixPartitionStore, materialize_buckets_owned,
};
use crate::engine::test_util::{
    CountingSpillIo, batch_of, col_f64, col_i64, col_u64, i64_batch, i64_pair_batch,
    make_outline_utf8_col, total_rows, variant_col_from_scalars,
};
use crate::engine::{BatchSliceSource, EngineConfig, MemoryReservation, PipelineGraph, Sink};
use crate::host::{
    InlineExecutor, IoError, MemSpillIo, NeverCancel, NoopClock, SpillFile, SpillIo, SyncLock,
};
use crate::ir::{AggOp, AggregateSpec, FrameBound, WindowFrame};
use crate::model::columnar::hash::{f64_to_sortable_u64, hash_i64};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnVector, DictKeys,
    ScalarValue, StringView, ValidityBitmap, VariantColumn, VariantMetadataBuilder, VariantRef,
    variant_enc,
};
use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

#[cfg(feature = "std")]
use crate::host::ThreadPoolExecutor;

const SEED: u64 = 0x517c_c1b7_2722_0a95;
const S2_STR: [LogicalType; 3] = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];

fn wspec(
    part: Vec<usize>,
    ord: Vec<SortKey>,
    kind: FrameKind,
    start: FrameBound,
    end: FrameBound,
    funcs: Vec<WindowOp>,
) -> WindowSpec {
    WindowSpec::new(
        part,
        ord,
        WindowFrame {
            kind,
            start,
            end,
            exclude: FrameExclude::NoOthers,
        },
        funcs,
    )
}

fn eval_sql(batches: &[OwnedBatch], spec: &WindowSpec) -> Result<Vec<OwnedBatch>, EngineError> {
    eval_window(
        batches,
        spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
}

fn col_scalars(b: &OwnedBatch, c: usize) -> Vec<ScalarValue> {
    (0..b.len())
        .map(|r| b.columns[c].slice_row_scalar(r))
        .collect()
}

fn rn_spec_unbounded() -> WindowSpec {
    wspec(
        vec![0],
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
        vec![WindowOp::RowNumber],
    )
}

fn dict_col_u32(
    val_ty: LogicalType,
    keys: Vec<u32>,
    values: ColumnVector<'static>,
) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Dict {
            key_bits: 32,
            value_type: Box::new(val_ty),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U32(keys),
            values: Arc::new(values),
        },
    )
}

fn make_wide_batch(
    keys: &[i64],
    str_len: usize,
    fill: impl Fn(usize) -> u8,
    seq: u64,
) -> OwnedBatch {
    VectorBatch::dense(
        vec![
            col_i64(keys.to_vec()),
            make_outline_utf8_col((0..keys.len()).map(|i| vec![fill(i); str_len])),
        ],
        keys.len(),
        seq,
    )
}

fn make_wide_ord_batch(
    keys: Vec<i64>,
    ords: Vec<i64>,
    str_len: usize,
    fill: impl Fn(usize) -> u8,
    seq: u64,
) -> OwnedBatch {
    let n = keys.len();
    VectorBatch::dense(
        vec![
            col_i64(keys),
            col_i64(ords),
            make_outline_utf8_col((0..n).map(|i| vec![fill(i); str_len])),
        ],
        n,
        seq,
    )
}

fn pick_distinct_sub_keys(seed: u64, count: usize) -> Vec<i64> {
    let sub_seed = seed
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9);
    let (mut keys, mut seen) = (Vec::with_capacity(count), Vec::with_capacity(count));
    for k in 1i64..10_000 {
        let sb = hash_i64(k, sub_seed) >> 60;
        if !seen.contains(&sb) {
            seen.push(sb);
            keys.push(k);
            if keys.len() == count {
                break;
            }
        }
    }
    assert_eq!(keys.len(), count);
    keys
}

#[cfg(feature = "std")]
fn pick_distinct_buckets(seed: u64, exclude_b: usize, count: usize) -> Vec<i64> {
    let (mut keys, mut used) = (Vec::with_capacity(count), vec![exclude_b]);
    for k in 1i64..100_000 {
        let b = (hash_i64(k, seed) >> 56) as usize;
        if !used.contains(&b) {
            used.push(b);
            keys.push(k);
            if keys.len() == count {
                break;
            }
        }
    }
    assert_eq!(keys.len(), count);
    keys
}

fn run_part_collect(
    schema: &[LogicalType],
    batches: &[&OwnedBatch],
    seed: u64,
    spec: &WindowSpec,
    pool: &BudgetPool,
    default_res: bool,
    pass_pool: bool,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let mut cols = Vec::with_capacity(batches.len());
    for b in batches {
        let res = if default_res {
            pool.register_default_reservation()
        } else {
            pool.register_reservation(0)
        };
        let mut c = WindowPartitionCollector::new(schema, &spec.partition_by, seed, res);
        c.push_batch(b, None)?;
        cols.push(c);
    }
    let mut sink = CollectBatchSink::new();
    eval_window_partitioned_into_sink(
        cols,
        spec,
        CmpMode::Sql3vl,
        pass_pool.then_some(pool),
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut sink,
    )?;
    Ok(sink.into_batches())
}

#[allow(clippy::too_many_arguments)]
fn run_sctx_batches(
    schema: &[LogicalType],
    w: (usize, usize),
    spec: &WindowSpec,
    pool: &BudgetPool,
    spilled: Option<&AtomicU64>,
    batches: Vec<OwnedBatch>,
    held: Option<MemoryReservation>,
    total: usize,
    seed: u64,
    can_repart: bool,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let mut sink = CollectBatchSink::new();
    let locked = SyncLock::new(LockedSeqSink::new(&mut sink));
    let sctx = mk_sctx(schema, w.0, w.1, spec, pool, spilled, &NeverCancel, &locked);
    sctx.eval_batches(
        batches,
        held,
        total,
        seed,
        0,
        can_repart,
        None,
        &mut BucketScratch::default(),
    )?;
    let _ = locked.into_inner();
    Ok(sink.into_batches())
}

#[allow(clippy::too_many_arguments)]
fn run_sctx_checked(
    schema: &[LogicalType],
    w: (usize, usize),
    spec: &WindowSpec,
    pool: &BudgetPool,
    spilled: Option<&AtomicU64>,
    batch: OwnedBatch,
    res: MemoryReservation,
    seed: u64,
    can_repart: bool,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let mut sink = CollectBatchSink::new();
    let locked = SyncLock::new(LockedSeqSink::new(&mut sink));
    let sctx = mk_sctx(schema, w.0, w.1, spec, pool, spilled, &NeverCancel, &locked);
    sctx.eval_checked(
        batch,
        res,
        seed,
        0,
        can_repart,
        None,
        &mut BucketScratch::default(),
    )?;
    let _ = locked.into_inner();
    Ok(sink.into_batches())
}

fn run_spool_window<R>(
    limit: usize,
    f: impl FnOnce(&BudgetPool, &SyncLock<LockedSeqSink<'_>>) -> R,
    check: impl FnOnce(R, &[OwnedBatch]),
) {
    let budget = BudgetPool::new(limit, None);
    let spilled = AtomicU64::new(0);
    let mut sink = SpoolBatchSink(
        BatchSpool::new(Vec::new(), budget.register_reservation(0)),
        &spilled,
    );
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let r = f(&budget, &locked_sink);
    assert!(budget.peak() <= limit);
    let _ = locked_sink.into_inner();
    let out = sink.0.materialize_batches().unwrap();
    check(r, &out);
    drop((out, sink));
    assert_eq!(budget.used(), 0);
}

fn collect_debug_sorted<const K: usize>(bs: &[OwnedBatch]) -> Vec<[ScalarValue; K]> {
    let mut rows: Vec<[ScalarValue; K]> = bs
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |r| core::array::from_fn(|c| b.columns[c].slice_row_scalar(r)))
        })
        .collect();
    rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
    rows
}

fn extract_i64_col(batches: &[OwnedBatch], col: usize) -> Vec<i64> {
    batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| match b.columns[col].slice_row_scalar(r) {
                ScalarValue::Int64(v) => v,
                other => panic!("expected Int64 at col {col}, got {other:?}"),
            })
        })
        .collect()
}

fn extract_i64_pair_sorted(batches: &[OwnedBatch], c0: usize, c1: usize) -> Vec<(i64, i64)> {
    let mut out: Vec<_> = batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                match (
                    b.columns[c0].slice_row_scalar(r),
                    b.columns[c1].slice_row_scalar(r),
                ) {
                    (ScalarValue::Int64(a), ScalarValue::Int64(b)) => (a, b),
                    other => panic!("expected (Int64, Int64), got {other:?}"),
                }
            })
        })
        .collect();
    out.sort_unstable();
    out
}

fn extract_i64_triple_sorted(
    batches: &[OwnedBatch],
    c0: usize,
    c1: usize,
    c2: usize,
) -> Vec<(i64, i64, i64)> {
    let mut out: Vec<_> = batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                match (
                    b.columns[c0].slice_row_scalar(r),
                    b.columns[c1].slice_row_scalar(r),
                    b.columns[c2].slice_row_scalar(r),
                ) {
                    (ScalarValue::Int64(a), ScalarValue::Int64(b), ScalarValue::Int64(c)) => {
                        (a, b, c)
                    }
                    other => panic!("expected (Int64, Int64, Int64), got {other:?}"),
                }
            })
        })
        .collect();
    out.sort_unstable();
    out
}

#[test]
fn swag_float_sum_has_zero_catastrophic_cancellation() {
    let batch = batch_of(
        vec![
            col_i64(vec![1, 2, 3, 4, 5]),
            col_f64(vec![1e16, 1.0, 2.0, 3.0, 4.0]),
        ],
        5,
    );
    let spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
        ],
    );
    let out = eval_sql(&[batch], &spec).unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(
        (2..6)
            .map(|c| out[0].columns[c].slice_row_scalar(3))
            .collect::<Vec<_>>(),
        vec![
            ScalarValue::Float64(6.0),
            ScalarValue::Float64(2.0),
            ScalarValue::Float64(1.0),
            ScalarValue::Float64(3.0)
        ]
    );
    assert_eq!(
        out[0].columns[2].slice_row_scalar(4),
        ScalarValue::Float64(9.0)
    );
}

#[test]
fn range_frame_and_ranking_and_lag_lead() {
    let batch = i64_pair_batch(vec![1, 1, 1, 1, 2, 2], vec![10, 10, 12, 20, 5, 8]);
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Range,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![
            WindowOp::RowNumber,
            WindowOp::Rank,
            WindowOp::DenseRank,
            WindowOp::Sum(1),
            WindowOp::Lag {
                col: 1,
                offset: 1,
                default: Some(ScalarValue::Int64(-1)),
                null_treatment: NullTreatment::RespectNulls,
            },
            WindowOp::Lead {
                col: 1,
                offset: 1,
                default: None,
                null_treatment: NullTreatment::RespectNulls,
            },
        ],
    );
    let out = eval_sql(&[batch], &spec).unwrap();
    let mut rows: Vec<[ScalarValue; 8]> = out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |r| core::array::from_fn(|c| b.columns[c].slice_row_scalar(r)))
        })
        .collect();
    rows.sort_by_key(|r| match (&r[0], &r[2]) {
        (ScalarValue::Int64(p), ScalarValue::Int64(rn)) => (*p, *rn),
        _ => (0, 0),
    });
    assert_eq!(rows.len(), 6);
    assert_eq!(
        &rows[0][2..8],
        &[
            ScalarValue::Int64(1),
            ScalarValue::Int64(1),
            ScalarValue::Int64(1),
            ScalarValue::Int128(20),
            ScalarValue::Int64(-1),
            ScalarValue::Int64(10)
        ]
    );
    assert_eq!(
        &rows[2][2..6],
        &[
            ScalarValue::Int64(3),
            ScalarValue::Int64(3),
            ScalarValue::Int64(2),
            ScalarValue::Int128(32)
        ]
    );
    assert_eq!(
        (&rows[3][5], &rows[3][7]),
        (&ScalarValue::Int128(20), &ScalarValue::Null)
    );
}

#[test]
fn bounded_rows_f64_minmax_nan_parity_with_general() {
    for vals in [
        vec![10.0, f64::NAN, f64::NAN],
        vec![f64::NAN, 5.0],
        vec![f64::NAN, f64::NAN],
    ] {
        let n = vals.len();
        let batch = batch_of(vec![col_i64((0..n as i64).collect()), col_f64(vals)], n);
        let direct_spec = wspec(
            Vec::new(),
            vec![SortKey::asc(0)],
            FrameKind::Rows,
            FrameBound::Preceding(1),
            FrameBound::CurrentRow,
            vec![WindowOp::Min(1), WindowOp::Max(1)],
        );
        let general_spec = WindowSpec {
            funcs: vec![WindowOp::Rank, WindowOp::Min(1), WindowOp::Max(1)],
            ..direct_spec.clone()
        };
        let direct = eval_sql(core::slice::from_ref(&batch), &direct_spec).unwrap();
        let general = eval_sql(&[batch], &general_spec).unwrap();
        for i in 0..n {
            for (dc, gc, lbl) in [(2, 3, "min"), (3, 4, "max")] {
                match (
                    direct[0].columns[dc].slice_row_scalar(i),
                    general[0].columns[gc].slice_row_scalar(i),
                ) {
                    (ScalarValue::Float64(a), ScalarValue::Float64(b)) => assert_eq!(
                        f64_to_sortable_u64(a),
                        f64_to_sortable_u64(b),
                        "{lbl} row {i}"
                    ),
                    other => panic!("unexpected {lbl}: {other:?}"),
                }
            }
        }
    }
}

#[test]
fn range_offset_frame_with_nan_in_order_by_asc_and_desc() {
    let batch = batch_of(
        vec![
            col_f64(vec![f64::NAN, f64::NAN, 1.0, 2.0, 3.0]),
            col_i64(vec![10, 20, 1, 2, 3]),
        ],
        5,
    );
    for descending in [false, true] {
        let spec = wspec(
            Vec::new(),
            vec![SortKey {
                col: 0,
                descending,
                nulls_first: false,
            }],
            FrameKind::Range,
            FrameBound::Preceding(1),
            FrameBound::Following(1),
            vec![WindowOp::CountStar, WindowOp::Sum(1)],
        );
        let b = &eval_sql(core::slice::from_ref(&batch), &spec).unwrap()[0];
        let mut got: Vec<_> = (0..b.len())
            .map(|r| {
                match (
                    b.columns[0].slice_row_scalar(r),
                    b.columns[2].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                ) {
                    (ScalarValue::Float64(x), ScalarValue::Int64(c), ScalarValue::Int128(s)) => {
                        (x.is_nan(), if x.is_nan() { 0 } else { x as i64 }, c, s)
                    }
                    other => panic!("unexpected {other:?}"),
                }
            })
            .collect();
        got.sort_by_key(|&(is_nan, v, _, _)| (is_nan, v));
        assert_eq!(
            got,
            vec![
                (false, 1, 2, 3),
                (false, 2, 3, 6),
                (false, 3, 2, 5),
                (true, 0, 2, 30),
                (true, 0, 2, 30)
            ],
            "descending={descending}"
        );
    }
}

#[test]
fn frame_bounds_reject_negative_and_handle_i64_max_safely() {
    let batch = i64_batch(vec![10, 20, 30]);
    let neg_spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::Preceding(-1),
        FrameBound::CurrentRow,
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_sql(core::slice::from_ref(&batch), &neg_spec),
        Err(EngineError::InvalidPlan(_))
    ));

    let max_spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::CurrentRow,
        FrameBound::Following(i64::MAX),
        vec![WindowOp::CountStar, WindowOp::Sum(0)],
    );
    let out = eval_sql(&[batch], &max_spec).unwrap();
    assert_eq!(
        (
            out[0].columns[1].slice_row_scalar(0),
            out[0].columns[2].slice_row_scalar(0)
        ),
        (ScalarValue::Int64(3), ScalarValue::Int128(60))
    );

    let date_spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame::default(),
        vec![WindowOp::Sum(0)],
    );
    assert!(matches!(
        window_output_schema(&[LogicalType::Date32], &date_spec),
        Err(EngineError::TypeMismatch(_))
    ));
}

#[test]
fn streaming_window_partition_collector_nulls_strings_and_high_card_parity() {
    let n = if cfg!(miri) { 32usize } else { 128usize };
    let schema = [LogicalType::Utf8, LogicalType::Int64, LogicalType::Float64];
    let mut val_bm = ValidityBitmap::all_valid(n);
    let fvals: Vec<f64> = (0..n)
        .map(|i| {
            if i % 9 == 0 {
                val_bm.set_null(i);
                0.0
            } else {
                (i as f64) * 1.5
            }
        })
        .collect();
    let batch = batch_of(
        vec![
            make_outline_utf8_col((0..n).map(|i| format!("partition_key_long_{:03}", i % 40))),
            col_i64((0..n).map(|i| (n - i) as i64).collect()),
            ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(fvals),
                Some(val_bm),
            ),
        ],
        n,
    );
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![WindowOp::Sum(2), WindowOp::Min(2), WindowOp::RowNumber],
    );
    let ref_out = eval_sql(core::slice::from_ref(&batch), &spec).unwrap();
    let budget = BudgetPool::new(usize::MAX, None);
    let mut col = WindowPartitionCollector::new(
        &schema,
        &spec.partition_by,
        0x1234_5678,
        budget.register_reservation(256 * 1024),
    );
    col.push_batch(&batch, None).unwrap();
    let mut sink = CollectBatchSink::new();
    eval_window_partitioned_into_sink(
        vec![col],
        &spec,
        CmpMode::Sql3vl,
        None,
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut sink,
    )
    .unwrap();
    assert_eq!(
        collect_debug_sorted::<6>(&sink.into_batches()),
        collect_debug_sorted::<6>(&ref_out)
    );
}

#[test]
fn mixed_batch_stream_window_partition_hash_parity_via_pipeline() {
    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Float64];
    let b0 = batch_of(
        vec![
            col_i64(vec![10, 20, 30, 10]),
            col_i64(vec![1, 1, 1, 2]),
            col_f64(vec![1.0, 2.0, 3.0, 4.0]),
        ],
        4,
    );
    let mut bm1 = ValidityBitmap::all_valid(4);
    bm1.set_null(1);
    bm1.set_null(3);
    let b1 = VectorBatch::dense(
        vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 0, 20, 0]),
                Some(bm1),
            ),
            col_i64(vec![3, 1, 2, 2]),
            col_f64(vec![5.0, 6.0, 7.0, 8.0]),
        ],
        4,
        1,
    );
    let mut b2 = VectorBatch::dense(
        vec![
            col_i64(vec![99, 20, 30, 99]),
            col_i64(vec![99, 3, 2, 99]),
            col_f64(vec![99.0, 9.0, 10.0, 99.0]),
        ],
        4,
        2,
    );
    b2.sel = Some(vec![1, 2]);
    let b3 = VectorBatch::dense(
        vec![
            dict_col_u32(LogicalType::Int64, vec![0, 2, 1], col_i64(vec![10, 20, 30])),
            col_i64(vec![4, 3, 4]),
            col_f64(vec![11.0, 12.0, 13.0]),
        ],
        3,
        3,
    );
    let batches = vec![b0, b1, b2, b3];
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![
            WindowOp::RowNumber,
            WindowOp::Sum(2),
            WindowOp::Lag {
                col: 2,
                offset: 1,
                default: None,
                null_treatment: NullTreatment::RespectNulls,
            },
        ],
    );
    let ref_out = eval_sql(&batches, &spec).unwrap();
    let (pipe_out, _) = PipelineGraph::new()
        .with_sink(Sink::Window(spec))
        .execute(
            &BatchSliceSource::new(schema.to_vec(), &batches),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();
    for (seq, b) in pipe_out.iter().enumerate() {
        assert_eq!(b.batch_seq, seq as u64);
    }
    assert_eq!(
        collect_debug_sorted::<6>(&pipe_out),
        collect_debug_sorted::<6>(&ref_out)
    );
}

#[test]
fn huge_bounded_rows_offsets_linear_and_monotonic_batch_seq() {
    let n = if cfg!(miri) { 128usize } else { 70_000usize };
    let batch = batch_of(
        vec![col_i64((0..n as i64).collect()), col_f64(vec![1.0; n])],
        n,
    );

    let spec_prec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::Preceding(10_000_000),
        FrameBound::CurrentRow,
        vec![
            WindowOp::Sum(1),
            WindowOp::Lag {
                col: 1,
                offset: 1,
                default: None,
                null_treatment: NullTreatment::RespectNulls,
            },
        ],
    );
    let mut seen = 0usize;
    for (seq, b) in eval_sql(core::slice::from_ref(&batch), &spec_prec)
        .unwrap()
        .iter()
        .enumerate()
    {
        assert_eq!(b.batch_seq, seq as u64);
        for r in 0..b.len() {
            let idx = seen + r;
            assert_eq!(
                b.columns[2].slice_row_scalar(r),
                ScalarValue::Float64((idx + 1) as f64)
            );
            assert_eq!(
                b.columns[3].slice_row_scalar(r),
                if idx == 0 {
                    ScalarValue::Null
                } else {
                    ScalarValue::Float64(1.0)
                }
            );
        }
        seen += b.len();
    }
    assert_eq!(seen, n);

    let spec_foll = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::CurrentRow,
        FrameBound::Following(i64::MAX),
        vec![WindowOp::Sum(1)],
    );
    let mut seen_f = 0usize;
    for (seq, b) in eval_sql(&[batch], &spec_foll).unwrap().iter().enumerate() {
        assert_eq!(b.batch_seq, seq as u64);
        for r in 0..b.len() {
            assert_eq!(
                b.columns[2].slice_row_scalar(r),
                ScalarValue::Float64((n - seen_f - r) as f64)
            );
        }
        seen_f += b.len();
    }
    assert_eq!(seen_f, n);
}

#[test]
fn range_i64_past_2_pow_53_is_exact_and_non_numeric_range_rejected() {
    let base = 1i64 << 54;
    let spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(1),
        FrameBound::CurrentRow,
        vec![WindowOp::CountStar],
    );
    let out = eval_sql(
        &[i64_batch(vec![base, base + 1, base + 2, base + 4])],
        &spec,
    )
    .unwrap();
    assert_eq!(
        col_scalars(&out[0], 1),
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Int64(2),
            ScalarValue::Int64(2),
            ScalarValue::Int64(1)
        ]
    );
    let str_batch = batch_of(vec![make_outline_utf8_col(["a", "b"])], 2);
    assert!(matches!(
        eval_sql(&[str_batch], &spec),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn lag_lead_default_type_validation_and_coercion() {
    let batch = i64_batch(vec![10, 20, 30]);
    let mk_lag = |def: ScalarValue| {
        WindowSpec::new(
            Vec::new(),
            vec![SortKey::asc(0)],
            WindowFrame::default(),
            vec![WindowOp::Lag {
                col: 0,
                offset: 1,
                default: Some(def),
                null_treatment: NullTreatment::RespectNulls,
            }],
        )
    };
    assert!(matches!(
        eval_sql(
            core::slice::from_ref(&batch),
            &mk_lag(ScalarValue::Utf8("bad".into()))
        ),
        Err(EngineError::TypeMismatch(_))
    ));
    let out = eval_sql(&[batch], &mk_lag(ScalarValue::Int32(-7))).unwrap();
    assert_eq!(
        out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Int64(-7)
    );
}

#[test]
fn nan_minmax_consistent_between_hash_agg_and_window_matching_duckdb() {
    let batch = batch_of(vec![col_f64(vec![1.0, f64::NAN, 5.0])], 3);
    let src = BatchSliceSource::from_batches(core::slice::from_ref(&batch));
    let (agg_out, _) = PipelineGraph::new()
        .with_sink(Sink::HashAggregate(AggregateSpec {
            group_by: Vec::new(),
            aggs: vec![AggOp::Min(0), AggOp::Max(0)],
            grouping_sets: Vec::new(),
        }))
        .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();
    assert_eq!(
        agg_out[0].columns[0].slice_row_scalar(0),
        ScalarValue::Float64(1.0)
    );
    assert!(
        matches!(agg_out[0].columns[1].slice_row_scalar(0), ScalarValue::Float64(v) if v.is_nan())
    );

    let win_spec = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
        vec![WindowOp::Min(0), WindowOp::Max(0)],
    );
    let win_out = eval_sql(&[batch], &win_spec).unwrap();
    assert_eq!(
        win_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Float64(1.0)
    );
    assert!(
        matches!(win_out[0].columns[2].slice_row_scalar(0), ScalarValue::Float64(v) if v.is_nan())
    );
}

#[test]
fn window_variant_and_dictionary_partitions_never_collapse() {
    // 1. Dictionary partition keys: 2 distinct dictionary values produce 2 distinct partitions.
    let dict_batch = batch_of(
        vec![
            dict_col_u32(
                LogicalType::Utf8,
                vec![0, 1, 0, 1],
                make_outline_utf8_col(["dept_a", "dept_b"]),
            ),
            col_i64(vec![10, 20, 30, 40]),
        ],
        4,
    );
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::CurrentRow,
        vec![WindowOp::RowNumber, WindowOp::Sum(1)],
    );
    let dict_out = eval_sql(&[dict_batch], &spec).unwrap();
    let mut dict_rows: Vec<_> = dict_out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |r| {
                (
                    b.columns[0].slice_row_scalar(r),
                    b.columns[2].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                )
            })
        })
        .collect();
    dict_rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
    assert_eq!(
        dict_rows,
        vec![
            (
                ScalarValue::Utf8(String::from("dept_a")),
                ScalarValue::Int64(1),
                ScalarValue::Int128(10)
            ),
            (
                ScalarValue::Utf8(String::from("dept_a")),
                ScalarValue::Int64(2),
                ScalarValue::Int128(40)
            ),
            (
                ScalarValue::Utf8(String::from("dept_b")),
                ScalarValue::Int64(1),
                ScalarValue::Int128(20)
            ),
            (
                ScalarValue::Utf8(String::from("dept_b")),
                ScalarValue::Int64(2),
                ScalarValue::Int128(60)
            ),
        ]
    );

    // 2. Variant partition keys through Pipeline (`WindowPartitionCollector` staging).
    let mut mb = VariantMetadataBuilder::with_seed(9);
    let k = mb.intern(b"p");
    let (meta, rm) = mb.finish();
    let mut arena = Vec::new();
    let mut pack = |bytes: &[u8]| {
        StringView::try_new_inline(bytes).unwrap_or_else(|| {
            let off = arena.len() as u32;
            arena.extend_from_slice(bytes);
            StringView::new_outline(bytes, 0, off)
        })
    };
    let (mut v1, mut v2, mut o1) = (Vec::new(), Vec::new(), Vec::new());
    variant_enc::encode_i64(&mut v1, 1);
    variant_enc::encode_str(&mut v2, b"partition_string_longer_than_12_bytes");
    variant_enc::encode_object(&mut o1, &[(rm[k as usize], &v1)]);
    let views = vec![pack(&v1), pack(&v2), pack(&o1), pack(&v1), pack(&v2)];
    let var_bufs = if arena.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(arena))
    };
    let var_batch = batch_of(
        vec![
            ColumnVector::new(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(VariantColumn::from_parts(meta, views, var_bufs))),
            ),
            col_i64(vec![10, 100, 1000, 20, 200]),
        ],
        5,
    );
    let (var_out, _) = PipelineGraph::new()
        .with_sink(Sink::Window(spec))
        .execute(
            &BatchSliceSource::from_batches(core::slice::from_ref(&var_batch)),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();
    let mut rn_sum_pairs: Vec<_> = var_out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |r| {
                (
                    b.columns[2].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                )
            })
        })
        .collect();
    rn_sum_pairs.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
    assert_eq!(
        rn_sum_pairs,
        vec![
            (ScalarValue::Int64(1), ScalarValue::Int128(10)),
            (ScalarValue::Int64(1), ScalarValue::Int128(100)),
            (ScalarValue::Int64(1), ScalarValue::Int128(1000)),
            (ScalarValue::Int64(2), ScalarValue::Int128(30)),
            (ScalarValue::Int64(2), ScalarValue::Int128(300)),
        ]
    );
}

#[test]
fn window_partition_bucket_spill_under_tight_budget_matches_unspilled() {
    let (n_batches, per_batch) = if cfg!(miri) {
        (4usize, 32usize)
    } else {
        (12usize, 256usize)
    };
    let batches: Vec<_> = (0..n_batches)
        .map(|bi| {
            let base = (bi * per_batch) as i64;
            VectorBatch::dense(
                vec![
                    col_i64((0..per_batch as i64).map(|i| (base + i) % 17).collect()),
                    col_i64((0..per_batch as i64).map(|i| base + i).collect()),
                    col_f64(
                        (0..per_batch as i64)
                            .map(|i| ((base + i) % 50) as f64 * 1.25)
                            .collect(),
                    ),
                ],
                per_batch,
                bi as u64,
            )
        })
        .collect();
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(5),
        FrameBound::CurrentRow,
        vec![WindowOp::Sum(2), WindowOp::Min(2), WindowOp::RowNumber],
    );

    let (ref_out, _) = PipelineGraph::new()
        .with_sink(Sink::Window(spec.clone()))
        .execute(
            &BatchSliceSource::from_batches(&batches),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();
    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let pool = Arc::new(BudgetPool::new(
        if cfg!(miri) { 2 * 1024 } else { 16 * 1024 },
        Some(Arc::clone(&spill) as _),
    ));
    let (spill_out, prof) = PipelineGraph::with_config(EngineConfig {
        budget_pool: Some(Arc::clone(&pool)),
        ..EngineConfig::default()
    })
    .with_sink(Sink::Window(spec))
    .execute(
        &BatchSliceSource::from_batches(&batches),
        &InlineExecutor,
        &NeverCancel,
        &NoopClock,
    )
    .unwrap();
    assert!(prof.ops.last().unwrap().spilled_bytes > 0);
    assert_eq!((spill.spill_bytes(), pool.used()), (0, 0));

    let extract = |bs: &[OwnedBatch]| -> Vec<(i64, i64, u64, u64, i64)> {
        let mut rows: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[3].slice_row_scalar(r),
                        b.columns[4].slice_row_scalar(r),
                        b.columns[5].slice_row_scalar(r),
                    ) {
                        (
                            ScalarValue::Int64(p),
                            ScalarValue::Int64(o),
                            ScalarValue::Float64(s),
                            ScalarValue::Float64(m),
                            ScalarValue::Int64(rn),
                        ) => (p, o, s.to_bits(), m.to_bits(), rn),
                        other => panic!("unexpected {other:?}"),
                    }
                })
            })
            .collect();
        rows.sort_unstable();
        rows
    };
    assert_eq!(extract(&ref_out), extract(&spill_out));
}

#[test]
fn segment_tree_range_frame_matches_general_bounds_with_floats_and_nans() {
    let batch = batch_of(
        vec![
            col_i64(vec![1, 2, 2, 5, 6, 10, 11]),
            col_f64(vec![1e16, 1.0, 2.0, -5.0, 3.0, f64::NAN, 7.0]),
            make_outline_utf8_col([
                "delta", "bravo", "charlie", "alpha", "echo", "golf", "foxtrot",
            ]),
        ],
        7,
    );
    let spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(3),
        FrameBound::Following(1),
        vec![
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
            WindowOp::Min(2),
            WindowOp::Max(2),
        ],
    );
    let b = &eval_sql(&[batch], &spec).unwrap()[0];
    assert_eq!(
        (3..7)
            .map(|c| b.columns[c].slice_row_scalar(3))
            .collect::<Vec<_>>(),
        vec![
            ScalarValue::Float64(1.0),
            ScalarValue::Float64(0.25),
            ScalarValue::Float64(-5.0),
            ScalarValue::Float64(3.0)
        ]
    );
    assert_eq!(
        (
            b.columns[7].slice_row_scalar(3),
            b.columns[8].slice_row_scalar(3)
        ),
        (
            ScalarValue::Utf8("alpha".into()),
            ScalarValue::Utf8("echo".into())
        )
    );
    assert_eq!(b.columns[5].slice_row_scalar(6), ScalarValue::Float64(7.0));
    assert!(matches!(b.columns[6].slice_row_scalar(6), ScalarValue::Float64(v) if v.is_nan()));
}

#[test]
fn window_multi_chunk_variant_remap_absent_dict_constant_range_and_1fd_spill() {
    // 1. WindowOp::Avg must reject non-numeric columns in window_output_schema.
    let bad_spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame::default(),
        vec![WindowOp::Avg(0)],
    );
    assert!(matches!(
        window_output_schema(&[LogicalType::Utf8], &bad_spec),
        Err(EngineError::TypeMismatch(_))
    ));

    // 2. Window SUM / AVG / RANGE numeric offset on Dictionary and Constant columns + absent preservation.
    let dict_col = dict_col_u32(
        LogicalType::Int64,
        vec![0, 1, 2, 1],
        col_i64(vec![10, 20, 30]),
    );
    let const_col = ColumnVector::new(
        LogicalType::Float64,
        ColumnData::Constant {
            value: ScalarValue::Float64(2.5),
            len: 4,
        },
    );
    let mut absent_col = col_i64(vec![1, 0, 3, 0]);
    let (mut v_bm, mut a_bm) = (ValidityBitmap::all_valid(4), ValidityBitmap::all_null(4));
    v_bm.set_null(1);
    v_bm.set_null(3);
    a_bm.set_valid(3); // row 1 is Null, row 3 is Absent
    absent_col.set_validity_and_absent(Some(v_bm), Some(Box::new(a_bm)));

    let batch = batch_of(vec![dict_col, const_col, absent_col], 4);
    let spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(10),
        FrameBound::CurrentRow,
        vec![
            WindowOp::Sum(0),
            WindowOp::Avg(0),
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Lag {
                col: 2,
                offset: 0,
                default: None,
                null_treatment: NullTreatment::RespectNulls,
            },
        ],
    );
    let ob = &eval_sql(core::slice::from_ref(&batch), &spec).unwrap()[0];
    assert_eq!(
        (3..7)
            .map(|c| ob.columns[c].slice_row_scalar(0))
            .collect::<Vec<_>>(),
        vec![
            ScalarValue::Int128(10),
            ScalarValue::Float64(10.0),
            ScalarValue::Float64(2.5),
            ScalarValue::Float64(2.5)
        ]
    );
    assert_eq!(ob.columns[3].slice_row_scalar(3), ScalarValue::Int128(70));
    assert_eq!(
        (
            (0..4).filter(|&r| ob.columns[2].is_absent(r)).count(),
            (0..4).filter(|&r| ob.columns[7].is_absent(r)).count()
        ),
        (1, 1)
    );

    // 3. Degenerate UNBOUNDED FOLLOWING / PRECEDING mixed with numeric RANGE offsets.
    let deg_spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(5),
        FrameBound::UnboundedPreceding,
        vec![WindowOp::CountStar],
    );
    let deg_out = eval_sql(&[i64_batch(vec![10, 10, 20, 30, 30])], &deg_spec).unwrap();
    assert_eq!(
        (0..3)
            .map(|r| deg_out[0].columns[1].slice_row_scalar(r))
            .collect::<Vec<_>>(),
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Int64(2),
            ScalarValue::Int64(0)
        ]
    );

    // 4. Multi-chunk WindowPartitionCollector Variant metadata remap.
    let make_var_batch = |key_name: &[u8], n_rows: usize, base_id: i64| -> OwnedBatch {
        let mut mb = VariantMetadataBuilder::with_seed(13);
        let kid = mb.intern(key_name);
        let (meta, rm) = mb.finish();
        let (mut arena, mut views) = (Vec::new(), Vec::with_capacity(n_rows));
        for i in 0..n_rows {
            let (mut val, mut obj) = (Vec::new(), Vec::new());
            variant_enc::encode_str(
                &mut val,
                format!("outline_variant_payload_{:04}", base_id + i as i64).as_bytes(),
            );
            variant_enc::encode_object(&mut obj, &[(rm[kid as usize], &val)]);
            let off = arena.len() as u32;
            arena.extend_from_slice(&obj);
            views.push(StringView::new_outline(&obj, 0, off));
        }
        batch_of(
            vec![
                col_i64(vec![42; n_rows]),
                col_i64((0..n_rows).map(|i| base_id + i as i64).collect()),
                ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_parts(
                        meta,
                        views,
                        BufferBackingList::One(BufferBacking::from_vec(arena)),
                    ))),
                ),
            ],
            n_rows,
        )
    };
    let chunk_n = if cfg!(miri) { 64 } else { BATCH_SIZE };
    let (vb0, vb1) = (
        make_var_batch(b"first_key", chunk_n, 0),
        make_var_batch(b"second_key", 16, chunk_n as i64),
    );
    let v_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Variant];
    let v_spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::CurrentRow,
        FrameBound::CurrentRow,
        vec![WindowOp::RowNumber],
    );
    let pool_unlim = BudgetPool::new(usize::MAX, None);
    let mut vc =
        WindowPartitionCollector::new(&v_schema, &[0], 99, MemoryReservation::new(pool_unlim, 0));
    vc.push_batch(&vb0, None).unwrap();
    vc.push_batch(&vb1, None).unwrap();
    let mut sink = CollectBatchSink::new();
    eval_window_partitioned_into_sink(
        vec![vc],
        &v_spec,
        CmpMode::Sql3vl,
        None,
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut sink,
    )
    .unwrap();
    assert_eq!(sink.rows() as usize, chunk_n + 16);
    let (mut decoded_first, mut decoded_second) = (0usize, 0usize);
    for b in sink.batches() {
        let ColumnData::Variant(col) = &b.columns[2].data else {
            panic!("expected Variant column");
        };
        for r in 0..b.len() {
            let VariantRef::Object(obj) = col.value_ref(r).unwrap() else {
                panic!("expected Variant Object at row {r}");
            };
            if obj.get(b"first_key").is_some() {
                decoded_first += 1;
            } else if obj.get(b"second_key").is_some() {
                decoded_second += 1;
            } else {
                panic!("corrupted remapped object keys at row {r}");
            }
        }
    }
    assert_eq!((decoded_first, decoded_second), (chunk_n, 16));

    // 5. WindowPartitionCollector spill multiplexes all 256 buckets into 1 SpillFile per flush!
    let c_spill = CountingSpillIo::new(32 << 20);
    let tight_pool = BudgetPool::new(16 * 1024, Some(Arc::clone(&c_spill) as _));
    let p_schema = [LogicalType::Int64, LogicalType::Int64];
    let mut sp_col = WindowPartitionCollector::new(
        &p_schema,
        &[0],
        7,
        tight_pool.register_default_reservation(),
    );
    let sp_batch = i64_pair_batch((0..1200i64).collect(), (0..1200i64).collect());
    sp_col.push_batch(&sp_batch, None).unwrap();
    assert_eq!(
        c_spill.created.load(AtomicOrdering::Relaxed),
        1,
        "spilling across all 256 buckets must create 1 multiplexed SpillFile per flush"
    );
    let mut sp_sink = CollectBatchSink::new();
    let sp_spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame::default(),
        vec![WindowOp::RowNumber],
    );
    eval_window_partitioned_into_sink(
        vec![sp_col],
        &sp_spec,
        CmpMode::Sql3vl,
        Some(&tight_pool),
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut sp_sink,
    )
    .unwrap();
    assert_eq!(
        (sp_sink.rows(), c_spill.spill_bytes(), tight_pool.used()),
        (1200, 0, 0)
    );
}

#[test]
fn window_variant_minmax_nan_aligns_with_cmp_mode() {
    let batch = batch_of(
        vec![variant_col_from_scalars(&[
            ScalarValue::Float64(5.0),
            ScalarValue::Float64(f64::NAN),
            ScalarValue::Float64(-2.0),
        ])],
        3,
    );
    let sql_spec = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
        vec![WindowOp::Min(0), WindowOp::Max(0)],
    );
    let check_mode = |mode: CmpMode, min_nan: bool, finite_val: f64| {
        let out = eval_window(
            core::slice::from_ref(&batch),
            &sql_spec,
            mode,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let (ColumnData::Variant(min_vc), ColumnData::Variant(max_vc)) =
            (&out[0].columns[1].data, &out[0].columns[2].data)
        else {
            panic!("expected variant");
        };
        if min_nan {
            assert!(matches!(min_vc.value_ref(0), Some(VariantRef::Float64(v)) if v.is_nan()));
            assert!(
                matches!(max_vc.value_ref(0), Some(VariantRef::Float64(v)) if (v - finite_val).abs() == 0.0)
            );
        } else {
            assert!(
                matches!(min_vc.value_ref(0), Some(VariantRef::Float64(v)) if (v - finite_val).abs() == 0.0)
            );
            assert!(matches!(max_vc.value_ref(0), Some(VariantRef::Float64(v)) if v.is_nan()));
        }
    };
    check_mode(CmpMode::Sql3vl, false, -2.0);
    check_mode(CmpMode::JqTotalOrder, true, 5.0);
}

#[test]
fn window_range_decimal_scale_and_variant_sum_avg() {
    // 1. Decimal(9, 2) RANGE offset scaling.
    let dec_batch = batch_of(
        vec![ColumnVector::new(
            LogicalType::Decimal {
                precision: 9,
                scale: 2,
            },
            ColumnData::FlatI32(vec![100, 150, 200, 350]),
        )],
        4,
    );
    let dec_spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(1),
        FrameBound::CurrentRow,
        vec![WindowOp::CountStar],
    );
    assert_eq!(
        extract_i64_col(&eval_sql(&[dec_batch], &dec_spec).unwrap(), 1),
        vec![1, 2, 3, 1]
    );

    // 2. Window SUM(Variant) and AVG(Variant) over mixed numeric/string/null Variant values.
    let var_batch = batch_of(
        vec![variant_col_from_scalars(&[
            ScalarValue::Int64(10),
            ScalarValue::Float64(20.5),
            ScalarValue::Utf8("skip".into()),
            ScalarValue::Int64(9),
        ])],
        4,
    );
    let var_spec = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
        vec![WindowOp::Sum(0), WindowOp::Avg(0)],
    );
    let var_out = eval_sql(&[var_batch], &var_spec).unwrap();
    assert_eq!(
        var_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Float64(39.5)
    );
    let ScalarValue::Float64(avg) = var_out[0].columns[2].slice_row_scalar(0) else {
        panic!("expected Float64 avg");
    };
    assert!((avg - (39.5 / 3.0)).abs() < 1e-12);

    // 3. Scaled Decimal AVG in framed ROWS and parallel unpartitioned window evaluation.
    let b_dec = batch_of(
        vec![
            col_i64(vec![1, 2]),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 18,
                    scale: 2,
                },
                ColumnData::FlatI64(vec![150, 250]),
            ),
        ],
        2,
    );
    let w_spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::CurrentRow,
        vec![WindowOp::Avg(1)],
    );
    let w_seq = eval_sql(core::slice::from_ref(&b_dec), &w_spec).unwrap();
    assert_eq!(
        col_scalars(&w_seq[0], 2),
        vec![ScalarValue::Float64(1.5), ScalarValue::Float64(2.0)]
    );

    #[cfg(feature = "std")]
    {
        let tp = ThreadPoolExecutor::new(2);
        let w_par = eval_window(&[b_dec], &w_spec, CmpMode::Sql3vl, &tp, &NeverCancel).unwrap();
        assert_eq!(
            col_scalars(&w_par[0], 2),
            vec![ScalarValue::Float64(1.5), ScalarValue::Float64(2.0)]
        );
    }
}

#[test]
fn window_budget_64kib_multi_partition_spills_bit_exact_and_fails_without_spill() {
    let (n_batches, per_batch) = if cfg!(miri) {
        (5usize, 32usize)
    } else {
        (11usize, 400usize)
    };
    let total = (n_batches * per_batch) as i64;
    let batches: Vec<_> = (0..n_batches)
        .map(|bi| {
            let base = (bi * per_batch) as i64;
            VectorBatch::dense(
                vec![
                    col_i64((0..per_batch as i64).map(|i| (base + i) % 37).collect()),
                    col_i64((0..per_batch as i64).map(|i| total - (base + i)).collect()),
                    col_f64(
                        (0..per_batch as i64)
                            .map(|i| (((base + i) * 13) % 97) as f64 * 0.5 - 10.0)
                            .collect(),
                    ),
                ],
                per_batch,
                bi as u64,
            )
        })
        .collect();
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(3),
        FrameBound::CurrentRow,
        vec![
            WindowOp::RowNumber,
            WindowOp::Sum(2),
            WindowOp::Avg(2),
            WindowOp::Min(2),
            WindowOp::Max(2),
            WindowOp::Lag {
                col: 2,
                offset: 1,
                default: Some(ScalarValue::Float64(-999.0)),
                null_treatment: NullTreatment::RespectNulls,
            },
        ],
    );
    type WinRow = (i64, i64, i64, u64, u64, u64, u64, u64);
    let extract = |bs: &[OwnedBatch]| -> Vec<WinRow> {
        let mut rows: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    let bits = |c: usize| match b.columns[c].slice_row_scalar(r) {
                        ScalarValue::Float64(v) => v.to_bits(),
                        other => panic!("f64 at {c}: {other:?}"),
                    };
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[3].slice_row_scalar(r),
                    ) {
                        (ScalarValue::Int64(p), ScalarValue::Int64(o), ScalarValue::Int64(rn)) => {
                            (p, o, rn, bits(4), bits(5), bits(6), bits(7), bits(8))
                        }
                        other => panic!("unexpected {other:?}"),
                    }
                })
            })
            .collect();
        rows.sort_unstable();
        rows
    };

    let ref_rows = extract(&eval_sql(&batches, &spec).unwrap());
    let limit = if cfg!(miri) { 4 * 1024 } else { 64 * 1024 };

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let pool = Arc::new(BudgetPool::new(limit, Some(Arc::clone(&spill) as _)));
    let (pipe_out, prof) = PipelineGraph::with_config(EngineConfig {
        budget_pool: Some(Arc::clone(&pool)),
        ..EngineConfig::default()
    })
    .with_sink(Sink::Window(spec.clone()))
    .execute(
        &BatchSliceSource::from_batches(&batches),
        &InlineExecutor,
        &NeverCancel,
        &NoopClock,
    )
    .unwrap();
    assert!(prof.ops.last().unwrap().spilled_bytes > 0 && pool.peak() <= limit);
    assert_eq!(
        (pool.used(), spill.spill_bytes(), extract(&pipe_out)),
        (0, 0, ref_rows.clone())
    );

    let direct_out = eval_window_with_budget(
        &batches,
        &spec,
        CmpMode::Sql3vl,
        Some(&pool),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(pool.peak() <= limit);
    assert_eq!(
        (pool.used(), spill.spill_bytes(), extract(&direct_out)),
        (0, 0, ref_rows)
    );

    let no_spill = Arc::new(BudgetPool::new(limit, None));
    assert_eq!(
        eval_window_with_budget(
            &batches,
            &spec,
            CmpMode::Sql3vl,
            Some(&no_spill),
            &InlineExecutor,
            &NeverCancel
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill.used(), 0);
    assert_eq!(
        PipelineGraph::with_config(EngineConfig {
            budget_pool: Some(Arc::clone(&no_spill)),
            ..EngineConfig::default()
        })
        .with_sink(Sink::Window(spec.clone()))
        .execute(
            &BatchSliceSource::from_batches(&batches),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill.used(), 0);

    let tiny_spill = Arc::new(MemSpillIo::new(2 * 1024));
    let tiny_pool = BudgetPool::new(limit, Some(Arc::clone(&tiny_spill) as _));
    assert_eq!(
        eval_window_with_budget(
            &batches,
            &spec,
            CmpMode::Sql3vl,
            Some(&tiny_pool),
            &InlineExecutor,
            &NeverCancel
        )
        .unwrap_err(),
        EngineError::Io(IoError::SpillLimitExceeded)
    );
    assert_eq!((tiny_pool.used(), tiny_spill.spill_bytes()), (0, 0));
}

#[test]
fn window_phase_b_repartitions_colliding_bucket_and_enforces_eval_budget() {
    let target = (hash_i64(0, SEED) >> 56) as usize;
    let keys: Vec<i64> = core::iter::once(0i64)
        .chain((1..200_000).filter(|&k| (hash_i64(k, SEED) >> 56) as usize == target))
        .take(4)
        .collect();
    assert_eq!(keys.len(), 4);

    let per = if cfg!(miri) { 24usize } else { 250usize };
    let batch = batch_of(
        vec![
            col_i64(
                keys.iter()
                    .flat_map(|&k| core::iter::repeat_n(k, per))
                    .collect(),
            ),
            col_i64(
                keys.iter()
                    .flat_map(|_| (0..per).map(|i| (per - i) as i64))
                    .collect(),
            ),
            col_f64(
                keys.iter()
                    .enumerate()
                    .flat_map(|(ki, _)| (0..per).map(move |i| (ki * 1000 + i) as f64 * 0.25))
                    .collect(),
            ),
        ],
        keys.len() * per,
    );
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![WindowOp::RowNumber, WindowOp::Sum(2), WindowOp::Max(2)],
    );
    let extract = |bs: &[OwnedBatch]| -> Vec<(i64, i64, i64, u64, u64)> {
        let mut out: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[3].slice_row_scalar(r),
                        b.columns[4].slice_row_scalar(r),
                        b.columns[5].slice_row_scalar(r),
                    ) {
                        (
                            ScalarValue::Int64(p),
                            ScalarValue::Int64(o),
                            ScalarValue::Int64(rn),
                            ScalarValue::Float64(s),
                            ScalarValue::Float64(m),
                        ) => (p, o, rn, s.to_bits(), m.to_bits()),
                        other => panic!("unexpected {other:?}"),
                    }
                })
            })
            .collect();
        out.sort_unstable();
        out
    };
    let ref_rows = extract(&eval_sql(core::slice::from_ref(&batch), &spec).unwrap());

    let limit = if cfg!(miri) { 4 * 1024 } else { 28 * 1024 };
    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
    let got = eval_window_with_budget(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        Some(&pool),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(pool.peak() <= limit);
    assert_eq!(
        (pool.used(), spill.spill_bytes(), extract(&got)),
        (0, 0, ref_rows)
    );

    let no_spill = BudgetPool::new(if cfg!(miri) { 3 * 1024 } else { 30 * 1024 }, None);
    assert_eq!(
        eval_window_with_budget(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            Some(&no_spill),
            &InlineExecutor,
            &NeverCancel
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill.used(), 0);
}

#[test]
fn window_spilled_utf8_outline_and_jq_total_order_parity() {
    let n = if cfg!(miri) { 64usize } else { 800usize };
    let mut bm = ValidityBitmap::all_valid(n);
    let vals: Vec<f64> = (0..n)
        .map(|i| {
            if i % 11 == 0 {
                bm.set_null(i);
                0.0
            } else if i % 13 == 0 {
                f64::NAN
            } else {
                (i % 41) as f64 * 1.5 - 12.0
            }
        })
        .collect();
    let batch = batch_of(
        vec![
            make_outline_utf8_col(
                (0..n).map(|i| format!("partition_outline_utf8_key_{:03}", i % 29)),
            ),
            col_i64((0..n).map(|i| (n - i) as i64).collect()),
            ColumnVector::with_validity(LogicalType::Float64, ColumnData::FlatF64(vals), Some(bm)),
        ],
        n,
    );
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![WindowOp::RowNumber, WindowOp::Min(2), WindowOp::Max(2)],
    );
    type Utf8Row = (String, i64, i64, Option<u64>, Option<u64>);
    let extract = |bs: &[OwnedBatch]| -> Vec<Utf8Row> {
        let mut out: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    let (ScalarValue::Utf8(p), ScalarValue::Int64(o), ScalarValue::Int64(rn)) = (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[3].slice_row_scalar(r),
                    ) else {
                        panic!("unexpected key/ord/rn");
                    };
                    let opt_f64 = |c: usize| match b.columns[c].slice_row_scalar(r) {
                        ScalarValue::Null => None,
                        ScalarValue::Float64(v) => Some(f64_to_sortable_u64(v)),
                        other => panic!("unexpected {other:?}"),
                    };
                    (p, o, rn, opt_f64(4), opt_f64(5))
                })
            })
            .collect();
        out.sort_unstable();
        out
    };

    for mode in [CmpMode::Sql3vl, CmpMode::JqTotalOrder] {
        let ref_rows = extract(
            &eval_window(
                core::slice::from_ref(&batch),
                &spec,
                mode,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap(),
        );
        let limit = if cfg!(miri) { 4 * 1024 } else { 32 * 1024 };
        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let pool = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let got = eval_window_with_budget(
            core::slice::from_ref(&batch),
            &spec,
            mode,
            Some(&pool),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert!(pool.peak() <= limit);
        assert_eq!(
            (pool.used(), spill.spill_bytes(), extract(&got)),
            (0, 0, ref_rows),
            "mode={mode:?}"
        );
    }
}

#[cfg(feature = "std")]
#[test]
fn window_parallel_and_serial_decimal_sum_overflow_match() {
    if cfg!(miri) {
        return;
    }
    let n = 16_384usize;
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let batch = batch_of(
        vec![ColumnVector::new(
            ty,
            ColumnData::FlatI128(vec![10i128.pow(35); n]),
        )],
        n,
    );
    let spec = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::CurrentRow,
        vec![WindowOp::Sum(0)],
    );
    let exec = ThreadPoolExecutor::new(4);
    assert_eq!(
        eval_sql(core::slice::from_ref(&batch), &spec).unwrap_err(),
        EngineError::Overflow
    );
    assert_eq!(
        eval_window(&[batch], &spec, CmpMode::Sql3vl, &exec, &NeverCancel).unwrap_err(),
        EngineError::Overflow
    );
}

#[test]
fn window_uint64_numeric_range_frame() {
    let batch = batch_of(
        vec![col_u64(vec![10, 12, 15, 25, u64::MAX - 2, u64::MAX])],
        6,
    );
    let spec = wspec(
        Vec::new(),
        vec![SortKey::asc(0)],
        FrameKind::Range,
        FrameBound::Preceding(3),
        FrameBound::Following(2),
        vec![WindowOp::CountStar],
    );
    assert_eq!(
        extract_i64_col(&eval_sql(&[batch], &spec).unwrap(), 1),
        vec![2, 2, 2, 1, 2, 2]
    );
}

#[test]
fn window_range_zero_preceding_following_validates_order_by() {
    let frame = WindowFrame {
        kind: FrameKind::Range,
        start: FrameBound::Preceding(0),
        end: FrameBound::Following(0),
        exclude: FrameExclude::NoOthers,
    };
    let spec_multi = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0), SortKey::asc(1)],
        frame,
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_sql(&[i64_pair_batch(vec![1, 2], vec![3, 4])], &spec_multi),
        Err(EngineError::InvalidPlan(_))
    ));

    let str_batch = batch_of(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8("a".into()),
                len: 2,
            },
        )],
        2,
    );
    let spec_str = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        frame,
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_sql(&[str_batch], &spec_str),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn window_bounded_halo_rows_do_not_cause_spurious_overflow() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let batch = batch_of(
        vec![ColumnVector::new(
            ty,
            ColumnData::FlatI128(vec![i128::MAX, i128::MAX, -i128::MAX, 1, 1, 1]),
        )],
        6,
    );
    let out = super::parallel::eval_bounded_block_split(
        &batch,
        None,
        (2, 6),
        (2, 0),
        CmpMode::Sql3vl,
        &[WindowOp::Sum(0)],
        None,
    )
    .unwrap();
    let got: Vec<ScalarValue> = out.iter().flat_map(|b| col_scalars(b, 1)).collect();
    assert_eq!(
        got,
        vec![
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Int128(1),
            ScalarValue::Int128(-i128::MAX + 2),
            ScalarValue::Int128(3)
        ]
    );
}

#[test]
fn window_sum_i192_exact_associative_cancellation() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let vals1 = vec![i128::MAX, 1, -1, i128::MAX, 1];
    let batch1 = batch_of(
        vec![ColumnVector::new(
            ty.clone(),
            ColumnData::FlatI128(vals1.clone()),
        )],
        vals1.len(),
    );
    let spec_2 = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::Preceding(2),
        FrameBound::CurrentRow,
        vec![WindowOp::Sum(0)],
    );
    assert_eq!(
        eval_sql(&[batch1], &spec_2).unwrap_err(),
        EngineError::Overflow
    );

    let tree1 = super::segtree::SegmentTree::build(
        super::segtree::SumI128Monoid,
        vals1.iter().map(|&v| (super::segtree::I192::from(v), 1u64)),
    );
    for (l, r) in [(0, 2), (1, 3), (2, 4)] {
        assert_eq!(tree1.query(l, r).0.try_to_i128(), Some(i128::MAX));
    }

    let p38 = 10i128.pow(38);
    let batch2 = batch_of(
        vec![ColumnVector::new(
            ty,
            ColumnData::FlatI128(vec![p38, p38, -p38, -p38]),
        )],
        4,
    );
    let spec_all = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing,
        vec![WindowOp::Sum(0)],
    );
    assert_eq!(
        col_scalars(&eval_sql(&[batch2], &spec_all).unwrap()[0], 1),
        vec![ScalarValue::Int128(0); 4]
    );
}

#[test]
fn window_unspilled_wide_string_bucket_budgets_concat_and_output_copy() {
    let (schema, seed) = ([LogicalType::Int64, LogicalType::Utf8], 0x55aa_u64);
    let shift = 64 - PARTITION_BUCKETS.trailing_zeros();
    let k0 = 1i64;
    let target_b = (hash_i64(k0, seed) >> shift) as usize;
    let k1 = (2..10_000i64)
        .find(|&k| (hash_i64(k, seed) >> shift) as usize == target_b)
        .unwrap();
    let b0 = make_wide_batch(
        &[k0; 8],
        16 * 1024,
        |i| b'a'.wrapping_add((i % 13) as u8),
        0,
    );
    let b1 = make_wide_batch(
        &[k1; 8],
        16 * 1024,
        |i| b'A'.wrapping_add((i % 13) as u8),
        1,
    );

    let bb = 16 * (16 * 1024 + 8 + 16);
    let (limit, spec) = (bb + bb / 2, rn_spec_unbounded());

    let no_spill_pool = BudgetPool::new(limit, None);
    assert_eq!(
        run_part_collect(
            &schema,
            &[&b0, &b1],
            seed,
            &spec,
            &no_spill_pool,
            false,
            true
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill_pool.used(), 0);

    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let spill_pool = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
    let out =
        run_part_collect(&schema, &[&b0, &b1], seed, &spec, &spill_pool, false, true).unwrap();
    assert_eq!(
        (total_rows(&out), spill.spill_bytes(), spill_pool.used()),
        (16, 0, 0)
    );
}

#[cfg(feature = "std")]
#[test]
fn window_parallel_and_serial_i192_block_split_match() {
    if cfg!(miri) {
        return;
    }
    let n = 16_384usize;
    let mut vals = vec![0i128; n];
    (vals[0], vals[4096], vals[4097]) = (-10, i128::MAX, 5);
    let batch = batch_of(
        vec![ColumnVector::new(
            LogicalType::Decimal {
                precision: 38,
                scale: 0,
            },
            ColumnData::FlatI128(vals),
        )],
        n,
    );
    let spec = wspec(
        Vec::new(),
        Vec::new(),
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::CurrentRow,
        vec![WindowOp::Sum(0)],
    );
    let exec = ThreadPoolExecutor::new(4);
    let collect = |ex: &dyn Executor| -> Vec<ScalarValue> {
        eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            ex,
            &NeverCancel,
        )
        .unwrap()
        .iter()
        .flat_map(|b| col_scalars(b, 1))
        .collect()
    };
    let (ser, par) = (collect(&InlineExecutor), collect(&exec));
    assert_eq!((ser.len(), &par), (n, &ser));
    assert_eq!(
        (
            ser[0].clone(),
            ser[4095].clone(),
            ser[4096].clone(),
            ser[4097].clone(),
            ser[n - 1].clone()
        ),
        (
            ScalarValue::Int128(-10),
            ScalarValue::Int128(-10),
            ScalarValue::Int128(i128::MAX - 10),
            ScalarValue::Int128(i128::MAX - 5),
            ScalarValue::Int128(i128::MAX - 5)
        )
    );
}

#[test]
fn window_prefix_overflow_uses_i192_exact_cancellation() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let mk_b = |vals: Vec<i128>| {
        batch_of(
            vec![ColumnVector::new(ty.clone(), ColumnData::FlatI128(vals))],
            4,
        )
    };
    let mk_spec = |start, end| {
        wspec(
            Vec::new(),
            Vec::new(),
            FrameKind::Rows,
            start,
            end,
            vec![WindowOp::Sum(0)],
        )
    };
    assert_eq!(
        eval_sql(
            &[mk_b(vec![i128::MAX, 1, -1, 5])],
            &mk_spec(FrameBound::Preceding(1), FrameBound::CurrentRow)
        )
        .unwrap_err(),
        EngineError::Overflow
    );
    let out = eval_sql(
        &[mk_b(vec![i128::MAX, 1, 10, 20])],
        &mk_spec(FrameBound::Following(1), FrameBound::Following(2)),
    )
    .unwrap();
    assert_eq!(
        col_scalars(&out[0], 1),
        vec![
            ScalarValue::Int128(11),
            ScalarValue::Int128(30),
            ScalarValue::Int128(20),
            ScalarValue::Null
        ]
    );
}

#[test]
fn window_materialized_bucket_needs_spill_and_variant_meta_expansion() {
    let make_meta = |prefix: &str| {
        let mut b = VariantMetadataBuilder::new();
        for i in 0..8 {
            b.intern(format!("{prefix}_{i}").as_bytes());
        }
        b.finish().0
    };
    let (m0, m1) = (make_meta("alpha"), make_meta("beta_"));
    assert!(m0.len() > 12 && m1.len() > 12 && m0 != m1);

    let (schema, rows_per, seed) = (
        [LogicalType::Int64, LogicalType::Variant],
        128usize,
        0x1234_u64,
    );
    let shift = 64 - PARTITION_BUCKETS.trailing_zeros();
    let bucket_of = |k: i64| (hash_i64(k, seed) >> shift) as usize;
    let (k0, k1) = (
        7i64,
        (8..10_000i64)
            .find(|&k| bucket_of(k) == bucket_of(7))
            .unwrap(),
    );
    let make_var_batch = |k: i64, meta: Vec<u8>, seq: u64| {
        let vc = VariantColumn::from_parts(
            meta,
            vec![variant_enc::int64_view(k); rows_per],
            BufferBackingList::Empty,
        );
        VectorBatch::dense(
            vec![
                col_i64(vec![k; rows_per]),
                ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc))),
            ],
            rows_per,
            seq,
        )
    };
    let (b0, b1) = (make_var_batch(k0, m0, 0), make_var_batch(k1, m1, 1));
    let est = estimate_batch_untracked_bytes(&b0) + estimate_batch_untracked_bytes(&b1);
    let mid_limit = est + (rows_per * 2 * 16) / 2;
    let zhashes = vec![0u64; rows_per];
    let stage = |bs: &[&OwnedBatch], pool: &BudgetPool| {
        bs.iter()
            .map(|b| {
                let mut s = RadixPartitionStore::new(&schema, 2, pool.register_reservation(0));
                s.push_batch_with_hashes(b, &zhashes, None).unwrap();
                let (mut pbs, r) = s.into_parts();
                drop(r);
                pbs.swap_remove(0)
            })
            .collect::<Vec<_>>()
    };

    // Part A: shrink-only concat_res under mid_limit.
    let mid_pool = BudgetPool::new(mid_limit, None);
    let MaterializedBucket::Combined(combined, concat_res) = materialize_buckets_owned(
        stage(&[&b0, &b1], &mid_pool),
        &schema,
        Some(&mid_pool),
        None,
    )
    .unwrap() else {
        panic!("expected Combined with shrink-only concat_res");
    };
    let concat_res = concat_res.expect("budgeted concat reservation");
    assert!(estimate_batch_untracked_bytes(&combined) > mid_limit && concat_res.used() == est);
    drop((combined, concat_res));
    assert_eq!(mid_pool.used(), 0);

    // Part B: tight limit forces `NeedsSpill`, evaluated via `sctx.eval_batches`.
    let rks = pick_distinct_sub_keys(seed, 3);
    let (rb0, rb1, rb2) = (
        make_var_batch(rks[0], make_meta("alpha"), 0),
        make_var_batch(rks[1], make_meta("beta_"), 1),
        make_var_batch(rks[2], make_meta("gamma"), 2),
    );
    let est3 = estimate_batch_untracked_bytes(&rb0)
        + estimate_batch_untracked_bytes(&rb1)
        + estimate_batch_untracked_bytes(&rb2);
    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(est3.saturating_sub(1), Some(Arc::clone(&spill) as _));
    let MaterializedBucket::NeedsSpill(batches) = materialize_buckets_owned(
        stage(&[&rb0, &rb1, &rb2], &pool),
        &schema,
        Some(&pool),
        None,
    )
    .unwrap() else {
        panic!("expected NeedsSpill under tight budget");
    };
    let (spec, spilled) = (rn_spec_unbounded(), AtomicU64::new(0));
    let out = run_sctx_batches(
        &schema,
        (24, 32),
        &spec,
        &pool,
        Some(&spilled),
        batches,
        None,
        rows_per * 3,
        seed,
        true,
    )
    .unwrap();
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
    assert_eq!(
        (total_rows(&out), spill.spill_bytes(), pool.used()),
        (rows_per * 3, 0, 0)
    );

    // Partitioned collector entry point with VariantMeta expansion.
    let mid_spill = Arc::new(MemSpillIo::new(16 << 20));
    let part_pool = BudgetPool::new(mid_limit, Some(Arc::clone(&mid_spill) as _));
    let out2 =
        run_part_collect(&schema, &[&b0, &b1], seed, &spec, &part_pool, false, true).unwrap();
    assert_eq!((total_rows(&out2), part_pool.used()), (rows_per * 2, 0));
}

#[test]
fn window_eval_stream_post_feed_concat_reserve_failure_falls_back_to_rp() {
    let (schema, seed) = ([LogicalType::Int64, LogicalType::Utf8], 0x55aa_u64);
    let ks = pick_distinct_sub_keys(seed, 2);
    let b0 = make_wide_batch(&[ks[0]; 8], 16 * 1024, |i| b'a'.wrapping_add(i as u8), 0);
    let b1 = make_wide_batch(&[ks[1]; 8], 16 * 1024, |i| b'A'.wrapping_add(i as u8), 1);
    let sum_bytes = estimate_batch_untracked_bytes(&b0) + estimate_batch_untracked_bytes(&b1);
    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(sum_bytes + sum_bytes / 4, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let out = run_sctx_batches(
        &schema,
        (24, 32),
        &rn_spec_unbounded(),
        &pool,
        Some(&spilled),
        vec![b0, b1],
        None,
        16,
        seed,
        true,
    )
    .unwrap();
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
    assert_eq!(
        (total_rows(&out), spill.spill_bytes(), pool.used()),
        (16, 0, 0)
    );
}

#[test]
fn window_eval_stream_mid_feed_mem_to_rp_drains_non_empty_prev() {
    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let (rows_per, str_len, seed) = (
        4usize,
        if cfg!(miri) { 1024 } else { 16 * 1024 },
        0x55aa_u64,
    );
    let keys = pick_distinct_sub_keys(seed, 4);
    let batches: Vec<_> = keys
        .iter()
        .zip([b'a', b'e', b'i', b'm'])
        .enumerate()
        .map(|(seq, (&k, tag))| {
            make_wide_batch(
                &vec![k; rows_per],
                str_len,
                |i| tag.wrapping_add(i as u8),
                seq as u64,
            )
        })
        .collect();
    let single_bytes = estimate_batch_untracked_bytes(&batches[0]);
    let (total_r, in_w, out_w) = (rows_per * 4, 24usize, 32usize);
    let limit = single_bytes * 2 + single_bytes / 2;
    assert!(
        total_r * (in_w + out_w) <= limit && single_bytes * 2 <= limit && single_bytes * 3 > limit
    );

    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let out = run_sctx_batches(
        &schema,
        (in_w, out_w),
        &rn_spec_unbounded(),
        &pool,
        Some(&spilled),
        batches,
        None,
        total_r,
        seed,
        true,
    )
    .unwrap();

    let mut want: Vec<(i64, i64)> = keys
        .iter()
        .flat_map(|&k| (1..=rows_per as i64).map(move |rn| (k, rn)))
        .collect();
    want.sort_unstable();
    assert_eq!(extract_i64_pair_sorted(&out, 0, 2), want);
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0 && pool.peak() <= limit);
    assert_eq!((spill.spill_bytes(), pool.used()), (0, 0));
}

#[test]
fn window_tracked_buf_batch_accounts_bb_total_in_partition_out_est() {
    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let (n, str_len, in_w, out_w) = (8usize, 8 * 1024usize, 24usize, 32usize);
    let tracked_bytes = n * str_len;

    let make_tracked_batch = |acct: &Arc<dyn BudgetAccount>| {
        let (mut arena, mut views) = (Vec::with_capacity(tracked_bytes), Vec::with_capacity(n));
        for i in 0..n {
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'x'.wrapping_add(i as u8), str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
        let bk = BufferBacking::from_vec_with_budget(arena, Some(acct))
            .expect("tracked buffer fits in budget");
        batch_of(
            vec![
                col_i64(vec![1; n]),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(bk),
                    },
                ),
            ],
            n,
        )
    };
    let spec = rn_spec_unbounded();
    let tight_limit = tracked_bytes + 16 * 1024;
    let tight_pool = Arc::new(BudgetPool::new(tight_limit, None));
    let tight_acct: Arc<dyn BudgetAccount> = Arc::clone(&tight_pool) as _;

    // 1a. Direct `eval_materialized_bucket_into_sink` rejects via `bb_total` in `partition_out_est`.
    {
        let batch = make_tracked_batch(&tight_acct);
        let bb = estimate_batch_untracked_bytes(&batch);
        assert_eq!(batch.tracked_buffer_bytes(), tracked_bytes);
        assert!(bb < 1024);
        assert!(
            tracked_bytes + bb + partition_out_est(bb + tracked_bytes, n, n, in_w, out_w)
                > tight_limit
        );
        assert!(tracked_bytes + bb + partition_out_est(bb, n, n, in_w, out_w) < tight_limit);
        let mut res = tight_pool.register_reservation(0);
        res.set_usage(bb).unwrap();
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let err = eval_materialized_bucket_into_sink(
            batch,
            true,
            &spec,
            CmpMode::Sql3vl,
            in_w,
            out_w,
            Some((&mut res, bb)),
            &NeverCancel,
            None,
            &mut BucketScratch::default(),
            &locked_sink,
        )
        .unwrap_err();
        assert_eq!(err, EngineError::OutOfMemory);
        assert!(sink.batches().is_empty());
    }
    assert_eq!(tight_pool.used(), 0);

    // 1b. `SpillCtx::eval_checked` also rejects via `bb_total` in `max_out_est`.
    {
        let batch = make_tracked_batch(&tight_acct);
        let err = run_sctx_checked(
            &schema,
            (in_w, out_w),
            &spec,
            &tight_pool,
            None,
            batch,
            tight_pool.register_reservation(0),
            0x1234,
            false,
        )
        .unwrap_err();
        assert_eq!(err, EngineError::OutOfMemory);
    }
    assert_eq!(tight_pool.used(), 0);

    // 2. Sufficient budget succeeds and records peak >= tracked_bytes + bb + partition_out_est(bb_total).
    let ok_pool = Arc::new(BudgetPool::new(tracked_bytes * 2 + 32 * 1024, None));
    let ok_acct: Arc<dyn BudgetAccount> = Arc::clone(&ok_pool) as _;
    let batch = make_tracked_batch(&ok_acct);
    let bb = estimate_batch_untracked_bytes(&batch);
    let expected_peak = tracked_bytes
        + bb
        + partition_out_est(bb + batch.tracked_buffer_bytes(), n, n, in_w, out_w);
    let out = run_sctx_checked(
        &schema,
        (in_w, out_w),
        &spec,
        &ok_pool,
        None,
        batch,
        ok_pool.register_reservation(0),
        0x1234,
        false,
    )
    .unwrap();
    assert_eq!(extract_i64_col(&out, 2), (1..=n as i64).collect::<Vec<_>>());
    assert!(ok_pool.peak() >= expected_peak && ok_pool.used() == 0);
}

#[test]
fn window_heavy_hitter_and_materialized_into_budgeted_spool_no_double_count() {
    let n_per_group = if cfg!(miri) { 16usize } else { 2_048usize };
    let str_len = if cfg!(miri) { 4 * 1024 } else { 256 };
    let (in_row_w, out_row_w) = (32usize, 40usize);
    let make_wide = |keys: &[i64]| {
        make_wide_ord_batch(
            keys.to_vec(),
            (0..keys.len()).map(|i| (keys.len() - i) as i64).collect(),
            str_len,
            |i| b'a'.wrapping_add((i % 26) as u8),
            0,
        )
    };
    let spec = rn_spec();

    // 1a. Multi-batch single-group heavy hitter into budgeted SpoolBatchSink.
    {
        let n = if cfg!(miri) { 64usize } else { 8_192usize };
        let batch = batch_of(
            vec![
                col_i64(vec![7; n]),
                col_i64((0..n as i64).rev().collect()),
                col_i64((0..n as i64).map(|i| i * 3).collect()),
                col_i64((0..n as i64).map(|i| i * 5).collect()),
            ],
            n,
        );
        let out_est = estimate_batch_untracked_bytes(&batch)
            .max(n * 32)
            .saturating_add(n * 8);
        let limit = out_est + if cfg!(miri) { 1024 } else { 64 * 1024 };
        assert!(out_est * 2 > limit);
        run_spool_window(
            limit,
            |budget, locked_sink| {
                let guard = Some(budget.reserve(out_est).unwrap());
                eval_heavy_hitter_bucket_into_sink(
                    batch,
                    None,
                    &spec,
                    CmpMode::Sql3vl,
                    SEED,
                    32,
                    40,
                    guard,
                    &InlineExecutor,
                    &NeverCancel,
                    locked_sink,
                )
                .unwrap();
            },
            |(), out| {
                if !cfg!(miri) {
                    assert_eq!(out.len(), 4);
                }
                assert_eq!(extract_i64_col(out, 4), (1..=n as i64).collect::<Vec<_>>());
            },
        );
    }

    // 1b. Single-group wide-string heavy hitter into budgeted SpoolBatchSink.
    {
        let n = n_per_group;
        let batch = make_wide(&vec![7i64; n]);
        let out_est = estimate_batch_untracked_bytes(&batch)
            .max(n * in_row_w)
            .saturating_add(n * (out_row_w - in_row_w));
        let limit = out_est + 64 * 1024;
        assert!(out_est * 2 > limit);
        run_spool_window(
            limit,
            |budget, locked_sink| {
                let guard = Some(budget.reserve(out_est).unwrap());
                eval_heavy_hitter_bucket_into_sink(
                    batch,
                    None,
                    &spec,
                    CmpMode::Sql3vl,
                    SEED,
                    in_row_w,
                    out_row_w,
                    guard,
                    &InlineExecutor,
                    &NeverCancel,
                    locked_sink,
                )
                .unwrap();
            },
            |(), out| assert_eq!(extract_i64_col(out, 3), (1..=n as i64).collect::<Vec<_>>()),
        );
    }

    // 2. Multi-group heavy hitter with wide strings and active `reload_res`.
    let keys2: Vec<i64> = core::iter::repeat_n(1i64, n_per_group)
        .chain(core::iter::repeat_n(2i64, n_per_group))
        .collect();
    {
        let (n, batch) = (keys2.len(), make_wide(&keys2));
        let in_bytes = estimate_batch_untracked_bytes(&batch);
        let out_est = in_bytes
            .max(n * in_row_w)
            .saturating_add(n * (out_row_w - in_row_w));
        let limit = in_bytes + out_est + 64 * 1024;
        assert!(in_bytes + out_est + out_est / 2 > limit);
        run_spool_window(
            limit,
            |budget, locked_sink| {
                let (reload_res, out_guard) = (
                    Some(budget.reserve(in_bytes).unwrap()),
                    Some(budget.reserve(out_est).unwrap()),
                );
                eval_heavy_hitter_bucket_into_sink(
                    batch,
                    reload_res,
                    &spec,
                    CmpMode::Sql3vl,
                    SEED,
                    in_row_w,
                    out_row_w,
                    out_guard,
                    &InlineExecutor,
                    &NeverCancel,
                    locked_sink,
                )
                .unwrap();
            },
            |(), out| {
                let want: Vec<_> = [1i64, 2]
                    .into_iter()
                    .flat_map(|k| (1..=n_per_group as i64).map(move |rn| (k, rn)))
                    .collect();
                assert_eq!(extract_i64_pair_sorted(out, 0, 3), want);
            },
        );
    }

    // 3. `eval_materialized_bucket_into_sink` (multi-group) into budgeted SpoolBatchSink.
    {
        let (n, batch) = (keys2.len(), make_wide(&keys2));
        let bb = estimate_batch_untracked_bytes(&batch);
        let out_est = partition_out_est(bb, n, n, in_row_w, out_row_w);
        let group_est = partition_out_est(bb, n_per_group, n, in_row_w, out_row_w);
        let limit = bb + out_est + 64 * 1024;
        assert!(bb + out_est + group_est > limit);
        run_spool_window(
            limit,
            |budget, locked_sink| {
                let mut res = budget.register_reservation(0);
                res.set_usage(bb).unwrap();
                let mut sc = BucketScratch::default();
                let single = group_bucket_rows(&batch, &spec, SEED, &mut sc);
                assert!(!single);
                eval_materialized_bucket_into_sink(
                    batch,
                    single,
                    &spec,
                    CmpMode::Sql3vl,
                    in_row_w,
                    out_row_w,
                    Some((&mut res, bb)),
                    &NeverCancel,
                    None,
                    &mut sc,
                    locked_sink,
                )
                .unwrap();
                assert_eq!((res.used(), res.reserved()), (0, 0));
            },
            |(), out| assert_eq!(total_rows(out), n),
        );
    }

    // 4. `eval_materialized_bucket_into_sink` single-group path with multi-batch output.
    {
        let n = if cfg!(miri) { 64usize } else { 6_144usize };
        let batch = i64_pair_batch(vec![42; n], (0..n as i64).rev().collect());
        let multi_op_spec = wspec(
            vec![0],
            vec![SortKey::asc(1)],
            FrameKind::Rows,
            FrameBound::UnboundedPreceding,
            FrameBound::CurrentRow,
            vec![WindowOp::RowNumber, WindowOp::Sum(1), WindowOp::Min(1)],
        );
        let bb = estimate_batch_untracked_bytes(&batch);
        let out_est = partition_out_est(bb, n, n, 16, 48);
        let limit = bb + out_est + if cfg!(miri) { 512 } else { 32 * 1024 };
        assert!(out_est * 2 > limit);
        run_spool_window(
            limit,
            |budget, locked_sink| {
                let mut res = budget.register_reservation(0);
                res.set_usage(bb).unwrap();
                let mut sc = BucketScratch::default();
                let single = group_bucket_rows(&batch, &multi_op_spec, SEED, &mut sc);
                assert!(single);
                eval_materialized_bucket_into_sink(
                    batch,
                    single,
                    &multi_op_spec,
                    CmpMode::Sql3vl,
                    16,
                    48,
                    Some((&mut res, bb)),
                    &NeverCancel,
                    None,
                    &mut sc,
                    locked_sink,
                )
                .unwrap();
            },
            |(), out| {
                if !cfg!(miri) {
                    assert_eq!(out.len(), 3);
                }
                let mut idx = 0usize;
                for b in out {
                    for r in 0..b.len() {
                        let v = idx as i64;
                        assert_eq!(
                            (
                                b.columns[2].slice_row_scalar(r),
                                b.columns[3].slice_row_scalar(r),
                                b.columns[4].slice_row_scalar(r)
                            ),
                            (
                                ScalarValue::Int64(v + 1),
                                ScalarValue::Int128(i128::from(v) * i128::from(v + 1) / 2),
                                ScalarValue::Int64(0)
                            )
                        );
                        idx += 1;
                    }
                }
                assert_eq!(idx, n);
            },
        );
    }
}

#[test]
fn window_wave1_single_direct_atomic_transfer_and_repart_accounting() {
    let spec = rn_spec();
    let make_wide_rows = |rows: &[(i64, i64)], str_len: usize| {
        make_wide_ord_batch(
            rows.iter().map(|&(k, _)| k).collect(),
            rows.iter().map(|&(_, o)| o).collect(),
            str_len,
            |i| b'a'.wrapping_add((i % 26) as u8),
            0,
        )
    };

    // 1. Wave 1 `single_direct` tight budget with non-chunk-aligned staged bytes.
    {
        let k0 = 0i64;
        let b0 = (hash_i64(k0, SEED) >> 56) as usize;
        let k1 = (1i64..100_000)
            .find(|&k| (hash_i64(k, SEED) >> 56) as usize != b0)
            .expect("distinct bucket key");
        let (n0, n1, str_len) = (
            if cfg!(miri) { 32 } else { 1_024 },
            if cfg!(miri) { 16 } else { 512 },
            200usize,
        );
        let rows: Vec<_> = (0..n0)
            .map(|i| (k0, (n0 - i) as i64))
            .chain((0..n1).map(|i| (k1, (n1 - i) as i64)))
            .collect();
        let batch = make_wide_rows(&rows, str_len);
        let (b0_bytes, b1_bytes) = (n0 * (32 + str_len), n1 * (32 + str_len));
        let limit = b0_bytes
            + b1_bytes
            + partition_out_est(b0_bytes, n0, n0, 32, 40)
            + if cfg!(miri) { 1024 } else { 4 * 1024 };
        let budget = BudgetPool::new(limit, None);
        let out = run_part_collect(&S2_STR, &[&batch], SEED, &spec, &budget, true, true).unwrap();
        assert!(budget.peak() <= limit && budget.used() == 0);
        let mut want: Vec<_> = (1..=n0 as i64)
            .map(|rn| (k0, rn))
            .chain((1..=n1 as i64).map(|rn| (k1, rn)))
            .collect();
        want.sort_unstable();
        assert_eq!(extract_i64_pair_sorted(&out, 0, 3), want);
    }

    // 2. `SpillCtx::eval_checked` keeps `res` alive while re-partitioning `batch` into `st`.
    {
        let n_per = if cfg!(miri) { 16usize } else { 256usize };
        let rows: Vec<_> = (0..n_per)
            .flat_map(|i| [(10i64, (n_per - i) as i64), (20i64, (n_per - i) as i64)])
            .collect();
        let batch = make_wide_rows(&rows, 256);
        let bb = estimate_batch_untracked_bytes(&batch);
        let half_out = partition_out_est(bb, n_per, n_per * 2, 32, 40);
        let limit = bb + half_out / 2;
        assert!(bb + half_out > limit);
        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();
        let out = run_sctx_checked(
            &S2_STR,
            (32, 40),
            &spec,
            &budget,
            Some(&spilled),
            batch,
            res,
            SEED,
            true,
        )
        .unwrap();
        assert!(spilled.load(AtomicOrdering::Relaxed) > 0 && budget.peak() <= limit);
        assert_eq!(
            (budget.used(), spill.spill_bytes(), total_rows(&out)),
            (0, 0, n_per * 2)
        );
    }

    // 3. Direct `SpillCtx::eval_batches(..., Some(held_res), ...)`.
    {
        let (num_batches, rows_per_key_per_batch) = (4usize, if cfg!(miri) { 4 } else { 32 });
        let keys = [10i64, 20, 30, 40];
        let batches: Vec<_> = (0..num_batches)
            .map(|bi| {
                let rows: Vec<_> = keys
                    .iter()
                    .flat_map(|&k| {
                        (0..rows_per_key_per_batch)
                            .map(move |r| (k, (bi * rows_per_key_per_batch + r) as i64))
                    })
                    .collect();
                make_wide_rows(&rows, 256)
            })
            .collect();
        let batch_bytes = estimate_batch_untracked_bytes(&batches[0]);
        let total_bytes: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
        let total_r = total_rows(&batches);
        let limit = total_bytes + batch_bytes + if cfg!(miri) { 4 * 1024 } else { 16 * 1024 };
        assert!(
            total_bytes + 2 * batch_bytes > limit
                && batch_bytes < (limit / 8).clamp(1024, 64 * 1024) * 2
        );

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut held_res = budget.register_reservation(0);
        held_res.set_usage(total_bytes).unwrap();
        assert!(held_res.reserved() > held_res.used());
        let out = run_sctx_batches(
            &S2_STR,
            (32, 40),
            &spec,
            &budget,
            Some(&spilled),
            batches.clone(),
            Some(held_res),
            total_r,
            SEED,
            true,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        assert_eq!((budget.used(), spill.spill_bytes()), (0, 0));
        let per_key = num_batches * rows_per_key_per_batch;
        let mut want: Vec<_> = keys
            .iter()
            .flat_map(|&k| (0..per_key).map(move |i| (k, i as i64, (i + 1) as i64)))
            .collect();
        want.sort_unstable();
        assert_eq!(extract_i64_triple_sorted(&out, 0, 1, 3), want);

        // 3b. No-spill tight budget with over-estimated `held_res`.
        let extra = if cfg!(miri) { 512usize } else { 2048usize };
        let no_spill_limit =
            2 * total_bytes + (total_bytes / 4) + if cfg!(miri) { 2048 } else { 16 * 1024 };
        assert!(3 * total_bytes > no_spill_limit);
        let no_spill_budget = BudgetPool::new(no_spill_limit, None);
        let mut held_over = no_spill_budget.register_reservation(0);
        held_over.set_usage(total_bytes + extra).unwrap();
        let out2 = run_sctx_batches(
            &S2_STR,
            (32, 40),
            &spec,
            &no_spill_budget,
            None,
            batches,
            Some(held_over),
            total_r,
            SEED,
            false,
        )
        .unwrap();
        assert!(no_spill_budget.peak() <= no_spill_limit);
        assert_eq!((no_spill_budget.used(), total_rows(&out2)), (0, total_r));
    }
}

#[cfg(feature = "std")]
#[test]
fn window_wave1_single_direct_concurrent_contention_and_wave3_tight_budget() {
    use core::sync::atomic::AtomicBool;
    let spec = rn_spec();

    // 1. Wave 1 `single_direct` atomic transfer under concurrent `BudgetPool` contention.
    {
        let (n, str_len) = (if cfg!(miri) { 64 } else { 1_024 }, 200usize);
        let bb = n * (32 + str_len);
        let out_est = partition_out_est(bb, n, n, 32, 40);
        let (limit, probe_bytes) = (bb + out_est + 4 * 1024, out_est + 16 * 1024);
        assert!(limit - bb < probe_bytes && limit >= probe_bytes);

        let batch = make_wide_ord_batch(
            vec![0; n],
            (0..n as i64).rev().collect(),
            str_len,
            |_| b'k',
            0,
        );
        let exec_race = ThreadPoolExecutor::new(2);
        for _ in 0..if cfg!(miri) { 2 } else { 8 } {
            let budget = BudgetPool::new(limit, None);
            let mut col = WindowPartitionCollector::new(
                &S2_STR,
                &[0],
                SEED,
                budget.register_default_reservation(),
            );
            col.push_batch(&batch, None).unwrap();

            let col_slot = SyncLock::new(Some(col));
            let res_slot: SyncLock<Option<Result<usize, EngineError>>> = SyncLock::new(None);
            let stop = AtomicBool::new(false);
            exec_race.run_parallel(2, &|wid, _| {
                if wid == 0 {
                    let col = col_slot.with(Option::take).expect("collector present");
                    let mut sink = CollectBatchSink::new();
                    let r = eval_window_partitioned_into_sink(
                        vec![col],
                        &spec,
                        CmpMode::Sql3vl,
                        Some(&budget),
                        None,
                        &InlineExecutor,
                        &NeverCancel,
                        &mut sink,
                    )
                    .map(|()| total_rows(sink.batches()));
                    stop.store(true, AtomicOrdering::Release);
                    res_slot.with(|slot| *slot = Some(r));
                } else {
                    while !stop.load(AtomicOrdering::Acquire) {
                        if let Ok(r) = budget.reserve(probe_bytes) {
                            core::hint::spin_loop();
                            drop(r);
                        } else {
                            core::hint::spin_loop();
                        }
                    }
                }
            });
            let total_out = res_slot
                .into_inner()
                .expect("worker 0 ran")
                .expect("atomic transfer_to must prevent spurious OOM under contention");
            assert!(budget.peak() <= limit);
            assert_eq!((budget.used(), total_out), (0, n));
        }
    }

    // 2. Wave 1 `single_direct` siblings + Wave 3 `heavy_bucket` into budgeted `SpoolBatchSink`.
    if !cfg!(miri) {
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let (heavy_n, sib_n) = (SINGLE_PART_PAR_MIN_ROWS, 512usize);
        let sibling_keys = pick_distinct_buckets(SEED, (hash_i64(0, SEED) >> 56) as usize, 4);
        let total = heavy_n + sibling_keys.len() * sib_n;
        let batch = i64_pair_batch(
            core::iter::repeat_n(0i64, heavy_n)
                .chain(
                    sibling_keys
                        .iter()
                        .flat_map(|&sk| core::iter::repeat_n(sk, sib_n)),
                )
                .collect(),
            (0..heavy_n)
                .map(|i| (heavy_n - i) as i64)
                .chain(
                    sibling_keys
                        .iter()
                        .flat_map(|_| (0..sib_n).map(|i| (sib_n - i) as i64)),
                )
                .collect(),
        );
        let limit = 2 * (heavy_n * 16 + heavy_n * 24);
        let budget = BudgetPool::new(limit, None);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            SEED,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();
        let exec = ThreadPoolExecutor::new(2);
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            None,
            &exec,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        let out = sink.0.materialize_batches().unwrap();
        assert_eq!(total_rows(&out), total);
        drop((out, sink));
        assert_eq!(budget.used(), 0);
    }
}

#[test]
fn window_eval_batches_mem_atomic_transfer_avoids_double_charge() {
    let spec = rn_spec();
    let (keys, per_key, str_len) = ([10i64, 20, 30, 40], 8usize, 3_168usize);
    let total_r = keys.len() * per_key;
    let b0 = make_wide_ord_batch(
        keys.iter()
            .flat_map(|&k| core::iter::repeat_n(k, per_key))
            .collect(),
        keys.iter()
            .flat_map(|_| (0..per_key).map(|r| (per_key - r) as i64))
            .collect(),
        str_len,
        |i| b'a' + (i % per_key) as u8,
        0,
    );
    let (bb, limit) = (estimate_batch_untracked_bytes(&b0), 150 * 1024usize);
    assert_eq!(bb, 100 * 1024);
    assert!(bb < limit && bb * 2 > limit);

    let mut want: Vec<_> = keys
        .iter()
        .flat_map(|&k| (1..=per_key as i64).map(move |r| (k, r, r)))
        .collect();
    want.sort_unstable();
    for extra in [0usize, 4096usize] {
        let budget = BudgetPool::new(limit, None);
        let mut held_res = budget.register_reservation(0);
        held_res.set_usage(bb + extra).unwrap();
        let out = run_sctx_batches(
            &S2_STR,
            (32, 40),
            &spec,
            &budget,
            None,
            vec![b0.clone()],
            Some(held_res),
            total_r,
            SEED,
            false,
        )
        .unwrap();
        assert!(budget.peak() <= limit && budget.used() == 0);
        assert_eq!(extract_i64_triple_sorted(&out, 0, 1, 3), want);
    }
}

#[test]
fn window_eval_checked_repart_multi_batch_size_stays_bounded() {
    if cfg!(miri) {
        return;
    }
    #[derive(Default)]
    struct FlushTracker {
        last_counter: u64,
        cur_start: u64,
        flushes: usize,
        max_flush_bytes: u64,
    }
    struct TrackingSpillFile {
        inner: Box<dyn SpillFile>,
        counter: Arc<AtomicU64>,
        tracker: Arc<SyncLock<FlushTracker>>,
    }
    impl SpillFile for TrackingSpillFile {
        fn write_at(&self, offset: u64, data: &[u8]) -> Result<(), IoError> {
            self.inner.write_at(offset, data)?;
            let (cnt, end) = (
                self.counter.load(AtomicOrdering::Relaxed),
                offset.saturating_add(data.len() as u64),
            );
            self.tracker.with(|t| {
                if t.flushes == 0 || cnt != t.last_counter {
                    t.flushes += 1;
                    t.last_counter = cnt;
                    t.cur_start = offset;
                }
                t.max_flush_bytes = t.max_flush_bytes.max(end.saturating_sub(t.cur_start));
            });
            Ok(())
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            self.inner.read_exact_at(offset, dst)
        }
        fn len(&self) -> u64 {
            self.inner.len()
        }
    }
    struct TrackingSpillIo {
        inner: Arc<MemSpillIo>,
        counter: Arc<AtomicU64>,
        tracker: Arc<SyncLock<FlushTracker>>,
    }
    impl SpillIo for TrackingSpillIo {
        fn create_file(&self) -> Result<Box<dyn SpillFile>, IoError> {
            Ok(Box::new(TrackingSpillFile {
                inner: self.inner.create_file()?,
                counter: Arc::clone(&self.counter),
                tracker: Arc::clone(&self.tracker),
            }))
        }
        fn spill_bytes(&self) -> u64 {
            self.inner.spill_bytes()
        }
    }

    let keys = pick_distinct_sub_keys(SEED, 4);
    let (num_slices, total_r) = (6usize, 6 * BATCH_SIZE);
    let per_key = total_r / keys.len();
    let spec = rn_spec();
    let batch = make_wide_ord_batch(
        (0..total_r).map(|i| keys[i % keys.len()]).collect(),
        (0..total_r)
            .map(|i| (per_key - i / keys.len()) as i64)
            .collect(),
        64,
        |i| b'a'.wrapping_add((i % 26) as u8),
        0,
    );
    let bb = estimate_batch_untracked_bytes(&batch);
    let limit = bb + 128 * 1024;
    assert!(bb + partition_out_est(bb, per_key, total_r, 32, 40) > limit);

    let (mem_spill, spilled, tracker) = (
        Arc::new(MemSpillIo::new(32 << 20)),
        Arc::new(AtomicU64::new(0)),
        Arc::new(SyncLock::new(FlushTracker::default())),
    );
    let spill_io = Arc::new(TrackingSpillIo {
        inner: Arc::clone(&mem_spill),
        counter: Arc::clone(&spilled),
        tracker: Arc::clone(&tracker),
    });
    let budget = BudgetPool::new(limit, Some(spill_io));
    let mut res = budget.register_reservation(0);
    res.set_usage(bb).unwrap();
    let out = run_sctx_checked(
        &S2_STR,
        (32, 40),
        &spec,
        &budget,
        Some(spilled.as_ref()),
        batch,
        res,
        SEED,
        true,
    )
    .unwrap();

    let (flushes, max_flush_bytes) = tracker.with(|t| (t.flushes, t.max_flush_bytes));
    assert!(
        flushes >= num_slices,
        "expected incremental per-BATCH_SIZE flushes (>= {num_slices}), got {flushes}"
    );
    assert!(
        max_flush_bytes < (bb as u64) / 3,
        "each incremental flush ({max_flush_bytes} B) must stay well below full batch ({bb} B)"
    );
    assert!(budget.peak() <= limit);
    assert_eq!((budget.used(), mem_spill.spill_bytes()), (0, 0));

    let mut want: Vec<_> = keys
        .iter()
        .flat_map(|&k| (1..=per_key as i64).map(move |r| (k, r, r)))
        .collect();
    want.sort_unstable();
    assert_eq!(extract_i64_triple_sorted(&out, 0, 1, 3), want);
}

#[cfg(all(feature = "std", not(target_family = "wasm")))]
#[test]
fn window_wave3_heavy_bucket_reserve_oom_falls_back_to_eval_checked() {
    if cfg!(miri) {
        return;
    }
    use crate::engine::pipeline::BatchSink;

    let b0 = (hash_i64(0, SEED) >> 56) as usize;
    let hb_keys: Vec<i64> = core::iter::once(0i64)
        .chain((1i64..100_000).filter(|&k| (hash_i64(k, SEED) >> 56) as usize == b0))
        .take(4)
        .collect();
    assert_eq!(hb_keys.len(), 4);
    let sib_keys = pick_distinct_buckets(SEED, b0, 8);

    let (heavy_n, sib_per_key, sib_str_len) = (SINGLE_PART_PAR_MIN_ROWS, 1_024usize, 160usize);
    let (hb_per_key, sib_total) = (heavy_n / hb_keys.len(), sib_keys.len() * sib_per_key);
    let total = heavy_n + sib_total;
    assert!(heavy_n > total / 2);

    let w_pay = vec![b'w'; sib_str_len];
    let batch = batch_of(
        vec![
            col_i64(
                hb_keys
                    .iter()
                    .flat_map(|&k| core::iter::repeat_n(k, hb_per_key))
                    .chain(
                        sib_keys
                            .iter()
                            .flat_map(|&sk| core::iter::repeat_n(sk, sib_per_key)),
                    )
                    .collect(),
            ),
            col_i64(
                hb_keys
                    .iter()
                    .flat_map(|_| (0..hb_per_key).map(|r| (hb_per_key - r) as i64))
                    .chain(
                        sib_keys
                            .iter()
                            .flat_map(|_| (0..sib_per_key).map(|r| (sib_per_key - r) as i64)),
                    )
                    .collect(),
            ),
            make_outline_utf8_col(
                core::iter::repeat_n(b"hb".as_slice(), heavy_n)
                    .chain(core::iter::repeat_n(w_pay.as_slice(), sib_total)),
            ),
        ],
        total,
    );
    let spec = wspec(
        vec![0],
        vec![SortKey::asc(1)],
        FrameKind::Rows,
        FrameBound::UnboundedPreceding,
        FrameBound::CurrentRow,
        vec![
            WindowOp::RowNumber,
            WindowOp::Sum(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
        ],
    );

    let (hb_in_est, hb_out_est) = (heavy_n * 32, heavy_n * 72);
    let limit = 2 * (hb_in_est + hb_out_est);
    let wave1_spool_bytes = sib_total * (72 + sib_str_len);
    assert!(hb_in_est + wave1_spool_bytes + hb_out_est > limit);

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let mut col =
        WindowPartitionCollector::new(&S2_STR, &[0], SEED, budget.register_default_reservation());
    col.push_batch(&batch, Some(&spilled)).unwrap();
    assert_eq!(spilled.load(AtomicOrdering::Relaxed), 0);

    struct CheckedWave1SpoolSink<'a> {
        inner: SpoolBatchSink<'a>,
        budget: &'a BudgetPool,
        hb_keys: &'a [i64],
        wave1_rows: usize,
        seen_rows: usize,
        wave1_verified: bool,
        hb_out_est: usize,
    }
    impl BatchSink for CheckedWave1SpoolSink<'_> {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            if self.seen_rows < self.wave1_rows {
                for r in 0..batch.len() {
                    let ScalarValue::Int64(k) = batch.columns[0].slice_row_scalar(r) else {
                        panic!("key");
                    };
                    assert!(
                        !self.hb_keys.contains(&k),
                        "heavy_bucket key {k} arrived before Wave 1 completed"
                    );
                }
            }
            self.seen_rows += batch.len();
            self.inner.push_batch(batch)?;
            if self.seen_rows == self.wave1_rows {
                assert!(!self.inner.0.is_spilled());
                assert!(self.budget.used().saturating_add(self.hb_out_est) > self.budget.limit());
                self.wave1_verified = true;
            }
            Ok(())
        }
    }

    let exec = ThreadPoolExecutor::new(2);
    let mut sink = CheckedWave1SpoolSink {
        inner: SpoolBatchSink(
            BatchSpool::new(
                Vec::new(),
                budget.register_reservation(wave1_spool_bytes + 1),
            ),
            &spilled,
        ),
        budget: &budget,
        hb_keys: &hb_keys,
        wave1_rows: sib_total,
        seen_rows: 0,
        wave1_verified: false,
        hb_out_est,
    };
    eval_window_partitioned_into_sink(
        vec![col],
        &spec,
        CmpMode::Sql3vl,
        Some(&budget),
        Some(&spilled),
        &exec,
        &NeverCancel,
        &mut sink,
    )
    .unwrap();

    assert!(sink.wave1_verified && sink.inner.0.is_spilled() && budget.peak() <= limit);
    let out = sink.inner.0.materialize_batches().unwrap();
    let mut got: Vec<_> = out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                match (
                    b.columns[0].slice_row_scalar(r),
                    b.columns[1].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                    b.columns[4].slice_row_scalar(r),
                    b.columns[5].slice_row_scalar(r),
                    b.columns[6].slice_row_scalar(r),
                ) {
                    (
                        ScalarValue::Int64(k),
                        ScalarValue::Int64(ord),
                        ScalarValue::Int64(rn),
                        ScalarValue::Int128(sum),
                        ScalarValue::Int64(min_v),
                        ScalarValue::Int64(max_v),
                    ) => (k, ord, rn, sum, min_v, max_v),
                    other => panic!("unexpected row {other:?}"),
                }
            })
        })
        .collect();
    got.sort_unstable();
    let mut want: Vec<_> = hb_keys
        .iter()
        .flat_map(|&k| {
            (1..=hb_per_key as i64)
                .map(move |r| (k, r, r, i128::from(r) * i128::from(r + 1) / 2, 1, r))
        })
        .chain(sib_keys.iter().flat_map(|&sk| {
            (1..=sib_per_key as i64)
                .map(move |r| (sk, r, r, i128::from(r) * i128::from(r + 1) / 2, 1, r))
        }))
        .collect();
    want.sort_unstable();
    assert_eq!(got, want);
    drop((out, sink));
    assert_eq!((budget.used(), spill.spill_bytes()), (0, 0));
}
