use super::*;
use crate::engine::hash_join::asof_keys::{
    AsOfEntry16, AsOfEntry32, NANOS_PER_DAY, ScaledTolerance, decode_f64, encode_f64_non_nan,
    encode_i64, encode_order_key_u128, project_f64_ceil_i128, project_f64_floor_i128,
    resolve_asof_key_domain, within_scalar_tolerance, within_tol_u64,
};
use crate::engine::hash_join::asof_sort::{lsd_radix_sort_16, lsd_radix_sort_32};
use crate::engine::pipeline::CollectBatchSink;
use crate::engine::test_util::{
    CancelAfterN, FlagCancel, batch_of, bm_with_nulls, col_bool, col_f64, col_i32, col_i64,
    col_i64s, col_scalars, col_u64, make_outline_utf8_col, mk_dict_col, total_rows,
    variant_col_from_scalars,
};

struct CancelAfterSink {
    batches: Vec<OwnedBatch>,
    chunks: usize,
    cancel_after: usize,
    flag: Arc<AtomicBool>,
    retain: bool,
}

impl CancelAfterSink {
    fn collecting(cancel_after: usize, flag: Arc<AtomicBool>) -> Self {
        Self {
            batches: Vec::new(),
            chunks: 0,
            cancel_after,
            flag,
            retain: true,
        }
    }

    fn counting(cancel_after: usize, flag: Arc<AtomicBool>) -> Self {
        Self {
            batches: Vec::new(),
            chunks: 0,
            cancel_after,
            flag,
            retain: false,
        }
    }
}

impl BatchSink for CancelAfterSink {
    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        self.chunks += 1;
        if self.retain {
            self.batches.push(batch);
        }
        if self.chunks >= self.cancel_after {
            self.flag.store(true, AtomicOrdering::Release);
        }
        Ok(())
    }
}
use crate::host::{InlineExecutor, MemSpillIo, NeverCancel};
use crate::ir::{AsofSpec, AsofTolerance, ColId, ExprArena, FrameInterval};
use crate::model::columnar::{DictKeys, TimeUnit, variant_enc};
use alloc::format;
use alloc::string::String;
use core::sync::atomic::{AtomicBool, Ordering as AtomicOrdering};

#[cfg(feature = "std")]
use crate::host::ThreadPoolExecutor;

const I1: [LogicalType; 1] = [LogicalType::Int64];
const I2: [LogicalType; 2] = [LogicalType::Int64, LogicalType::Int64];
const I3: [LogicalType; 3] = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];

fn col_i64_val(v: Vec<i64>, val: ValidityBitmap) -> ColumnVector<'static> {
    ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(v), Some(val))
}

fn chunked_batches(total: usize, mut f: impl FnMut(usize, usize) -> OwnedBatch) -> Vec<OwnedBatch> {
    (0..total)
        .step_by(BATCH_SIZE)
        .map(|s| f(s, (s + BATCH_SIZE).min(total)))
        .collect()
}

fn spill_pool_mb(limit: usize, mb: usize) -> BudgetPool {
    BudgetPool::new(limit, Some(Arc::new(MemSpillIo::new((mb as u64) << 20))))
}

fn make_payloads(n: usize, f: impl Fn(usize) -> String) -> Vec<String> {
    (0..n).map(f).collect()
}

fn assert_pool_clean<T>(out: T, pool: &BudgetPool) {
    drop(out);
    assert_eq!(pool.used(), 0);
}

fn gated_variant_batches(invalid_kept: bool) -> Vec<OwnedBatch> {
    (0..2)
        .map(|bi| {
            let mut flags = vec![1u8; BATCH_SIZE];
            let mut vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                .collect();
            if bi == 1 {
                flags[BATCH_SIZE - 1] = u8::from(invalid_kept);
                vals[BATCH_SIZE - 1] = ScalarValue::Bool(true);
            }
            batch_of(
                vec![col_bool(flags), variant_col_from_scalars(&vals)],
                BATCH_SIZE,
            )
        })
        .collect()
}

fn gated_asof_spec(kind: JoinKind) -> JoinSpec {
    let mut ra = ExprArena::new();
    let rid = ra.col(ColId(0));
    let mut spec = JoinSpec::new(kind, vec![], vec![]).with_residual_arena(ra, rid);
    spec.asof = Some(AsofSpec {
        left_col: 1,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    spec
}

const fn sv_i(v: i64) -> ScalarValue {
    ScalarValue::Int64(v)
}
const fn sv_u(v: u64) -> ScalarValue {
    ScalarValue::UInt64(v)
}
const fn sv_i128(v: i128) -> ScalarValue {
    ScalarValue::Int128(v)
}
const fn sv_f(v: f64) -> ScalarValue {
    ScalarValue::Float64(v)
}
const fn sv_d(v: i32) -> ScalarValue {
    ScalarValue::Date32(v)
}
const fn tol_i(v: i128) -> AsofTolerance {
    AsofTolerance::Int(v)
}
const fn tol_f(v: f64) -> AsofTolerance {
    AsofTolerance::Float(v)
}
const fn dec10(value: i128, scale: i8) -> ScalarValue {
    ScalarValue::Decimal128 {
        value,
        precision: 10,
        scale,
    }
}
const fn dec38(value: i128, scale: i8) -> ScalarValue {
    ScalarValue::Decimal128 {
        value,
        precision: 38,
        scale,
    }
}
const fn ts_sv(ticks: i64, unit: TimeUnit) -> ScalarValue {
    ScalarValue::Timestamp64 {
        ticks,
        tz_id: 0,
        unit,
    }
}

fn asof_spec(
    kind: JoinKind,
    has_eq: bool,
    left_col: usize,
    right_col: usize,
    cmp: AsofCmp,
    tolerance: Option<AsofTolerance>,
) -> JoinSpec {
    let eq = if has_eq { vec![0] } else { vec![] };
    let mut spec = JoinSpec::new(kind, eq.clone(), eq);
    spec.asof = Some(AsofSpec {
        left_col,
        right_col,
        cmp,
        tolerance,
    });
    spec
}

fn between_spec(left_col: usize, right_lo: usize, right_hi: usize) -> RangeJoinSpec {
    RangeJoinSpec::Between {
        left_col,
        right_lo,
        right_hi,
        lo_inclusive: true,
        hi_inclusive: true,
    }
}

fn ineq_spec(left_col: usize, right_col: usize, cmp: AsofCmp) -> RangeJoinSpec {
    RangeJoinSpec::Inequality {
        left_col,
        right_col,
        cmp,
    }
}

fn arena_bytes(b: &[OwnedBatch]) -> usize {
    PinnedBatchArena::from_batches(b).unwrap().estimated_bytes()
}

fn arena_pair_bytes(lb: &[OwnedBatch], rb: &[OwnedBatch]) -> usize {
    arena_bytes(lb) + arena_bytes(rb)
}

#[allow(clippy::too_many_arguments)]
fn run_asof_with(
    l_batches: &[OwnedBatch],
    l_schema: &[LogicalType],
    r_batches: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    budget: &BudgetPool,
    seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
    let mut sink = CollectBatchSink::new();
    let spilled = super::super::asof_merge_join_batches_into_sink(
        l_batches, l_schema, r_batches, r_schema, spec, budget, seed, exec, cancel, &mut sink,
    )?;
    Ok((sink.into_batches(), spilled))
}

fn run_asof_collect(
    l_batches: &[OwnedBatch],
    l_schema: &[LogicalType],
    r_batches: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    budget: &BudgetPool,
    seed: u64,
) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
    run_asof_with(
        l_batches,
        l_schema,
        r_batches,
        r_schema,
        spec,
        budget,
        seed,
        &InlineExecutor,
        &NeverCancel,
    )
}

#[allow(clippy::too_many_arguments)]
fn run_range_with(
    l_batches: &[OwnedBatch],
    l_schema: &[LogicalType],
    r_batches: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    range: RangeJoinSpec,
    budget: &BudgetPool,
    seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let mut sink = CollectBatchSink::new();
    execute_range_merge_join(
        l_batches, l_schema, r_batches, r_schema, spec, range, budget, seed, exec, cancel,
        &mut sink,
    )?;
    Ok(sink.into_batches())
}

#[allow(clippy::too_many_arguments)]
fn run_range_collect(
    l_batches: &[OwnedBatch],
    l_schema: &[LogicalType],
    r_batches: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    range: RangeJoinSpec,
    budget: &BudgetPool,
    seed: u64,
) -> Result<Vec<OwnedBatch>, EngineError> {
    run_range_with(
        l_batches,
        l_schema,
        r_batches,
        r_schema,
        spec,
        range,
        budget,
        seed,
        &InlineExecutor,
        &NeverCancel,
    )
}

#[allow(clippy::too_many_arguments)]
fn assert_tight_asof_tier(
    lb: &[OwnedBatch],
    l_schema: &[LogicalType],
    rb: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    entry_sz: usize,
    total_entries: usize,
    expected_str_bytes: usize,
    expected_rows: usize,
) -> (Vec<OwnedBatch>, BudgetPool) {
    let est = arena_pair_bytes(lb, rb) + total_entries * entry_sz;
    let limit = est + 4_096;
    assert!(est + expected_str_bytes > limit);
    let pool = BudgetPool::new(limit, None);
    let (out, spilled) = run_asof_collect(lb, l_schema, rb, r_schema, spec, &pool, 1).unwrap();
    assert_eq!((spilled, total_rows(&out)), (0, expected_rows));
    (out, pool)
}

#[allow(clippy::too_many_arguments)]
fn assert_tight_range_run(
    lb: &[OwnedBatch],
    l_schema: &[LogicalType],
    rb: &[OwnedBatch],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    range: RangeJoinSpec,
    limit: usize,
    min_peak: Option<usize>,
    expected_rows: usize,
    seed: u64,
    exec: &dyn Executor,
) -> (Vec<OwnedBatch>, BudgetPool) {
    let pool = BudgetPool::new(limit, None);
    let out = run_range_with(
        lb,
        l_schema,
        rb,
        r_schema,
        spec,
        range,
        &pool,
        seed,
        exec,
        &NeverCancel,
    )
    .unwrap();
    if let Some(p) = min_peak {
        assert!(pool.peak() >= p);
    }
    assert_eq!(total_rows(&out), expected_rows);
    (out, pool)
}

fn collect_col_i64_sorted(batches: Vec<OwnedBatch>, col: usize) -> Vec<i64> {
    let mut v = col_i64s(&batches, col);
    v.sort_unstable();
    v
}

#[test]
fn canonical_f64_encoding_unifies_zero_rejects_nan_and_roundtrips() {
    for nan in [
        f64::NAN,
        f64::from_bits(0x7FF8_0000_0000_0001),
        f64::from_bits(0xFFF8_1234_5678_9ABC),
    ] {
        assert_eq!(encode_f64_non_nan(nan), None);
    }
    let pos0 = encode_f64_non_nan(0.0).unwrap();
    assert_eq!(
        (pos0, encode_f64_non_nan(-0.0).unwrap()),
        (0x8000_0000_0000_0000, pos0)
    );

    let ordered = [
        f64::NEG_INFINITY,
        -1e100,
        -1.0,
        -f64::MIN_POSITIVE,
        -0.0,
        0.0,
        f64::MIN_POSITIVE,
        1.0,
        1e100,
        f64::INFINITY,
    ];
    let encs: Vec<u64> = ordered
        .iter()
        .map(|&f| encode_f64_non_nan(f).unwrap())
        .collect();
    assert!(encs.windows(2).all(|w| w[0] <= w[1]) && encs[0] < encs[1] && encs[8] < encs[9]);
    for &f in &ordered {
        assert_eq!(
            decode_f64(encode_f64_non_nan(f).unwrap()),
            if f == 0.0 { 0.0 } else { f }
        );
    }
}

#[test]
fn f64_to_i128_floor_ceil_exact_beyond_2p53() {
    let two53 = (1i64 << 53) as f64;
    assert_eq!(
        (project_f64_floor_i128(two53), project_f64_ceil_i128(two53)),
        (1i128 << 53, 1i128 << 53)
    );
    assert!(project_f64_floor_i128(two53) < i128::from((1i64 << 53) + 1));
    assert_eq!(
        (
            project_f64_floor_i128(1.7),
            project_f64_ceil_i128(1.7),
            project_f64_floor_i128(-1.7),
            project_f64_ceil_i128(-1.7)
        ),
        (1, 2, -2, -1)
    );
    assert!(project_f64_floor_i128(f64::NEG_INFINITY) < i128::from(i64::MIN));
    assert!(project_f64_ceil_i128(f64::INFINITY) > i128::from(i64::MAX));
}

#[test]
fn decimal_tolerance_scales_atomically_and_u64_sub_overflow_free() {
    let d_ty = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    assert_eq!(
        resolve_asof_key_domain(&d_ty, &d_ty, Some(tol_i(5))),
        (
            PhysicalKeyDomain::Decimal64 { scale: 2 },
            ScaledTolerance::U64(500)
        )
    );

    let (hi, lo) = (encode_i64(i64::MAX), encode_i64(i64::MIN));
    assert!(within_tol_u64::<false>(
        hi,
        lo,
        ScaledTolerance::U64(u64::MAX),
        PhysicalKeyDomain::Int64
    ));
    assert!(!within_tol_u64::<false>(
        hi,
        lo,
        ScaledTolerance::U64(u64::MAX - 1),
        PhysicalKeyDomain::Int64
    ));
    assert!(within_tol_u64::<true>(
        !lo,
        !hi,
        ScaledTolerance::U64(u64::MAX),
        PhysicalKeyDomain::Int64
    ));
}

#[test]
fn lsd_radix_sorts_handle_presorted_random_and_ties() {
    fn check<T: Clone, K: Ord>(
        mut v: Vec<T>,
        key: impl Fn(&T) -> K,
        row: impl Fn(&T) -> u32,
        sort: impl Fn(&mut [T], &mut Vec<T>),
    ) {
        let mut exp = v.clone();
        exp.sort_by_key(&key);
        let want: Vec<u32> = exp.iter().map(&row).collect();
        let mut scratch = Vec::new();
        sort(&mut v, &mut scratch);
        assert_eq!(v.iter().map(&row).collect::<Vec<_>>(), want);
        // Re-running on already-sorted data takes the pre-sorted fast path idempotently.
        sort(&mut v, &mut scratch);
        assert_eq!(v.iter().map(&row).collect::<Vec<_>>(), want);
    }

    let v16: Vec<AsOfEntry16> = (0u32..200)
        .map(|i| AsOfEntry16 {
            order_key: encode_i64(i64::from((i * 37) % 13)),
            eq_key32: (i * 11) % 5,
            row_ref: PackedRowRef::pack(0, i),
        })
        .collect();
    check(
        v16,
        |e| (e.eq_key32, e.order_key, e.row_ref.0),
        |e| e.row_ref.0,
        lsd_radix_sort_16,
    );

    let v24: Vec<AsOfEntry24> = (0u32..200)
        .map(|i| AsOfEntry24 {
            eq_key_or_hash: u64::from((i * 13) % 7),
            order_key: encode_i64(i64::from((i * 41) % 17)),
            row_ref: PackedRowRef::pack(0, i),
            aux_tag: 0,
        })
        .collect();
    check(
        v24,
        |e| (e.eq_key_or_hash, e.order_key, e.row_ref.0),
        |e| e.row_ref.0,
        lsd_radix_sort_24,
    );

    let v32: Vec<AsOfEntry32> = (0u32..120)
        .map(|i| {
            let k = (u128::from((i * 7) % 5) << 64) | u128::from((i * 29) % 11);
            AsOfEntry32 {
                eq_u64: u64::from(i % 3),
                order_hi: (k >> 64) as u64,
                order_lo: k as u64,
                row_ref: PackedRowRef::pack(0, i),
                aux_tag: 0,
            }
        })
        .collect();
    check(
        v32,
        |e| (e.eq_u64, e.order_hi, e.order_lo, e.row_ref.0),
        |e| e.row_ref.0,
        lsd_radix_sort_32,
    );
}

#[test]
fn mixed_int_left_float_right_routes_generic_and_matches_exact() {
    assert_eq!(
        resolve_asof_key_domain(&LogicalType::Int64, &LogicalType::Float64, None).0,
        PhysicalKeyDomain::Generic
    );
    let (lb, rb, budget) = (
        vec![batch_of(vec![col_i64(vec![5])], 1)],
        vec![batch_of(vec![col_f64(vec![4.9, 4.1])], 2)],
        BudgetPool::new(usize::MAX, None),
    );
    for (cmp, exp) in [
        (AsofCmp::Ge, Some(4.9)),
        (AsofCmp::Gt, Some(4.9)),
        (AsofCmp::Le, None),
        (AsofCmp::Lt, None),
    ] {
        let (out, _) = run_asof_collect(
            &lb,
            &I1,
            &rb,
            &[LogicalType::Float64],
            &asof_spec(JoinKind::AsofLeft, false, 0, 0, cmp, None),
            &budget,
            7,
        )
        .unwrap();
        let got = match out[0].columns[1].slice_row_typed_scalar(0) {
            ScalarValue::Float64(f) => Some(f),
            ScalarValue::Null => None,
            other => panic!("unexpected {other:?}"),
        };
        assert_eq!(got, exp);
    }
}

#[test]
fn decimal64_cross_scale_rescales() {
    let (l_ty, r_ty) = (
        LogicalType::Decimal {
            precision: 10,
            scale: 2,
        },
        LogicalType::Decimal {
            precision: 10,
            scale: 4,
        },
    );
    let (dom, _) = resolve_asof_key_domain(&l_ty, &r_ty, None);
    assert_eq!(dom, PhysicalKeyDomain::Decimal64 { scale: 4 });
    let lc = ColumnVector::new(l_ty.clone(), ColumnData::FlatI64(vec![100]));
    let rc = ColumnVector::new(r_ty.clone(), ColumnData::FlatI64(vec![200]));
    assert_eq!(
        (
            encode_order_key_u64(&lc, 0, dom),
            encode_order_key_u64(&rc, 0, dom)
        ),
        (Some(encode_i64(10_000)), Some(encode_i64(200)))
    );

    let (out, _) = run_asof_collect(
        &[batch_of(vec![lc], 1)],
        &[l_ty],
        &[batch_of(vec![rc], 1)],
        &[r_ty],
        &asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None),
        &BudgetPool::new(usize::MAX, None),
        11,
    )
    .unwrap();
    assert_eq!(total_rows(&out), 1);
}

#[test]
fn hash_eq_keys_cross_type_parity() {
    let seed = 0x1234_5678_9abc_def0;
    let check = |a: ColumnVector<'static>, b: ColumnVector<'static>| {
        assert_eq!(
            hash_eq_keys(&batch_of(vec![a], 1), 0, &[0], seed),
            hash_eq_keys(&batch_of(vec![b], 1), 0, &[0], seed)
        );
    };
    let d10_2 = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let d10_4 = LogicalType::Decimal {
        precision: 10,
        scale: 4,
    };
    check(col_i64(vec![42]), col_f64(vec![42.0]));
    check(col_i64(vec![42]), col_u64(vec![42]));
    check(
        ColumnVector::new(d10_2.clone(), ColumnData::FlatI64(vec![150])),
        ColumnVector::new(d10_4, ColumnData::FlatI64(vec![15_000])),
    );
    check(
        ColumnVector::new(
            LogicalType::Timestamp64 {
                tz_id: 0,
                unit: TimeUnit::Second,
            },
            ColumnData::FlatI64(vec![7]),
        ),
        ColumnVector::new(
            LogicalType::Timestamp64 {
                tz_id: 0,
                unit: TimeUnit::Millisecond,
            },
            ColumnData::FlatI64(vec![7_000]),
        ),
    );
    check(variant_col_from_scalars(&[sv_i(42)]), col_i64(vec![42]));
    check(
        ColumnVector::new(d10_2.clone(), ColumnData::FlatI64(vec![150])),
        ColumnVector::new(
            d10_2,
            ColumnData::Constant {
                value: dec10(150, 2),
                len: 1,
            },
        ),
    );
}

#[test]
fn spilled_exact32_keys() {
    let n = 64usize;
    let l_i32: Vec<i32> = (0..n as i32).map(|i| i % 4).collect();
    let l_ts: Vec<i64> = (0..n as i64).map(|i| i * 10).collect();
    let r_ts: Vec<i64> = (0..n as i64).map(|i| i * 10 - 5).collect();
    let l_b: Vec<u8> = (0..n).map(|i| (i & 1) as u8).collect();
    let spec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);

    for (eq_ty, l_eq, r_eq) in [
        (
            LogicalType::Int32,
            ColumnData::FlatI32(l_i32.clone()),
            ColumnData::FlatI32(l_i32.clone()),
        ),
        (
            LogicalType::Date32,
            ColumnData::FlatI32(l_i32.clone()),
            ColumnData::FlatI32(l_i32),
        ),
        (
            LogicalType::Bool,
            ColumnData::FlatBool(l_b.clone()),
            ColumnData::FlatBool(l_b),
        ),
    ] {
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(eq_ty.clone(), l_eq),
                col_i64(l_ts.clone()),
            ],
            n,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(eq_ty.clone(), r_eq),
                col_i64(r_ts.clone()),
            ],
            n,
        )];
        let schema = [eq_ty, LogicalType::Int64];
        let (out, spilled) = run_asof_collect(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &spill_pool_mb(512, 4),
            99,
        )
        .unwrap();
        assert!(spilled > 0 && total_rows(&out) == n);
    }
}

#[test]
fn wide_decimal_overflow_and_scale_delta() {
    assert_eq!(
        resolve_asof_key_domain(
            &LogicalType::Decimal {
                precision: 30,
                scale: 0
            },
            &LogicalType::Decimal {
                precision: 30,
                scale: 15
            },
            None
        )
        .0,
        PhysicalKeyDomain::Generic
    );
    let col = ColumnVector::new(
        LogicalType::Decimal {
            precision: 20,
            scale: -50,
        },
        ColumnData::FlatI128(vec![1]),
    );
    let wide_dom = PhysicalKeyDomain::WideI128 {
        is_temporal: false,
        decimal_scale: Some(100),
        left_f64_right_int: false,
    };
    assert_eq!(
        encode_order_key_u128(&col, 0, wide_dom, true, AsofCmp::Ge),
        None
    );
}

#[test]
fn temporal_u128_tolerance_scaling() {
    let huge_days = i128::from(u64::MAX) + 1;
    assert_eq!(
        resolve_asof_key_domain(
            &LogicalType::Date32,
            &LogicalType::Date32,
            Some(tol_i(huge_days))
        ),
        (PhysicalKeyDomain::Date32Days, ScaledTolerance::None)
    );
    let ts_ns = LogicalType::Timestamp64 {
        tz_id: 0,
        unit: TimeUnit::Nanosecond,
    };
    let huge_iv = FrameInterval {
        months: 0,
        days: i32::MAX,
        nanos: 0,
    };
    let (tdom, ttol) =
        resolve_asof_key_domain(&ts_ns, &ts_ns, Some(AsofTolerance::Interval(huge_iv)));
    assert!(matches!(
        tdom,
        PhysicalKeyDomain::WideI128 {
            is_temporal: true,
            ..
        }
    ));
    assert_eq!(
        ttol,
        ScaledTolerance::U128((i128::from(i32::MAX) * NANOS_PER_DAY) as u128)
    );
}

#[test]
fn absent_preserved_in_gather_and_spill() {
    let mut val = ValidityBitmap::all_null(2);
    let mut abs = Box::new(ValidityBitmap::all_null(2));
    abs.set_valid(0);
    let col = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![0, 0]),
        Some(val.clone()),
        Some(abs),
    );
    let b = batch_of(vec![col], 2);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    let cache = ArenaGatherCache::new(&arena, &I1);
    let gathered = gather_packed_column(
        &cache,
        0,
        &LogicalType::Int64,
        &[PackedRowRef::pack(0, 0), PackedRowRef::pack(0, 1)],
        None,
    )
    .unwrap();
    assert!(gathered.is_absent(0) && !gathered.is_absent(1) && !gathered.is_valid(1));

    val = ValidityBitmap::all_null(1);
    let l_b = vec![batch_of(vec![col_i64(vec![10])], 1)];
    let r_b = vec![batch_of(
        vec![
            col_i64(vec![5]),
            ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0]),
                Some(val),
                Some(Box::new(ValidityBitmap::all_valid(1))),
            ),
        ],
        1,
    )];
    let (out, spilled) = run_asof_collect(
        &l_b,
        &I1,
        &r_b,
        &I2,
        &asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None),
        &spill_pool_mb(16, 4),
        3,
    )
    .unwrap();
    assert!(spilled > 0 && out[0].columns[2].is_absent(0));
}

#[test]
fn scatter_bufs_single_partition() {
    let mut sb = ScatterBufs::new(1, 0u32, 8);
    sb.push(0xFFFF_FFFF, 7);
    sb.push(42, 9);
    assert_eq!(sb.finish(), vec![vec![7, 9]]);
}

#[test]
fn splat_packed_row_shares_out_of_line_buffer() {
    let long_s = "abcdefghijklmnopqrstuvwxyz_0123456789";
    let b = batch_of(vec![make_outline_utf8_col([long_s])], 1);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    let out = splat_packed_row(
        &arena,
        0,
        &LogicalType::Utf8,
        PackedRowRef::pack(0, 0),
        64,
        None,
    )
    .unwrap();
    let ColumnData::StringView { views, buffers } = &out.data else {
        panic!("expected StringView");
    };
    assert_eq!(
        (buffers.len(), buffers.as_slice()[0].len(), views.len()),
        (1, long_s.len(), 64)
    );
    assert_eq!(views[63].as_bytes(buffers.as_slice()), long_s.as_bytes());
}

#[test]
fn pinned_batch_arena_compacts_unsorted_sel() {
    let mut b = batch_of(vec![col_i64(vec![10, 20, 30])], 3);
    b.sel = Some(vec![2, 0, 2]);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    assert!(arena.batch(0).sel.is_none() && arena.batch(0).raw_len == 3);
}

#[test]
fn tier32_forced_hash_collision_splits_subgroups() {
    let dec = LogicalType::Decimal {
        precision: 20,
        scale: 0,
    };
    let lb = vec![batch_of(
        vec![
            make_outline_utf8_col(["aaa", "bbb"]),
            ColumnVector::new(dec.clone(), ColumnData::FlatI128(vec![10, 10])),
        ],
        2,
    )];
    let rb = vec![batch_of(
        vec![
            make_outline_utf8_col(["bbb", "aaa"]),
            ColumnVector::new(dec, ColumnData::FlatI128(vec![5, 8])),
        ],
        2,
    )];
    let (l_arena, r_arena) = (
        PinnedBatchArena::from_batches(&lb).unwrap(),
        PinnedBatchArena::from_batches(&rb).unwrap(),
    );
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);
    let asof = spec.asof.unwrap();
    let e32 = |lo, row| AsOfEntry32 {
        eq_u64: 1,
        order_hi: 0,
        order_lo: lo,
        row_ref: PackedRowRef::pack(0, row),
        aux_tag: 7,
    };
    let (lp, rp) = (vec![e32(10, 0), e32(10, 1)], vec![e32(8, 1), e32(5, 0)]);
    let mut out = Vec::new();
    super::super::asof_join::merge_slice_32_for_test(
        &lp, &rp, &l_arena, &r_arena, &spec, asof, &mut out,
    );
    out.sort_unstable_by_key(|p| p.0.0);
    assert_eq!(
        (out.len(), out[0].1.unpack().1, out[1].1.unpack().1),
        (2, 1, 0)
    );
}

#[test]
fn gallop_advance_ge_threshold_boundaries() {
    for len in [17usize, 18, 32, 64] {
        let data: Vec<usize> = (0..len).collect();
        for target in [0usize, 15, 16, 17, len - 1, len]
            .into_iter()
            .filter(|&t| t <= len)
        {
            assert_eq!(
                gallop_advance_ge(&data, 0, |&x| x < target),
                target,
                "len={len}, target={target}"
            );
        }
    }
    let data: Vec<usize> = (0..30).collect();
    for dist in [15usize, 16, 17] {
        assert_eq!(gallop_advance_ge(&data, 5, |&x| x < 5 + dist), 5 + dist);
    }
}

#[test]
fn spilled_flush_truncates_bitmaps_to_batch_len() {
    let l_b = vec![batch_of(vec![col_i64(vec![10, 20, 30, 1])], 4)];
    let r_val = bm_with_nulls(3, [1, 2]);
    let mut r_abs = Box::new(ValidityBitmap::all_null(3));
    r_abs.set_valid(2);
    let r_b = vec![batch_of(
        vec![
            col_i64(vec![5, 15, 25]),
            ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![99, 0, 0]),
                Some(r_val),
                Some(r_abs),
            ),
        ],
        3,
    )];
    let (out, spilled) = run_asof_collect(
        &l_b,
        &I1,
        &r_b,
        &I2,
        &asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None),
        &spill_pool_mb(16, 4),
        11,
    )
    .unwrap();
    assert!(spilled > 0 && out.len() == 1);
    let b = &out[0];
    assert_eq!(
        (
            b.len(),
            b.columns[2].validity().map(ValidityBitmap::len),
            b.columns[2].absent().map(ValidityBitmap::len)
        ),
        (4, Some(4), Some(4))
    );
    assert_eq!(
        (
            (0..b.len()).filter(|&i| b.columns[2].is_valid(i)).count(),
            b.columns[2].validity().unwrap().count_valid(),
            b.columns[2].absent().unwrap().count_valid()
        ),
        (1, 1, 1)
    );
}

#[test]
fn within_scalar_tolerance_temporal_and_exact_numeric() {
    let two63 = 9_223_372_036_854_775_808.0_f64;
    let d_ns = ts_sv(10 * NANOS_PER_DAY as i64, TimeUnit::Nanosecond);
    for (a, b, tol, ns, exp) in [
        (sv_d(12), sv_d(10), tol_i(2), false, true),
        (sv_d(13), sv_d(10), tol_i(2), false, false),
        (sv_d(11), d_ns.clone(), tol_i(NANOS_PER_DAY), true, true),
        (sv_d(11), d_ns, tol_i(NANOS_PER_DAY - 1), true, false),
        (
            ts_sv(105, TimeUnit::Millisecond),
            ts_sv(100, TimeUnit::Millisecond),
            tol_f(5_000_000.0),
            true,
            true,
        ),
        (sv_i(i64::MAX), sv_i(i64::MAX - 1), tol_i(0), false, false),
        (sv_i(i64::MAX), sv_i(i64::MAX - 1), tol_i(1), false, true),
        (sv_u(u64::MAX), sv_u(u64::MAX - 1), tol_i(0), false, false),
        (sv_u(u64::MAX), sv_u(u64::MAX - 1), tol_i(1), false, true),
        (
            sv_i128(i128::MAX),
            sv_i128(i128::MAX - 1),
            tol_i(0),
            false,
            false,
        ),
        (
            sv_i128(i128::MAX),
            sv_i128(i128::MAX - 5),
            tol_i(5),
            false,
            true,
        ),
        (
            sv_i128(i128::MAX),
            sv_i128(i128::MIN),
            tol_i(i128::MAX),
            false,
            false,
        ),
        (dec10(1500, 2), dec10(100, 1), tol_i(5), false, true),
        (dec10(1501, 2), dec10(100, 1), tol_i(5), false, false),
        (
            dec38(10_000_000_000_000_000_000_000_000_000_000_000_001, 1),
            dec38(1_000_000_000_000_000_000_000_000_000_000_000_000, 0),
            tol_i(0),
            false,
            false,
        ),
        (dec10(1001, 2), sv_i(9), tol_i(1), false, false),
        (dec10(1000, 2), sv_i(9), tol_i(1), false, true),
        (sv_f(two63), sv_i(i64::MAX), tol_i(0), false, false),
        (sv_f(two63), sv_i(i64::MAX), tol_i(1), false, true),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, ns), exp);
    }
}

#[test]
fn eq_rows_exact_checks_logical_type_for_string_view() {
    let l_b = vec![batch_of(vec![make_outline_utf8_col(["abc"])], 1)];
    let r_bin = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Binary,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"abc").unwrap()],
                buffers: BufferBackingList::new(),
            },
        )],
        1,
    )];
    let (la, ra_bin, ra_utf8) = (
        PinnedBatchArena::from_batches(&l_b).unwrap(),
        PinnedBatchArena::from_batches(&r_bin).unwrap(),
        PinnedBatchArena::from_batches(&l_b).unwrap(),
    );
    let r0 = PackedRowRef::pack(0, 0);
    assert!(!eq_rows_exact(
        &la,
        r0,
        &[0],
        &ra_bin,
        r0,
        &[0],
        &[false],
        CmpMode::Sql3vl
    ));
    assert!(eq_rows_exact(
        &la,
        r0,
        &[0],
        &ra_utf8,
        r0,
        &[0],
        &[false],
        CmpMode::Sql3vl
    ));
}

#[test]
fn multi_run_kway_spill_tie_breaking_ge_vs_le() {
    let (total, n_cols) = (2 * BATCH_SIZE + 17, 16usize);
    let r_schema = vec![LogicalType::Int64; n_cols];
    let r_batches = chunked_batches(total, |s, e| {
        let chunk = e - s;
        let (mut keys, mut tags) = (Vec::with_capacity(chunk), Vec::with_capacity(chunk));
        for g in s..e {
            if g == 5 || g == BATCH_SIZE + 5 || g == 2 * BATCH_SIZE + 5 {
                keys.push(1000i64);
                tags.push(g as i64);
            } else {
                keys.push(((g * 17) % 5000) as i64 * 2);
                tags.push(-(g as i64));
            }
        }
        let mut cols = vec![col_i64(keys), col_i64(tags)];
        cols.extend((2..n_cols).map(|_| col_i64(vec![0; chunk])));
        batch_of(cols, chunk)
    });
    let l_b = vec![batch_of(vec![col_i64(vec![1000])], 1)];
    let tight = spill_pool_mb(16, 16);
    for (cmp, exp_tag) in [(AsofCmp::Ge, (2 * BATCH_SIZE + 5) as i64), (AsofCmp::Le, 5)] {
        let (out, sp) = run_asof_collect(
            &l_b,
            &I1,
            &r_batches,
            &r_schema,
            &asof_spec(JoinKind::AsofInner, false, 0, 0, cmp, None),
            &tight,
            23,
        )
        .unwrap();
        assert!(sp > 0 && out.len() == 1 && out[0].len() == 1);
        assert_eq!(out[0].columns[2].slice_row_typed_scalar(0), sv_i(exp_tag));
    }
}

#[test]
fn dictionary_null_and_absent_preserved_in_gather_splat_and_spill() {
    let v_val = bm_with_nulls(3, [1, 2]);
    let mut v_abs = Box::new(ValidityBitmap::all_null(3));
    v_abs.set_valid(2);
    let dict_vals = Arc::new(ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![42, 0, 0]),
        Some(v_val),
        Some(v_abs),
    ));
    let dict_ty = LogicalType::Dict {
        key_bits: 16,
        value_type: Box::new(LogicalType::Int64),
    };
    let dict_col = mk_dict_col(
        dict_ty.clone(),
        DictKeys::U16(vec![0, 1, 2]),
        dict_vals,
        None,
    );
    let b = batch_of(vec![dict_col.clone()], 3);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    let cache = ArenaGatherCache::new(&arena, &I1);

    let gathered = gather_packed_column(
        &cache,
        0,
        &LogicalType::Int64,
        &[
            PackedRowRef::pack(0, 0),
            PackedRowRef::pack(0, 1),
            PackedRowRef::pack(0, 2),
        ],
        None,
    )
    .unwrap();
    assert_eq!(gathered.slice_row_typed_scalar(0), sv_i(42));
    assert!(!gathered.is_valid(1) && !gathered.is_absent(1) && gathered.is_absent(2));

    let splat_null = splat_packed_row(
        &arena,
        0,
        &LogicalType::Int64,
        PackedRowRef::pack(0, 1),
        4,
        None,
    )
    .unwrap();
    let splat_abs = splat_packed_row(
        &arena,
        0,
        &LogicalType::Int64,
        PackedRowRef::pack(0, 2),
        4,
        None,
    )
    .unwrap();
    assert!(
        !splat_null.is_valid(0)
            && !splat_null.is_absent(3)
            && splat_abs.is_absent(0)
            && splat_abs.is_absent(3)
    );

    let lb = vec![batch_of(vec![col_i64(vec![10, 20, 30]), dict_col], 3)];
    let rb = vec![batch_of(vec![col_i64(vec![5, 15, 25])], 3)];
    let (out, sp) = run_asof_collect(
        &lb,
        &[LogicalType::Int64, dict_ty],
        &rb,
        &I1,
        &asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None),
        &spill_pool_mb(16, 4),
        31,
    )
    .unwrap();
    assert!(sp > 0 && out[0].len() == 3);
    assert_eq!(out[0].columns[1].slice_row_typed_scalar(0), sv_i(42));
    assert!(
        !out[0].columns[1].is_valid(1)
            && !out[0].columns[1].is_absent(1)
            && out[0].columns[1].is_absent(2)
    );
}

#[test]
fn float_tolerance_exact_above_2p53() {
    let (t0, t127, t128, t200) = (
        1_700_000_000_000_000_000i64,
        1_700_000_000_000_000_127,
        1_700_000_000_000_000_128,
        1_700_000_000_000_000_200,
    );
    let (i_hi, i_lo, u_hi, u_lo) = ((1i64 << 54) + 3, (1i64 << 54) + 1, u64::MAX, u64::MAX - 2);
    let ts_dom = PhysicalKeyDomain::Timestamp64 {
        unit: TimeUnit::Nanosecond,
    };

    for (hi, lo, tol, dom, exp) in [
        (encode_i64(t128), encode_i64(t127), 100.0, ts_dom, true),
        (encode_i64(t200), encode_i64(t0), 100.0, ts_dom, false),
        (
            encode_i64(i_hi),
            encode_i64(i_lo),
            1.0,
            PhysicalKeyDomain::Int64,
            false,
        ),
        (
            encode_i64(i_hi),
            encode_i64(i_lo),
            2.0,
            PhysicalKeyDomain::Int64,
            true,
        ),
        (u_hi, u_lo, 1.0, PhysicalKeyDomain::UInt64, false),
        (u_hi, u_lo, 2.0, PhysicalKeyDomain::UInt64, true),
    ] {
        assert_eq!(
            within_tol_u64::<false>(hi, lo, ScaledTolerance::Float(tol), dom),
            exp
        );
    }

    for (a, b, tol, ns, exp) in [
        (
            ts_sv(t128, TimeUnit::Nanosecond),
            ts_sv(t127, TimeUnit::Nanosecond),
            100.0,
            true,
            true,
        ),
        (
            ts_sv(t200, TimeUnit::Nanosecond),
            ts_sv(t0, TimeUnit::Nanosecond),
            100.0,
            true,
            false,
        ),
        (sv_i(i_hi), sv_i(i_lo), 1.0, false, false),
        (sv_u(u_hi), sv_u(u_lo), 1.0, false, false),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol_f(tol), ns), exp);
    }
}

#[test]
fn negative_scale_decimal128_tolerance_fallback() {
    for (a, b, tol, exp) in [
        (dec38(5, 38), dec10(0, -1), 1, true),
        (dec38(100, 0), dec10(0, -1), 1, false),
        (dec38(-5, 38), dec10(-1, -1), 9, false),
        (dec38(-5, 38), dec10(-1, -1), 10, true),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol_i(tol), false), exp);
    }
}

#[test]
fn splat_packed_row_variant_inline_outline_and_per_row_meta() {
    let (meta_a, meta_b): ([u8; 5], [u8; 5]) = (
        [0x01, 0x01, 0x00, 0x01, b'a'],
        [0x01, 0x01, 0x00, 0x01, b'b'],
    );
    let long_str = "variant_outline_payload_0123456789_abcdef";
    let (mut raw_inline, mut raw_outline) = (Vec::new(), Vec::new());
    variant_enc::encode_scalar(&mut raw_inline, &sv_i(77));
    variant_enc::encode_scalar(&mut raw_outline, &ScalarValue::Utf8(long_str.into()));
    assert!(raw_outline.len() > 12);

    let mut vc = VariantColumn::with_capacity(2);
    let _ = vc
        .buffers
        .push(BufferBacking::from_vec(raw_outline.clone(), None).unwrap());
    vc.values
        .push(StringView::try_new_inline(&raw_inline).unwrap());
    vc.values.push(StringView::new_outline(&raw_outline, 0, 0));
    vc.metadata.push_row_meta(0, &meta_a);
    vc.metadata.push_row_meta(1, &meta_b);
    assert!(!vc.metadata.is_shared());

    let b = batch_of(
        vec![ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(vc)),
        )],
        2,
    );
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();

    for (row, exp_meta, exp_bufs, exp_sv) in [
        (0u32, &meta_a, None, sv_i(77)),
        (
            1u32,
            &meta_b,
            Some(1usize),
            ScalarValue::Utf8(long_str.into()),
        ),
    ] {
        let splat = splat_packed_row(
            &arena,
            0,
            &LogicalType::Variant,
            PackedRowRef::pack(0, row),
            8,
            None,
        )
        .unwrap();
        let ColumnData::Variant(out_vc) = &splat.data else {
            panic!("expected Variant");
        };
        assert_eq!(
            (out_vc.meta_for_row(7), out_vc.slice_row_typed_scalar(7)),
            (&exp_meta[..], exp_sv)
        );
        if let Some(nb) = exp_bufs {
            assert_eq!(out_vc.buffers.len(), nb);
        }
    }
}

#[test]
fn semi_and_anti_between_overlapping_intervals() {
    let lb = vec![batch_of(vec![col_i64(vec![1, 5, 10, 15, 25])], 5)];
    let rb = vec![batch_of(
        vec![col_i64(vec![3, 6, 12]), col_i64(vec![11, 14, 16])],
        3,
    )];
    let (range, budget) = (between_spec(0, 0, 1), BudgetPool::new(usize::MAX, None));
    for (kind, exp) in [
        (JoinKind::Semi, vec![5, 10, 15]),
        (JoinKind::Anti, vec![1, 25]),
    ] {
        let out = run_range_collect(
            &lb,
            &I1,
            &rb,
            &I2,
            &JoinSpec::new(kind, vec![], vec![]),
            range,
            &budget,
            17,
        )
        .unwrap();
        assert_eq!(collect_col_i64_sorted(out, 0), exp);
    }
}

#[test]
fn left_f64_right_int_all_cmps_and_tolerances() {
    let (lb, rb, budget) = (
        vec![batch_of(vec![col_f64(vec![10.5])], 1)],
        vec![batch_of(vec![col_i64(vec![9, 10, 11, 13])], 4)],
        BudgetPool::new(usize::MAX, None),
    );
    for (cmp, tol, exp) in [
        (AsofCmp::Ge, None, Some(10)),
        (AsofCmp::Gt, None, Some(10)),
        (AsofCmp::Le, None, Some(11)),
        (AsofCmp::Lt, None, Some(11)),
        (AsofCmp::Ge, Some(tol_f(0.5)), Some(10)),
        (AsofCmp::Ge, Some(tol_f(0.4)), None),
        (AsofCmp::Le, Some(tol_i(1)), Some(11)),
        (AsofCmp::Le, Some(tol_i(0)), None),
    ] {
        let (out, _) = run_asof_collect(
            &lb,
            &[LogicalType::Float64],
            &rb,
            &I1,
            &asof_spec(JoinKind::AsofLeft, false, 0, 0, cmp, tol),
            &budget,
            5,
        )
        .unwrap();
        let got = match out[0].columns[1].slice_row_typed_scalar(0) {
            ScalarValue::Int64(v) => Some(v),
            ScalarValue::Null => None,
            other => panic!("unexpected {other:?}"),
        };
        assert_eq!(got, exp);
    }
}

#[cfg(feature = "std")]
#[test]
fn parallel_range_and_asof_tiers_execute_and_cancel() {
    struct FailingSink;
    impl BatchSink for FailingSink {
        fn push_batch(&mut self, _: OwnedBatch) -> Result<(), EngineError> {
            Err(EngineError::OutOfMemory)
        }
    }

    let (exec, budget, n) = (
        ThreadPoolExecutor::new(4),
        BudgetPool::new(usize::MAX, None),
        5_000usize,
    );
    let l_keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
    let l_ord: Vec<i64> = (0..n as i64).collect();
    let lb = vec![batch_of(
        vec![col_i64(l_keys.clone()), col_i64(l_ord.clone())],
        n,
    )];
    let rb = vec![batch_of(
        vec![
            col_i64(l_keys.clone()),
            col_i64((0..n as i64).map(|i| i - 1).collect()),
            col_i64((0..n as i64).map(|i| i + 1).collect()),
        ],
        n,
    )];

    // Parallel range join (Inner + mid-run cancel + sink error).
    let (rspec, range) = (
        JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
        between_spec(1, 1, 2),
    );
    assert_eq!(
        total_rows(
            &run_range_with(
                &lb,
                &I2,
                &rb,
                &I3,
                &rspec,
                range,
                &budget,
                42,
                &exec,
                &NeverCancel
            )
            .unwrap()
        ),
        n
    );
    assert!(matches!(
        run_range_with(
            &lb,
            &I2,
            &rb,
            &I3,
            &rspec,
            range,
            &budget,
            42,
            &exec,
            &CancelAfterN::new(6)
        ),
        Err(EngineError::Cancelled)
    ));
    assert!(matches!(
        execute_range_merge_join(
            &lb,
            &I2,
            &rb,
            &I3,
            &rspec,
            range,
            &budget,
            42,
            &exec,
            &NeverCancel,
            &mut FailingSink
        ),
        Err(EngineError::OutOfMemory)
    ));

    // Parallel ASOF Tier 16 (Exact32), Tier 24 (Exact64), Tier 32 (Decimal128), and tiny-probe.
    let eq32: Vec<i32> = (0..n as i32).map(|i| i % 64).collect();
    let aspec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);
    let s16 = [LogicalType::Int32, LogicalType::Int64];
    let lb16 = vec![batch_of(
        vec![col_i32(eq32.clone()), col_i64(l_ord.clone())],
        n,
    )];
    let rb16 = vec![batch_of(vec![col_i32(eq32), col_i64(l_ord.clone())], n)];
    assert_eq!(
        total_rows(
            &run_asof_with(
                &lb16,
                &s16,
                &rb16,
                &s16,
                &aspec,
                &budget,
                7,
                &exec,
                &NeverCancel
            )
            .unwrap()
            .0
        ),
        n
    );
    assert_eq!(
        total_rows(
            &run_asof_with(&lb, &I2, &rb, &I3, &aspec, &budget, 7, &exec, &NeverCancel)
                .unwrap()
                .0
        ),
        n
    );

    let dec_ty = LogicalType::Decimal {
        precision: 24,
        scale: 2,
    };
    let dec_col = || {
        ColumnVector::new(
            dec_ty.clone(),
            ColumnData::FlatI128((0..n as i128).collect()),
        )
    };
    let s32 = [LogicalType::Int64, dec_ty.clone()];
    let lb32 = vec![batch_of(vec![col_i64(l_keys.clone()), dec_col()], n)];
    let rb32 = vec![batch_of(vec![col_i64(l_keys), dec_col()], n)];
    assert_eq!(
        total_rows(
            &run_asof_with(
                &lb32,
                &s32,
                &rb32,
                &s32,
                &aspec,
                &budget,
                7,
                &exec,
                &NeverCancel
            )
            .unwrap()
            .0
        ),
        n
    );

    let lb_tiny = vec![batch_of(
        vec![col_i64((0..16).map(|i| i * 300).collect())],
        16,
    )];
    let rb_big = vec![batch_of(vec![col_i64(l_ord)], n)];
    assert_eq!(
        total_rows(
            &run_asof_with(
                &lb_tiny,
                &I1,
                &rb_big,
                &I1,
                &asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None),
                &budget,
                7,
                &exec,
                &NeverCancel
            )
            .unwrap()
            .0
        ),
        16
    );
}

#[test]
fn exact_float_tolerance_mixed_int_float_and_int_tol_on_float_above_2p53() {
    let (two53, two53_f, two54_f) = (1i64 << 53, (1i64 << 53) as f64, (1i64 << 54) as f64);
    let (two127_f, two128_f) = (
        f64::from_bits(0x47E0_0000_0000_0000),
        f64::from_bits(0x47F0_0000_0000_0000),
    );
    let tol_int = (1i128 << 54) + 3;
    let base_f = (5u64 << 54) as f64;
    let dec_p10 = ScalarValue::Decimal128 {
        value: (1i128 << 53) + 1,
        precision: 20,
        scale: -1,
    };

    for (a, b, tol, exp) in [
        (sv_f(two53_f + 2.0), sv_i(two53 + 1), tol_f(0.5), false),
        (sv_f(two53_f + 2.0), sv_i(two53 + 1), tol_f(1.0), true),
        (sv_i(two53 + 1), sv_f(two53_f), tol_f(1.5), true),
        (sv_i(two53 + 1), sv_f(two53_f), tol_f(0.5), false),
        (sv_f(-0.3), sv_i(-1), tol_f(0.7), false),
        (sv_f(-1e-20), sv_i(-1), tol_f(1.0), true),
        (
            sv_f(-1e-20),
            sv_i(-1),
            tol_f(1.0 - f64::EPSILON / 2.0),
            false,
        ),
        (sv_f(two127_f), sv_i128(i128::MAX), tol_f(0.5), false),
        (sv_f(two127_f), sv_i128(i128::MAX), tol_f(1.0), true),
        (sv_i128(i128::MAX), sv_f(-0.5), tol_f(two127_f), true),
        (sv_i128(i128::MAX), sv_f(-1.5), tol_f(two127_f), false),
        (
            sv_f(two128_f),
            sv_i128(i128::MIN),
            tol_f(two128_f + two127_f),
            true,
        ),
        (sv_f(two54_f + 4.0), sv_f(0.0), tol_i(tol_int), false),
        (sv_f(two54_f + 4.0), sv_f(1.0), tol_i(tol_int), true),
        (sv_f(two53_f + 2.0), sv_f(1.0), tol_i(1i128 << 53), false),
        (sv_f(base_f + 16.0), dec_p10.clone(), tol_i(5), false),
        (sv_f(base_f + 16.0), dec_p10.clone(), tol_i(6), true),
        (dec_p10.clone(), sv_f(base_f), tol_i(9), false),
        (dec_p10, sv_f(base_f), tol_i(10), true),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }

    let (dom_ff, stol_ff) = resolve_asof_key_domain(
        &LogicalType::Float64,
        &LogicalType::Float64,
        Some(tol_i(tol_int)),
    );
    assert_eq!(
        (dom_ff, stol_ff),
        (PhysicalKeyDomain::Float64, ScaledTolerance::Int(tol_int))
    );
    assert!(!within_tol_u64::<false>(
        encode_f64_non_nan(two54_f + 4.0).unwrap(),
        encode_f64_non_nan(0.0).unwrap(),
        stol_ff,
        dom_ff
    ));
    assert!(within_tol_u64::<false>(
        encode_f64_non_nan(two54_f + 4.0).unwrap(),
        encode_f64_non_nan(1.0).unwrap(),
        stol_ff,
        dom_ff
    ));

    let budget = BudgetPool::new(usize::MAX, None);
    let lb_fi = vec![batch_of(vec![col_f64(vec![two53_f + 2.0])], 1)];
    let rb_fi = vec![batch_of(vec![col_i64(vec![two53 + 1])], 1)];
    let lb_if = vec![batch_of(vec![col_i64(vec![two53 + 1])], 1)];
    let rb_if = vec![batch_of(vec![col_f64(vec![two53_f])], 1)];
    let lb_ff = vec![batch_of(vec![col_f64(vec![two54_f + 4.0])], 1)];
    let rb_ff = vec![batch_of(vec![col_f64(vec![0.0])], 1)];
    for (lb, lt, rb, rt, tol, seed, exp) in [
        (
            &lb_fi,
            LogicalType::Float64,
            &rb_fi,
            LogicalType::Int64,
            tol_f(0.5),
            1,
            ScalarValue::Null,
        ),
        (
            &lb_if,
            LogicalType::Int64,
            &rb_if,
            LogicalType::Float64,
            tol_f(1.5),
            2,
            sv_f(two53_f),
        ),
        (
            &lb_if,
            LogicalType::Int64,
            &rb_if,
            LogicalType::Float64,
            tol_f(0.5),
            2,
            ScalarValue::Null,
        ),
        (
            &lb_ff,
            LogicalType::Float64,
            &rb_ff,
            LogicalType::Float64,
            tol_i(tol_int),
            3,
            ScalarValue::Null,
        ),
    ] {
        let (out, _) = run_asof_collect(
            lb,
            &[lt],
            rb,
            &[rt],
            &asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, Some(tol)),
            &budget,
            seed,
        )
        .unwrap();
        assert_eq!(out[0].columns[1].slice_row_typed_scalar(0), exp);
    }
}

#[test]
fn decimal_diff_le_i128_sl_gt_sh_with_negative_sh() {
    let (p36, p38) = (10i128.pow(36), 10i128.pow(38));
    for (a, b, tol, exp) in [
        (dec38(10, -2), dec38(p36, 36), 999, true),
        (dec38(10, -2), dec38(p36, 36), 998, false),
        (dec38(10, -2), dec38(p36 - 1, 36), 999, false),
        (dec38(10, -2), dec38(p36 - 1, 36), 1000, true),
        (dec38(10, -2), dec38(-1, 36), 1000, false),
        (dec38(10, -2), dec38(-1, 36), 1001, true),
        (dec38(10, -2), dec38(p38, 38), 999, true),
        (dec38(10, -2), dec38(p38 - 1, 38), 999, false),
        (dec38(10, -2), dec38(-p38, 38), 1001, true),
        (dec38(10, -2), dec38(-p38, 38), 1000, false),
        (dec38(10, -2), dec38(-(p38 + 1), 38), 1001, false),
        (dec38(1, -40), dec38(1, 0), i128::MAX, false),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol_i(tol), false), exp);
    }
}

#[test]
fn range_join_bnl_fallbacks_null_eq_rle_splat_and_invalid_kinds() {
    let (r_between, unlim) = (between_spec(0, 0, 1), BudgetPool::new(usize::MAX, None));

    // 1. Disallowed JoinKinds rejected.
    let (one_l, one_r) = (
        vec![batch_of(vec![col_i64(vec![5])], 1)],
        vec![batch_of(vec![col_i64(vec![1]), col_i64(vec![10])], 1)],
    );
    for bad_kind in [
        JoinKind::Mark,
        JoinKind::Single,
        JoinKind::AsofInner,
        JoinKind::AsofLeft,
    ] {
        assert!(matches!(
            run_range_collect(
                &one_l,
                &I1,
                &one_r,
                &I2,
                &JoinSpec::new(bad_kind, vec![], vec![]),
                r_between,
                &unlim,
                1
            ),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    // 2. Tight-budget BNL fallback for primitive u64 (Between & Inequality) matches fast path.
    let lb_u64 = vec![
        batch_of(vec![col_i64(vec![1, 2, 1]), col_i64(vec![5, 15, 50])], 3),
        batch_of(vec![col_i64(vec![1, 2]), col_i64(vec![1000, 2000])], 2),
    ];
    let rb_u64 = vec![
        batch_of(
            vec![
                col_i64(vec![1, 2]),
                col_i64(vec![1, 10]),
                col_i64(vec![20, 20]),
            ],
            2,
        ),
        batch_of(
            vec![col_i64(vec![1]), col_i64(vec![900]), col_i64(vec![1100])],
            1,
        ),
    ];
    let tight_u64 = BudgetPool::new(arena_pair_bytes(&lb_u64, &rb_u64) + 1, None);
    let (spec_eq, range_eq, range_ineq) = (
        JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
        between_spec(1, 1, 2),
        ineq_spec(1, 1, AsofCmp::Ge),
    );
    let bnl_vals = collect_col_i64_sorted(
        run_range_collect(
            &lb_u64, &I2, &rb_u64, &I3, &spec_eq, range_eq, &tight_u64, 7,
        )
        .unwrap(),
        1,
    );
    let fast_vals = collect_col_i64_sorted(
        run_range_collect(&lb_u64, &I2, &rb_u64, &I3, &spec_eq, range_eq, &unlim, 7).unwrap(),
        1,
    );
    assert_eq!((bnl_vals.clone(), bnl_vals), (vec![5, 15, 1000], fast_vals));
    assert_eq!(
        collect_col_i64_sorted(
            run_range_collect(
                &lb_u64, &I2, &rb_u64, &I3, &spec_eq, range_ineq, &tight_u64, 7
            )
            .unwrap(),
            1
        ),
        collect_col_i64_sorted(
            run_range_collect(&lb_u64, &I2, &rb_u64, &I3, &spec_eq, range_ineq, &unlim, 7).unwrap(),
            1
        )
    );

    // 3. Generic BNL fallback + `execute_range_generic` with `has_eq && null_eq = [true]` on Utf8.
    let (l_eq_val, r_eq_val) = (bm_with_nulls(3, [0, 1]), bm_with_nulls(3, [0]));
    let null_u1 = || {
        ColumnVector::with_validity(
            LogicalType::Utf8,
            make_outline_utf8_col([""]).data,
            Some(ValidityBitmap::all_null(1)),
        )
    };
    let lb_gen = vec![batch_of(
        vec![
            col_i64_val(vec![0, 0, 1], l_eq_val),
            make_outline_utf8_col(["b", "z", "m"]),
        ],
        3,
    )];
    let rb_gen = vec![
        batch_of(vec![col_i64(vec![9]), null_u1(), null_u1()], 1),
        batch_of(
            vec![
                col_i64_val(vec![0, 1, 2], r_eq_val),
                make_outline_utf8_col(["a", "k", "a"]),
                make_outline_utf8_col(["c", "n", "z"]),
            ],
            3,
        ),
    ];
    let mut spec_null_eq = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    spec_null_eq.null_eq = vec![true];
    let (gen_ls, gen_rs) = (
        [LogicalType::Int64, LogicalType::Utf8],
        [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8],
    );
    let collect_utf8 = |batches: Vec<OwnedBatch>| -> Vec<String> {
        let mut v: Vec<String> = batches
            .into_iter()
            .flat_map(|b| {
                (0..b.len()).map(move |i| match b.columns[1].slice_row_typed_scalar(i) {
                    ScalarValue::Utf8(s) => s,
                    other => panic!("unexpected {other:?}"),
                })
            })
            .collect();
        v.sort();
        v
    };
    let tight_gen = BudgetPool::new(arena_pair_bytes(&lb_gen, &rb_gen) + 1, None);
    let gen_vals = collect_utf8(
        run_range_collect(
            &lb_gen,
            &gen_ls,
            &rb_gen,
            &gen_rs,
            &spec_null_eq,
            range_eq,
            &unlim,
            9,
        )
        .unwrap(),
    );
    assert_eq!(gen_vals, vec!["b", "m"]);
    assert_eq!(
        collect_utf8(
            run_range_collect(
                &lb_gen,
                &gen_ls,
                &rb_gen,
                &gen_rs,
                &spec_null_eq,
                range_eq,
                &tight_gen,
                9
            )
            .unwrap()
        ),
        gen_vals
    );
    assert_eq!(
        collect_utf8(
            run_range_collect(
                &lb_gen,
                &gen_ls,
                &rb_gen,
                &gen_rs,
                &spec_null_eq,
                range_ineq,
                &tight_gen,
                9
            )
            .unwrap()
        ),
        vec!["b", "m", "z"]
    );

    // 4. RangeOutputEmitter `>= 2,048`-row RLE splat path (fixed-right Between & fixed-left Inequality).
    let (n_big, long_payload) = (BATCH_SIZE + 52, "rle_splat_out_of_line_payload_0123456789");
    let spec_full = JoinSpec::new(JoinKind::Full, vec![], vec![]);
    let lb_splat = vec![batch_of(
        vec![col_i64(
            (1..=n_big as i64).chain(core::iter::once(50_000)).collect(),
        )],
        n_big + 1,
    )];
    let rb_splat = vec![batch_of(
        vec![
            col_i64(vec![0, 90_000]),
            col_i64(vec![10_000, 95_000]),
            make_outline_utf8_col([long_payload, "unmatched_right_payload_0123456789"]),
        ],
        2,
    )];
    let fr = run_range_collect(
        &lb_splat,
        &I1,
        &rb_splat,
        &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        &spec_full,
        r_between,
        &unlim,
        13,
    )
    .unwrap();
    assert!(fr.iter().any(|b| b.len() == BATCH_SIZE) && total_rows(&fr) == n_big + 2);
    assert_eq!(
        fr[0].columns[3].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Utf8(long_payload.into())
    );

    let lb_ineq = vec![batch_of(
        vec![
            col_i64(vec![10_000, -10]),
            make_outline_utf8_col([long_payload, "unmatched_left_payload_0123456789"]),
        ],
        2,
    )];
    let rb_ineq = vec![batch_of(
        vec![col_i64(
            (1..=n_big as i64).chain(core::iter::once(90_000)).collect(),
        )],
        n_big + 1,
    )];
    let r_ineq = ineq_spec(0, 0, AsofCmp::Ge);
    let fl = run_range_collect(
        &lb_ineq,
        &[LogicalType::Int64, LogicalType::Utf8],
        &rb_ineq,
        &I1,
        &spec_full,
        r_ineq,
        &unlim,
        15,
    )
    .unwrap();
    assert!(fl.iter().any(|b| b.len() == BATCH_SIZE) && total_rows(&fl) == n_big + 2);
    assert_eq!(
        fl[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Utf8(long_payload.into())
    );

    // 5. Per-chunk CancelToken in `finish_outer` across `> BATCH_SIZE` unmatched rows.
    let lb_unm = vec![batch_of(
        vec![col_i64((0..(2 * BATCH_SIZE + 5) as i64).collect())],
        2 * BATCH_SIZE + 5,
    )];
    assert!(matches!(
        run_range_with(
            &lb_unm,
            &I1,
            &[],
            &I1,
            &JoinSpec::new(JoinKind::Left, vec![], vec![]),
            r_ineq,
            &unlim,
            19,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));
}

#[test]
fn asof_spilled_tolerances_and_cross_scale_decimal64() {
    let f1 = [LogicalType::Float64];
    let run_sp = |lb: &[OwnedBatch],
                  ls: &[LogicalType],
                  rb: &[OwnedBatch],
                  rs: &[LogicalType],
                  tol: AsofTolerance,
                  seed: u64| {
        let (out, sp) = run_asof_collect(
            lb,
            ls,
            rb,
            rs,
            &asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, Some(tol)),
            &spill_pool_mb(16, 4),
            seed,
        )
        .unwrap();
        assert!(sp > 0);
        (0..out[0].len())
            .map(|r| out[0].columns[1].slice_row_typed_scalar(r))
            .collect::<Vec<_>>()
    };

    let (lb_i, rb_i) = (
        vec![batch_of(vec![col_i64(vec![10, 20, 30])], 3)],
        vec![batch_of(vec![col_i64(vec![4, 17, 29])], 3)],
    );
    assert_eq!(
        run_sp(&lb_i, &I1, &rb_i, &I1, tol_i(5), 3),
        vec![ScalarValue::Null, sv_i(17), sv_i(29)]
    );
    assert_eq!(
        run_sp(&lb_i, &I1, &rb_i, &I1, tol_f(2.5), 3),
        vec![ScalarValue::Null, ScalarValue::Null, sv_i(29)]
    );

    let two54_f = (1i64 << 54) as f64;
    let (lb_f, rb_f0, rb_f1, big_tol) = (
        vec![batch_of(vec![col_f64(vec![two54_f + 4.0])], 1)],
        vec![batch_of(vec![col_f64(vec![0.0])], 1)],
        vec![batch_of(vec![col_f64(vec![1.0])], 1)],
        tol_i((1i128 << 54) + 3),
    );
    assert_eq!(
        run_sp(&lb_f, &f1, &rb_f0, &f1, big_tol, 5),
        vec![ScalarValue::Null]
    );
    assert_eq!(run_sp(&lb_f, &f1, &rb_f1, &f1, big_tol, 5), vec![sv_f(1.0)]);

    let (l_ty, r_ty) = (
        LogicalType::Decimal {
            precision: 10,
            scale: 2,
        },
        LogicalType::Decimal {
            precision: 10,
            scale: 4,
        },
    );
    let lb_d = vec![batch_of(
        vec![ColumnVector::new(
            l_ty.clone(),
            ColumnData::FlatI64(vec![100, 500, 1000]),
        )],
        3,
    )];
    let rb_d = vec![batch_of(
        vec![ColumnVector::new(
            r_ty.clone(),
            ColumnData::FlatI64(vec![8_000, 42_000, 80_000]),
        )],
        3,
    )];
    let extract = |svs: Vec<ScalarValue>| -> Vec<Option<i128>> {
        svs.into_iter()
            .map(|s| match s {
                ScalarValue::Decimal128 { value, .. } => Some(value),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            })
            .collect()
    };
    assert_eq!(
        extract(run_sp(
            &lb_d,
            core::slice::from_ref(&l_ty),
            &rb_d,
            core::slice::from_ref(&r_ty),
            tol_i(1),
            7
        )),
        vec![Some(8_000), Some(42_000), None]
    );
    assert_eq!(
        extract(run_sp(
            &lb_d,
            core::slice::from_ref(&l_ty),
            &rb_d,
            core::slice::from_ref(&r_ty),
            tol_f(0.5),
            7
        )),
        vec![Some(8_000), None, None]
    );
}

#[test]
fn arena_gather_cache_heterogeneous_encodings_and_validities() {
    let gather_svs =
        |batches: &[OwnedBatch], schema: &[LogicalType], col: usize, refs: &[PackedRowRef]| {
            let arena = PinnedBatchArena::from_batches(batches).unwrap();
            let cache = ArenaGatherCache::new(&arena, schema);
            let g = gather_packed_column(&cache, col, &schema[col], refs, None).unwrap();
            (0..refs.len())
                .map(|i| g.slice_row_typed_scalar(i))
                .collect::<Vec<_>>()
        };

    // 1. Heterogeneous encodings: FlatI64 + Constant + Dictionary.
    let dict_bm = bm_with_nulls(2, [1]);
    let het = vec![
        batch_of(vec![col_i64(vec![10, 20, 30])], 3),
        batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::Constant {
                    value: sv_i(99),
                    len: 2,
                },
            )],
            2,
        ),
        batch_of(
            vec![mk_dict_col(
                LogicalType::Dict {
                    key_bits: 16,
                    value_type: Box::new(LogicalType::Int64),
                },
                DictKeys::U16(vec![0, 1]),
                Arc::new(col_i64_val(vec![777, 0], dict_bm)),
                None,
            )],
            2,
        ),
    ];
    let het_refs = [
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(0, 1),
        PackedRowRef::pack(1, 0),
        PackedRowRef::pack(2, 0),
        PackedRowRef::pack(2, 1),
        PackedRowRef::pack(0, 2),
    ];
    assert_eq!(
        gather_svs(&het, &I1, 0, &het_refs),
        vec![
            ScalarValue::Null,
            sv_i(20),
            sv_i(99),
            sv_i(777),
            ScalarValue::Null,
            sv_i(30)
        ]
    );

    // 2. Mismatched `logical_type` across FlatI64 batches falls back to General.
    let mis = vec![
        batch_of(vec![col_i64(vec![11, 22])], 2),
        batch_of(
            vec![ColumnVector::new(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Second,
                    tz_id: 0,
                },
                ColumnData::FlatI64(vec![33, 44]),
            )],
            2,
        ),
    ];
    assert_eq!(
        gather_svs(
            &mis,
            &[LogicalType::Variant],
            0,
            &[
                PackedRowRef::pack(0, 0),
                PackedRowRef::UNMATCHED,
                PackedRowRef::pack(1, 1)
            ]
        ),
        vec![
            sv_i(11),
            ScalarValue::Null,
            ts_sv(44_000_000, TimeUnit::Microsecond)
        ]
    );

    // 2b. `FlatI64` with `has_absent()` preserves Absent vs Null.
    let abs_val = bm_with_nulls(2, [1]);
    let mut abs_bm = ValidityBitmap::all_null(2);
    abs_bm.set_valid(1);
    let abs = vec![
        batch_of(vec![col_i64(vec![5, 6])], 2),
        batch_of(
            vec![ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![7, 0]),
                Some(abs_val),
                Some(Box::new(abs_bm)),
            )],
            2,
        ),
    ];
    assert_eq!(
        gather_svs(
            &abs,
            &I1,
            0,
            &[
                PackedRowRef::pack(0, 1),
                PackedRowRef::pack(1, 1),
                PackedRowRef::UNMATCHED
            ]
        ),
        vec![sv_i(6), ScalarValue::Absent, ScalarValue::Null]
    );

    // 3. Homogeneous FlatI64 & FlatF64 with validities and interleaved UNMATCHED/valid/null.
    let (bm_i, bm_f) = (bm_with_nulls(4, [1, 3]), bm_with_nulls(4, [0, 2]));
    let val_b = vec![
        batch_of(
            vec![col_i64(vec![100, 200, 300]), col_f64(vec![1.5, 2.5, 3.5])],
            3,
        ),
        batch_of(
            vec![
                col_i64_val(vec![400, -1, 600, -2], bm_i),
                ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![-9.0, 5.5, -8.0, 7.5]),
                    Some(bm_f),
                ),
            ],
            4,
        ),
    ];
    let refs = [
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(0, 0),
        PackedRowRef::pack(1, 1),
        PackedRowRef::pack(1, 0),
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(1, 2),
        PackedRowRef::pack(1, 3),
        PackedRowRef::pack(0, 2),
    ];
    let vs = [LogicalType::Int64, LogicalType::Float64];
    assert_eq!(
        gather_svs(&val_b, &vs, 0, &refs),
        vec![
            ScalarValue::Null,
            sv_i(100),
            ScalarValue::Null,
            sv_i(400),
            ScalarValue::Null,
            sv_i(600),
            ScalarValue::Null,
            sv_i(300)
        ]
    );
    assert_eq!(
        gather_svs(&val_b, &vs, 1, &refs),
        vec![
            ScalarValue::Null,
            sv_f(1.5),
            sv_f(5.5),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
            sv_f(7.5),
            sv_f(3.5)
        ]
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_range_merge_join_outer_semi_anti_hits_merge() {
    let (exec, budget, n) = (
        ThreadPoolExecutor::new(4),
        BudgetPool::new(usize::MAX, None),
        5_000usize,
    );
    let lb = vec![batch_of(
        vec![
            col_i64((0..n as i64).map(|i| i % 80).collect()),
            col_i64((0..n as i64).map(|i| i * 2).collect()),
        ],
        n,
    )];
    let rb = vec![batch_of(
        vec![
            col_i64(
                (0..n as i64)
                    .map(|i| if i % 5 == 0 { 80 + (i % 16) } else { i % 60 })
                    .collect(),
            ),
            col_i64((0..n as i64).map(|i| i * 2 - 2).collect()),
            col_i64((0..n as i64).map(|i| i * 2 + 2).collect()),
        ],
        n,
    )];
    let collect_rows = |batches: Vec<OwnedBatch>| -> Vec<Vec<Option<i64>>> {
        let mut rows: Vec<_> = batches
            .into_iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    (0..b.columns.len())
                        .map(|c| match b.columns[c].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => Some(v),
                            ScalarValue::Null => None,
                            other => panic!("unexpected {other:?}"),
                        })
                        .collect()
                })
            })
            .collect();
        rows.sort();
        rows
    };

    let (between, ineq) = (between_spec(1, 1, 2), ineq_spec(1, 1, AsofCmp::Ge));
    for kind in [
        JoinKind::Left,
        JoinKind::Right,
        JoinKind::Full,
        JoinKind::Semi,
        JoinKind::Anti,
    ] {
        let spec = JoinSpec::new(kind, vec![0], vec![0]);
        let seq = collect_rows(
            run_range_collect(&lb, &I2, &rb, &I3, &spec, between, &budget, 42).unwrap(),
        );
        let par = collect_rows(
            run_range_with(
                &lb,
                &I2,
                &rb,
                &I3,
                &spec,
                between,
                &budget,
                42,
                &exec,
                &NeverCancel,
            )
            .unwrap(),
        );
        assert_eq!(par, seq, "parallel mismatch on Between {kind:?}");
        assert!(!par.is_empty());
    }

    let r_small = vec![batch_of(
        vec![
            col_i64((0..200i64).map(|i| i % 80).collect()),
            col_i64((0..200i64).map(|i| 4_000 + i * 20).collect()),
            col_i64((0..200i64).map(|i| 4_010 + i * 20).collect()),
        ],
        200,
    )];
    for kind in [JoinKind::Full, JoinKind::Anti] {
        let spec = JoinSpec::new(kind, vec![0], vec![0]);
        let seq = collect_rows(
            run_range_collect(&lb, &I2, &r_small, &I3, &spec, ineq, &budget, 19).unwrap(),
        );
        let par = collect_rows(
            run_range_with(
                &lb,
                &I2,
                &r_small,
                &I3,
                &spec,
                ineq,
                &budget,
                19,
                &exec,
                &NeverCancel,
            )
            .unwrap(),
        );
        assert_eq!(par, seq, "parallel mismatch on Inequality {kind:?}");
    }
}

#[test]
fn asof_per_chunk_and_ingest_cancellation_and_empty_right() {
    let budget = BudgetPool::new(usize::MAX, None);

    // 1. Per-chunk cancellation inside `MatchChunkEmitter::flush`.
    let n_big = 2 * BATCH_SIZE + 123;
    let lb_big = vec![batch_of(vec![col_i64((0..n_big as i64).collect())], n_big)];
    let rb_big = vec![batch_of(vec![col_i64((0..n_big as i64).collect())], n_big)];
    let spec_big = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut chunk_sink = CancelAfterSink::counting(1, flag);
    let err = super::super::asof_merge_join_batches_into_sink(
        &lb_big,
        &I1,
        &rb_big,
        &I1,
        &spec_big,
        &budget,
        7,
        &InlineExecutor,
        &cancel_tok,
        &mut chunk_sink,
    );
    assert!(matches!(err, Err(EngineError::Cancelled)) && chunk_sink.chunks == 1);

    // 2. Per-batch cancel inside `ingest_side` across Tier 16, Tier 24, Tier 32.
    let spec16 = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);
    let dec38_ty = LogicalType::Decimal {
        precision: 38,
        scale: 4,
    };
    let b16: Vec<_> = (0..6)
        .map(|b| {
            batch_of(
                vec![
                    col_i32(vec![b, b + 1]),
                    col_i64(vec![i64::from(b * 10), i64::from(b * 10 + 5)]),
                ],
                2,
            )
        })
        .collect();
    let b24: Vec<_> = (0..6)
        .map(|b| {
            batch_of(
                vec![col_i64(vec![b, b + 1]), col_i64(vec![b * 10, b * 10 + 5])],
                2,
            )
        })
        .collect();
    let b32: Vec<_> = (0..6i128)
        .map(|b| {
            batch_of(
                vec![
                    col_i64(vec![b as i64, (b + 1) as i64]),
                    ColumnVector::new(
                        dec38_ty.clone(),
                        ColumnData::FlatI128(vec![b * 10_000, b * 10_000 + 5_000]),
                    ),
                ],
                2,
            )
        })
        .collect();
    for (bs, schema) in [
        (&b16, [LogicalType::Int32, LogicalType::Int64]),
        (&b24, I2),
        (&b32, [LogicalType::Int64, dec38_ty]),
    ] {
        assert!(matches!(
            run_asof_with(
                bs,
                &schema,
                bs,
                &schema,
                &spec16,
                &budget,
                1,
                &InlineExecutor,
                &CancelAfterN::new(3)
            ),
            Err(EngineError::Cancelled)
        ));
    }

    // 3. Per-batch cancel inside `execute_range_bnl_zoned_u64` during right zone-map scan.
    let lb_bnl = vec![batch_of(vec![col_i64(vec![10, 20])], 2)];
    let rb_bnl: Vec<_> = (0..8i64)
        .map(|b| batch_of(vec![col_i64(vec![b * 5]), col_i64(vec![b * 5 + 10])], 1))
        .collect();
    let tight_bnl = BudgetPool::new(arena_pair_bytes(&lb_bnl, &rb_bnl) + 1, None);
    assert!(matches!(
        run_range_with(
            &lb_bnl,
            &I1,
            &rb_bnl,
            &I2,
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            between_spec(0, 0, 1),
            &tight_bnl,
            1,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));

    // 4. Empty-right early exit for `AsofInner` while still surfacing `spec.residual` errors.
    let tiny = BudgetPool::new(1, None);
    let (out_empty, sp) = run_asof_collect(&lb_big, &I1, &[], &I1, &spec_big, &tiny, 7).unwrap();
    assert_eq!((sp, out_empty.is_empty()), (0, true));

    let mut bad_ra = ExprArena::new();
    let bad_rid = bad_ra.col(ColId(99));
    let mut spec_bad =
        JoinSpec::new(JoinKind::AsofInner, vec![], vec![]).with_residual_arena(bad_ra, bad_rid);
    spec_bad.asof = spec_big.asof;
    assert!(run_asof_collect(&lb_big, &I1, &[], &I1, &spec_bad, &tiny, 7).is_err());
}

#[cfg(feature = "std")]
#[test]
fn parallel_asof_drain_pairs_per_chunk_cancellation() {
    let (exec, budget, n) = (
        ThreadPoolExecutor::new(4),
        BudgetPool::new(usize::MAX, None),
        5_000usize,
    );
    let (keys, ord): (Vec<i64>, Vec<i64>) = (
        (0..n as i64).map(|i| i % 64).collect(),
        (0..n as i64).collect(),
    );
    let (lb, rb) = (
        vec![batch_of(
            vec![col_i64(keys.clone()), col_i64(ord.clone())],
            n,
        )],
        vec![batch_of(vec![col_i64(keys), col_i64(ord)], n)],
    );
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut sink = CancelAfterSink::counting(1, flag);
    let err = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &budget,
        11,
        &exec,
        &cancel_tok,
        &mut sink,
    );
    assert!(matches!(err, Err(EngineError::Cancelled)) && sink.chunks == 1);
}

#[test]
fn within_scalar_tolerance_decimal_f64_overflow_and_zero_float() {
    let (p38, half38) = (10i128.pow(38), 5 * 10i128.pow(37));
    let (lo_half, lo_almost_one, hi_over_one) =
        (dec38(half38, 38), dec38(p38 - 1, 38), dec38(p38 + 1, 38));
    let (two127, two128) = (
        f64::from_bits(0x47E0_0000_0000_0000),
        f64::from_bits(0x47F0_0000_0000_0000),
    );
    let (neg_2m60, neg_2m150) = (-libm::ldexp(1.0, -60), -libm::ldexp(1.0, -150));
    let (q_under, neg_mag_f) = (
        -(1i128 << 76) - 1,
        -(((1u128 << 127) + (1u128 << 76)) as f64),
    );

    for (a, b, tol, exp) in [
        (sv_f(10.5), lo_half.clone(), tol_i(10), true),
        (
            sv_f(10.5 + f64::EPSILON * 16.0),
            lo_half.clone(),
            tol_i(10),
            false,
        ),
        (sv_f(10.0), lo_half.clone(), tol_i(10), true),
        (sv_f(11.0), lo_half, tol_i(10), false),
        (sv_f(3.0), lo_almost_one.clone(), tol_i(2), false),
        (
            sv_f(3.0 - f64::EPSILON * 2.0),
            lo_almost_one,
            tol_i(2),
            true,
        ),
        (sv_f(two127), dec38(p38 + 5, 38), tol_i(i128::MAX), true),
        (sv_f(two128), dec38(p38 + 5, 38), tol_i(i128::MAX), false),
        (hi_over_one.clone(), sv_f(-1.0), tol_i(2), false),
        (hi_over_one, sv_f(-1.0 + f64::EPSILON), tol_i(2), true),
        (dec38(p38 - 1, 38), sv_f(-1.0), tol_i(2), true),
        (
            dec38(p38 - 1, 38),
            sv_f(-1.0 - f64::EPSILON),
            tol_i(2),
            false,
        ),
        (dec38(i128::MAX, 38), sv_f(-0.25), tol_i(2), true),
        (dec38(i128::MAX, 38), sv_f(-0.30), tol_i(2), false),
        (dec38(p38 + half38, 38), sv_f(-0.5), tol_i(2), true),
        (
            dec38(p38 + half38, 38),
            sv_f(-0.5 - f64::EPSILON),
            tol_i(2),
            false,
        ),
        (sv_f(1.0 - f64::EPSILON), dec38(-1, 39), tol_i(1), true),
        (sv_f(1.0), dec38(-1, 39), tol_i(1), false),
        (dec38(1, 39), sv_f(-1.0 + f64::EPSILON), tol_i(1), true),
        (dec38(1, 39), sv_f(-1.0), tol_i(1), false),
        (dec38(-1, 39), sv_f(-1.0), tol_i(1), true),
        (dec38(-1, 39), sv_f(-1.0 - f64::EPSILON), tol_i(1), false),
        (sv_f(neg_2m60), dec38(-1, 38), tol_i(0), true),
        (sv_f(neg_2m150), dec38(-1, 38), tol_i(0), false),
        (
            dec38(q_under * 10, 1),
            sv_f(neg_mag_f),
            tol_i(i128::MAX),
            true,
        ),
        (
            dec38(q_under * 10 + 1, 1),
            sv_f(neg_mag_f),
            tol_i(i128::MAX),
            false,
        ),
        (sv_f(1.0), dec38(p38 - 1, 38), tol_f(0.0), false),
        (dec38(p38 - 1, 38), sv_f(1.0), tol_f(0.0), true),
        (dec38(p38 + 1, 38), sv_f(1.0), tol_f(0.0), false),
        (sv_f(1.0), dec38(p38, 38), tol_f(0.0), true),
        (sv_f(f64::NAN), dec38(0, 0), tol_f(0.0), false),
        (dec38(1, 38), dec38(-1, -1), tol_f(10.0), false),
        (dec38(0, 38), dec38(-1, -1), tol_f(10.0), true),
        (
            dec38(1, 38),
            dec38(-1, -1),
            tol_f(10.0 + f64::EPSILON * 16.0),
            true,
        ),
        (dec38(half38, 38), dec38(-1, -1), tol_f(10.5), true),
        (dec38(half38 + 1, 38), dec38(-1, -1), tol_f(10.5), false),
        (dec38(1, -1), dec38(-1, 38), tol_f(10.0), false),
        (dec38(1, -1), dec38(1, 38), tol_f(10.0), true),
        (dec38(1, -1), dec38(1, 38), tol_f(9.5), false),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }
}

#[test]
fn within_scalar_tolerance_exact_decimal_f64_and_twodiff_boundaries() {
    let (two54_i, two54_f) = (1i128 << 54, (1i128 << 54) as f64);
    let (two127_f, two128_f) = (
        f64::from_bits(0x47E0_0000_0000_0000),
        f64::from_bits(0x47F0_0000_0000_0000),
    );
    let hi_neg1 = ((1u128 << 127) as f64) * 10.0;
    let (p38, p36, min_sub) = (10i128.pow(38), 10i128.pow(36), f64::from_bits(1));

    for (a, b, tol, exp) in [
        (sv_f(two54_f), dec38(two54_i - 1, 0), tol_f(0.5), false),
        (sv_f(two54_f), dec38(two54_i - 1, 0), tol_f(1.0), true),
        (dec38(two54_i + 1, 0), sv_f(two54_f), tol_f(0.5), false),
        (dec38(two54_i + 1, 0), sv_f(two54_f), tol_f(1.0), true),
        (sv_f(two128_f), dec38(i128::MAX, 0), tol_f(two127_f), false),
        (sv_f(hi_neg1), dec38(i128::MAX, -1), tol_i(5), false),
        (sv_f(hi_neg1), dec38(i128::MAX, -1), tol_i(9), false),
        (sv_f(hi_neg1), dec38(i128::MAX, -1), tol_i(10), true),
        (dec38(p38, -1), sv_f((p38 as f64) * 10.0), tol_i(1), false),
        (dec38(i128::MAX, 0), dec38(-11, 1), tol_f(two127_f), false),
        (
            dec38(125 * p36 + 1, 39),
            dec38(-p38, 38),
            tol_f(1.125),
            false,
        ),
        (
            dec38(125 * p36 - 1, 39),
            dec38(-p38, 38),
            tol_f(1.125),
            true,
        ),
        (
            dec38(i128::MAX, 1),
            dec38(-(1i128 << 74), 1),
            tol_f(((1u128 << 127) as f64) / 10.0),
            false,
        ),
        (
            dec38(i128::MAX, -1),
            dec38(-(1i128 << 74), -1),
            tol_f(((1u128 << 127) as f64) * 10.0),
            false,
        ),
        (sv_f(f64::MAX), dec38(1, 127), tol_f(min_sub), false),
        (sv_f(f64::MAX), dec38(1, 127), tol_f(f64::MAX), true),
        (sv_f(f64::MAX), dec38(-1, 127), tol_f(f64::MAX), false),
        (
            dec38(i128::MAX, -128),
            dec38(i128::MIN, 127),
            tol_f(min_sub),
            false,
        ),
        (
            dec38(i128::MAX, -128),
            dec38(i128::MIN, 127),
            tol_f(f64::MAX),
            true,
        ),
        (sv_f(min_sub), dec38(-1, 127), tol_f(min_sub), false),
        (sv_f(min_sub), dec38(1, 127), tol_f(min_sub), true),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }

    let two53_f = (1i64 << 53) as f64;
    for (h, l, tol, exp) in [
        (two53_f + 2.0, 1.0, two53_f, false),
        (two53_f + 2.0, 2.0, two53_f, true),
        (1.0 + f64::EPSILON, f64::EPSILON / 2.0, 1.0, false),
        (1.0 + f64::EPSILON, f64::EPSILON, 1.0, true),
        (f64::MAX, -min_sub, f64::MAX, false),
        (f64::MAX, min_sub, f64::MAX, true),
        (f64::MAX, -f64::MAX, f64::MAX, false),
    ] {
        assert_eq!(
            within_scalar_tolerance(&sv_f(h), &sv_f(l), tol_f(tol), false),
            exp
        );
        let (he, le) = (
            encode_f64_non_nan(h).unwrap(),
            encode_f64_non_nan(l).unwrap(),
        );
        assert_eq!(
            within_tol_u64::<false>(
                he,
                le,
                ScaledTolerance::Float(tol),
                PhysicalKeyDomain::Float64
            ),
            exp
        );
        assert_eq!(
            within_tol_u64::<true>(
                !le,
                !he,
                ScaledTolerance::Float(tol),
                PhysicalKeyDomain::Float64
            ),
            exp
        );
    }
}

#[test]
fn asof_generic_variant_date32_tolerance_uses_days_not_nanos() {
    let (budget, schema) = (BudgetPool::new(usize::MAX, None), [LogicalType::Variant]);
    let lb = vec![batch_of(vec![variant_col_from_scalars(&[sv_d(12)])], 1)];
    let rb = vec![batch_of(vec![variant_col_from_scalars(&[sv_d(10)])], 1)];
    let lb_mix = vec![batch_of(
        vec![variant_col_from_scalars(&[ts_sv(
            10 * (NANOS_PER_DAY as i64) + 500,
            TimeUnit::Nanosecond,
        )])],
        1,
    )];
    for (l, tol, exp) in [
        (&lb, 2, 1),
        (&lb, 1, 0),
        (&lb_mix, 1000, 1),
        (&lb_mix, 100, 0),
    ] {
        let (out, _) = run_asof_collect(
            l,
            &schema,
            &rb,
            &schema,
            &asof_spec(
                JoinKind::AsofInner,
                false,
                0,
                0,
                AsofCmp::Ge,
                Some(tol_i(tol)),
            ),
            &budget,
            1,
        )
        .unwrap();
        assert_eq!(total_rows(&out), exp);
    }
}

#[test]
fn zero_match_inner_sweep_cancellation() {
    let (budget, n) = (BudgetPool::new(usize::MAX, None), 3_000usize);
    let (inner, ineq) = (
        JoinSpec::new(JoinKind::Inner, vec![], vec![]),
        ineq_spec(0, 0, AsofCmp::Ge),
    );
    let check_range =
        |lb: &[OwnedBatch], ls: &[LogicalType], rb: &[OwnedBatch], rs: &[LogicalType]| {
            let probe = CancelAfterN::new(usize::MAX);
            assert!(
                run_range_with(
                    lb,
                    ls,
                    rb,
                    rs,
                    &inner,
                    ineq,
                    &budget,
                    1,
                    &InlineExecutor,
                    &probe
                )
                .unwrap()
                .is_empty()
            );
            let polls = probe.calls.load(AtomicOrdering::Relaxed);
            assert!(polls >= 6);
            assert!(matches!(
                run_range_with(
                    lb,
                    ls,
                    rb,
                    rs,
                    &inner,
                    ineq,
                    &budget,
                    1,
                    &InlineExecutor,
                    &CancelAfterN::new(polls - 2)
                ),
                Err(EngineError::Cancelled)
            ));
        };

    let lb_u64 = vec![batch_of(vec![col_i64((0..n as i64).collect())], n)];
    let rb_u64 = vec![batch_of(
        vec![
            col_i64((10_000..10_000 + n as i64).collect()),
            col_i64((10_001..10_001 + n as i64).collect()),
        ],
        n,
    )];
    check_range(&lb_u64, &I1, &rb_u64, &I2);

    let lb_u = vec![batch_of(
        vec![make_outline_utf8_col((0..n).map(|i| format!("a_{i:05}")))],
        n,
    )];
    let rb_u = vec![batch_of(
        vec![make_outline_utf8_col((0..n).map(|i| format!("z_{i:05}")))],
        n,
    )];
    let u1 = [LogicalType::Utf8];
    check_range(&lb_u, &u1, &rb_u, &u1);

    let (asof_sp, probe) = (
        asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None),
        CancelAfterN::new(usize::MAX),
    );
    assert!(
        run_asof_with(
            &lb_u,
            &u1,
            &rb_u,
            &u1,
            &asof_sp,
            &budget,
            1,
            &InlineExecutor,
            &probe
        )
        .unwrap()
        .0
        .is_empty()
    );
    let polls = probe.calls.load(AtomicOrdering::Relaxed);
    assert!(polls >= 6);
    assert!(matches!(
        run_asof_with(
            &lb_u,
            &u1,
            &rb_u,
            &u1,
            &asof_sp,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(polls - 2)
        ),
        Err(EngineError::Cancelled)
    ));
}

#[test]
fn spilled_asof_inner_right_heap_advance_cancellation() {
    let lb = vec![batch_of(vec![col_i64(vec![10]), col_i64(vec![10_000])], 1)];
    let r_ord: Vec<i64> = (0..BATCH_SIZE as i64).collect();
    let rb = vec![
        batch_of(
            vec![col_i64(vec![1; BATCH_SIZE]), col_i64(r_ord.clone())],
            BATCH_SIZE,
        ),
        batch_of(
            vec![col_i64(vec![10; BATCH_SIZE]), col_i64(r_ord)],
            BATCH_SIZE,
        ),
    ];
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);

    let probe = CancelAfterN::new(usize::MAX);
    let (out, sp) = run_asof_with(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &spill_pool_mb(512, 4),
        1,
        &InlineExecutor,
        &probe,
    )
    .unwrap();
    assert!(sp > 0 && total_rows(&out) == 1);
    assert_eq!(
        out[0].columns[3].slice_row_typed_scalar(0),
        sv_i((BATCH_SIZE - 1) as i64)
    );
    let total_polls = probe.calls.load(AtomicOrdering::Relaxed);
    assert!(total_polls >= 12, "expected >= 12 polls, got {total_polls}");

    let cancel_mid = CancelAfterN::new(total_polls - 2);
    let mut cancel_sink = CollectBatchSink::new();
    let res = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &spill_pool_mb(512, 4),
        1,
        &InlineExecutor,
        &cancel_mid,
        &mut cancel_sink,
    );
    assert!(matches!(res, Err(EngineError::Cancelled)) && cancel_sink.into_batches().is_empty());
    assert_eq!(
        cancel_mid.calls.load(AtomicOrdering::Relaxed),
        total_polls - 1
    );
}

#[test]
fn range_merge_join_empty_side_validates_generic_variant_types() {
    let (budget, schema, range) = (
        BudgetPool::new(usize::MAX, None),
        [LogicalType::Variant],
        ineq_spec(0, 0, AsofCmp::Ge),
    );
    let bad = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Bool(true)])],
        1,
    )];
    let good = vec![batch_of(vec![variant_col_from_scalars(&[sv_i(5)])], 1)];
    assert!(matches!(
        run_range_collect(
            &bad,
            &schema,
            &[],
            &schema,
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            range,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    assert!(matches!(
        run_range_collect(
            &[],
            &schema,
            &bad,
            &schema,
            &JoinSpec::new(JoinKind::Right, vec![], vec![]),
            range,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    assert_eq!(
        total_rows(
            &run_range_collect(
                &[],
                &schema,
                &good,
                &schema,
                &JoinSpec::new(JoinKind::Right, vec![], vec![]),
                range,
                &budget,
                1
            )
            .unwrap()
        ),
        1
    );
}

#[test]
fn range_join_generic_utf8_sweep_tracks_heap_and_falls_back_to_bnl() {
    let (n, pad) = (48usize, "x".repeat(4096));
    let lb = vec![batch_of(
        vec![make_outline_utf8_col(
            (0..n).map(|i| format!("{pad}_{i:04}")),
        )],
        n,
    )];
    let rb = vec![batch_of(
        vec![
            make_outline_utf8_col((0..n).map(|i| {
                if i < 2 {
                    format!("{pad}_{i:04}")
                } else {
                    format!("z{pad}_{i:04}")
                }
            })),
            make_outline_utf8_col((0..n).map(|i| {
                if i < 2 {
                    format!("{pad}_{i:04}")
                } else {
                    format!("z{pad}_{:04}", i + 1)
                }
            })),
        ],
        n,
    )];
    let (ls, rs, spec, range) = (
        [LogicalType::Utf8],
        [LogicalType::Utf8, LogicalType::Utf8],
        JoinSpec::new(JoinKind::Inner, vec![], vec![]),
        between_spec(0, 0, 1),
    );
    let expected_rows = total_rows(
        &run_range_collect(
            &lb,
            &ls,
            &rb,
            &rs,
            &spec,
            range,
            &BudgetPool::new(usize::MAX, None),
            3,
        )
        .unwrap(),
    );
    assert_eq!(expected_rows, 2);

    let spine_est = n
        * (core::mem::size_of::<(PackedRowRef, ScalarValue)>()
            + core::mem::size_of::<(PackedRowRef, ScalarValue, Option<ScalarValue>)>());
    let mid_budget = BudgetPool::new(arena_pair_bytes(&lb, &rb) + spine_est + 65_536, None);
    assert_eq!(
        total_rows(&run_range_collect(&lb, &ls, &rb, &rs, &spec, range, &mid_budget, 3).unwrap()),
        expected_rows
    );
}

#[test]
fn encode_order_key_u64_decimal_flat_i32_and_zonemap_skips_inverted_between() {
    let dec_ty = LogicalType::Decimal {
        precision: 9,
        scale: 2,
    };
    let col = ColumnVector::new(dec_ty.clone(), ColumnData::FlatI32(vec![-125, 0, 4200]));
    assert_eq!(
        encode_order_key_u64(&col, 0, PhysicalKeyDomain::Decimal64 { scale: 2 }),
        Some(encode_i64(-125))
    );
    assert_eq!(
        encode_order_key_u64(&col, 2, PhysicalKeyDomain::Decimal64 { scale: 2 }),
        Some(encode_i64(4200))
    );
    assert_eq!(
        encode_order_key_u64(&col, 2, PhysicalKeyDomain::Decimal64 { scale: 4 }),
        Some(encode_i64(420_000))
    );
    let col_i64_dec = ColumnVector::new(dec_ty, ColumnData::FlatI64(vec![-125, 0, 4200]));
    for row in 0..3 {
        assert_eq!(encode_eq64(&col, row), encode_eq64(&col_i64_dec, row));
    }

    let (lb, rb) = (
        vec![batch_of(vec![col_i64(vec![5, 10, 15])], 3)],
        vec![batch_of(
            vec![col_i64(vec![20, 10]), col_i64(vec![1, 10])],
            2,
        )],
    );
    let tight = BudgetPool::new(arena_pair_bytes(&lb, &rb) + 1, None);
    let range = RangeJoinSpec::Between {
        left_col: 0,
        right_lo: 0,
        right_hi: 1,
        lo_inclusive: true,
        hi_inclusive: false,
    };
    assert!(
        run_range_collect(
            &lb,
            &I1,
            &rb,
            &I2,
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            range,
            &tight,
            1
        )
        .unwrap()
        .is_empty()
    );
}

#[test]
fn asof_tiny_probe_succeeds_in_memory_under_tight_budget() {
    let (l_rows, r_rows) = (16usize, 4 * BATCH_SIZE);
    let lb = vec![batch_of(
        vec![
            col_i64((0..l_rows as i64).map(|i| i % 4).collect()),
            col_i64((0..l_rows as i64).map(|i| 500 + i * 250).collect()),
        ],
        l_rows,
    )];
    let rb = chunked_batches(r_rows, |s, e| {
        batch_of(
            vec![
                col_i64((s as i64..e as i64).map(|i| i % 4).collect()),
                col_i64((s as i64..e as i64).collect()),
            ],
            e - s,
        )
    });
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);

    let (expected, expected_sp) = run_asof_collect(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &BudgetPool::new(usize::MAX, None),
        7,
    )
    .unwrap();
    assert_eq!((expected_sp, total_rows(&expected)), (0, l_rows));

    let base_bytes = arena_pair_bytes(&lb, &rb);
    let tight_limit = base_bytes + 8_192;
    assert!(tight_limit < base_bytes + r_rows * 24);

    let (out_no_sp, sp_none) = run_asof_collect(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &BudgetPool::new(tight_limit, None),
        7,
    )
    .unwrap();
    assert_eq!((sp_none, total_rows(&out_no_sp)), (0, l_rows));
    for col in 0..4 {
        assert_eq!(
            col_scalars(&out_no_sp[..1], col),
            col_scalars(&expected[..1], col)
        );
    }

    let (out_with_sp, sp_bytes) =
        run_asof_collect(&lb, &I2, &rb, &I2, &spec, &spill_pool_mb(tight_limit, 8), 7).unwrap();
    assert_eq!((sp_bytes, total_rows(&out_with_sp)), (0, l_rows));

    let under = base_bytes / 2;
    assert!(matches!(
        run_asof_collect(&lb, &I2, &rb, &I2, &spec, &BudgetPool::new(under, None), 7),
        Err(EngineError::OutOfMemory)
    ));
    let (out_sp, sp_fb) =
        run_asof_collect(&lb, &I2, &rb, &I2, &spec, &spill_pool_mb(under, 8), 7).unwrap();
    assert!(sp_fb > 0);
    let quads = |bs: &[OwnedBatch]| -> Vec<[i64; 4]> {
        let mut r: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |i| {
                    core::array::from_fn(|c| match b.columns[c].slice_row_typed_scalar(i) {
                        ScalarValue::Int64(v) => v,
                        other => panic!("col {c}: {other:?}"),
                    })
                })
            })
            .collect();
        r.sort_unstable();
        r
    };
    assert_eq!(quads(&out_sp), quads(&expected));
}

#[test]
fn asof_empty_left_validates_non_empty_right_variant_keys() {
    let (budget, var_s) = (BudgetPool::new(usize::MAX, None), [LogicalType::Variant]);
    let plain = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let with_tol = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(tol_i(5)),
    );
    let var_b =
        |vals: &[ScalarValue]| vec![batch_of(vec![variant_col_from_scalars(vals)], vals.len())];

    let bad_bool = var_b(&[ScalarValue::Bool(true)]);
    let utf8_r = var_b(&[ScalarValue::Utf8("alpha".into())]);
    let mixed_cat = var_b(&[sv_i(1), ScalarValue::Utf8("a".into())]);
    let mixed_tz = var_b(&[
        ts_sv(10, TimeUnit::Nanosecond),
        ScalarValue::Timestamp64 {
            ticks: 20,
            tz_id: 1,
            unit: TimeUnit::Nanosecond,
        },
    ]);
    let left_plain = asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None);
    for (ls, rb, spec) in [
        (&var_s[..], &bad_bool, &plain),
        (&var_s[..], &bad_bool, &left_plain),
        (&var_s[..], &utf8_r, &with_tol),
        (&var_s[..], &mixed_cat, &plain),
        (&var_s[..], &mixed_tz, &plain),
        (&I1[..], &utf8_r, &plain),
    ] {
        assert!(matches!(
            run_asof_collect(&[], ls, rb, &var_s, spec, &budget, 1),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    let good = var_b(&[sv_i(10), sv_i(20)]);
    let (out_ok, sp_ok) =
        run_asof_collect(&[], &var_s, &good, &var_s, &with_tol, &budget, 1).unwrap();
    assert_eq!((sp_ok, out_ok.is_empty()), (0, true));
}

#[test]
fn asof_spilled_enforces_budget_on_right_strings_and_left_nested_columns() {
    let (n, keys) = (200usize, (0..200i64).collect::<Vec<_>>());
    let big_strs = make_payloads(n, |i| format!("{}_{i:04}", "p".repeat(512)));
    let small_strs = make_payloads(n, |i| format!("tiny_val_{i:04}"));
    let spec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let plain = vec![batch_of(vec![col_i64(keys.clone())], n)];

    // 1. Right-side large Utf8 strings exceed BudgetPool.
    let rb_str = vec![batch_of(
        vec![col_i64(keys.clone()), make_outline_utf8_col(&big_strs)],
        n,
    )];
    assert!(matches!(
        run_asof_collect(
            &plain,
            &I1,
            &rb_str,
            &[LogicalType::Int64, LogicalType::Utf8],
            &spec,
            &spill_pool_mb(8_192, 8),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 2. Left-side `List(Utf8)` exceeding BudgetPool vs fitting inside budget.
    let list_ty = LogicalType::List(Box::new(LogicalType::Utf8));
    let mk_list = |strs: &[String]| {
        vec![batch_of(
            vec![
                col_i64(keys.clone()),
                ColumnVector::new(
                    list_ty.clone(),
                    ColumnData::List {
                        offsets: (0..=n as u32).collect(),
                        values: Box::new(make_outline_utf8_col(strs)),
                    },
                ),
            ],
            n,
        )]
    };
    assert!(matches!(
        run_asof_collect(
            &mk_list(&big_strs),
            &[LogicalType::Int64, list_ty.clone()],
            &plain,
            &I1,
            &spec,
            &spill_pool_mb(8_192, 8),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 3. Left-side `Struct([("s", Utf8)])` exceeding BudgetPool.
    let struct_ty = LogicalType::Struct(Arc::from([(Box::from("s"), LogicalType::Utf8)]));
    let lb_struct = vec![batch_of(
        vec![
            col_i64(keys.clone()),
            ColumnVector::new(
                struct_ty.clone(),
                ColumnData::Struct {
                    fields: vec![(Box::from("s"), make_outline_utf8_col(&big_strs))],
                    len: n,
                },
            ),
        ],
        n,
    )];
    assert!(matches!(
        run_asof_collect(
            &lb_struct,
            &[LogicalType::Int64, struct_ty],
            &plain,
            &I1,
            &spec,
            &spill_pool_mb(8_192, 8),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 4. Control: small `List(Utf8)` spills and succeeds.
    let (out_ok, sp_ok) = run_asof_collect(
        &mk_list(&small_strs),
        &[LogicalType::Int64, list_ty],
        &plain,
        &I1,
        &spec,
        &spill_pool_mb(8_192, 8),
        1,
    )
    .unwrap();
    assert!(sp_ok > 0 && total_rows(&out_ok) == n);
}

#[test]
fn spilled_asof_left_unmatched_multi_chunk_drain_and_cancellation() {
    let (extra, total_left) = (502usize, BATCH_SIZE + 502);
    let mut b0_ord = vec![0i64; BATCH_SIZE];
    (b0_ord[0], b0_ord[1]) = (10, 20);
    let mut b0_val = ValidityBitmap::all_null(BATCH_SIZE);
    b0_val.set_valid(0);
    b0_val.set_valid(1);
    let lb = vec![
        batch_of(
            vec![
                col_i64_val(b0_ord, b0_val),
                col_i64((0..BATCH_SIZE as i64).collect()),
            ],
            BATCH_SIZE,
        ),
        batch_of(
            vec![
                col_i64_val(vec![0; extra], ValidityBitmap::all_null(extra)),
                col_i64((BATCH_SIZE as i64..total_left as i64).collect()),
            ],
            extra,
        ),
    ];
    let rb = vec![batch_of(
        vec![col_i64(vec![10, 20]), col_i64(vec![100, 200])],
        2,
    )];
    let spec = asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None);

    let (out, sp) = run_asof_collect(&lb, &I2, &rb, &I2, &spec, &spill_pool_mb(512, 8), 1).unwrap();
    assert!(sp > 0 && out.len() == 3);
    assert_eq!(
        (out[0].len(), out[1].len(), out[2].len()),
        (BATCH_SIZE, extra - 2, 2)
    );
    for (i, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, i as u64);
    }
    let mut expected_id = 2i64;
    for b in &out[..2] {
        for r in 0..b.len() {
            assert_eq!(
                (
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[2].slice_row_typed_scalar(r),
                    b.columns[3].slice_row_typed_scalar(r)
                ),
                (sv_i(expected_id), ScalarValue::Null, ScalarValue::Null)
            );
            expected_id += 1;
        }
    }
    assert_eq!(
        (
            expected_id,
            out[2].columns[3].slice_row_typed_scalar(0),
            out[2].columns[3].slice_row_typed_scalar(1)
        ),
        (total_left as i64, sv_i(100), sv_i(200))
    );

    // Cancel immediately after first streamed disqualified chunk.
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut partial = CancelAfterSink::collecting(1, flag);
    let res = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &spill_pool_mb(512, 8),
        1,
        &InlineExecutor,
        &cancel_tok,
        &mut partial,
    );
    assert!(matches!(res, Err(EngineError::Cancelled)) && partial.batches.len() == 1);
    assert_eq!(
        (partial.batches[0].len(), partial.batches[0].seq().0),
        (BATCH_SIZE, 0)
    );

    // All-disqualified left avoids spilling right side.
    let all_null_lb = vec![
        batch_of(
            vec![
                col_i64_val(vec![0; BATCH_SIZE], ValidityBitmap::all_null(BATCH_SIZE)),
                col_i64((0..BATCH_SIZE as i64).collect()),
            ],
            BATCH_SIZE,
        ),
        lb[1].clone(),
    ];
    let (ad_out, ad_sp) = run_asof_collect(
        &all_null_lb,
        &I2,
        &rb,
        &I2,
        &spec,
        &spill_pool_mb(512, 8),
        1,
    )
    .unwrap();
    assert_eq!(
        (
            ad_sp,
            ad_out.len(),
            ad_out[0].len(),
            ad_out[1].len(),
            ad_out[0].seq().0,
            ad_out[1].seq().0
        ),
        (0, 2, BATCH_SIZE, extra, 0, 1)
    );

    // Mixed disqualified + qualified left against all-disqualified right.
    let all_null_rb = vec![batch_of(
        vec![
            col_i64_val(vec![0, 0], ValidityBitmap::all_null(2)),
            col_i64(vec![100, 200]),
        ],
        2,
    )];
    let (mr_out, mr_sp) = run_asof_collect(
        &lb,
        &I2,
        &all_null_rb,
        &I2,
        &spec,
        &spill_pool_mb(512, 8),
        1,
    )
    .unwrap();
    assert!(
        mr_sp > 0
            && mr_out.len() == 3
            && (mr_out[0].len(), mr_out[1].len(), mr_out[2].len()) == (BATCH_SIZE, extra - 2, 2)
    );
    for (i, b) in mr_out.iter().enumerate() {
        assert_eq!(b.seq().0, i as u64);
        for r in 0..b.len() {
            assert_eq!(
                (
                    b.columns[2].slice_row_typed_scalar(r),
                    b.columns[3].slice_row_typed_scalar(r)
                ),
                (ScalarValue::Null, ScalarValue::Null)
            );
        }
    }

    // Spilled `AsofInner` against all-disqualified right short-circuits immediately.
    let inner_pool = spill_pool_mb(512, 8);
    let (in_out, in_sp) = run_asof_collect(
        &lb,
        &I2,
        &all_null_rb,
        &I2,
        &asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None),
        &inner_pool,
        1,
    )
    .unwrap();
    assert!(in_out.is_empty() && in_sp > 0 && inner_pool.used() == 0);

    // Budget accounting enforced on streamed disqualified `Utf8` rows.
    struct DroppingCountSink {
        rows: usize,
        next_seq: u64,
    }
    impl BatchSink for DroppingCountSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            assert_eq!(batch.seq().0, self.next_seq);
            self.next_seq += 1;
            self.rows += batch.len();
            Ok(())
        }
    }
    let big_pay = make_payloads(BATCH_SIZE, |i| {
        format!("disq_stream_payload_{i:06}_{}", "x".repeat(20))
    });
    let lb_str: Vec<_> = (0..3usize)
        .map(|ci| {
            let (mut val, mut ord) = (ValidityBitmap::all_null(BATCH_SIZE), vec![0i64; BATCH_SIZE]);
            if ci == 2 {
                val.set_valid(0);
                ord[0] = 10;
            }
            batch_of(
                vec![col_i64_val(ord, val), make_outline_utf8_col(&big_pay)],
                BATCH_SIZE,
            )
        })
        .collect();
    let str_ls = [LogicalType::Int64, LogicalType::Utf8];
    let stream_limit = BATCH_SIZE * big_pay[0].len() + 32_768;
    let collect_pool = spill_pool_mb(stream_limit, 16);
    assert!(matches!(
        run_asof_collect(&lb_str, &str_ls, &rb, &I2, &spec, &collect_pool, 1),
        Err(EngineError::OutOfMemory)
    ));
    assert_eq!(collect_pool.used(), 0);

    let stream_pool = spill_pool_mb(stream_limit, 16);
    let mut drop_sink = DroppingCountSink {
        rows: 0,
        next_seq: 0,
    };
    let sp_stream = super::super::asof_merge_join_batches_into_sink(
        &lb_str,
        &str_ls,
        &rb,
        &I2,
        &spec,
        &stream_pool,
        1,
        &InlineExecutor,
        &NeverCancel,
        &mut drop_sink,
    )
    .unwrap();
    assert!(
        sp_stream > 0
            && drop_sink.rows == 3 * BATCH_SIZE
            && drop_sink.next_seq == 4
            && stream_pool.used() == 0
    );
}

#[test]
fn asof_empty_right_inner_validates_variant_in_o1_memory_and_respects_gate() {
    let inner_spec = |lc, tol| asof_spec(JoinKind::AsofInner, false, lc, 0, AsofCmp::Ge, tol);
    let tight_of = |lb: &[OwnedBatch]| BudgetPool::new(arena_bytes(lb) + 4_096, None);

    let lb_utf8 = chunked_batches(2 * BATCH_SIZE, |s, e| {
        batch_of(
            vec![make_outline_utf8_col(
                (0..e - s).map(|i| format!("k_{}_{i:04}", s / BATCH_SIZE)),
            )],
            e - s,
        )
    });
    let (out_u, sp_u) = run_asof_collect(
        &lb_utf8,
        &[LogicalType::Utf8],
        &[],
        &[LogicalType::Utf8],
        &inner_spec(0, None),
        &tight_of(&lb_utf8),
        1,
    )
    .unwrap();
    assert_eq!((sp_u, out_u.is_empty()), (0, true));

    let var_s = [LogicalType::Variant];
    let mk_var = |bad_last: bool| {
        chunked_batches(2 * BATCH_SIZE, |s, e| {
            let vals: Vec<_> = (s..e)
                .map(|g| {
                    if bad_last && g + 1 == 2 * BATCH_SIZE {
                        ScalarValue::Bool(true)
                    } else {
                        sv_i(g as i64)
                    }
                })
                .collect();
            batch_of(vec![variant_col_from_scalars(&vals)], e - s)
        })
    };
    let lb_ok = mk_var(false);
    let (out_v, sp_v) = run_asof_collect(
        &lb_ok,
        &var_s,
        &[],
        &var_s,
        &inner_spec(0, Some(tol_i(5))),
        &tight_of(&lb_ok),
        1,
    )
    .unwrap();
    assert_eq!((sp_v, out_v.is_empty()), (0, true));

    let lb_bad = mk_var(true);
    let lb_str = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Utf8(
            "alpha".into(),
        )])],
        1,
    )];
    for (lb, sp) in [
        (&lb_bad, inner_spec(0, None)),
        (&lb_str, inner_spec(0, Some(tol_i(5)))),
    ] {
        assert!(matches!(
            run_asof_collect(lb, &var_s, &[], &var_s, &sp, &tight_of(lb), 1),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    let (l_gs, lb_out, lb_kept, gspec) = (
        [LogicalType::Bool, LogicalType::Variant],
        gated_variant_batches(false),
        gated_variant_batches(true),
        gated_asof_spec(JoinKind::AsofInner),
    );
    assert!(matches!(
        run_asof_collect(
            &lb_out,
            &l_gs,
            &[],
            &var_s,
            &inner_spec(1, None),
            &tight_of(&lb_out),
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    let (out_g, sp_g) =
        run_asof_collect(&lb_out, &l_gs, &[], &var_s, &gspec, &tight_of(&lb_out), 1).unwrap();
    assert_eq!((sp_g, out_g.is_empty()), (0, true));
    assert!(matches!(
        run_asof_collect(&lb_kept, &l_gs, &[], &var_s, &gspec, &tight_of(&lb_kept), 1),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn asof_single_threaded_tiers_release_entries_before_string_emission() {
    let n = BATCH_SIZE;
    let payloads = make_payloads(n, |i| format!("payload_string_row_idx_{i:09}"));
    let str_bytes: usize = payloads.iter().map(String::len).sum();
    assert_eq!(str_bytes, n * 32);
    let rev: Vec<i64> = (0..n as i64).rev().collect();
    let (no_eq, with_eq) = (
        asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None),
        asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None),
    );

    // Tier 1 (`AsOfEntry16`), Tier 2 Exact64, Tier 2 Hashed Utf8, Tier 3 WideI128 (Date32 vs Ts).
    assert_tight_asof_tier(
        &[batch_of(
            vec![col_i64(rev.clone()), make_outline_utf8_col(&payloads)],
            n,
        )],
        &[LogicalType::Int64, LogicalType::Utf8],
        &[batch_of(vec![col_i64(rev.clone())], n)],
        &I1,
        &no_eq,
        16,
        3 * n,
        str_bytes,
        n,
    );
    let eq64: Vec<i64> = (0..n as i64).map(|i| i % 8).collect();
    assert_tight_asof_tier(
        &[batch_of(
            vec![
                col_i64(eq64.clone()),
                col_i64(rev.clone()),
                make_outline_utf8_col(&payloads),
            ],
            n,
        )],
        &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        &[batch_of(vec![col_i64(eq64), col_i64(rev.clone())], n)],
        &I2,
        &with_eq,
        24,
        3 * n,
        str_bytes,
        n,
    );
    let eq_strs = make_payloads(n, |i| format!("g{}", i % 8));
    assert_tight_asof_tier(
        &[batch_of(
            vec![
                make_outline_utf8_col(&eq_strs),
                col_i64(rev.clone()),
                make_outline_utf8_col(&payloads),
            ],
            n,
        )],
        &[LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8],
        &[batch_of(
            vec![make_outline_utf8_col(&eq_strs), col_i64(rev)],
            n,
        )],
        &[LogicalType::Utf8, LogicalType::Int64],
        &with_eq,
        24,
        3 * n,
        str_bytes,
        n,
    );
    let ts_ty = LogicalType::Timestamp64 {
        tz_id: 0,
        unit: TimeUnit::Nanosecond,
    };
    assert_tight_asof_tier(
        &[batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Date32,
                    ColumnData::FlatI32((0..n as i32).rev().collect()),
                ),
                make_outline_utf8_col(&payloads),
            ],
            n,
        )],
        &[LogicalType::Date32, LogicalType::Utf8],
        &[batch_of(
            vec![ColumnVector::new(
                ts_ty.clone(),
                ColumnData::FlatI64(
                    (0..n as i64)
                        .rev()
                        .map(|d| d * 86_400_000_000_000)
                        .collect(),
                ),
            )],
            n,
        )],
        &[ts_ty],
        &no_eq,
        32,
        3 * n,
        str_bytes,
        n,
    );

    // Multi-partition single-threaded Tier 1 (`Inner` and `AsofLeft` with `rp.is_empty()` + disqualified rows).
    let (m, s32_l, s32_r) = (
        4_200usize,
        [LogicalType::Int32, LogicalType::Int64, LogicalType::Utf8],
        [LogicalType::Int32, LogicalType::Int64],
    );
    let m_entries = m + m + m.div_ceil(16);
    {
        let (eq, ord, pay) = (
            (0..m as i32).map(|i| i % 64).collect::<Vec<_>>(),
            (0..m as i64).rev().collect::<Vec<_>>(),
            make_payloads(m, |i| format!("part_payload_row_{i:07}")),
        );
        let sb: usize = pay.iter().map(String::len).sum();
        assert_eq!(sb, m * 24);
        let lb = chunked_batches(m, |s, e| {
            batch_of(
                vec![
                    col_i32(eq[s..e].to_vec()),
                    col_i64(ord[s..e].to_vec()),
                    make_outline_utf8_col(&pay[s..e]),
                ],
                e - s,
            )
        });
        let rb = chunked_batches(m, |s, e| {
            batch_of(
                vec![col_i32(eq[s..e].to_vec()), col_i64(ord[s..e].to_vec())],
                e - s,
            )
        });
        assert_tight_asof_tier(&lb, &s32_l, &rb, &s32_r, &with_eq, 16, m_entries, sb, m);
    }
    {
        let pay = make_payloads(m, |i| format!("asof_left_row_id_{i:07}"));
        let sb: usize = pay.iter().map(String::len).sum();
        assert_eq!(sb, m * 24);
        let mut expected_matched = 0usize;
        let lb = chunked_batches(m, |s, e| {
            let mut lv = ValidityBitmap::all_valid(e - s);
            for g in s..e {
                if g % 10 == 9 {
                    lv.set_null(g - s);
                } else if (g % 64) < 8 {
                    expected_matched += 1;
                }
            }
            batch_of(
                vec![
                    col_i32((s..e).map(|i| (i % 64) as i32).collect()),
                    col_i64_val((s as i64..e as i64).collect(), lv),
                    make_outline_utf8_col(&pay[s..e]),
                ],
                e - s,
            )
        });
        let rb = chunked_batches(m, |s, e| {
            let mut rv = ValidityBitmap::all_valid(e - s);
            for g in s..e {
                if g % 10 == 9 {
                    rv.set_null(g - s);
                }
            }
            batch_of(
                vec![
                    col_i32((s..e).map(|i| (i % 8) as i32).collect()),
                    col_i64_val((s as i64..e as i64).collect(), rv),
                ],
                e - s,
            )
        });
        let (out, pool) = assert_tight_asof_tier(
            &lb,
            &s32_l,
            &rb,
            &s32_r,
            &asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None),
            16,
            m_entries,
            sb,
            m,
        );
        let (mut matched, mut unmatched) = (0usize, 0usize);
        for b in &out {
            for r in 0..b.len() {
                let (leq, lo, req, ro) = (
                    b.columns[0].slice_row_typed_scalar(r),
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[3].slice_row_typed_scalar(r),
                    b.columns[4].slice_row_typed_scalar(r),
                );
                if matches!(leq, ScalarValue::Int32(k) if k < 8) && lo != ScalarValue::Null {
                    assert_eq!(req, leq);
                    assert!(
                        matches!((lo, ro), (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l)
                    );
                    matched += 1;
                } else {
                    assert_eq!((req, ro), (ScalarValue::Null, ScalarValue::Null));
                    unmatched += 1;
                }
            }
        }
        assert_eq!(
            (matched, unmatched),
            (expected_matched, m - expected_matched)
        );
        assert_pool_clean(out, &pool);
    }
}

#[test]
fn asof_empty_right_left_streams_o1_memory_with_null_padding() {
    let left_spec = |lc| asof_spec(JoinKind::AsofLeft, false, lc, 0, AsofCmp::Ge, None);
    let schema = [LogicalType::Utf8, LogicalType::Int64];
    let lb_utf8 = chunked_batches(2 * BATCH_SIZE, |s, e| {
        batch_of(
            vec![
                make_outline_utf8_col(
                    (0..e - s).map(|i| format!("left_utf8_key_{}_{i:08}", s / BATCH_SIZE)),
                ),
                col_i64((s as i64..e as i64).collect()),
            ],
            e - s,
        )
    });
    let l_bytes = arena_bytes(&lb_utf8);
    let tight = BudgetPool::new(l_bytes + 4_096, None);
    let (out, sp) =
        run_asof_collect(&lb_utf8, &schema, &[], &schema, &left_spec(0), &tight, 1).unwrap();
    assert_eq!((sp, out.len()), (0, 2));
    let mut expected_row = 0usize;
    for (bi, b) in out.iter().enumerate() {
        assert_eq!((b.seq().0, b.len()), (bi as u64, BATCH_SIZE));
        for r in 0..b.len() {
            assert_eq!(
                (
                    b.columns[0].slice_row_typed_scalar(r),
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[2].slice_row_typed_scalar(r),
                    b.columns[3].slice_row_typed_scalar(r)
                ),
                (
                    ScalarValue::Utf8(format!("left_utf8_key_{bi}_{r:08}")),
                    sv_i(expected_row as i64),
                    ScalarValue::Null,
                    ScalarValue::Null
                )
            );
            expected_row += 1;
        }
    }
    assert_eq!(expected_row, 2 * BATCH_SIZE);
    assert_pool_clean(out, &tight);

    let (lb_gated, l_gs, r_vs) = (
        gated_variant_batches(false),
        [LogicalType::Bool, LogicalType::Variant],
        [LogicalType::Variant],
    );
    let g_bytes = arena_bytes(&lb_gated);
    assert!(matches!(
        run_asof_collect(
            &lb_gated,
            &l_gs,
            &[],
            &r_vs,
            &left_spec(1),
            &BudgetPool::new(g_bytes + 4_096, None),
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    let (out_g, sp_g) = run_asof_collect(
        &lb_gated,
        &l_gs,
        &[],
        &r_vs,
        &gated_asof_spec(JoinKind::AsofLeft),
        &BudgetPool::new(g_bytes + 4_096, None),
        1,
    )
    .unwrap();
    assert_eq!(
        (
            sp_g,
            total_rows(&out_g),
            out_g[1].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
            out_g[1].columns[2].slice_row_typed_scalar(BATCH_SIZE - 1)
        ),
        (
            0,
            2 * BATCH_SIZE,
            ScalarValue::Bool(true),
            ScalarValue::Null
        )
    );

    assert!(matches!(
        run_asof_with(
            &lb_utf8,
            &schema,
            &[],
            &schema,
            &left_spec(0),
            &BudgetPool::new(l_bytes + 4_096, None),
            1,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));
}

#[cfg(feature = "std")]
#[test]
fn asof_parallel_partitions_release_budget_and_worker_pairs_before_string_emission() {
    let (m, workers, num_parts) = (4_800usize, 4usize, 16usize);
    let exec = ThreadPoolExecutor::new(workers);
    let payloads = make_payloads(m, |i| {
        format!("parallel_asof_utf8_payload_row_sequence_index_{i:06}")
    });
    let total_str_bytes: usize = payloads.iter().map(String::len).sum();
    assert_eq!(total_str_bytes, m * 52);

    let mut expected_matched = 0usize;
    let lb = chunked_batches(m, |s, e| {
        let mut l_val = ValidityBitmap::all_valid(e - s);
        let l_eq: Vec<i64> = (s..e)
            .map(|g| {
                let leq = (g % 64) as i64;
                if g % 8 == 7 {
                    l_val.set_null(g - s);
                } else if leq != 0 {
                    expected_matched += 1;
                }
                leq
            })
            .collect();
        batch_of(
            vec![
                col_i64(l_eq),
                col_i64_val((s as i64..e as i64).collect(), l_val),
                make_outline_utf8_col(&payloads[s..e]),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(m, |s, e| {
        let mut r_val = ValidityBitmap::all_valid(e - s);
        for g in s..e {
            if g >= 63 && g % 12 == 11 {
                r_val.set_null(g - s);
            }
        }
        batch_of(
            vec![
                col_i64((s..e).map(|g| ((g % 63) + 1) as i64).collect()),
                col_i64_val(
                    (s..e).map(|g| if g < 63 { 0 } else { g as i64 }).collect(),
                    r_val,
                ),
            ],
            e - s,
        )
    });

    let ls = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let spec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);
    let est = arena_pair_bytes(&lb, &rb)
        + (m + m + workers * m.div_ceil(num_parts)) * core::mem::size_of::<AsOfEntry24>();
    let limit = est + 4_096;
    assert!(est + total_str_bytes > limit);
    let pool = BudgetPool::new(limit, None);

    let (out, sp) =
        run_asof_with(&lb, &ls, &rb, &I2, &spec, &pool, 7, &exec, &NeverCancel).unwrap();
    assert_eq!((sp, total_rows(&out)), (0, m));
    let mut actual_matched = 0usize;
    for b in &out {
        for r in 0..b.len() {
            let (leq, lo, req, ro) = (
                b.columns[0].slice_row_typed_scalar(r),
                b.columns[1].slice_row_typed_scalar(r),
                b.columns[3].slice_row_typed_scalar(r),
                b.columns[4].slice_row_typed_scalar(r),
            );
            if leq != sv_i(0) && lo != ScalarValue::Null {
                assert_eq!(req, leq);
                assert!(
                    matches!((lo, ro), (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l)
                );
                actual_matched += 1;
            } else {
                assert_eq!((req, ro), (ScalarValue::Null, ScalarValue::Null));
            }
        }
    }
    assert_eq!(actual_matched, expected_matched);
    assert_pool_clean(out, &pool);
}

#[test]
fn range_single_threaded_primitive_u64_releases_partitions_before_string_emission() {
    let (m, num_parts) = (4_200usize, 16usize);
    let payloads = make_payloads(m, |i| format!("range_join_utf8_payload_row_id_{i:05}"));
    let total_str_bytes: usize = payloads.iter().map(String::len).sum();
    assert_eq!(total_str_bytes, m * 36);

    let lb = chunked_batches(m, |s, e| {
        batch_of(
            vec![
                col_i64((s..e).map(|i| (i % 64) as i64).collect()),
                col_i64((s as i64..e as i64).collect()),
                make_outline_utf8_col(&payloads[s..e]),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(m, |s, e| {
        batch_of(
            vec![
                col_i64((s..e).map(|i| (i % 64) as i64).collect()),
                col_i64((s as i64..e as i64).collect()),
                col_i64((s as i64..e as i64).collect()),
            ],
            e - s,
        )
    });
    let (ls, spec, range) = (
        [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
        between_spec(1, 1, 2),
    );

    let base = arena_pair_bytes(&lb, &rb);
    let mut part_counts = [0usize; 16];
    for i in 0..m {
        part_counts[(part_hash_u64(encode_i64((i % 64) as i64), 1) >> 60) as usize] += 1;
    }
    let l_sc = part_counts
        .into_iter()
        .max()
        .unwrap()
        .max(m.div_ceil(num_parts))
        * core::mem::size_of::<AsOfEntry24>();
    let sweep_est = m * core::mem::size_of::<AsOfEntry24>()
        + m * core::mem::size_of::<RightInterval32>()
        + l_sc;
    let limit = base + sweep_est + 4_096;
    assert!(base + sweep_est + total_str_bytes > limit);

    let (out, pool) = assert_tight_range_run(
        &lb,
        &ls,
        &rb,
        &I3,
        &spec,
        range,
        limit,
        Some(base + sweep_est),
        m,
        1,
        &InlineExecutor,
    );
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
        assert_eq!(
            col_scalars(core::slice::from_ref(b), 1),
            col_scalars(core::slice::from_ref(b), 4)
        );
    }
    assert_pool_clean(out, &pool);
}

#[test]
fn range_output_emitter_flush_keeps_batch_seq_contiguous_with_residual_and_semi() {
    let total = BATCH_SIZE + 952;
    let lb = chunked_batches(total, |s, e| {
        batch_of(
            vec![
                col_i64((s as i64..e as i64).collect()),
                col_bool((s..e).map(|i| u8::from(i >= BATCH_SIZE)).collect()),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(total, |s, e| {
        batch_of(
            vec![
                col_i64((s as i64..e as i64).collect()),
                col_i64((s as i64..e as i64).collect()),
            ],
            e - s,
        )
    });
    let (ls, range, pool) = (
        [LogicalType::Int64, LogicalType::Bool],
        between_spec(0, 0, 1),
        BudgetPool::new(usize::MAX, None),
    );

    for kind in [JoinKind::Inner, JoinKind::Semi] {
        let mut ra = ExprArena::new();
        let rid = ra.col(ColId(1));
        let out = run_range_collect(
            &lb,
            &ls,
            &rb,
            &I2,
            &JoinSpec::new(kind, vec![], vec![]).with_residual_arena(ra, rid),
            range,
            &pool,
            1,
        )
        .unwrap();
        assert_eq!((out.len(), out[0].len(), out[0].seq().0), (1, 952, 0));
    }
}

#[test]
fn range_keyless_single_threaded_releases_l_scratch_before_string_emission() {
    let n = 3_000usize;
    let payloads = make_payloads(n, |i| format!("keyless_range_{i:06}"));
    assert_eq!(payloads.iter().map(String::len).sum::<usize>(), n * 20);
    let first_chunk_str_bytes = BATCH_SIZE * 20;

    let lb = chunked_batches(n, |s, e| {
        batch_of(
            vec![
                col_i64((s..e).map(|i| (n - 1 - i) as i64).collect()),
                make_outline_utf8_col(&payloads[s..e]),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(n, |s, e| {
        let ord: Vec<i64> = (s..e).map(|i| (n - 1 - i) as i64).collect();
        batch_of(vec![col_i64(ord.clone()), col_i64(ord)], e - s)
    });
    let (base, l_sc) = (
        arena_pair_bytes(&lb, &rb),
        n * core::mem::size_of::<AsOfEntry24>(),
    );
    let sweep_est = l_sc * 2 + n * core::mem::size_of::<RightInterval32>();
    let limit = base + sweep_est + 4_096;
    assert!(base + sweep_est + first_chunk_str_bytes > limit && first_chunk_str_bytes < l_sc);

    let (out, pool) = assert_tight_range_run(
        &lb,
        &[LogicalType::Int64, LogicalType::Utf8],
        &rb,
        &I2,
        &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
        between_spec(0, 0, 1),
        limit,
        None,
        n,
        1,
        &InlineExecutor,
    );
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
        for r in 0..b.len() {
            let ord_v = b.columns[0].slice_row_typed_scalar(r);
            assert_eq!(
                (&ord_v, &ord_v),
                (
                    &b.columns[2].slice_row_typed_scalar(r),
                    &b.columns[3].slice_row_typed_scalar(r)
                )
            );
            let ScalarValue::Int64(k) = ord_v else {
                panic!("expected Int64 order key");
            };
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(r),
                ScalarValue::Utf8(payloads[n - 1 - k as usize].clone())
            );
        }
    }
    assert_pool_clean(out, &pool);
}

#[cfg(all(feature = "std", not(target_family = "wasm")))]
#[test]
fn range_parallel_outer_and_semi_release_budgets_before_finish_outer() {
    let (m, workers, num_parts) = (4_800usize, 4usize, 16usize);
    let num_batches = m.div_ceil(BATCH_SIZE);
    let (exec, range) = (ThreadPoolExecutor::new(workers), between_spec(1, 1, 2));
    let ls = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];

    let mut l_counts = [0usize; 16];
    for i in 0..m {
        l_counts[(part_hash_u64(encode_i64((i % 256) as i64), 7) >> 60) as usize] += 1;
    }
    l_counts.sort_unstable();
    let l_sc = (l_counts[12..].iter().sum::<usize>() * core::mem::size_of::<AsOfEntry24>())
        .max(workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>());
    let base_sweep_est = m * core::mem::size_of::<AsOfEntry24>()
        + m * core::mem::size_of::<RightInterval32>()
        + l_sc;

    // 1. `JoinKind::Full`: exercises both `l_hit` and `r_hit` per-worker bitmaps.
    {
        let worker_bm = workers * (2 * num_batches) * (32 * core::mem::size_of::<u64>());
        let sweep_est = base_sweep_est + worker_bm;
        let target_per_row = sweep_est.saturating_sub(1_500) / m;
        let (l_len, r_len) = (target_per_row / 2, target_per_row - target_per_row / 2);
        let (l_pad, r_pad) = ("a".repeat(l_len - 16), "b".repeat(r_len - 16));
        let l_pay = make_payloads(m, |i| format!("par_fl_{l_pad}_{i:08}"));
        let r_pay = make_payloads(m, |i| format!("par_fr_{r_pad}_{i:08}"));
        assert_eq!((l_pay[0].len(), r_pay[0].len()), (l_len, r_len));

        let mut expected_matched = 0usize;
        let lb = chunked_batches(m, |s, e| {
            batch_of(
                vec![
                    col_i64((s..e).map(|i| (i % 256) as i64).collect()),
                    col_i64((s as i64..e as i64).collect()),
                    make_outline_utf8_col(&l_pay[s..e]),
                ],
                e - s,
            )
        });
        let rb = chunked_batches(m, |s, e| {
            let r_eq: Vec<i64> = (s..e)
                .map(|i| {
                    let k = (i % 256) as i64;
                    if k < 64 {
                        expected_matched += 1;
                        k
                    } else {
                        256 + k
                    }
                })
                .collect();
            batch_of(
                vec![
                    col_i64(r_eq),
                    col_i64((s as i64..e as i64).collect()),
                    col_i64((s as i64..e as i64).collect()),
                    make_outline_utf8_col(&r_pay[s..e]),
                ],
                e - s,
            )
        });
        assert_eq!((lb.len(), rb.len()), (num_batches, num_batches));
        let rs = [
            LogicalType::Int64,
            LogicalType::Int64,
            LogicalType::Int64,
            LogicalType::Utf8,
        ];
        let base = arena_pair_bytes(&lb, &rb);
        let limit = base + sweep_est + 1_024;
        assert!(
            base + m * (l_len + r_len) <= limit && base + m * (l_len + r_len) + worker_bm > limit
        );

        let (out, pool) = assert_tight_range_run(
            &lb,
            &ls,
            &rb,
            &rs,
            &JoinSpec::new(JoinKind::Full, vec![0], vec![0]),
            range,
            limit,
            Some(base + sweep_est),
            2 * m - expected_matched,
            7,
            &exec,
        );
        let (mut matched, mut left_only, mut right_only) = (0usize, 0usize, 0usize);
        for b in &out {
            for r in 0..b.len() {
                match (
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[4].slice_row_typed_scalar(r),
                ) {
                    (ScalarValue::Int64(l), ScalarValue::Int64(rv)) => {
                        assert_eq!(
                            (l, b.columns[0].slice_row_typed_scalar(r)),
                            (rv, b.columns[3].slice_row_typed_scalar(r))
                        );
                        matched += 1;
                    }
                    (ScalarValue::Int64(l), ScalarValue::Null) => {
                        assert!(
                            l % 256 >= 64
                                && b.columns[6].slice_row_typed_scalar(r) == ScalarValue::Null
                        );
                        left_only += 1;
                    }
                    (ScalarValue::Null, ScalarValue::Int64(rv)) => {
                        assert!(
                            rv % 256 >= 64
                                && b.columns[2].slice_row_typed_scalar(r) == ScalarValue::Null
                        );
                        right_only += 1;
                    }
                    other => panic!("unexpected full-outer row: {other:?}"),
                }
            }
        }
        assert_eq!(
            (matched, left_only, right_only),
            (expected_matched, m - expected_matched, m - expected_matched)
        );
        assert_pool_clean(out, &pool);
    }

    // 2. `JoinKind::Semi`: marks hits into per-worker `l_hit` bitmaps and emits in `finish_outer`.
    {
        let worker_bm = workers * num_batches * (32 * core::mem::size_of::<u64>());
        let sweep_est = base_sweep_est + worker_bm;
        let semi_len = (sweep_est / m).max(24) + 2;
        let matched_count = (sweep_est.saturating_sub(512) / semi_len).min(m);
        let semi_pad = "s".repeat(semi_len - 18);
        let l_pay = make_payloads(m, |i| format!("par_sm_{semi_pad}_{i:010}"));
        assert_eq!(l_pay[0].len(), semi_len);

        let lb = chunked_batches(m, |s, e| {
            batch_of(
                vec![
                    col_i64((s..e).map(|i| (i % 256) as i64).collect()),
                    col_i64((s as i64..e as i64).collect()),
                    make_outline_utf8_col(&l_pay[s..e]),
                ],
                e - s,
            )
        });
        let rb = chunked_batches(m, |s, e| {
            let r_ord: Vec<i64> = (s..e)
                .map(|i| {
                    if i < matched_count {
                        i as i64
                    } else {
                        (i + 10_000) as i64
                    }
                })
                .collect();
            batch_of(
                vec![
                    col_i64((s..e).map(|i| (i % 256) as i64).collect()),
                    col_i64(r_ord.clone()),
                    col_i64(r_ord),
                ],
                e - s,
            )
        });
        assert_eq!(lb.len(), num_batches);
        let base = arena_pair_bytes(&lb, &rb);
        let limit = base + sweep_est + 512;
        assert!(
            base + matched_count * semi_len <= limit
                && base + matched_count * semi_len + worker_bm > limit
        );

        let (out, pool) = assert_tight_range_run(
            &lb,
            &ls,
            &rb,
            &I3,
            &JoinSpec::new(JoinKind::Semi, vec![0], vec![0]),
            range,
            limit,
            Some(base + sweep_est),
            matched_count,
            7,
            &exec,
        );
        for b in &out {
            for r in 0..b.len() {
                let ScalarValue::Int64(v) = b.columns[1].slice_row_typed_scalar(r) else {
                    panic!("expected Int64 semi output order key");
                };
                assert!(
                    (v as usize) < matched_count
                        && b.columns[2].slice_row_typed_scalar(r)
                            == ScalarValue::Utf8(l_pay[v as usize].clone())
                );
            }
        }
        assert_pool_clean(out, &pool);
    }
}

#[test]
fn range_generic_disqualified_and_inverted_between_releases_budget_before_utf8_emission() {
    let (n, valid_l, valid_r) = (3_000usize, 240usize, 10usize);
    let l_keys = make_payloads(n, |i| format!("generic_order_k_{i:04}"));
    let l_pay = make_payloads(n, |i| {
        format!("generic_range_utf8_payload_row_{i:06}_{}", "p".repeat(42))
    });
    assert_eq!(l_pay[0].len(), 80);

    let lb = chunked_batches(n, |s, e| {
        let mut l_val = ValidityBitmap::all_null(e - s);
        for g in s..e {
            if g < valid_l {
                l_val.set_valid(g - s);
            }
        }
        batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Utf8,
                    make_outline_utf8_col(&l_keys[s..e]).data,
                    Some(l_val),
                ),
                make_outline_utf8_col(&l_pay[s..e]),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(n, |s, e| {
        batch_of(
            vec![
                make_outline_utf8_col((s..e).map(|i| {
                    if i < valid_r {
                        "generic_order_k_0000"
                    } else {
                        "zzzzzzzzzzzzzzzzzzzz"
                    }
                })),
                make_outline_utf8_col((s..e).map(|i| {
                    if i < valid_r {
                        "generic_order_k_9999"
                    } else {
                        "aaaaaaaaaaaaaaaaaaaa"
                    }
                })),
            ],
            e - s,
        )
    });

    let u2 = [LogicalType::Utf8, LogicalType::Utf8];
    let base = arena_pair_bytes(&lb, &rb);
    let (l_ib, r_ib) = generic_range_item_bytes(&u2, &u2, 0, 0, Some(1));
    let sweep_est = n * (l_ib + r_ib);
    let limit = base + sweep_est + 16_384;
    assert!(base + sweep_est + BATCH_SIZE * 80 > limit);

    let (out, pool) = assert_tight_range_run(
        &lb,
        &u2,
        &rb,
        &u2,
        &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
        between_spec(0, 0, 1),
        limit,
        Some(base + sweep_est),
        valid_l * valid_r,
        1,
        &InlineExecutor,
    );
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
    }
    assert_pool_clean(out, &pool);

    // Multi-group generic range join exercising `l_refs_buf`/`r_refs_buf` reuse across groups.
    let (big_grp, total_mg) = (BATCH_SIZE + 64, BATCH_SIZE + 76);
    let mg_lb = chunked_batches(total_mg, |s, e| {
        batch_of(
            vec![
                col_i64((s..e).map(|i| i64::from(i >= big_grp)).collect()),
                make_outline_utf8_col((s..e).map(|i| format!("k{i:06}"))),
            ],
            e - s,
        )
    });
    let mg_rb = chunked_batches(total_mg, |s, e| {
        let ord = make_payloads(e - s, |j| format!("k{:06}", s + j));
        batch_of(
            vec![
                col_i64((s..e).map(|i| i64::from(i >= big_grp)).collect()),
                make_outline_utf8_col(&ord),
                make_outline_utf8_col(&ord),
            ],
            e - s,
        )
    });
    let (mg_ls, mg_rs, mg_spec, mg_pool) = (
        [LogicalType::Int64, LogicalType::Utf8],
        [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8],
        JoinSpec::new(JoinKind::Inner, vec![0], vec![0]),
        BudgetPool::new(64 << 20, None),
    );
    assert_eq!(
        total_rows(
            &run_range_collect(
                &mg_lb,
                &mg_ls,
                &mg_rb,
                &mg_rs,
                &mg_spec,
                between_spec(1, 1, 2),
                &mg_pool,
                1
            )
            .unwrap()
        ),
        total_mg
    );
    let mg_lb_small = vec![batch_of(
        vec![
            col_i64(vec![0, 1]),
            make_outline_utf8_col(["k999999", "k999999"]),
        ],
        2,
    )];
    assert_eq!(
        total_rows(
            &run_range_collect(
                &mg_lb_small,
                &mg_ls,
                &mg_rb,
                &mg_rs,
                &mg_spec,
                ineq_spec(1, 1, AsofCmp::Ge),
                &mg_pool,
                1
            )
            .unwrap()
        ),
        total_mg
    );
    assert_eq!(mg_pool.used(), 0);
}

#[test]
fn range_finish_outer_streams_chunks_and_checks_cancellation() {
    let lb = chunked_batches(BATCH_SIZE + 128, |s, e| {
        batch_of(vec![col_i64((s as i64..e as i64).collect())], e - s)
    });
    let (range, pool) = (
        ineq_spec(0, 0, AsofCmp::Ge),
        BudgetPool::new(64 << 20, None),
    );
    let rb_one = [batch_of(vec![col_i64(vec![0])], 1)];

    for (l, r, kind) in [
        (&lb[..], &[][..], JoinKind::Left),
        (&lb[..], &[][..], JoinKind::Anti),
        (&lb[..], &[][..], JoinKind::Full),
        (&[][..], &lb[..], JoinKind::Right),
        (&[][..], &lb[..], JoinKind::Full),
        (&lb[..], &rb_one[..], JoinKind::Semi),
    ] {
        let flag = Arc::new(AtomicBool::new(false));
        let cancel = FlagCancel(Arc::clone(&flag));
        let mut sink = CancelAfterSink::collecting(1, flag);
        let res = execute_range_merge_join(
            l,
            &I1,
            r,
            &I1,
            &JoinSpec::new(kind, vec![], vec![]),
            range,
            &pool,
            1,
            &InlineExecutor,
            &cancel,
            &mut sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)) && sink.batches.len() == 1);
        assert_eq!(
            (sink.batches[0].len(), sink.batches[0].seq().0),
            (BATCH_SIZE, 0)
        );
    }
    assert_eq!(pool.used(), 0);
}

#[test]
fn bounded_domains_huge_int_tolerance_stay_fast_and_mixed_int_uint_stays_exact() {
    let huge = i128::from(u64::MAX) + 1;
    let ts_ns = LogicalType::Timestamp64 {
        unit: TimeUnit::Nanosecond,
        tz_id: 0,
    };

    for (lt, rt, dom) in [
        (
            LogicalType::Int64,
            LogicalType::Int64,
            PhysicalKeyDomain::Int64,
        ),
        (
            LogicalType::Int32,
            LogicalType::Int64,
            PhysicalKeyDomain::Int64,
        ),
        (
            LogicalType::UInt64,
            LogicalType::UInt64,
            PhysicalKeyDomain::UInt64,
        ),
        (
            LogicalType::Date32,
            LogicalType::Date32,
            PhysicalKeyDomain::Date32Days,
        ),
        (
            ts_ns.clone(),
            ts_ns.clone(),
            PhysicalKeyDomain::Timestamp64 {
                unit: TimeUnit::Nanosecond,
            },
        ),
    ] {
        assert_eq!(
            resolve_asof_key_domain(&lt, &rt, Some(tol_i(huge))),
            (dom, ScaledTolerance::None)
        );
    }

    let make_spec = |cmp, tol| asof_spec(JoinKind::AsofInner, false, 0, 0, cmp, Some(tol_i(tol)));
    for (ty, l_col, r_col) in [
        (
            LogicalType::Int64,
            col_i64(vec![i64::MAX]),
            col_i64(vec![i64::MIN]),
        ),
        (
            LogicalType::UInt64,
            col_u64(vec![u64::MAX]),
            col_u64(vec![0]),
        ),
        (
            LogicalType::Date32,
            ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(vec![i32::MAX])),
            ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(vec![i32::MIN])),
        ),
        (
            ts_ns.clone(),
            ColumnVector::new(ts_ns.clone(), ColumnData::FlatI64(vec![i64::MAX])),
            ColumnVector::new(ts_ns.clone(), ColumnData::FlatI64(vec![i64::MIN])),
        ),
    ] {
        let (out, sp) = run_asof_collect(
            &[batch_of(vec![l_col], 1)],
            core::slice::from_ref(&ty),
            &[batch_of(vec![r_col], 1)],
            core::slice::from_ref(&ty),
            &make_spec(AsofCmp::Ge, huge),
            &spill_pool_mb(16, 4),
            1,
        )
        .unwrap();
        assert!(sp > 0 && total_rows(&out) == 1);
    }

    let (mdom, mtol) =
        resolve_asof_key_domain(&LogicalType::UInt64, &LogicalType::Int64, Some(tol_i(huge)));
    assert!(
        matches!(mdom, PhysicalKeyDomain::WideI128 { .. })
            && mtol == ScaledTolerance::U128(huge as u128)
    );

    let exact_diff = i128::from(u64::MAX) - i128::from(i64::MIN);
    assert!(exact_diff > huge);
    let (pool, lb_u64, rb_i64, u1) = (
        BudgetPool::new(16 << 20, None),
        vec![batch_of(vec![col_u64(vec![u64::MAX])], 1)],
        vec![batch_of(vec![col_i64(vec![i64::MIN])], 1)],
        [LogicalType::UInt64],
    );
    for (tol, exp) in [(huge, 0), (exact_diff - 1, 0), (exact_diff, 1)] {
        assert_eq!(
            total_rows(
                &run_asof_collect(
                    &lb_u64,
                    &u1,
                    &rb_i64,
                    &I1,
                    &make_spec(AsofCmp::Ge, tol),
                    &pool,
                    1
                )
                .unwrap()
                .0
            ),
            exp
        );
    }
    for (tol, exp) in [(huge, 0), (exact_diff, 1)] {
        assert_eq!(
            total_rows(
                &run_asof_collect(
                    &rb_i64,
                    &I1,
                    &lb_u64,
                    &u1,
                    &make_spec(AsofCmp::Le, tol),
                    &pool,
                    1
                )
                .unwrap()
                .0
            ),
            exp
        );
    }
}

#[test]
fn range_skewed_equality_key_reserves_scratch_conserves_budget_and_falls_back_to_bnl() {
    let (m, num_parts) = (4_800usize, 16usize);
    let lb = chunked_batches(m, |s, e| {
        batch_of(
            vec![
                col_i64(vec![0; e - s]),
                col_i64((s..e).map(|i| (m - 1 - i) as i64).collect()),
            ],
            e - s,
        )
    });
    let rb = chunked_batches(m, |s, e| {
        let ord: Vec<i64> = (s..e).map(|i| (m - 1 - i) as i64).collect();
        batch_of(
            vec![col_i64(vec![0; e - s]), col_i64(ord.clone()), col_i64(ord)],
            e - s,
        )
    });
    let (spec, range, base) = (
        JoinSpec::new(JoinKind::Full, vec![0], vec![0]),
        between_spec(1, 1, 2),
        arena_pair_bytes(&lb, &rb),
    );
    let entries_b =
        m * (core::mem::size_of::<AsOfEntry24>() + core::mem::size_of::<RightInterval32>());
    let full_sc = m * core::mem::size_of::<AsOfEntry24>();

    let check_run = |limit, min_peak, exec: &dyn Executor| {
        let (out, pool) = assert_tight_range_run(
            &lb, &I2, &rb, &I3, &spec, range, limit, min_peak, m, 5, exec,
        );
        assert_pool_clean(out, &pool);
    };

    check_run(
        base + entries_b + full_sc + 1_024,
        Some(base + entries_b + full_sc),
        &InlineExecutor,
    );
    let init_sc = m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
    assert!(init_sc + 1_024 < full_sc);
    check_run(base + entries_b + init_sc + 1_024, None, &InlineExecutor);

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    {
        let (workers, exec) = (4usize, ThreadPoolExecutor::new(4));
        let worker_bm = workers * (lb.len() + rb.len()) * (32 * core::mem::size_of::<u64>());
        check_run(
            base + entries_b + full_sc + worker_bm + 1_024,
            Some(base + entries_b + full_sc + worker_bm),
            &exec,
        );
        let init_par = workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
        assert!(init_par + 1_024 < full_sc);
        check_run(base + entries_b + init_par + worker_bm + 1_024, None, &exec);
    }
}

#[test]
fn asof_skewed_equality_key_reserves_scratch_falls_back_to_spill_and_conserves_budget() {
    let (m, num_parts) = (4_800usize, 16usize);
    let build_batches = |eq_kind: u8| -> (Vec<OwnedBatch>, Vec<LogicalType>, usize) {
        let dec = LogicalType::Decimal {
            precision: 24,
            scale: 2,
        };
        let batches = chunked_batches(m, |s, e| {
            let ord: Vec<i64> = (s..e).map(|i| (m - 1 - i) as i64).collect();
            let (ec, oc) = match eq_kind {
                0 => (col_i32(vec![0; e - s]), col_i64(ord)),
                1 => (col_i64(vec![0; e - s]), col_i64(ord)),
                2 => (
                    make_outline_utf8_col(core::iter::repeat_n("skew_key", e - s)),
                    col_i64(ord),
                ),
                _ => (
                    col_i64(vec![0; e - s]),
                    ColumnVector::new(
                        dec.clone(),
                        ColumnData::FlatI128(
                            ord.into_iter().map(|v| i128::from(v) * 100).collect(),
                        ),
                    ),
                ),
            };
            batch_of(vec![ec, oc], e - s)
        });
        let (schema, sz) = match eq_kind {
            0 => (vec![LogicalType::Int32, LogicalType::Int64], 16),
            1 => (I2.to_vec(), 24),
            2 => (vec![LogicalType::Utf8, LogicalType::Int64], 24),
            _ => (vec![LogicalType::Int64, dec], 32),
        };
        (batches, schema, sz)
    };
    let spec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);

    for eq_kind in 0..4u8 {
        let (lb, schema, sz) = build_batches(eq_kind);
        let rb = lb.clone();
        let (base, entries_b, full_sc) = (arena_pair_bytes(&lb, &rb), 2 * m * sz, m * sz);
        let check_mode = |workers: usize, exec: &dyn Executor, check_no_spill: bool| {
            let init_sc = workers * m.div_ceil(num_parts) * sz;
            assert!(init_sc + 1_024 < full_sc);

            let ok_pool = BudgetPool::new(base + entries_b + full_sc + 1_024, None);
            let (out, sp) = run_asof_with(
                &lb,
                &schema,
                &rb,
                &schema,
                &spec,
                &ok_pool,
                9,
                exec,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!((sp, total_rows(&out)), (0, m));
            assert!(ok_pool.peak() >= base + entries_b + full_sc);
            assert_pool_clean(out, &ok_pool);

            if check_no_spill {
                let no_sp = BudgetPool::new(base + entries_b + init_sc + 1_024, None);
                assert!(matches!(
                    run_asof_with(
                        &lb,
                        &schema,
                        &rb,
                        &schema,
                        &spec,
                        &no_sp,
                        9,
                        exec,
                        &NeverCancel
                    ),
                    Err(EngineError::OutOfMemory)
                ));
                assert_eq!(no_sp.used(), 0);
            }

            let sp_pool = spill_pool_mb(base + entries_b + init_sc + 1_024, 16);
            let res = run_asof_with(
                &lb,
                &schema,
                &rb,
                &schema,
                &spec,
                &sp_pool,
                9,
                exec,
                &NeverCancel,
            );
            if eq_kind <= 1 {
                let (out, sp) = res.unwrap();
                assert!(sp > 0 && total_rows(&out) == m);
                drop(out);
            } else {
                assert!(matches!(res, Err(EngineError::OutOfMemory)));
            }
            assert_eq!(sp_pool.used(), 0);
        };
        check_mode(1, &InlineExecutor, true);
        #[cfg(all(feature = "std", not(target_family = "wasm")))]
        check_mode(4, &ThreadPoolExecutor::new(4), false);
    }
}
